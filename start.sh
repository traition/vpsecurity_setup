#!/bin/bash
#===============================================================================
# AlmaLinux 10: SSH 密钥(ed25519) + Google Authenticator 双因素认证配置脚本
# 附加: 系统时区 UTC（新用户可选个人时区）、后量子 SSH 密钥交换、firewalld 放行 SSH 端口、fail2ban 防护 SSH
# 用法: sudo bash script.sh -u <用户名> -p <端口> [-z <时区>]
# 示例: sudo bash script.sh -u myadmin -p 7022
# 脚本将自动生成 ed25519 密钥对，公钥写入 authorized_keys；
# 脚本结束时会输出私钥内容供本地保存，随后从服务器删除私钥。
#===============================================================================

set -e

# ---------- 默认值 ----------
USERNAME="ec2-user"
SSHPORT="7022"
USER_TZ=""   # 新用户时区；留空则交互选择（默认 UTC）

# ---------- 解析参数 ----------
while getopts "u:p:z:h" opt; do
    case $opt in
        u) USERNAME="$OPTARG" ;;
        p) SSHPORT="$OPTARG" ;;
        z) USER_TZ="$OPTARG" ;;
        h)
            echo "用法: $0 -u <用户名> -p <端口> [-z <时区，如 Asia/Hong_Kong>]"
            exit 0
            ;;
        *)
            echo "无效参数，使用 -h 查看帮助"
            exit 1
            ;;
    esac
done

# ---------- 权限检查 ----------
if [ "$EUID" -ne 0 ]; then
    echo "请使用 root 用户执行此脚本 (sudo ...)"
    exit 1
fi

# ---------- 设置系统时区为 UTC ----------
echo ">>> 设置系统时区为 UTC ..."
if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone UTC
else
    ln -sf /usr/share/zoneinfo/UTC /etc/localtime
    echo "UTC" > /etc/timezone 2>/dev/null || true
fi

# 校验时区名称是否有效
valid_tz() {
    [ -n "$1" ] && [[ "$1" != *..* ]] && [ -f "/usr/share/zoneinfo/$1" ]
}

# 为用户选择时区并写入 ~/.bashrc（仅对本次新创建的用户调用）
configure_user_tz() {
    local tz="${USER_TZ}"
    if [ -n "${tz}" ] && ! valid_tz "${tz}"; then
        echo "警告: 参数指定的时区 ${tz} 无效，改为交互选择。"
        tz=""
    fi
    while [ -z "${tz}" ]; do
        local input=""
        if [ -r /dev/tty ]; then
            read -r -p "请为用户 ${USERNAME} 选择时区（如 Asia/Hong_Kong、Asia/Shanghai，直接回车默认 UTC）: " input </dev/tty || input=""
        fi
        input="${input:-UTC}"
        if valid_tz "${input}"; then
            tz="${input}"
        else
            echo "无效的时区: ${input}（可用 timedatectl list-timezones 查看）"
            [ -r /dev/tty ] || tz="UTC"
        fi
    done
    local bashrc="/home/${USERNAME}/.bashrc"
    touch "${bashrc}"
    sed -i '/^# >>> user timezone >>>$/,/^# <<< user timezone <<<$/d' "${bashrc}"
    printf '# >>> user timezone >>>\nexport TZ=%s\n# <<< user timezone <<<\n' "${tz}" >> "${bashrc}"
    chown "${USERNAME}:${USERNAME}" "${bashrc}"
    USER_TZ="${tz}"
    echo "用户 ${USERNAME} 时区已设置为 ${tz}（写入 ${bashrc}）"
}

# ---------- 创建用户 ----------
echo ">>> 创建用户 ${USERNAME} ..."
if id "${USERNAME}" &>/dev/null; then
    echo "用户 ${USERNAME} 已存在，跳过创建。"
else
    useradd -m -s /bin/bash "${USERNAME}"
    configure_user_tz
    echo "请设置用户 ${USERNAME} 的密码:"
    while true; do
        if [ ! -r /dev/tty ]; then
            echo "错误：无法读取终端输入。请直接运行脚本而不是通过 stdin 管道。"
            exit 1
        fi

        read -s -p "New password: " PASSWORD1 </dev/tty
        echo
        read -s -p "Retype new password: " PASSWORD2 </dev/tty
        echo

        if [ "${PASSWORD1}" != "${PASSWORD2}" ]; then
            echo "两次输入的密码不一致，请重新输入。"
            continue
        fi

        if [ -z "${PASSWORD1}" ]; then
            echo "密码不能为空，请重新输入。"
            continue
        fi

        if command -v chpasswd >/dev/null 2>&1; then
            echo "${USERNAME}:${PASSWORD1}" | chpasswd
        else
            echo "${PASSWORD1}" | passwd --stdin "${USERNAME}"
        fi

        if [ $? -eq 0 ]; then
            break
        fi

        echo "设置密码失败，请重新输入。"
    done
