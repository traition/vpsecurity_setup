#!/bin/bash
#===============================================================================
# AlmaLinux 10: SSH 公钥 + Google Authenticator 双因素认证 + 后量子 SSH 配置脚本
# 附加: 系统时区 UTC（新用户可选个人时区）、firewalld 放行 SSH 端口、fail2ban 防护 SSH
#
# 用法:
#   sudo bash start.sh -u <用户名> -p <端口> -k <公钥或公钥文件> [-z <时区>] [--allow-ssh-secrets]
#   sudo bash start.sh --retry-pqc        # 回滚后重新启用后量子 KexAlgorithms
#
# 安全模型（防 "先录制、后量子解密"）:
#   - 脚本在控制台运行: 直接设置密码、生成 TOTP 并显示密钥/QR/备用码。
#   - 脚本在 SSH 会话中运行（该会话可能不是后量子加密）: 不输出任何机密。
#       * 不提示输入密码（用户以锁定密码创建）；
#       * 不生成 TOTP；该用户在首次登录前仅要求 publickey（Match 块），不放宽 PAM；
#       * 新 sshd 仅允许后量子 KexAlgorithms；用户首次通过后量子 SSH 登录时，
#         被强制执行 passwd + 2FA 注册，机密只经后量子通道传输；
#       * 10 分钟内无人成功登录则自动回滚为默认 KEX（回滚后强制流程拒绝执行）。
#   - 不再在服务器生成 SSH 私钥，仅接收客户端生成的公钥（-k，或运行时粘贴）。
#   - --allow-ssh-secrets: 明确接受风险，在 SSH 会话中也按控制台方式输出机密。
#===============================================================================

set -e

# ---------- 常量 ----------
PQC_CFG="/etc/ssh/sshd_config.d/00-pqc-only.conf"
PQC_KEX="mlkem768x25519-sha256,mlkem1024nistp384-sha384,mlkem768nistp256-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com"
SSHD_CFG="/etc/ssh/sshd_config"
STATE_DIR="/var/lib/vpsec"
HELPER_FIRST="/usr/local/sbin/vpsec-first-login"
HELPER_ROLLBACK="/usr/local/sbin/vpsec-pqc-rollback"
HELPER_CONFIRM="/usr/local/sbin/vpsec-pq-confirm"
ROLLBACK_UNIT="vpsec-pqc-rollback"
ROLLBACK_MIN=10
MARK_BEGIN="# >>> vpsec first-login >>>"
MARK_END="# <<< vpsec first-login <<<"

# ---------- 默认值 ----------
USERNAME="ec2-user"
SSHPORT="7022"
USER_TZ=""            # 新用户时区；留空则交互选择（默认 UTC）
PUBKEY_ARG=""         # -k: 公钥字符串或文件路径
ALLOW_SSH_SECRETS=0
RETRY_PQC=0

usage() {
    echo "用法: $0 -u <用户名> -p <端口> -k <公钥或公钥文件> [-z <时区>] [--allow-ssh-secrets]"
    echo "      $0 --retry-pqc"
}

# ---------- 解析参数 ----------
while [ $# -gt 0 ]; do
    case "$1" in
        -u) USERNAME="${2:?缺少用户名}"; shift 2 ;;
        -p) SSHPORT="${2:?缺少端口}"; shift 2 ;;
        -z) USER_TZ="${2:?缺少时区}"; shift 2 ;;
        -k) PUBKEY_ARG="${2:?缺少公钥}"; shift 2 ;;
        --allow-ssh-secrets) ALLOW_SSH_SECRETS=1; shift ;;
        --retry-pqc) RETRY_PQC=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "无效参数: $1"; usage; exit 1 ;;
    esac
done

# ---------- 权限检查 ----------
if [ "$EUID" -ne 0 ]; then
    echo "请使用 root 用户执行此脚本 (sudo ...)"
    exit 1
fi

