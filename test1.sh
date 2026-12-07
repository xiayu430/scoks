#!/usr/bin/env bash
set -Eeuo pipefail

# Socks5 非交互安装脚本
# 注意：出口国家/地区由服务器位置决定；将本脚本运行在海外服务器上才有海外出口。
# 默认用户名/密码：q123 / q123，建议通过环境变量覆盖。

SOCKS_USER="${SOCKS_USER:-q123}"
SOCKS_PASS="${SOCKS_PASS:-q123}"
BASE_PORT="${BASE_PORT:-$((RANDOM % 40000 + 10000))}"
BIND_ADDRESS="${BIND_ADDRESS:-0.0.0.0}"
CONFIG_DIR="/etc/sk5"
CONFIG_FILE="${CONFIG_DIR}/sk5_configs.txt"
SERVE_CONFIG="${CONFIG_DIR}/serve.toml"
SERVICE_FILE="/etc/systemd/system/sk5.service"
BINARY_PATH="/usr/local/bin/sk5"
DOWNLOAD_URL="${SK5_DOWNLOAD_URL:-https://raw.githubusercontent.com/yanpeng997995/prxoy/main/sk5}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-10}"

log() { printf '\n>>> %s\n' "$*"; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }
cleanup() {
    local status=$?
    if (( status != 0 )); then
        printf '\n[ERROR] 安装失败（退出码 %s）。请检查上方错误信息。\n' "$status" >&2
    fi
    return "$status"
}
trap cleanup EXIT

[[ "$EUID" -eq 0 ]] || die "请使用 root 用户运行。"
[[ "$BASE_PORT" =~ ^[0-9]+$ ]] || die "BASE_PORT 必须是数字。"
(( BASE_PORT >= 1024 && BASE_PORT <= 65000 )) || die "BASE_PORT 必须在 1024-65000 之间。"
[[ -n "$SOCKS_USER" && -n "$SOCKS_PASS" ]] || die "用户名和密码不能为空。"

# 检查系统与依赖
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
else
    die "无法识别操作系统。"
fi

install_packages() {
    local packages=("$@")
    case "${ID:-}:${ID_LIKE:-}" in
        *debian*|*ubuntu*)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y
            apt-get install -y --no-install-recommends "${packages[@]}"
            ;;
        *rhel*|*centos*|*fedora*|*rocky*|*alma*)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y "${packages[@]}"
            else
                yum install -y "${packages[@]}"
            fi
            ;;
        *) die "暂不支持的系统：${ID:-unknown}" ;;
    esac
}