fi

# ---------- 安装所需软件 ----------
echo ">>> 安装 EPEL 与必要软件包 ..."
dnf install -y epel-release || echo "EPEL 安装失败，继续尝试安装剩余包"
dnf install -y google-authenticator sudo expect fail2ban firewalld

# ---------- 加入 wheel 组 ----------
usermod -aG wheel "${USERNAME}"

# ---------- 本地生成 ed25519 密钥对并部署公钥 ----------
echo ">>> 在本地生成 ed25519 密钥对 ..."
SSH_DIR="/home/${USERNAME}/.ssh"
AUTH_KEYS="${SSH_DIR}/authorized_keys"
SSH_PRIV_KEY="${SSH_DIR}/id_ed25519"
mkdir -p "${SSH_DIR}"
chmod 700 "${SSH_DIR}"

# 在 /tmp 下生成临时密钥（缓存）
TMP_KEY="/tmp/tmp_ssh_key_${USERNAME}"
ssh-keygen -t ed25519 -f "${TMP_KEY}" -N "" -C "${USERNAME}@$(hostname)" >/dev/null 2>&1

# 将公钥写入 authorized_keys（覆盖以保证只允许该密钥）
cat "${TMP_KEY}.pub" > "${AUTH_KEYS}"
echo "公钥已写入 ${AUTH_KEYS}"

# 将私钥移动到用户 .ssh 目录（脚本结束前会输出并删除）
mv "${TMP_KEY}" "${SSH_PRIV_KEY}"
chmod 600 "${SSH_PRIV_KEY}"
chown -R "${USERNAME}:${USERNAME}" "${SSH_DIR}"
echo "私钥已生成: ${SSH_PRIV_KEY}（脚本结束时会输出内容并删除）"

# 清理 /tmp 下的临时公钥文件（私钥已移走）
rm -f "${TMP_KEY}.pub"

# ---------- 修改 SSH 主配置文件 ----------
echo ">>> 修改 SSH 配置 /etc/ssh/sshd_config ..."
SSHD_CFG="/etc/ssh/sshd_config"
declare -A SETTINGS=(
    ["Port"]="${SSHPORT}"
    ["LoginGraceTime"]="30s"
    ["PermitRootLogin"]="no"
    ["PasswordAuthentication"]="no"
    ["PubkeyAuthentication"]="yes"
    ["ChallengeResponseAuthentication"]="yes"
    ["UsePAM"]="yes"
    ["KbdInteractiveAuthentication"]="yes"
    ["AuthenticationMethods"]="publickey,keyboard-interactive"
)

for KEY in "${!SETTINGS[@]}"; do
    VALUE="${SETTINGS[$KEY]}"
    if grep -qE "^[#]?${KEY}\b" "${SSHD_CFG}"; then
        sed -i "s|^#\?${KEY}\b.*|${KEY} ${VALUE}|" "${SSHD_CFG}"
    else
        echo "${KEY} ${VALUE}" >> "${SSHD_CFG}"
    fi
done

# ---------- 处理 drop-in 配置文件 ----------
echo ">>> 处理 /etc/ssh/sshd_config.d/50-redhat.conf ..."
REDHAT_CFG="/etc/ssh/sshd_config.d/50-redhat.conf"
if [ -f "${REDHAT_CFG}" ]; then
    if grep -qE "^[#]?ChallengeResponseAuthentication" "${REDHAT_CFG}"; then
        sed -i 's/^#\?ChallengeResponseAuthentication.*/ChallengeResponseAuthentication yes/' "${REDHAT_CFG}"
    else
        echo "ChallengeResponseAuthentication yes" >> "${REDHAT_CFG}"
    fi
fi

CLOUD_CFG="/etc/ssh/sshd_config.d/50-cloud-init.conf"
if [ -f "${CLOUD_CFG}" ]; then
    echo ">>> 处理 ${CLOUD_CFG} ..."
    sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' "${CLOUD_CFG}"