# ---------- 公共函数 ----------
# 判断当前是否处于 SSH 会话（环境变量 + 父进程链中是否有 sshd；sudo 会清除环境变量）
is_ssh_session() {
    [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_TTY:-}" ] && return 0
    local pid=$$ comm
    while [ -n "${pid}" ] && [ "${pid}" -gt 1 ] 2>/dev/null; do
        comm=$(cat "/proc/${pid}/comm" 2>/dev/null || true)
        case "${comm}" in sshd*) return 0 ;; esac
        pid=$(awk '{print $4}' "/proc/${pid}/stat" 2>/dev/null || true)
    done
    return 1
}

# 写入后量子配置并安排回滚定时器；调用后由调用者重启 sshd
apply_pqc_config() {
    mkdir -p /etc/ssh/sshd_config.d
    tee "${PQC_CFG}" >/dev/null <<EOF
KexAlgorithms ${PQC_KEX}
EOF
    chmod 644 "${PQC_CFG}"
    if ! sshd -t; then
        rm -f "${PQC_CFG}"
        echo "错误: sshd 不接受后量子 KexAlgorithms（OpenSSH 需 9.9+）。已移除 ${PQC_CFG}，未重启 sshd。"
        exit 1
    fi
}

schedule_rollback() {
    systemctl stop "${ROLLBACK_UNIT}.timer" 2>/dev/null || true
    systemctl reset-failed "${ROLLBACK_UNIT}.service" 2>/dev/null || true
    systemd-run --quiet --unit="${ROLLBACK_UNIT}" --on-active="${ROLLBACK_MIN}m" "${HELPER_ROLLBACK}"
    echo "已安排 ${ROLLBACK_MIN} 分钟后自动回滚：若期间没有成功的后量子 SSH 登录，将恢复默认 KEX。"
}

# 安装辅助脚本（回滚 / 登录确认 / 首次登录强制配置）
install_helpers() {
    mkdir -p "${STATE_DIR}"
    chmod 755 "${STATE_DIR}"

    cat > "${HELPER_ROLLBACK}" <<'HELPER_EOF'
#!/bin/bash
# 后量子登录未在限定时间内确认 -> 回滚为默认 KEX
PQC_CFG="/etc/ssh/sshd_config.d/00-pqc-only.conf"
[ -f "${PQC_CFG}" ] || exit 0
rm -f "${PQC_CFG}"
if sshd -t; then
    systemctl restart sshd
fi
touch /var/lib/vpsec/rolled-back
logger -p auth.warning -t vpsec "未检测到后量子 SSH 登录，已回滚 ${PQC_CFG}；请在控制台运行 start.sh --retry-pqc"
HELPER_EOF

    cat > "${HELPER_CONFIRM}" <<'HELPER_EOF'
#!/bin/bash
# pam_exec session: PQ-only 配置生效期间，任何成功登录必然使用后量子 KEX -> 取消回滚
[ "${PAM_TYPE:-}" = "open_session" ] || exit 0
[ -f /etc/ssh/sshd_config.d/00-pqc-only.conf ] || exit 0
if systemctl is-active --quiet vpsec-pqc-rollback.timer; then
    systemctl stop vpsec-pqc-rollback.timer
    logger -p auth.notice -t vpsec "后量子 SSH 登录已确认（用户 ${PAM_USER:-?}），回滚已取消"
fi
exit 0
HELPER_EOF

    cat > "${HELPER_FIRST}" <<'HELPER_EOF'
#!/bin/bash
# 首次登录强制配置（以 root 经 sudo 运行，仅限目标用户）：passwd + Google Authenticator
PQC_CFG="/etc/ssh/sshd_config.d/00-pqc-only.conf"
SSHD_CFG="/etc/ssh/sshd_config"
STATE_DIR="/var/lib/vpsec"
U="${SUDO_USER:-}"

if [ "$(id -u)" -ne 0 ] || [ -z "${U}" ] || [ ! -f "${STATE_DIR}/pending-${U}" ]; then
    echo "没有待处理的首次登录配置。"
    exit 1
fi
if [ ! -f "${PQC_CFG}" ]; then
    echo "后量子 SSH 已回滚，本会话可能不是后量子加密，拒绝传输密码/2FA 机密。"
    echo "请在服务器控制台运行: sudo bash start.sh --retry-pqc，然后重新登录。"
    exit 1
fi
if [ ! -t 0 ] || [ ! -t 1 ]; then
    echo "需要交互终端，请使用: ssh -t ..."
    exit 1
fi

GA_FILE="/home/${U}/.google_authenticator"
echo "============================================="
echo "首次登录配置（本会话使用后量子密钥交换）"
echo "============================================="

case "$(passwd -S "${U}" | awk '{print $2}')" in
    L|LK)
        echo "请设置用户 ${U} 的密码（用于 sudo）:"
        until passwd "${U}"; do echo "设置失败，请重试。"; done
        ;;
