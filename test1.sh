#!/usr/bin/env bash
set -Eeuo pipefail

# 在国外服务器上运行：安装标准 3proxy，提供 SOCKS5 出口。
# 用法：
#   sudo SOCKS_USER=q123 SOCKS_PASS='q123' SOCKS_PORT=13888 ./install_foreign_proxy.sh

SOCKS_USER="${SOCKS_USER:-q123}"
SOCKS_PASS="${SOCKS_PASS:-q123}"
SOCKS_PORT="${SOCKS_PORT:-13888}"
SERVICE_NAME="foreign-socks5"
CONFIG_FILE="/etc/3proxy/3proxy.cfg"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

log() { printf '\n>>> %s\n' "$*"; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[[ "$EUID" -eq 0 ]] || die "请使用 root 用户运行。"
[[ "$SOCKS_PORT" =~ ^[0-9]+$ ]] || die "SOCKS_PORT 必须是数字。"
(( SOCKS_PORT >= 1024 && SOCKS_PORT <= 65535 )) || die "SOCKS_PORT 必须在 1024-65535 之间。"
[[ -n "$SOCKS_USER" && -n "$SOCKS_PASS" ]] || die "用户名和密码不能为空。"
[[ "$SOCKS_USER" != *:* && "$SOCKS_PASS" != *:* ]] || die "用户名和密码不能包含冒号。"

[[ -r /etc/os-release ]] || die "无法识别操作系统。"
# shellcheck disable=SC1091
. /etc/os-release

install_prerequisites() {
    case "${ID:-}:${ID_LIKE:-}" in
        *debian*|*ubuntu*)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y
            apt-get install -y --no-install-recommends ca-certificates curl gnupg
            ;;
        *rhel*|*centos*|*fedora*|*rocky*|*alma*)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y ca-certificates curl gnupg2
            else
                yum install -y ca-certificates curl gnupg2
            fi
            ;;
        *) die "暂不支持的系统：${ID:-unknown}" ;;
    esac
}

install_3proxy() {
    case "${ID:-}:${ID_LIKE:-}" in
        *debian*|*ubuntu*)
            install -d -m 0755 /usr/share/keyrings
            curl -fsSL --connect-timeout 10 --max-time 60 \
                https://3proxy.org/repo/3proxy-release-key.asc \
                -o /usr/share/keyrings/3proxy.asc
            cat > /etc/apt/sources.list.d/3proxy.sources <<'EOF'
Types: deb
URIs: https://3proxy.org/repo/deb
Suites: current
Components: main
Signed-By: /usr/share/keyrings/3proxy.asc
EOF
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y
            apt-get install -y --no-install-recommends 3proxy
            ;;
        *rhel*|*centos*|*fedora*|*rocky*|*alma*)
            cat > /etc/yum.repos.d/3proxy.repo <<'EOF'
[3proxy]
name=3proxy
baseurl=https://3proxy.org/repo/rpm/current/el$releasever/$basearch/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://3proxy.org/repo/3proxy-release-key.asc
EOF
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y 3proxy
            else
                yum install -y 3proxy
            fi
            ;;
        *) die "暂不支持的系统：${ID:-unknown}" ;;
    esac
}

log "安装依赖和 3proxy"
install_prerequisites
install_3proxy

BINARY_PATH="$(command -v 3proxy)" || die "未找到 3proxy 可执行文件。"
[[ -x "$BINARY_PATH" ]] || die "3proxy 不可执行：$BINARY_PATH"

if command -v ss >/dev/null 2>&1 && ss -H -ltn "sport = :${SOCKS_PORT}" | grep -q .; then
    die "TCP 端口 ${SOCKS_PORT} 已被占用，请更换 SOCKS_PORT。"
fi

log "生成 3proxy 配置"
mkdir -p /etc/3proxy
cat > "$CONFIG_FILE" <<EOF
# 由 install_foreign_proxy.sh 生成
log
nserver 1.1.1.1
nserver 8.8.8.8
nscache 65536
timeouts 1 5 30 60 180
maxconn 256

auth strong
users ${SOCKS_USER}:CL:${SOCKS_PASS}
allow ${SOCKS_USER}

socks -p${SOCKS_PORT}
EOF
chmod 0600 "$CONFIG_FILE"

log "配置 systemd 服务"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Foreign SOCKS5 proxy via 3proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BINARY_PATH} ${CONFIG_FILE}
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
if ! timeout 20 systemctl restart "$SERVICE_NAME"; then
    journalctl -u "$SERVICE_NAME" -n 80 --no-pager >&2 || true
    die "3proxy 启动失败或启动超时。"
fi

sleep 2
if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    journalctl -u "$SERVICE_NAME" -n 80 --no-pager >&2 || true
    die "3proxy 服务未正常运行。"
fi

log "测试本机 SOCKS5"
if ! timeout 15 curl -4 -fsS --connect-timeout 3 --max-time 10 \
    --socks5-hostname "${SOCKS_USER}:${SOCKS_PASS}@127.0.0.1:${SOCKS_PORT}" \
    https://api.ipify.org; then
    journalctl -u "$SERVICE_NAME" -n 80 --no-pager >&2 || true
    die "本机 SOCKS5 测试失败。"
fi

log "国外代理安装完成"
printf '监听地址: 0.0.0.0\n端口: %s\n用户名: %s\n密码: %s\n服务名: %s\n' \
    "$SOCKS_PORT" "$SOCKS_USER" "$SOCKS_PASS" "$SERVICE_NAME"
printf '\n请在云平台安全组中放行 TCP %s。\n' "$SOCKS_PORT"
printf '如果只让国内中转服务器使用，请仅允许国内服务器的公网 IP。\n'