fi

# ---------- 启用后量子密钥交换算法 ----------
echo ">>> 配置后量子 KexAlgorithms (/etc/ssh/sshd_config.d/00-pqc-only.conf) ..."
PQC_CFG="/etc/ssh/sshd_config.d/00-pqc-only.conf"
mkdir -p /etc/ssh/sshd_config.d
tee "${PQC_CFG}" >/dev/null <<'EOF'
KexAlgorithms mlkem768x25519-sha256,mlkem1024nistp384-sha384,mlkem768nistp256-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com
EOF
chmod 644 "${PQC_CFG}"

# ---------- 验证 SSH 配置并重启 ----------
echo ">>> 测试 SSH 配置 ..."
if ! sshd -t; then
    if [ -f "${PQC_CFG}" ]; then
        echo "警告: 当前 OpenSSH 可能不支持所配置的后量子算法，移除 ${PQC_CFG} 后重试 ..."
        rm -f "${PQC_CFG}"
    fi
    if ! sshd -t; then
        echo "错误: sshd 配置测试失败，请检查配置文件。"
        exit 1
    fi
    echo "警告: 已回退为不启用后量子算法，请升级 OpenSSH（需 9.9+）。"
fi

# ---------- 配置 firewalld 放行 SSH 端口 ----------
echo ">>> 配置 firewalld，放行 TCP ${SSHPORT} ..."
systemctl enable --now firewalld
firewall-cmd --permanent --add-port="${SSHPORT}/tcp"
firewall-cmd --reload
firewall-cmd --list-ports

echo ">>> 重启 sshd 服务 ..."
systemctl restart sshd
systemctl status sshd --no-pager

# ---------- 配置 fail2ban 保护 SSH ----------
echo ">>> 配置 fail2ban（sshd 防护）..."
FAIL2BAN_JAIL="/etc/fail2ban/jail.d/sshd.local"
cat > "${FAIL2BAN_JAIL}" <<EOF
[sshd]
enabled = true
port = ${SSHPORT}
backend = systemd
journalmatch = _SYSTEMD_UNIT=sshd.service + _COMM=sshd
maxretry = 5
findtime = 600
bantime = 3600
EOF

systemctl enable --now fail2ban
systemctl restart fail2ban
fail2ban-client status sshd 2>/dev/null || echo "fail2ban 已启动，sshd jail 将在首次失败登录后生效"

# ---------- 自动配置 Google Authenticator（命令行参数方式）----------
echo "============================================="
echo "接下来将以 ${USERNAME} 身份配置 Google Authenticator"
echo "============================================="

# 非交互必须用 -C；输出用 tee 同步到终端（勿只重定向到文件，否则看不到 QR/密钥）
# -r/-R 必须成对，使用粘连写法 -r3 -R30
GA_LOG="/tmp/ga_output_${USERNAME}.txt"
GA_FILE="/home/${USERNAME}/.google_authenticator"
GA_BASE='google-authenticator -t -f -C -d -w 3 -e 5 -Q ANSI'

run_ga() {
    local extra_opts="$1"
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "${USERNAME}" -- ${GA_BASE} ${extra_opts}
    else
        su - "${USERNAME}" -c "${GA_BASE} ${extra_opts}"
    fi
}

set +e
run_ga '-r3 -R30' 2>&1 | tee "${GA_LOG}"
GA_RC=${PIPESTATUS[0]}
set -e

if [ "${GA_RC}" -ne 0 ] && grep -q 'Must set -r when setting -R' "${GA_LOG}"; then
    echo ">>> 速率限制选项不兼容，改用 -u（禁用速率限制）重试 ..."
    set +e
    run_ga '-u' 2>&1 | tee "${GA_LOG}"
    GA_RC=${PIPESTATUS[0]}
    set -e
fi

if [ "${GA_RC}" -ne 0 ]; then
    echo "错误: Google Authenticator 配置失败（退出码 ${GA_RC}）。"
    exit 1
fi

if [ ! -s "${GA_FILE}" ]; then
    echo "错误: 未生成 ${GA_FILE}，配置可能未真正完成。"
    exit 1
fi

if ! grep -q 'Your new secret key is:' "${GA_LOG}" 2>/dev/null; then
    echo "警告: 日志中未找到密钥输出，请检查 ${GA_LOG} 或手动运行:"
    echo "  runuser -u ${USERNAME} -- ${GA_BASE} -u"