esac

SAVED="${STATE_DIR}/ga-${U}.txt"   # 暂存注册输出（root 只读），确认保存后删除
if [ ! -s "${GA_FILE}" ]; then
    GA_BASE=(google-authenticator -t -f -C -d -w 3 -e 5 -Q ANSI)
    run_ga() { runuser -u "${U}" -- env HOME="/home/${U}" "${GA_BASE[@]}" "$@"; }
    ( umask 077; : > "${SAVED}" )
    { run_ga -r3 -R30 || run_ga -u || true; } 2>&1 | tee "${SAVED}"
elif [ -s "${SAVED}" ]; then
    echo "上次注册尚未确认保存，重新显示："
    cat "${SAVED}"
fi
if [ ! -s "${GA_FILE}" ]; then
    rm -f "${SAVED}"
    echo "错误: Google Authenticator 配置失败，请重新登录重试。"
    exit 1
fi

# 必须由用户明确确认后才结束会话；客户端提前断开时，重新登录会再次显示上述内容
echo ""
echo "============================================="
echo "⚠️  请立即保存上面的密钥/QR 与 5 个紧急备用码！"
echo "    在你确认之前不会完成配置，会话也不会自动结束。"
echo "    若不慎断开，重新登录可再次查看。"
echo "============================================="
while true; do
    read -r -p "已保存并已在验证器 App 中添加？输入 SAVED 继续: " ANS || exit 1
    [ "${ANS}" = "SAVED" ] && break
done
rm -f "${SAVED}"

# ---- 收尾：恢复严格 2FA、取消强制命令 ----
rm -f "${STATE_DIR}/pending-${U}"
if ! ls "${STATE_DIR}"/pending-* >/dev/null 2>&1; then
    for f in /etc/pam.d/sshd /etc/pam.d/system-auth; do
        [ -f "$f" ] && sed -i '/pam_google_authenticator\.so/ s/[[:space:]]\+nullok//' "$f"
    done
    sed -i '/# vpsec-pending$/d' /etc/pam.d/sshd
fi
sed -i '/^# >>> vpsec first-login >>>$/,/^# <<< vpsec first-login <<<$/d' "${SSHD_CFG}"
rm -f /etc/sudoers.d/vpsec-first-login
if sshd -t; then systemctl reload sshd; fi
echo "配置完成，2FA 已强制启用。请断开并重新登录（密钥 + 验证码）。"
HELPER_EOF

    chmod 700 "${HELPER_FIRST}" "${HELPER_ROLLBACK}" "${HELPER_CONFIRM}"
    chown root:root "${HELPER_FIRST}" "${HELPER_ROLLBACK}" "${HELPER_CONFIRM}"
}

# ---------- --retry-pqc 模式 ----------
if [ "${RETRY_PQC}" -eq 1 ]; then
    echo ">>> 重新启用后量子 KexAlgorithms ..."
    install_helpers
    rm -f "${STATE_DIR}/rolled-back"
    apply_pqc_config
    schedule_rollback
    systemctl restart sshd
    echo "已重启 sshd。请在 ${ROLLBACK_MIN} 分钟内用支持后量子的客户端登录:"
    echo "  ssh -o KexAlgorithms=mlkem768x25519-sha256 -p <端口> <用户>@<IP>"
    exit 0
fi

