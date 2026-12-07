# vpsecurity_setup

面向 **AlmaLinux 10**（及兼容的 RHEL 系发行版）的一键脚本，用于加固 SSH 登录：接收客户端公钥、启用 **Google Authenticator（TOTP）** 双因素认证，并调整 **sshd / PAM** 相关配置。

**仅限在全新主机上运行**

## 功能概览

| 项目 | 说明 |
|------|------|
| 时区 | 系统时区设为 **UTC**；新建用户可选择时区（`-z` 参数或交互输入，默认 UTC），写入 `~/.bashrc` |
| 用户 | 创建指定用户（已存在则跳过），加入 `wheel` 组 |
| SSH 密钥 | 接收客户端生成的公钥（`-k`）写入 `~/.ssh/authorized_keys`；服务器不生成私钥 |
| SSH 服务 | 自定义端口、禁止 root / 密码登录、仅允许 `publickey,keyboard-interactive`、仅允许后量子密钥交换（`mlkem768x25519-sha256` 等，客户端需 OpenSSH 9.9+，10 分钟无登录自动回滚） |
| 防火墙 | 安装并启用 **firewalld**，永久放行用户指定的 SSH 端口 |
| fail2ban | 安装并启用 **fail2ban**，为 sshd 开启防护（5 次失败 / 10 分钟内封禁 1 小时） |
| 2FA | 非交互配置 Google Authenticator（QR 码、密钥、5 个紧急备用码） |
| PAM | 在 `sshd`、`system-auth` 中启用 `pam_google_authenticator`；注释 `sshd` 中与 2FA 冲突的 `password-auth` / `postlogin` 行 |

## 环境要求

- **操作系统**：AlmaLinux 10（或同类 RHEL 系，使用 `dnf`）
- **权限**：必须以 **root** 执行（`sudo` 或 root 登录）
- **网络**：可访问 EPEL 与软件仓库（安装 `google-authenticator`、`qrencode`、`fail2ban`、`firewalld` 等）
- **终端**：新建用户设置密码、扫描 GA 二维码时，需要可用的 **TTY**（勿在无交互管道中创建新用户）

## 快速开始

在服务器上以 root 执行（将 `username`、`2222`、公钥换成实际值）：

```bash
curl -sS https://raw.githubusercontent.com/traition/vpsecurity_setup/refs/heads/main/start.sh | bash -s -- -u username -p 2222 -k "ssh-ed25519 AAAA... me@laptop"
```

若当前不是 root 用户，请使用 `sudo`：

```bash
curl -sS https://raw.githubusercontent.com/traition/vpsecurity_setup/refs/heads/main/start.sh | sudo bash -s -- -u username -p 2222 -k "ssh-ed25519 AAAA... me@laptop"
```

### 本地执行

克隆仓库后：

```bash
sudo bash start.sh -u username -p 2222 -k ./id_ed25519.pub
```

## 参数说明

| 参数 | 说明 | 默认值 |
|------|------|--------|
| `-u` | SSH 登录用户名 | `ec2-user` |
| `-p` | SSH 监听端口 | `7022` |
| `-k` | 客户端公钥（字符串或文件路径）；省略则运行时提示粘贴 | — |
| `-z` | 新用户时区（如 `Asia/Hong_Kong`），省略则交互选择，默认 UTC | — |
| `--allow-ssh-secrets` | 在 SSH 会话中也直接输出机密（风险自负） | 关闭 |
| `--retry-pqc` | 回滚后重新启用后量子 KexAlgorithms 并重新计时 | — |
| `-h` | 显示帮助并退出 | — |

示例：

```bash
sudo bash start.sh -u myadmin -p 7022 -k "ssh-ed25519 AAAA... me@laptop"
```

## 执行流程中请完成的事项

先在**本地**生成密钥对（服务器不会生成私钥）：

```bash
ssh-keygen -t ed25519 -f ./id_ed25519
```

**A. 在服务器控制台运行**（非 SSH 会话）：按提示设置密码，扫描 GA 二维码并保存 5 个备用码。

**B. 在 SSH 会话中运行**（默认）：脚本不输出机密，也不会让你输入密码。完成后：