packages=()
command -v curl >/dev/null 2>&1 || packages+=(curl)
command -v wget >/dev/null 2>&1 || packages+=(wget)
command -v file >/dev/null 2>&1 || packages+=(file)
command -v systemctl >/dev/null 2>&1 || die "未找到 systemd。"
if (( ${#packages[@]} > 0 )); then
    log "安装依赖：${packages[*]}"
    install_packages "${packages[@]}"
fi

# 检查端口冲突
mapfile -t ips < <(hostname -I 2>/dev/null | tr ' ' '\n' | awk 'NF' | sort -u)
(( ${#ips[@]} > 0 )) || die "未检测到本机 IP 地址。"

for ((i=0; i<${#ips[@]}; i++)); do
    port=$((BASE_PORT + i))
    (( port <= 65535 )) || die "IP 数量过多，端口超出 65535。"
    if command -v ss >/dev/null 2>&1 && ss -H -ltn "sport = :${port}" | grep -q .; then
        die "TCP 端口 ${port} 已被占用，请更换 BASE_PORT。"
    fi
done

log "下载 sk5 二进制文件"
tmp_binary="$(mktemp)"
# shellcheck disable=SC2064
trap "rm -f '$tmp_binary'" RETURN
if ! curl -fL --connect-timeout 10 --max-time 180 --retry 2 \
    -o "$tmp_binary" "$DOWNLOAD_URL"; then
    die "sk5 下载失败，请检查网络或通过 SK5_DOWNLOAD_URL 指定可用的下载地址。"
fi
[[ -s "$tmp_binary" ]] || die "下载的 sk5 文件为空。"
file "$tmp_binary" | grep -q 'ELF' || die "下载的文件不是有效的 Linux 可执行文件。"
install -m 0755 "$tmp_binary" "$BINARY_PATH"
rm -f "$tmp_binary"
trap - RETURN

log "生成配置"
mkdir -p "$CONFIG_DIR"
: > "$SERVE_CONFIG"
: > "$CONFIG_FILE"

get_public_ip() {
    local lip="$1"
    local public_ip=""
    public_ip="$(curl -4 --interface "$lip" -fsS --connect-timeout 3 --max-time 6 \
        https://api.ipify.org 2>/dev/null || true)"
    if [[ -z "$public_ip" ]]; then
        public_ip="$(curl -4 -fsS --connect-timeout 3 --max-time 6 \
            https://api.ipify.org 2>/dev/null || true)"
    fi
    printf '%s' "$public_ip"
}

for ip in "${ips[@]}"; do
    # 回环地址不作为外部代理入口
    [[ "$ip" == 127.* ]] && continue
    port=$((BASE_PORT + i))
    public_ip="$(get_public_ip "$ip")"
    public_ip="${public_ip:-UNKNOWN}"

    # 持久化记录：本机IP 端口 用户名 密码 公网IP
    printf '%s %s %s %s %s\n' "$ip" "$port" "$SOCKS_USER" "$SOCKS_PASS" "$public_ip" >> "$CONFIG_FILE"

    cat >> "$SERVE_CONFIG" <<EOF

[[inbounds]]
listen = "${BIND_ADDRESS}"
port = ${port}
protocol = "socks"
tag = "$((i + 1))"
[inbounds.settings]
auth = "password"
udp = true
ip = "${ip}"
[[inbounds.settings.accounts]]
user = "${SOCKS_USER}"
pass = "${SOCKS_PASS}"
[[routing.rules]]
type = "field"
inboundTag = "$((i + 1))"
outboundTag = "$((i + 1))"

[[outbounds]]
sendThrough = "${ip}"
protocol = "freedom"
tag = "$((i + 1))"
EOF
    printf '  %s:%s  公网出口: %s\n' "$ip" "$port" "$public_ip"
done

[[ -s "$CONFIG_FILE" ]] || die "没有生成有效配置，请检查本机网络接口。"

cat > "$SERVICE_FILE" <<'EOF'
[Unit]
Description=The sk5 Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/sk5 -c /etc/sk5/serve.toml
ExecStop=/bin/kill -s QUIT $MAINPID
Restart=always
RestartSec=15s

[Install]
WantedBy=multi-user.target
EOF

log "启动服务"
systemctl daemon-reload
systemctl enable sk5 >/dev/null 2>&1
if ! systemctl restart sk5; then
    journalctl -u sk5 -n 50 --no-pager >&2 || true
    die "sk5 启动失败。"
fi

sleep 3
if ! systemctl is-active --quiet sk5; then
    journalctl -u sk5 -n 50 --no-pager >&2 || true
    die "sk5 服务未正常运行。"
fi

log "测试代理连通性"
while read -r local_ip port user pass expected_ip; do
    printf '  %s:%s ... ' "$local_ip" "$port"
    if export_ip="$(curl -4 -fsS --connect-timeout 3 --max-time 8 \
        --socks5-hostname "${user}:${pass}@${local_ip}:${port}" \
        https://api.ipify.org 2>/dev/null)"; then
        printf 'OK，出口 IP: %s' "$export_ip"
        [[ "$export_ip" == "$expected_ip" ]] || printf '（与检测值 %s 不同）' "$expected_ip"
        printf '\n'
    else
        printf '失败（服务可能已启动，但连通性检测未通过）\n'
    fi
done < "$CONFIG_FILE"

log "安装完成"
printf '用户名: %s\n密码: %s\n起始端口: %s\n配置记录: %s\n' \
    "$SOCKS_USER" "$SOCKS_PASS" "$BASE_PORT" "$CONFIG_FILE"
printf '\n代理列表（公网IP:端口:用户名:密码）：\n'
awk '{printf "  %s:%s:%s:%s\n", $5, $2, $3, $4}' "$CONFIG_FILE"
printf '\n提示：出口国家/地区取决于服务器位置，与端口数字无关。\n'