# ---------- 运行环境判断 ----------
if is_ssh_session && [ "${ALLOW_SSH_SECRETS}" -ne 1 ]; then
    SECRET_MODE="deferred"
    echo ">>> 检测到 SSH 会话：为避免机密经非后量子通道传输，将推迟密码/2FA 注册到首次后量子登录。"
else
    SECRET_MODE="console"
    if is_ssh_session; then
        echo "⚠️  已指定 --allow-ssh-secrets：机密将经当前 SSH 会话输出，请确认该会话为后量子加密。"
    fi
fi

# ---------- 检查 OpenSSH 是否支持所需算法 ----------
if command -v ssh >/dev/null 2>&1 && ! ssh -Q kex 2>/dev/null | grep -qx 'mlkem768x25519-sha256'; then
    echo "错误: 当前 OpenSSH 不支持 mlkem768x25519-sha256（需 OpenSSH 9.9+），请先升级后再运行。"
    exit 1
fi

# ---------- 读取并校验公钥 ----------
load_pubkey() {
    local raw="${PUBKEY_ARG}"
    if [ -z "${raw}" ]; then
        if [ ! -r /dev/tty ]; then
            echo "错误: 必须通过 -k 提供公钥（无法读取终端输入）。"
            exit 1
        fi
        read -r -p "请粘贴客户端生成的 SSH 公钥（一行，如 ssh-ed25519 AAAA...）: " raw </dev/tty
    fi
    if [ -f "${raw}" ]; then
        raw=$(grep -v '^[[:space:]]*$' "${raw}" | head -n 1)
    fi
    local tmp
    tmp=$(mktemp)
    printf '%s\n' "${raw}" > "${tmp}"
    if [ -z "${raw}" ] || [ "$(wc -l < "${tmp}")" -ne 1 ] || ! ssh-keygen -l -f "${tmp}" >/dev/null 2>&1; then
        rm -f "${tmp}"
        echo "错误: 公钥无效。请提供一行有效的 OpenSSH 公钥（切勿提供私钥）。"
        exit 1
    fi
    rm -f "${tmp}"
    PUBKEY="${raw}"
}
load_pubkey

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
    if [ "${SECRET_MODE}" = "deferred" ]; then
        passwd -l "${USERNAME}" >/dev/null
        echo "用户 ${USERNAME} 以锁定密码创建；密码将在首次后量子登录时设置。"
    else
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

            if echo "${USERNAME}:${PASSWORD1}" | chpasswd; then
                break
            fi

            echo "设置密码失败，请重新输入。"
        done
    fi
fi

# ---------- 安装所需软件 ----------
echo ">>> 安装 EPEL 与必要软件包 ..."
. /etc/os-release 2>/dev/null || true
echo "系统: ${PRETTY_NAME:-未知}"
# EPEL 10 的部分依赖位于 CRB 仓库，需先启用
dnf install -y 'dnf-command(config-manager)' >/dev/null 2>&1 || true
dnf config-manager --set-enabled crb 2>/dev/null || /usr/bin/crb enable 2>/dev/null || true
if ! dnf install -y epel-release; then
    echo "错误: epel-release 安装失败。本脚本面向 AlmaLinux/RHEL 系；Amazon Linux 等发行版没有 EPEL，fail2ban/google-authenticator 需自行提供。"
    exit 1
fi
dnf makecache -y || true
if ! dnf install -y google-authenticator sudo fail2ban firewalld; then
    echo "错误: 软件包安装失败。请检查: dnf repolist（应含 epel、crb）、dnf info fail2ban google-authenticator"
    exit 1
fi

# ---------- 加入 wheel 组 ----------
usermod -aG wheel "${USERNAME}"

# ---------- 部署客户端公钥（服务器不生成私钥）----------
echo ">>> 部署公钥 ..."
SSH_DIR="/home/${USERNAME}/.ssh"
AUTH_KEYS="${SSH_DIR}/authorized_keys"
mkdir -p "${SSH_DIR}"
chmod 700 "${SSH_DIR}"
printf '%s\n' "${PUBKEY}" > "${AUTH_KEYS}"
chmod 600 "${AUTH_KEYS}"
chown -R "${USERNAME}:${USERNAME}" "${SSH_DIR}"
echo "公钥已写入 ${AUTH_KEYS}（覆盖以保证只允许该密钥）"