1. 在 **10 分钟内**用新终端、支持后量子的客户端（OpenSSH 9.9+）登录：

   ```bash
   ssh -t -o KexAlgorithms=mlkem768x25519-sha256 -i ./id_ed25519 -p 2222 username@<服务器IP>
   ```
2. 首次登录会被强制：设置密码 → 注册 Google Authenticator（扫描 QR、保存备用码），通过后量子通道传输。
3. 完成后断开重连：密钥 + 6 位验证码。
4. 超时无人登录则自动回滚为默认 KEX（且首次登录流程拒绝执行）；在控制台运行 `sudo bash start.sh --retry-pqc` 重新启用。

**修改 SSH 端口前**：请另开终端并保持当前会话，避免失联。

验证 sudo 是否也要求 2FA：

```bash
sudo whoami
```

## 脚本会修改的主要文件

- 系统时区（`timedatectl set-timezone UTC`）；新用户时区写入 `~/.bashrc`（`export TZ=...`）
- `/etc/ssh/sshd_config.d/00-pqc-only.conf`（后量子 KexAlgorithms）
- `/etc/ssh/sshd_config` 及 `sshd_config.d` 下相关片段（如 `50-redhat.conf`、`50-cloud-init.conf`）；推迟模式下临时在 `sshd_config` 末尾加入 `Match User` + `ForceCommand` 块
- `/usr/local/sbin/vpsec-*`（首次登录强制配置、登录确认、回滚脚本）、`/etc/sudoers.d/vpsec-first-login`（临时）、`/var/lib/vpsec/`
- **firewalld** 规则（永久放行 `-p` 指定的 TCP 端口）
- `/etc/fail2ban/jail.d/sshd.local`（启用 sshd jail，端口与 `-p` 一致）
- `/etc/pam.d/sshd`（2FA 模块、登录确认钩子，注释 `password-auth` / `postlogin` 相关 `auth` 行）
- `/etc/pam.d/system-auth`（备份为 `system-auth.bak` 后添加 2FA）
- `/home/<用户名>/.ssh/`、`~/.google_authenticator`

## 安全提示

- 脚本会 **关闭密码登录**、**禁止 root SSH**，仅允许密钥 + 2FA，且仅允许后量子 KexAlgorithms。
- **后量子防护模型**：在 SSH 会话中运行脚本时，该会话可能不是后量子加密，因此脚本不输出任何机密（无私钥、无 TOTP 密钥/备用码、不输入密码）；这些全部推迟到首次**后量子**登录时处理。
- 首次登录流程期间，仅该用户在 `sshd_config` 的 `Match User` 块中被设为 `AuthenticationMethods publickey` 并强制进入注册流程；PAM 不放宽，流程完成后该块自动移除。
- 紧急备用码等同于账户权限，请离线妥善保管。
- `--allow-ssh-secrets` 会让脚本在 SSH 会话中按控制台方式输出机密，仅在确认当前会话为后量子加密时使用。
- 通过 `curl | bash` 执行前，请先审阅 [start.sh](./start.sh) 源码，确认符合你的安全策略。
- 重复执行可能覆盖 `authorized_keys`、重新生成 2FA 配置，请在维护窗口谨慎操作。

## 故障排查

| 现象 | 建议 |
|------|------|
| 首次登录被拒/提示"已回滚" | 后量子 SSH 超时回滚后强制流程会拒绝；在控制台运行 `sudo bash start.sh --retry-pqc` 后重新登录 |
| 客户端无法连接 | 客户端需 OpenSSH 9.9+；测试：`ssh -o KexAlgorithms=mlkem768x25519-sha256 ...` |
| `ssh` 提示需要终端 | 首次登录必须交互：`ssh -t ...` |
| 改端口后无法连接 | 检查云厂商安全组、`firewall-cmd --list-ports` 是否含新端口；用旧会话修复 `sshd` 配置 |
| fail2ban 误封 IP | `fail2ban-client set sshd unbanip <IP>`；检查 `/var/log/fail2ban.log` |
| `sshd -t` 失败 | 根据报错检查 `/etc/ssh/sshd_config`，脚本会移除后量子配置并中止 |

## 许可证

None