fi

echo ""
echo "============================================="
echo "⚠️  重要：请立即保存上面显示的 5 个紧急备用验证码！"
echo "这些备用码可在手机丢失时用于登录，务必妥善保管。"
echo "QR 码/密钥已保存，请用 Google Authenticator 应用扫描二维码或手动输入密钥。"
echo "============================================="


# ---------- PAM 配置 ----------
echo ">>> 配置 PAM 模块 ..."

PAM_SSHD="/etc/pam.d/sshd"
if ! grep -q "pam_google_authenticator.so" "${PAM_SSHD}"; then
    if grep -q '^#%PAM-1.0' "${PAM_SSHD}"; then
        sed -i '/^#%PAM-1.0/a auth required pam_google_authenticator.so' "${PAM_SSHD}"
    else
        sed -i '1i auth required pam_google_authenticator.so' "${PAM_SSHD}"
    fi
    echo "已添加 google_authenticator 到 ${PAM_SSHD}"
else
    echo "${PAM_SSHD} 已包含 google_authenticator"
fi

# 已启用 2FA 时，注释会与 keyboard-interactive 冲突的 password-auth / postlogin
comment_pam_line_if_active() {
    local pattern="$1"
    local desc="$2"
    if grep -qE "^[[:space:]]*${pattern}[[:space:]]*$" "${PAM_SSHD}"; then
        sed -i -E "/^[[:space:]]*${pattern}[[:space:]]*$/{
            /^[[:space:]]*#/! s/^([[:space:]]*)auth/\1#auth/
        }" "${PAM_SSHD}"
        echo "已注释 ${PAM_SSHD} 中的: ${desc}"
    fi
}
comment_pam_line_if_active 'auth[[:space:]]+substack[[:space:]]+password-auth' \
    'auth substack password-auth'
comment_pam_line_if_active 'auth[[:space:]]+include[[:space:]]+postlogin' \
    'auth include postlogin'

PAM_SYS="/etc/pam.d/system-auth"
if [ -f "${PAM_SYS}" ]; then
    cp "${PAM_SYS}" "${PAM_SYS}.bak"
    if ! grep -q "pam_google_authenticator.so" "${PAM_SYS}"; then
        sed -i '0,/^auth/s/^auth/auth required pam_google_authenticator.so\nauth/' "${PAM_SYS}"
        echo "已添加 google_authenticator 到 ${PAM_SYS}"
    else
        echo "${PAM_SYS} 已包含 google_authenticator"
    fi
fi

echo ">>> 验证 sudo PAM 配置 ..."
if grep -q system-auth /etc/pam.d/sudo; then
    echo "sudo 已包含 system-auth，sudo 时将触发 2FA。"
else
    echo "警告: sudo 未引用 system-auth，sudo 时可能不需要 2FA。请手动检查 /etc/pam.d/sudo。"
fi

echo "============================================="
echo "配置完成！请验证以下功能："
echo "0. 系统时区: $(timedatectl show -p Timezone --value 2>/dev/null || echo 'UTC')；用户时区: ${USER_TZ:-未变更（用户已存在）}"
echo "   SSH 密钥交换: 仅后量子算法（${PQC_CFG}）；客户端需 OpenSSH 9.9+ 才能连接"
echo "   防火墙: firewalld 已放行 TCP ${SSHPORT}；fail2ban 已启用 sshd 防护"
echo "1. 将下方输出的私钥保存到本地文件，并执行 chmod 600 <私钥文件>"
echo "   登录: ssh -i <私钥文件> ${USERNAME}@<服务器IP> -p ${SSHPORT}"
echo "   预期: 密钥 + 2FA 验证码"
echo "2. 登录后执行 sudo whoami，应要求输入 2FA 验证码"
echo "3. 尝试 root 登录应被拒绝: ssh root@<IP> -p ${SSHPORT}"
echo "============================================="

echo ""
echo "============================================="
echo "⚠️  SSH 私钥内容（请立即复制保存到本地，随后将从服务器删除）"
echo "============================================="
if [ -f "${SSH_PRIV_KEY}" ]; then
    cat "${SSH_PRIV_KEY}"
    rm -f "${SSH_PRIV_KEY}"
    echo "============================================="
    echo "服务器私钥已删除: ${SSH_PRIV_KEY}"
else
    echo "警告: 未找到私钥文件 ${SSH_PRIV_KEY}"
    echo "============================================="
fi
echo "============================================="