# ---------- 修改 SSH 主配置文件 ----------
echo ">>> 修改 SSH 配置 ${SSHD_CFG} ..."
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

# 先移除旧的 Match 块，避免新增配置项被错误地归入 Match 作用域
sed -i "/^${MARK_BEGIN//\//\\/}\$/,/^${MARK_END//\//\\/}\$/d" "${SSHD_CFG}"

for KEY in "${!SETTINGS[@]}"; do
    VALUE="${SETTINGS[$KEY]}"
    if grep -qE "^[#]?${KEY}\b" "${SSHD_CFG}"; then
        sed -i "s|^#\?${KEY}\b.*|${KEY} ${VALUE}|" "${SSHD_CFG}"
    else
        echo "${KEY} ${VALUE}" >> "${SSHD_CFG}"
    fi
done

# ---------- 处理 drop-in 配置文件 ----------
REDHAT_CFG="/etc/ssh/sshd_config.d/50-redhat.conf"
if [ -f "${REDHAT_CFG}" ]; then
    echo ">>> 处理 ${REDHAT_CFG} ..."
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

# ---------- 推迟模式：首次登录强制配置（passwd + 2FA）----------
install_helpers
GA_FILE="/home/${USERNAME}/.google_authenticator"
PENDING=0
if [ "${SECRET_MODE}" = "deferred" ]; then
    case "$(passwd -S "${USERNAME}" | awk '{print $2}')" in L|LK) PENDING=1 ;; esac
    [ -s "${GA_FILE}" ] || PENDING=1
fi
rm -f "${STATE_DIR}/pending-${USERNAME}" /etc/sudoers.d/vpsec-first-login
if [ "${PENDING}" -eq 1 ]; then
    echo ">>> 配置首次登录强制流程（passwd + 2FA 注册）..."
    touch "${STATE_DIR}/pending-${USERNAME}"
    cat > /etc/sudoers.d/vpsec-first-login <<EOF
${USERNAME} ALL=(root) NOPASSWD: ${HELPER_FIRST}
EOF
    chmod 440 /etc/sudoers.d/vpsec-first-login
    visudo -cf /etc/sudoers.d/vpsec-first-login >/dev/null
    # Match 块必须位于主配置文件末尾
    cat >> "${SSHD_CFG}" <<EOF
${MARK_BEGIN}
Match User ${USERNAME}
    AuthenticationMethods publickey
    ForceCommand /usr/bin/sudo -n ${HELPER_FIRST}
${MARK_END}
EOF
fi

# ---------- 启用后量子密钥交换（仅后量子算法）----------
echo ">>> 配置后量子 KexAlgorithms (${PQC_CFG}) ..."
apply_pqc_config
echo "⚠️  sshd 将仅接受后量子密钥交换：客户端需 OpenSSH 9.9+。"
echo "    当前会话保持打开；请在新终端测试："
echo "    ssh -o KexAlgorithms=mlkem768x25519-sha256 -i <私钥> -p ${SSHPORT} ${USERNAME}@<服务器IP>"

# ---------- 验证 SSH 配置 ----------
echo ">>> 测试 SSH 配置 ..."
if ! sshd -t; then
    rm -f "${PQC_CFG}"
    echo "错误: sshd 配置测试失败，请检查配置文件。"
    exit 1
fi

# ---------- 配置 firewalld 放行 SSH 端口 ----------
echo ">>> 配置 firewalld，放行 TCP ${SSHPORT} ..."
systemctl enable --now firewalld
firewall-cmd --permanent --add-port="${SSHPORT}/tcp"
firewall-cmd --reload
firewall-cmd --list-ports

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

# ---------- 控制台模式：立即配置 Google Authenticator ----------
if [ "${SECRET_MODE}" = "console" ]; then
    echo "============================================="
    echo "接下来将以 ${USERNAME} 身份配置 Google Authenticator"
    echo "============================================="

    # 非交互必须用 -C；输出用 tee 同步到终端（勿只重定向到文件，否则看不到 QR/密钥）
    # -r/-R 必须成对，使用粘连写法 -r3 -R30
    GA_LOG="/tmp/ga_output_${USERNAME}.txt"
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
    ( umask 077; : > "${GA_LOG}" )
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
        rm -f "${GA_LOG}"
        echo "错误: Google Authenticator 配置失败（退出码 ${GA_RC}）。"
        exit 1
    fi

    if [ ! -s "${GA_FILE}" ]; then
        rm -f "${GA_LOG}"
        echo "错误: 未生成 ${GA_FILE}，配置可能未真正完成。"
        exit 1
    fi

    # 日志含机密（密钥/备用码），用后立即删除
    rm -f "${GA_LOG}"

    echo ""
    echo "============================================="
    echo "⚠️  重要：请立即保存上面显示的 5 个紧急备用验证码！"
    echo "这些备用码可在手机丢失时用于登录，务必妥善保管。"
    echo "QR 码/密钥已保存，请用 Google Authenticator 应用扫描二维码或手动输入密钥。"
    echo "============================================="
fi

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

# 清理旧版本遗留的 nullok / pam_permit（重复执行时）。
# 推迟模式下，待注册账户通过 Match 块仅要求 publickey，无需放宽 PAM，避免削弱其他账户的 2FA。
for f in "${PAM_SSHD}" "${PAM_SYS}"; do
    [ -f "$f" ] && sed -i '/pam_google_authenticator\.so/ s/[[:space:]]\+nullok//' "$f"
done
sed -i '/# vpsec-pending$/d' "${PAM_SSHD}"

# 登录确认钩子：PQ-only 期间任何成功登录即取消回滚
if ! grep -q "vpsec-pq-confirm" "${PAM_SSHD}"; then
    echo "session optional pam_exec.so quiet ${HELPER_CONFIRM}" >> "${PAM_SSHD}"
fi

echo ">>> 验证 sudo PAM 配置 ..."
if grep -q system-auth /etc/pam.d/sudo; then
    echo "sudo 已包含 system-auth，sudo 时将触发 2FA。"
else
    echo "警告: sudo 未引用 system-auth，sudo 时可能不需要 2FA。请手动检查 /etc/pam.d/sudo。"
fi

# ---------- 重启 sshd（带回滚保护）----------
echo ">>> 重启 sshd 服务 ..."
schedule_rollback
systemctl restart sshd
systemctl status sshd --no-pager

echo "============================================="
echo "配置完成！请验证以下功能："
echo "0. 系统时区: $(timedatectl show -p Timezone --value 2>/dev/null || echo 'UTC')；用户时区: ${USER_TZ:-未变更（用户已存在）}"
echo "   防火墙: firewalld 已放行 TCP ${SSHPORT}；fail2ban 已启用 sshd 防护"
echo "1. 在 ${ROLLBACK_MIN} 分钟内用新终端测试后量子登录（客户端需 OpenSSH 9.9+）："
echo "   ssh -t -o KexAlgorithms=mlkem768x25519-sha256 -i <私钥> -p ${SSHPORT} ${USERNAME}@<服务器IP>"
if [ "${PENDING}" -eq 1 ]; then
    echo "   首次登录将被强制执行：设置密码 + 注册 Google Authenticator（经后量子通道）。"
    echo "   完成后断开重连，预期：密钥 + 2FA 验证码。"
else
    echo "   预期：密钥 + 2FA 验证码。"
fi
echo "   若超时无人登录，将自动回滚为默认 KEX；之后可在控制台运行: sudo bash $0 --retry-pqc"
echo "2. 登录后执行 sudo whoami，应要求输入 2FA 验证码"
echo "3. 尝试 root 登录应被拒绝: ssh root@<IP> -p ${SSHPORT}"
echo "============================================="