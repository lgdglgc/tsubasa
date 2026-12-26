#!/usr/bin/env bash
# ==============================================================================
# tsubasa 服务端一键安装与交互式管理脚本（仿 3x-ui 菜单风格）
# 适用项目: https://github.com/AFK-in-RL/tsubasa (tsubasa-tun 服务端)
# 说明: 外挂封装官方 Release 二进制，不修改源码；仅供非商业个人/学习用途使用
# ==============================================================================

set -u

# -------------------------- 常量与路径定义 ------------------------------------
REPO="AFK-in-RL/tsubasa"
SCRIPT_REPO="lgdglgc/tsubasa"
SCRIPT_RAW_URL="https://raw.githubusercontent.com/${SCRIPT_REPO}/main/tsubasa-manager/tsubasa-mgr.sh"
DEFAULT_VER="312.25"
INSTALL_BIN_DIR="/usr/local/bin"
SHORTCUT_PATH="/usr/local/bin/tsubasa"
CONF_DIR="/etc/tsubasa"
EXIT_TOML="${CONF_DIR}/exit.toml"
PEERS_TOML="${CONF_DIR}/peers.toml"
ENV_FILE="${CONF_DIR}/tun.env"
PANEL_CONF="${CONF_DIR}/panel.conf"
SERVICE_NAME="tsubasa-tun"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
CONTROL_SOCK="/run/tsubasa.sock"
MAX_CLIENTS=64

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
PLAIN='\033[0m'

# -------------------------- 基础辅助函数 --------------------------------------
info()  { echo -e "${CYAN}[信息]${PLAIN} $*"; }
ok()    { echo -e "${GREEN}[成功]${PLAIN} $*"; }
warn()  { echo -e "${YELLOW}[警告]${PLAIN} $*"; }
err()   { echo -e "${RED}[错误]${PLAIN} $*" >&2; }

pause() {
    echo ""
    read -rp "按回车键返回菜单..." _
}

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        err "请使用 root 权限运行此脚本（例如：sudo bash $0 或 sudo tsubasa）"
        exit 1
    fi
}

check_arch() {
    local m
    m=$(uname -m)
    case "$m" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)
            err "不支持的 CPU 架构: $m（官方仅提供 linux-amd64 / linux-arm64）"
            return 1
            ;;
    esac
}

detect_pkg_mgr() {
    if command -v apt-get >/dev/null 2>&1; then
        echo "apt"
    elif command -v dnf >/dev/null 2>&1; then
        echo "dnf"
    elif command -v yum >/dev/null 2>&1; then
        echo "yum"
    else
        echo "unknown"
    fi
}

ensure_base_tools() {
    local missing=()
    for cmd in curl tar gzip sha256sum openssl; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        return 0
    fi
    warn "缺少基础工具: ${missing[*]}，尝试自动安装..."
    local pm
    pm=$(detect_pkg_mgr)
    case "$pm" in
        apt) apt-get update -y && apt-get install -y "${missing[@]}" ca-certificates ;;
        dnf) dnf install -y "${missing[@]}" ca-certificates ;;
        yum) yum install -y "${missing[@]}" ca-certificates ;;
        *)   err "无法自动安装依赖，请手动安装: ${missing[*]}"; return 1 ;;
    esac
}

gen_password() {
    # 生成 24 位无特殊符号高强度随机密码（避免 URL 编码问题）
    openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24
}

detect_public_ip() {
    local ip=""
    for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
        ip=$(curl -fsS --max-time 4 -4 "$url" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    echo ""
}

get_latest_version() {
    local tag=""
    tag=$(curl -fsS --max-time 8 -H "User-Agent: tsubasa-mgr" \
        "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\?\([^"]*\)".*/\1/p' | head -n1)
    if [[ -n "$tag" ]]; then
        echo "$tag"
    else
        echo "$DEFAULT_VER"
    fi
}

is_installed() {
    [[ -x "${INSTALL_BIN_DIR}/tsubasa-tun" ]]
}

is_running() {
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

get_installed_version_line() {
    if is_installed; then
        "${INSTALL_BIN_DIR}/tsubasa-tun" -version 2>/dev/null | head -n1
    else
        echo "未安装"
    fi
}

# 读取 exit.toml 中的简单键值（去掉注释与引号）
toml_get() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 0
    awk -v k="$key" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
            line = $0
            sub(/[[:space:]]*#.*$/, "", line)
            if (match(line, "^[[:space:]]*" k "[[:space:]]*=")) {
                val = substr(line, RLENGTH + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
                gsub(/^"|"$/, "", val)
                print val
                exit
            }
        }
    ' "$file"
}

# 更新或写入 exit.toml 中的键值（值为空则删除该键）
toml_set() {
    local file="$1" key="$2" val="$3" is_raw="${4:-0}"
    local formatted tmp
    if [[ "$is_raw" == "1" ]]; then
        formatted="${key} = ${val}"
    else
        formatted="${key} = \"${val}\""
    fi
    tmp=$(mktemp)
    if [[ -f "$file" ]]; then
        awk -v k="$key" -v repl="$formatted" -v empty="$([[ -z "$val" ]] && echo 1 || echo 0)" '
            BEGIN { done = 0 }
            {
                if ($0 ~ "^[[:space:]]*" k "[[:space:]]*=") {
                    if (empty == 0 && done == 0) {
                        print repl
                        done = 1
                    }
                    next
                }
                print
            }
            END {
                if (empty == 0 && done == 0) {
                    print repl
                }
            }
        ' "$file" > "$tmp"
    else
        [[ -n "$val" ]] && echo "$formatted" > "$tmp"
    fi
    chmod 644 "$tmp"
    mv "$tmp" "$file"
}

load_panel_conf() {
    SERVER_HOST=""
    GH_PROXY="${GH_PROXY:-}"
    if [[ -f "$PANEL_CONF" ]]; then
        # shellcheck disable=SC1090
        source "$PANEL_CONF"
    fi
}

save_panel_conf() {
    mkdir -p "$CONF_DIR"
    local tmp
    tmp=$(mktemp)
    cat > "$tmp" <<EOF
SERVER_HOST="${SERVER_HOST:-}"
GH_PROXY="${GH_PROXY:-}"
EOF
    chmod 600 "$tmp"
    mv "$tmp" "$PANEL_CONF"
}

install_self_shortcut() {
    local self_path
    self_path=$(readlink -f "$0" 2>/dev/null || echo "$0")
    if [[ -f "$self_path" && ! -p "$self_path" && "$self_path" != /dev/fd/* && "$self_path" != /proc/self/fd/* ]]; then
        if [[ "$self_path" != "$SHORTCUT_PATH" ]]; then
            install -m755 "$self_path" "$SHORTCUT_PATH"
        fi
        return 0
    fi
    # 通过 bash <(curl ...) 远程管道运行时，自动拉取脚本保存到 /usr/local/bin/tsubasa
    load_panel_conf
    local prefix="${GH_PROXY}" url tmp
    if [[ -n "$prefix" && "${prefix: -1}" != "/" ]]; then
        prefix="${prefix}/"
    fi
    url="${prefix}${SCRIPT_RAW_URL}"
    tmp=$(mktemp)
    if curl -fsSL --max-time 15 -o "$tmp" "$url" && head -n1 "$tmp" | grep -q '^#!/usr/bin/env bash'; then
        install -m755 "$tmp" "$SHORTCUT_PATH"
        rm -f "$tmp"
        ok "已安装全局快捷命令: ${SHORTCUT_PATH}"
    else
        rm -f "$tmp"
        warn "通过管道运行未能下载快捷脚本至 ${SHORTCUT_PATH}，可稍后手动执行 tsubasa self-update。"
    fi
}

action_update_script() {
    ensure_base_tools || return 1
    load_panel_conf
    local prefix="${GH_PROXY}" url tmp
    if [[ -n "$prefix" && "${prefix: -1}" != "/" ]]; then
        prefix="${prefix}/"
    fi
    url="${prefix}${SCRIPT_RAW_URL}"
    info "正在从 ${SCRIPT_REPO} 更新管理脚本..."
    tmp=$(mktemp)
    if curl -fsSL --max-time 15 -o "$tmp" "$url" && head -n1 "$tmp" | grep -q '^#!/usr/bin/env bash'; then
        install -m755 "$tmp" "$SHORTCUT_PATH"
        rm -f "$tmp"
        ok "管理脚本已更新至最新版本 (${SHORTCUT_PATH})，重新输入 tsubasa 即可生效。"
    else
        rm -f "$tmp"
        err "更新管理脚本失败: ${url}"
        return 1
    fi
}

# 校验 listen 端口或端口段（官方限制端口段最多 64 个端口）
validate_listen_port() {
    local raw="$1" port_part p1 p2 cnt
    port_part="${raw##*:}"
    if [[ "$port_part" =~ ^[0-9]+$ ]]; then
        if (( port_part >= 1 && port_part <= 65535 )); then
            return 0
        fi
        err "端口必须在 1-65535 之间。"
        return 1
    elif [[ "$port_part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        p1="${BASH_REMATCH[1]}"
        p2="${BASH_REMATCH[2]}"
        if (( p1 < 1 || p2 > 65535 || p1 >= p2 )); then
            err "端口段范围不合法：${port_part}（要求 1 <= 起始端口 < 结束端口 <= 65535）。"
            return 1
        fi
        cnt=$(( p2 - p1 + 1 ))
        if (( cnt > 64 )); then
            err "端口段 ${port_part} 包含 ${cnt} 个端口，超出 tsubasa 官方上限（最多 64 个端口，例如 15300-15307 或 15300-15363）！"
            return 1
        fi
        return 0
    else
        err "端口格式错误：${raw}（示例：15300 或 15300-15307）。"
        return 1
    fi
}

# -------------------------- 防火墙辅助函数 ------------------------------------
open_firewall_ports() {
    local listen_val="$1" transport_val="$2"
    local port_part proto_list=()
    port_part="${listen_val##*:}"
    if [[ -z "$port_part" ]]; then
        warn "未能从 listen='${listen_val}' 解析端口，跳过防火墙配置。"
        return 0
    fi

    case "$transport_val" in
        faketcp) proto_list=("tcp") ;;
        auto)    proto_list=("udp" "tcp") ;;
        *)       proto_list=("udp") ;;
    esac

    local port_colon="${port_part//-/:}"
    local port_dash="${port_part//:/-}"

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        for p in "${proto_list[@]}"; do
            ufw allow "${port_colon}/${p}" >/dev/null 2>&1 && ok "UFW 已放行 ${port_colon}/${p}"
        done
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        for p in "${proto_list[@]}"; do
            firewall-cmd --permanent --add-port="${port_dash}/${p}" >/dev/null 2>&1
        done
        firewall-cmd --reload >/dev/null 2>&1
        ok "firewalld 已放行 ${port_dash} (${proto_list[*]})"
    elif command -v iptables >/dev/null 2>&1; then
        for p in "${proto_list[@]}"; do
            iptables -C INPUT -p "$p" --dport "$port_colon" -j ACCEPT 2>/dev/null || \
                iptables -I INPUT -p "$p" --dport "$port_colon" -j ACCEPT 2>/dev/null
        done
        ok "iptables 已尝试放行 ${port_colon} (${proto_list[*]})（重启后可能需手动持久化）"
    else
        warn "未检测到活动的 ufw/firewalld，请确认手动放行端口 ${port_part} (${proto_list[*]})。"
    fi
    info "如使用阿里云/腾讯云/AWS/Oracle/GCP 等云主机，请务必同时在【云安全组】放行上述端口！"
}

# -------------------------- 下载与安装二进制 ----------------------------------
download_and_install_binaries() {
    local ver="$1" arch tmpdir tar_name sum_name base_url prefix
    arch=$(check_arch) || return 1
    tar_name="tsubasa-${ver}-linux-${arch}.tar.gz"
    sum_name="SHA256SUMS-${ver}"

    load_panel_conf
    prefix="${GH_PROXY}"
    if [[ -n "$prefix" && "${prefix: -1}" != "/" ]]; then
        prefix="${prefix}/"
    fi
    base_url="${prefix}https://github.com/${REPO}/releases/download/v${ver}"

    tmpdir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$tmpdir'" RETURN

    info "正在下载 tsubasa v${ver} (linux-${arch})..."
    if ! curl -fL --progress-bar -o "${tmpdir}/${tar_name}" "${base_url}/${tar_name}"; then
        err "下载失败: ${base_url}/${tar_name}"
        return 1
    fi

    if curl -fsSL -o "${tmpdir}/${sum_name}" "${base_url}/${sum_name}"; then
        info "正在校验 SHA256..."
        if ! (cd "$tmpdir" && grep -E "[ *]${tar_name}$" "${sum_name}" | sha256sum -c -); then
            err "SHA256 校验失败，安装已中止！"
            return 1
        fi
        ok "SHA256 校验通过。"
    else
        warn "未获取到校验文件，跳过校验。"
    fi

    tar -xzf "${tmpdir}/${tar_name}" -C "$tmpdir"
    local src_dir="${tmpdir}/tsubasa-${ver}-linux-${arch}"
    if [[ ! -f "${src_dir}/tsubasa-tun" ]]; then
        err "压缩包结构异常，未找到 tsubasa-tun。"
        return 1
    fi

    install -m755 "${src_dir}/tsubasa-tun" "${src_dir}/tsubasa-server" \
        "${src_dir}/tsubasa-client" "${src_dir}/tsubasa-middle" "${INSTALL_BIN_DIR}/"

    if [[ -f "${src_dir}/deploy/systemd/tsubasa-tun.service" ]]; then
        install -m644 "${src_dir}/deploy/systemd/tsubasa-tun.service" "$SERVICE_FILE"
    else
        write_fallback_service
    fi
    systemctl daemon-reload
    ok "二进制与 systemd 服务文件已安装至 ${INSTALL_BIN_DIR}/"
}

write_fallback_service() {
    cat > "$SERVICE_FILE" <<'EOF'
[Unit]
Description=tsubasa TUN VPN (full-IP over size-window-dodging transport)
Documentation=https://github.com/AFK-in-RL/tsubasa
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
EnvironmentFile=/etc/tsubasa/tun.env
ExecStart=/usr/local/bin/tsubasa-tun $TSUBASA_FLAGS
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=5s
KillSignal=SIGTERM
TimeoutStopSec=20s
LimitNOFILE=1048576

AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE
DeviceAllow=/dev/net/tun rw
NoNewPrivileges=yes
ProtectHome=yes
ProtectControlGroups=yes
RestrictNamespaces=yes
LockPersonality=yes

[Install]
WantedBy=multi-user.target
EOF
}

# -------------------------- 控制面 API 与热重载 -------------------------------
control_api() {
    local method="$1" path="$2"
    if [[ ! -S "$CONTROL_SOCK" ]]; then
        return 1
    fi
    curl -fsS --max-time 5 --unix-socket "$CONTROL_SOCK" -X "$method" "http://localhost${path}" 2>/dev/null
}

reload_peers() {
    if ! is_running; then
        warn "服务当前未运行，配置已保存，下次启动时生效。"
        return 0
    fi
    local res
    if res=$(control_api POST "/v1/reload"); then
        ok "已通过控制接口热重载用户列表（不影响其他在线设备）。"
        echo -e "${CYAN}返回结果:${PLAIN} ${res}"
    else
        warn "控制接口不可用，改用 systemctl reload 尝试热重载..."
        systemctl reload "$SERVICE_NAME" 2>/dev/null && ok "已发送热重载信号。" || err "热重载失败，请检查日志。"
    fi
}

# -------------------------- peers.toml 解析与管理 -----------------------------
# 输出格式: name|password|ips|refuse
list_peers_raw() {
    [[ -f "$PEERS_TOML" ]] || return 0
    awk '
        function flush() {
            if (name != "") {
                printf "%s|%s|%s|%s\n", name, pw, ips, refuse
            }
            name = ""; pw = ""; ips = ""; refuse = ""
        }
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        /^[[:space:]]*\[[a-zA-Z0-9_-]+\][[:space:]]*$/ {
            flush()
            s = $0
            gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", s)
            name = s
            next
        }
        {
            line = $0
            sub(/[[:space:]]*#.*$/, "", line)
            if (match(line, /^[[:space:]]*password[[:space:]]*=/)) {
                v = substr(line, RLENGTH + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                gsub(/^"|"$/, "", v)
                pw = v
            } else if (match(line, /^[[:space:]]*ips[[:space:]]*=/)) {
                v = substr(line, RLENGTH + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                ips = v
            } else if (match(line, /^[[:space:]]*refuse[[:space:]]*=/)) {
                v = substr(line, RLENGTH + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                gsub(/^"|"$/, "", v)
                refuse = v
            }
        }
        END { flush() }
    ' "$PEERS_TOML"
}

count_peers() {
    if [[ ! -f "$PEERS_TOML" ]]; then
        echo 0
        return
    fi
    list_peers_raw | grep -c '|' || true
}

peer_exists() {
    local target="$1"
    list_peers_raw | awk -F'|' -v t="$target" '$1 == t { found=1 } END { exit !found }'
}

# 自动分配下一个空闲的 10.9.0.X 主机号 (2..254)
next_free_octet() {
    local used octet
    used=$(list_peers_raw | grep -oE '10\.9\.0\.[0-9]+' | awk -F'.' '{print $4}' | sort -un)
    for octet in $(seq 2 254); do
        if ! echo "$used" | grep -qx "$octet"; then
            echo "$octet"
            return 0
        fi
    done
    return 1
}

has_ipv6_enabled() {
    local ta
    ta=$(toml_get "$EXIT_TOML" "tun-addr")
    [[ "$ta" == *","* ]]
}

# 将内存/管道中 name|pw|ips|refuse 行原子写回 peers.toml
write_peers_from_stdin() {
    local tmp
    tmp=$(mktemp)
    cat > "$tmp" <<'EOF'
# /etc/tsubasa/peers.toml — 由 tsubasa 管理脚本维护 (chmod 600)
# 请勿添加除 password / ips / refuse 以外的未知字段

EOF
    while IFS='|' read -r name pw ips refuse; do
        [[ -z "$name" ]] && continue
        {
            echo "[${name}]"
            echo "password = \"${pw}\""
            echo "ips = ${ips}"
            if [[ -n "$refuse" ]]; then
                echo "refuse = \"${refuse}\""
            fi
            echo ""
        } >> "$tmp"
    done
    chmod 600 "$tmp"
    mv "$tmp" "$PEERS_TOML"
}

# -------------------------- 1. 一键安装向导 -----------------------------------
action_install() {
    echo -e "${BOLD}${CYAN}========== 一键安装 tsubasa 服务端 ==========${PLAIN}"

    if [[ ! -e /dev/net/tun ]]; then
        err "未检测到 /dev/net/tun 设备！tsubasa-tun 必须开启 TUN/TAP 才能运行。"
        warn "请先在 VPS 服务商控制面板中开启 TUN/TAP 后重试。"
        return 1
    fi
    if ! command -v nft >/dev/null 2>&1 && ! command -v iptables >/dev/null 2>&1; then
        warn "未检测到 nft 或 iptables，-gateway 自动 NAT 需要其中之一。"
    fi

    ensure_base_tools || return 1

    load_panel_conf
    echo ""
    read -rp "如需使用 GitHub 加速前缀请输入（如 https://ghfast.top/，输入 none 清除，回车保持）[当前: ${GH_PROXY:-无}]: " in_proxy
    if [[ "$in_proxy" == "none" ]]; then
        GH_PROXY=""
        save_panel_conf
    elif [[ -n "$in_proxy" ]]; then
        GH_PROXY="$in_proxy"
        save_panel_conf
    fi

    local latest ver
    latest=$(get_latest_version)
    read -rp "请输入要安装的版本号 [默认最新 ${latest}]: " ver
    ver="${ver:-$latest}"
    ver="${ver#v}"

    # 若正在运行先停止以防二进制占用
    if is_running; then
        info "检测到服务正在运行，先暂停服务..."
        systemctl stop "$SERVICE_NAME"
    fi

    download_and_install_binaries "$ver" || return 1
    install_self_shortcut

    # 引导配置参数
    echo ""
    echo -e "${BOLD}--- 基础网络与伪装配置 ---${PLAIN}"
    local auto_ip host listen_port transport_mode disguise_choice look_site max_rate enable_v6 tun_addr

    auto_ip=$(detect_public_ip)
    read -rp "服务器对外公网 IP 或域名（用于生成客户端链接）[默认 ${auto_ip:-需手动输入}]: " host
    host="${host:-$auto_ip}"
    SERVER_HOST="$host"
    save_panel_conf

    echo "监听端口支持单端口（如 15300）或端口段（最多 64 个端口，如 15300-15307 或 15300-15363）"
    while true; do
        read -rp "请输入监听端口或端口段 [默认 15300]: " listen_port
        listen_port="${listen_port:-15300}"
        [[ "$listen_port" == *:* ]] || listen_port=":${listen_port}"
        if validate_listen_port "$listen_port"; then
            break
        fi
    done

    echo ""
    echo "传输模式选择："
    echo "  1) udp     - 纯 UDP 传输（默认，性能最好、CPU 占用最低）"
    echo "  2) auto    - 同时监听 UDP + Fake-TCP（适合 UDP 可能被封或限速的线路）"
    echo "  3) faketcp - 仅 Fake-TCP（适合彻底封禁 UDP 的网络）"
    read -rp "请选择传输模式 [1-3，默认 1]: " t_choice
    case "${t_choice:-1}" in
        2) transport_mode="auto" ;;
        3) transport_mode="faketcp" ;;
        *) transport_mode="udp" ;;
    esac

    echo ""
    echo "流量伪装方式（服务端自动适配客户端，这里同时决定生成分享链接的默认样式）："
    echo "  1) 默认混淆 (obfs=tls) — 无需额外域名，开箱即用"
    echo "  2) Chrome QUIC 伪装 (look=quic) — 伪装为 HTTP/3 站点，探测流量回落至真实网站（建议端口用 443）"
    read -rp "请选择伪装方式 [1-2，默认 1]: " disguise_choice
    look_site=""
    if [[ "${disguise_choice:-1}" == "2" ]]; then
        read -rp "请输入支持 HTTP/3 的真实回落站点 host:port [默认 www.cloudflare.com:443]: " look_site
        look_site="${look_site:-www.cloudflare.com:443}"
        if [[ "$listen_port" != ":443" ]]; then
            warn "提示：QUIC 伪装通常建议服务端监听 443 端口（当前为 ${listen_port}），后续可在配置菜单修改。"
        fi
    fi

    echo ""
    read -rp "是否开启隧道内 IPv6 双栈转发 (fd09::1/64)？[y/N]: " enable_v6
    if [[ "${enable_v6,,}" == "y" ]]; then
        tun_addr="10.9.0.1/24,fd09::1/64"
    else
        tun_addr="10.9.0.1/24"
    fi

    read -rp "是否限制出口带宽上限 max-rate（如 100M / 500M，留空不限制）: " max_rate

    # 写入配置目录与文件
    mkdir -p "$CONF_DIR"
    cat > "$EXIT_TOML" <<EOF
# /etc/tsubasa/exit.toml — 由 tsubasa 管理脚本生成
mode     = "server"
listen   = "${listen_port}"
tun-addr = "${tun_addr}"
gateway  = true
streams  = true
fec      = true
multi    = true
transport = "${transport_mode}"
peers    = "${PEERS_TOML}"
control  = "unix:${CONTROL_SOCK}"
EOF
    if [[ "${disguise_choice:-1}" == "2" ]]; then
        {
            echo 'look = "quic"'
            echo "look-site = \"${look_site}\""
        } >> "$EXIT_TOML"
    fi
    if [[ -n "$max_rate" ]]; then
        echo "max-rate = \"${max_rate}\"" >> "$EXIT_TOML"
    fi
    chmod 644 "$EXIT_TOML"

    # 创建 env 文件（启用 peers 后无需共享密码，更安全）
    cat > "$ENV_FILE" <<EOF
TSUBASA_FLAGS=-config ${EXIT_TOML}
EOF
    chmod 600 "$ENV_FILE"

    # 若尚无 peers.toml，创建初始用户 admin
    if [[ ! -f "$PEERS_TOML" || $(count_peers) -eq 0 ]]; then
        local init_user init_pw init_ips
        read -rp "请输入首个初始客户端用户名 [默认 admin]: " init_user
        init_user="${init_user:-admin}"
        [[ "$init_user" =~ ^[a-zA-Z0-9_-]+$ ]] || init_user="admin"
        init_pw=$(gen_password)
        if [[ "${enable_v6,,}" == "y" ]]; then
            init_ips='["10.9.0.2", "fd09::2"]'
        else
            init_ips='["10.9.0.2"]'
        fi
        printf "%s|%s|%s|\n" "$init_user" "$init_pw" "$init_ips" | write_peers_from_stdin
        ok "已创建初始用户 [${init_user}]，分配内网地址 ${init_ips}"
    else
        info "检测到已有 ${PEERS_TOML}，保留现有用户列表。"
    fi

    # 放行防火墙
    open_firewall_ports "$listen_port" "$transport_mode"

    # 启动并设为开机自启
    systemctl enable --now "$SERVICE_NAME"
    sleep 1
    if is_running; then
        ok "tsubasa-tun 服务已成功启动并设为开机自启！"
        echo ""
        action_show_links
    else
        err "服务启动失败！最近日志如下："
        journalctl -u "$SERVICE_NAME" -n 25 --no-pager
        return 1
    fi
    echo ""
    ok "快捷命令已安装：以后随时输入 ${BOLD}tsubasa${PLAIN} 即可呼出管理菜单！"
}

# -------------------------- 2. 升级到最新版 -----------------------------------
action_update() {
    if ! is_installed; then
        warn "尚未安装 tsubasa，请先执行一键安装。"
        return 1
    fi
    ensure_base_tools || return 1
    local cur latest ver was_running=0
    cur=$(get_installed_version_line)
    latest=$(get_latest_version)
    info "当前版本: ${cur}"
    info "GitHub 最新版本: v${latest}"
    read -rp "请输入要升级到的版本号 [默认 ${latest}]: " ver
    ver="${ver:-$latest}"
    ver="${ver#v}"

    is_running && was_running=1
    if [[ "$was_running" == "1" ]]; then
        info "正在停止旧版服务..."
        systemctl stop "$SERVICE_NAME"
    fi

    if download_and_install_binaries "$ver"; then
        ok "升级完成！当前版本: $(get_installed_version_line)"
        if [[ "$was_running" == "1" ]]; then
            systemctl start "$SERVICE_NAME"
            sleep 1
            is_running && ok "服务已重新启动。" || { err "重启失败，请查看日志。"; journalctl -u "$SERVICE_NAME" -n 20 --no-pager; }
        fi
    else
        err "升级失败。"
        [[ "$was_running" == "1" ]] && systemctl start "$SERVICE_NAME"
    fi
}

# -------------------------- 7. 修改服务端配置 ---------------------------------
action_edit_config() {
    if [[ ! -f "$EXIT_TOML" ]]; then
        err "未找到配置文件 ${EXIT_TOML}，请先安装。"
        return 1
    fi
    while true; do
        clear 2>/dev/null || true
        load_panel_conf
        local cur_listen cur_trans cur_look cur_site cur_rate cur_c2c cur_tun
        cur_listen=$(toml_get "$EXIT_TOML" "listen")
        cur_trans=$(toml_get "$EXIT_TOML" "transport"); cur_trans="${cur_trans:-udp}"
        cur_look=$(toml_get "$EXIT_TOML" "look")
        cur_site=$(toml_get "$EXIT_TOML" "look-site")
        cur_rate=$(toml_get "$EXIT_TOML" "max-rate"); cur_rate="${cur_rate:-不限}"
        cur_c2c=$(toml_get "$EXIT_TOML" "client-to-client"); cur_c2c="${cur_c2c:-false}"
        cur_tun=$(toml_get "$EXIT_TOML" "tun-addr")

        echo -e "${BOLD}${CYAN}========== 修改服务端配置 (${EXIT_TOML}) ==========${PLAIN}"
        echo -e "  1. 修改监听端口/端口段      [当前: ${GREEN}${cur_listen}${PLAIN}]"
        echo -e "  2. 切换传输模式 (udp/auto)  [当前: ${GREEN}${cur_trans}${PLAIN}]"
        echo -e "  3. 切换伪装模式 (obfs/quic) [当前: ${GREEN}${cur_look:-obfs(默认)} ${cur_site}${PLAIN}]"
        echo -e "  4. 设置出口带宽上限 max-rate [当前: ${GREEN}${cur_rate}${PLAIN}]"
        echo -e "  5. 切换客户端互通 c2c       [当前: ${GREEN}${cur_c2c}${PLAIN}]"
        echo -e "  6. 切换隧道 IPv6 双栈       [当前: ${GREEN}${cur_tun}${PLAIN}]"
        echo -e "  7. 修改对外公网 IP / 域名   [当前: ${GREEN}${SERVER_HOST:-未设置}${PLAIN}]"
        echo -e "  8. 手动编辑 exit.toml"
        echo -e "  0. 返回主菜单"
        echo -e "${CYAN}=====================================================${PLAIN}"
        read -rp "请选择 [0-8]: " ch
        local need_restart=0

        case "$ch" in
            1)
                read -rp "新监听端口或端口段（最多 64 个端口，如 15300、15300-15307、443）: " np
                if [[ -n "$np" ]]; then
                    [[ "$np" == *:* ]] || np=":${np}"
                    if validate_listen_port "$np"; then
                        toml_set "$EXIT_TOML" "listen" "$np"
                        open_firewall_ports "$np" "$cur_trans"
                        need_restart=1
                    fi
                fi
                ;;
            2)
                echo "  1) udp   2) auto (UDP+FakeTCP)   3) faketcp"
                read -rp "选择 [1-3]: " tc
                case "$tc" in
                    1) toml_set "$EXIT_TOML" "transport" "udp"; need_restart=1 ;;
                    2) toml_set "$EXIT_TOML" "transport" "auto"; open_firewall_ports "$cur_listen" "auto"; need_restart=1 ;;
                    3) toml_set "$EXIT_TOML" "transport" "faketcp"; open_firewall_ports "$cur_listen" "faketcp"; need_restart=1 ;;
                    *) warn "无效选择" ;;
                esac
                ;;
            3)
                echo "  1) 默认混淆 (obfs=tls)"
                echo "  2) Chrome QUIC 伪装 (look=quic，需真实 HTTP/3 回落站点)"
                read -rp "选择 [1-2]: " dc
                if [[ "$dc" == "1" ]]; then
                    toml_set "$EXIT_TOML" "look" ""
                    toml_set "$EXIT_TOML" "look-site" ""
                    need_restart=1
                elif [[ "$dc" == "2" ]]; then
                    read -rp "回落站点 host:port [默认 www.cloudflare.com:443]: " ls
                    ls="${ls:-www.cloudflare.com:443}"
                    toml_set "$EXIT_TOML" "look" "quic"
                    toml_set "$EXIT_TOML" "look-site" "$ls"
                    need_restart=1
                fi
                ;;
            4)
                read -rp "输入带宽上限（如 100M、500M，输入 0 或留空取消限制）: " mr
                if [[ -z "$mr" || "$mr" == "0" ]]; then
                    toml_set "$EXIT_TOML" "max-rate" ""
                else
                    toml_set "$EXIT_TOML" "max-rate" "$mr"
                fi
                need_restart=1
                ;;
            5)
                if [[ "$cur_c2c" == "true" ]]; then
                    toml_set "$EXIT_TOML" "client-to-client" "false" 1
                    ok "已关闭客户端互通。"
                else
                    toml_set "$EXIT_TOML" "client-to-client" "true" 1
                    ok "已开启客户端互通（客户端间可通过 10.9.0.x 互访）。"
                fi
                need_restart=1
                ;;
            6)
                if has_ipv6_enabled; then
                    toml_set "$EXIT_TOML" "tun-addr" "10.9.0.1/24"
                    ok "已切换为仅 IPv4 (10.9.0.1/24)。"
                else
                    toml_set "$EXIT_TOML" "tun-addr" "10.9.0.1/24,fd09::1/64"
                    ok "已开启双栈 IPv4 + IPv6 (10.9.0.1/24,fd09::1/64)。"
                fi
                need_restart=1
                ;;
            7)
                read -rp "输入新的服务器对外 IP 或域名: " nh
                if [[ -n "$nh" ]]; then
                    SERVER_HOST="$nh"
                    save_panel_conf
                    ok "已保存对外地址: ${SERVER_HOST}"
                fi
                ;;
            8)
                "${EDITOR:-vi}" "$EXIT_TOML"
                need_restart=1
                ;;
            0) return 0 ;;
            *) warn "无效选项" ;;
        esac

        if [[ "$need_restart" == "1" ]]; then
            read -rp "配置已修改，是否立即重启服务生效？[Y/n]: " rs
            if [[ "${rs,,}" != "n" ]]; then
                systemctl restart "$SERVICE_NAME"
                sleep 1
                is_running && ok "服务已重启并正常运行。" || { err "重启失败，请查看日志！"; journalctl -u "$SERVICE_NAME" -n 20 --no-pager; }
            fi
        fi
        pause
    done
}

# -------------------------- 8. 用户管理（支持热重载） -------------------------
show_users_table() {
    echo -e "${BOLD}${CYAN}---------- 当前用户列表 (${PEERS_TOML}) ----------${PLAIN}"
    if [[ ! -f "$PEERS_TOML" ]]; then
        warn "未找到 ${PEERS_TOML}"
        return
    fi
    printf "${BOLD}%-16s %-26s %-12s %-26s${PLAIN}\n" "用户名" "内网IP / 模式" "状态" "密码(前8位...)"
    echo "--------------------------------------------------------------------------------"
    while IFS='|' read -r name pw ips refuse; do
        [[ -z "$name" ]] && continue
        local status_str masked
        if [[ -n "$refuse" ]]; then
            status_str="${RED}已禁用${PLAIN}"
        else
            status_str="${GREEN}正常${PLAIN}"
        fi
        masked="${pw:0:8}..."
        printf "%-16s %-26s %-21b %-26s\n" "$name" "$ips" "$status_str" "$masked"
    done < <(list_peers_raw)
    echo "--------------------------------------------------------------------------------"
    echo -e "总计: $(count_peers) / ${MAX_CLIENTS} 个客户端"
}

user_add() {
    local total
    total=$(count_peers)
    if (( total >= MAX_CLIENTS )); then
        err "已达到单实例最大客户端数上限 (${MAX_CLIENTS})！"
        return 1
    fi
    local uname pw ips octet mode_ch
    read -rp "请输入新用户名（仅字母/数字/_/-）: " uname
    if [[ ! "$uname" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        err "用户名格式不合法！"
        return 1
    fi
    if peer_exists "$uname"; then
        err "用户 [${uname}] 已存在！"
        return 1
    fi

    echo "客户端接入类型："
    echo "  1) 标准全功能（自动分配内网 IP，同时支持 TUN 网卡和代理模式）[推荐]"
    echo "  2) 仅流代理模式（ips = \"none\"，无内网 IP，仅限 yamabiko 代理模式 TCP 流）"
    read -rp "请选择 [1-2，默认 1]: " mode_ch
    if [[ "${mode_ch:-1}" == "2" ]]; then
        ips='"none"'
    else
        octet=$(next_free_octet) || { err "10.9.0.2~254 地址池已满！"; return 1; }
        if has_ipv6_enabled; then
            ips="[\"10.9.0.${octet}\", \"fd09::${octet}\"]"
        else
            ips="[\"10.9.0.${octet}\"]"
        fi
    fi

    read -rp "请输入密码（直接回车自动生成 24 位随机强密码）: " pw
    [[ -z "$pw" ]] && pw=$(gen_password)
    if [[ "$pw" == *"|"* || "$pw" == *'"'* ]]; then
        err "密码不能包含 | 或双引号 \"。"
        return 1
    fi

    {
        list_peers_raw
        printf "%s|%s|%s|\n" "$uname" "$pw" "$ips"
    } | write_peers_from_stdin

    ok "已添加用户 [${uname}]，IP: ${ips}"
    reload_peers
    echo ""
    show_single_user_link "$uname"
}

user_reset_password() {
    show_users_table
    local uname new_pw
    read -rp "请输入要重置密码的用户名: " uname
    if [[ -z "$uname" ]] || ! peer_exists "$uname"; then
        err "用户不存在。"
        return 1
    fi
    read -rp "输入新密码（回车自动生成）: " new_pw
    [[ -z "$new_pw" ]] && new_pw=$(gen_password)
    if [[ "$new_pw" == *"|"* || "$new_pw" == *'"'* ]]; then
        err "密码不能包含 | 或双引号 \"。"
        return 1
    fi

    list_peers_raw | awk -F'|' -v OFS='|' -v t="$uname" -v np="$new_pw" \
        '$1 == t { $2 = np } { print }' | write_peers_from_stdin
    ok "已重置用户 [${uname}] 密码。"
    reload_peers
    echo ""
    show_single_user_link "$uname"
}

user_toggle_disable() {
    show_users_table
    local uname reason
    read -rp "请输入要禁用/启用的用户名: " uname
    if [[ -z "$uname" ]] || ! peer_exists "$uname"; then
        err "用户不存在。"
        return 1
    fi
    local cur_refuse
    cur_refuse=$(list_peers_raw | awk -F'|' -v t="$uname" '$1 == t { print $4 }')
    if [[ -n "$cur_refuse" ]]; then
        list_peers_raw | awk -F'|' -v OFS='|' -v t="$uname" \
            '$1 == t { $4 = "" } { print }' | write_peers_from_stdin
        ok "已重新启用用户 [${uname}]。"
    else
        read -rp "输入禁用原因（默认 disabled）: " reason
        reason="${reason:-disabled}"
        reason="${reason//\"/}"
        list_peers_raw | awk -F'|' -v OFS='|' -v t="$uname" -v r="$reason" \
            '$1 == t { $4 = r } { print }' | write_peers_from_stdin
        ok "已禁用用户 [${uname}]（原因: ${reason}）。"
    fi
    reload_peers
}

user_delete() {
    show_users_table
    local total uname confirm
    total=$(count_peers)
    if (( total <= 1 )); then
        err "tsubasa-tun 启用 peers 文件时至少需要保留 1 个用户，不能删除最后一个用户！（可用“禁用”代替）"
        return 1
    fi
    read -rp "请输入要删除的用户名: " uname
    if [[ -z "$uname" ]] || ! peer_exists "$uname"; then
        err "用户不存在。"
        return 1
    fi
    read -rp "确认永久删除用户 [${uname}]？[y/N]: " confirm
    [[ "${confirm,,}" == "y" ]] || return 0

    list_peers_raw | awk -F'|' -v t="$uname" '$1 != t { print }' | write_peers_from_stdin
    ok "已删除用户 [${uname}]。"
    reload_peers
}

action_manage_users() {
    if [[ ! -f "$PEERS_TOML" ]]; then
        err "未找到用户文件 ${PEERS_TOML}，请先安装。"
        return 1
    fi
    while true; do
        clear 2>/dev/null || true
        show_users_table
        echo ""
        echo "  1. 新增用户（自动分配内网 IP + 热重载）"
        echo "  2. 重置用户密码（热重载）"
        echo "  3. 禁用 / 启用用户（热重载）"
        echo "  4. 删除用户（热重载）"
        echo "  5. 查看所有用户节点链接"
        echo "  0. 返回主菜单"
        echo ""
        read -rp "请选择 [0-5]: " uch
        case "$uch" in
            1) user_add; pause ;;
            2) user_reset_password; pause ;;
            3) user_toggle_disable; pause ;;
            4) user_delete; pause ;;
            5) action_show_links; pause ;;
            0) return 0 ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

# -------------------------- 9. 导出节点链接与二维码 ---------------------------
ensure_server_host() {
    load_panel_conf
    if [[ -z "$SERVER_HOST" ]]; then
        local auto_ip
        auto_ip=$(detect_public_ip)
        read -rp "请输入服务器对外公网 IP 或域名 [默认 ${auto_ip}]: " SERVER_HOST
        SERVER_HOST="${SERVER_HOST:-$auto_ip}"
        [[ -n "$SERVER_HOST" ]] && save_panel_conf
    fi
    [[ -n "$SERVER_HOST" ]]
}

generate_links_output() {
    if [[ ! -f "$EXIT_TOML" ]]; then
        err "未找到 ${EXIT_TOML}"
        return 1
    fi
    ensure_server_host || { err "未设置服务器对外地址，无法生成链接。"; return 1; }
    (
        set -a
        # shellcheck disable=SC1090
        [[ -f "$ENV_FILE" ]] && source "$ENV_FILE"
        set +a
        "${INSTALL_BIN_DIR}/tsubasa-tun" -config "$EXIT_TOML" -link "$SERVER_HOST"
    )
}

show_single_user_link() {
    local target="$1" lines line uri
    lines=$(generate_links_output 2>/dev/null) || return 1
    line=$(echo "$lines" | awk -v t="$target" '$1 == t { print; exit }')
    if [[ -n "$line" ]]; then
        uri=$(echo "$line" | awk '{print $2}')
        echo -e "${BOLD}${GREEN}用户 [${target}] 的 yamabiko 导入链接：${PLAIN}"
        echo -e "${YELLOW}${uri}${PLAIN}"
        if command -v qrencode >/dev/null 2>&1; then
            echo ""
            qrencode -t ANSIUTF8 "$uri"
        fi
    fi
}

action_show_links() {
    echo -e "${BOLD}${CYAN}========== 客户端导入链接 (tsubasa://) ==========${PLAIN}"
    local out
    if ! out=$(generate_links_output); then
        err "生成链接失败，请检查 ${EXIT_TOML} 与 ${PEERS_TOML} 配置。"
        return 1
    fi
    echo "$out" | while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if [[ "$line" == *"  tsubasa://"* ]]; then
            local u l
            u=$(echo "$line" | awk '{print $1}')
            l=$(echo "$line" | awk '{print $2}')
            echo -e "${GREEN}[${u}]${PLAIN}"
            echo -e "  ${YELLOW}${l}${PLAIN}"
        else
            echo -e "  ${YELLOW}${line}${PLAIN}"
        fi
    done
    echo ""
    info "使用方法：复制上面的 tsubasa:// 链接，直接粘贴到 yamabiko 面板即可。"

    if command -v qrencode >/dev/null 2>&1; then
        read -rp "如需查看指定用户的终端二维码，请输入用户名（直接回车跳过）: " qname
        if [[ -n "$qname" ]]; then
            local quri
            quri=$(echo "$out" | awk -v t="$qname" '$1 == t { print $2; exit }')
            if [[ -n "$quri" ]]; then
                echo ""
                qrencode -t ANSIUTF8 "$quri"
            else
                warn "未找到用户 [${qname}] 的链接。"
            fi
        fi
    else
        info "提示：安装 qrencode 后（如 apt install -y qrencode）可直接在终端显示二维码。"
    fi
}

# -------------------------- 10. 实时流量与连接统计 ----------------------------
action_show_stats() {
    if ! is_running; then
        warn "服务未运行，无法获取实时统计。"
        return 1
    fi
    local users_json flows_json
    if ! users_json=$(control_api GET "/v1/users"); then
        err "无法连接控制接口 (${CONTROL_SOCK})，请确认 exit.toml 中已设置 control = \"unix:${CONTROL_SOCK}\"。"
        return 1
    fi
    flows_json=$(control_api GET "/v1/flows" || echo "[]")

    echo -e "${BOLD}${CYAN}========== 在线用户与累计流量统计 (自本次服务启动起) ==========${PLAIN}"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$users_json" "$flows_json" <<'PYEOF'
import json, sys

def fmt_bytes(b):
    b = float(b)
    for u in ("B", "KB", "MB", "GB", "TB"):
        if b < 1024.0:
            return f"{b:.2f} {u}"
        b /= 1024.0
    return f"{b:.2f} PB"

users = json.loads(sys.argv[1]) if sys.argv[1].strip() else []
flows = json.loads(sys.argv[2]) if sys.argv[2].strip() else []

if not users:
    print("  (当前暂无活跃会话或历史流量记录)")
else:
    print(f"{'用户名':<14} {'会话数':>6} {'活跃流':>6} {'上传(客户端→服)':>16} {'下载(服→客户端)':>16}  {'起始时间(UTC)'}")
    print("-" * 82)
    for u in users:
        print(f"{u.get('name',''):<14} {u.get('sessions',0):>6} {u.get('flows',0):>6} "
              f"{fmt_bytes(u.get('bytes_from_client',0)):>16} {fmt_bytes(u.get('bytes_to_client',0)):>16}  "
              f"{u.get('since','')}")

print("\n========== 当前活跃流连接 (最多显示前 30 条) ==========")
if not flows:
    print("  (当前无活跃流连接)")
else:
    print(f"{'用户':<12} {'协议':<6} {'目标地址':<32} {'上传':>10} {'下载':>10}")
    print("-" * 78)
    for f in flows[:30]:
        print(f"{f.get('user',''):<12} {f.get('kind',''):<6} {str(f.get('to',''))[:32]:<32} "
              f"{fmt_bytes(f.get('bytes_from_client',0)):>10} {fmt_bytes(f.get('bytes_to_client',0)):>10}")
    if len(flows) > 30:
        print(f"  ... 共 {len(flows)} 条活跃流连接")
PYEOF
    elif command -v jq >/dev/null 2>&1; then
        echo "$users_json" | jq .
        echo -e "\n${CYAN}活跃连接:${PLAIN}"
        echo "$flows_json" | jq .
    else
        echo "用户统计 JSON: $users_json"
        echo "活跃流 JSON:   $flows_json"
    fi
}

# -------------------------- 12. 卸载 ------------------------------------------
action_uninstall() {
    echo -e "${RED}${BOLD}警告：即将卸载 tsubasa 服务端！${PLAIN}"
    read -rp "确认卸载？[y/N]: " c1
    [[ "${c1,,}" == "y" ]] || return 0

    if systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE_NAME}.service"; then
        systemctl stop "$SERVICE_NAME" 2>/dev/null || true
        systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    fi
    rm -f "$SERVICE_FILE"
    systemctl daemon-reload 2>/dev/null || true

    rm -f "${INSTALL_BIN_DIR}/tsubasa-tun" "${INSTALL_BIN_DIR}/tsubasa-server" \
          "${INSTALL_BIN_DIR}/tsubasa-client" "${INSTALL_BIN_DIR}/tsubasa-middle" \
          "$CONTROL_SOCK"

    read -rp "是否同时删除配置文件目录 ${CONF_DIR} 和快捷命令 ${SHORTCUT_PATH}？[y/N]: " c2
    if [[ "${c2,,}" == "y" ]]; then
        rm -rf "$CONF_DIR" "$SHORTCUT_PATH"
        ok "已彻底清理所有程序与配置。"
    else
        ok "已卸载程序，配置文件保留在 ${CONF_DIR}。"
    fi
}

# -------------------------- 主菜单界面 ----------------------------------------
show_header() {
    clear 2>/dev/null || true
    load_panel_conf
    local status_text ver_line listen_v trans_v look_v peer_cnt
    if ! is_installed; then
        status_text="${YELLOW}未安装${PLAIN}"
    elif is_running; then
        status_text="${GREEN}运行中 (active)${PLAIN}"
    else
        status_text="${RED}已停止 (inactive)${PLAIN}"
    fi
    ver_line=$(get_installed_version_line)
    listen_v=$(toml_get "$EXIT_TOML" "listen"); listen_v="${listen_v:--}"
    trans_v=$(toml_get "$EXIT_TOML" "transport"); trans_v="${trans_v:-udp}"
    look_v=$(toml_get "$EXIT_TOML" "look"); look_v="${look_v:-obfs}"
    peer_cnt=$(count_peers)

    echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${PLAIN}"
    echo -e "${CYAN}║${PLAIN}        ${BOLD}tsubasa 服务端管理面板 (3x-ui 风格菜单)${PLAIN}           ${CYAN}║${PLAIN}"
    echo -e "${CYAN}╠══════════════════════════════════════════════════════════╣${PLAIN}"
    echo -e "${CYAN}║${PLAIN}  服务状态 : ${status_text}"
    echo -e "${CYAN}║${PLAIN}  程序版本 : ${ver_line}"
    echo -e "${CYAN}║${PLAIN}  监听地址 : ${listen_v}   传输: ${trans_v}   伪装: ${look_v}"
    echo -e "${CYAN}║${PLAIN}  对外主机 : ${SERVER_HOST:-未设置}   用户数: ${peer_cnt}/${MAX_CLIENTS}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${PLAIN}"
    echo ""
    echo -e "  ${GREEN}1.${PLAIN} 一键安装 / 重新配置 tsubasa"
    echo -e "  ${GREEN}2.${PLAIN} 升级到最新版本（保留配置与用户）"
    echo -e "  ${CYAN}────────────────────────────────────────────────────────${PLAIN}"
    echo -e "  ${GREEN}3.${PLAIN} 启动服务"
    echo -e "  ${GREEN}4.${PLAIN} 停止服务"
    echo -e "  ${GREEN}5.${PLAIN} 重启服务"
    echo -e "  ${GREEN}6.${PLAIN} 查看服务状态与实时日志"
    echo -e "  ${CYAN}────────────────────────────────────────────────────────${PLAIN}"
    echo -e "  ${GREEN}7.${PLAIN} 修改服务端配置（端口/QUIC伪装/Fake-TCP/IPv6/限速）"
    echo -e "  ${GREEN}8.${PLAIN} 用户管理（新增/改密/禁用/删除，无中断热重载）"
    echo -e "  ${GREEN}9.${PLAIN} 查看节点链接 (tsubasa://) 与二维码"
    echo -e "  ${GREEN}10.${PLAIN} 查看实时在线用户、连接与流量统计"
    echo -e "  ${CYAN}────────────────────────────────────────────────────────${PLAIN}"
    echo -e "  ${GREEN}11.${PLAIN} 放行当前端口防火墙规则"
    echo -e "  ${GREEN}12.${PLAIN} 更新本管理脚本 (${SCRIPT_REPO})"
    echo -e "  ${RED}13.${PLAIN} 卸载 tsubasa"
    echo -e "  ${GREEN}0.${PLAIN} 退出脚本"
    echo ""
}

main_menu() {
    while true; do
        show_header
        read -rp "请输入选项数字 [0-13]: " choice
        echo ""
        case "$choice" in
            1)  action_install; pause ;;
            2)  action_update; pause ;;
            3)  systemctl start "$SERVICE_NAME" && ok "已启动服务。" || err "启动失败。"; pause ;;
            4)  systemctl stop "$SERVICE_NAME" && ok "已停止服务（TUN/NAT 已自动清理）。" || err "停止失败。"; pause ;;
            5)  systemctl restart "$SERVICE_NAME" && ok "已重启服务。" || err "重启失败。"; pause ;;
            6)
                systemctl status "$SERVICE_NAME" --no-pager || true
                echo ""
                read -rp "是否持续跟踪实时日志 (Ctrl+C 退出跟踪)？[y/N]: " fl
                [[ "${fl,,}" == "y" ]] && journalctl -u "$SERVICE_NAME" -f
                pause
                ;;
            7)  action_edit_config ;;
            8)  action_manage_users ;;
            9)  action_show_links; pause ;;
            10) action_show_stats; pause ;;
            11)
                if [[ -f "$EXIT_TOML" ]]; then
                    open_firewall_ports "$(toml_get "$EXIT_TOML" "listen")" "$(toml_get "$EXIT_TOML" "transport")"
                else
                    warn "尚未生成配置文件。"
                fi
                pause
                ;;
            12) action_update_script; pause ;;
            13) action_uninstall; pause ;;
            0)  exit 0 ;;
            *)  warn "无效选项，请输入 0-13。"; sleep 1 ;;
        esac
    done
}

# -------------------------- 入口路由 ------------------------------------------
require_root

case "${1:-}" in
    "")          main_menu ;;
    install)     action_install ;;
    update)      action_update ;;
    self-update) action_update_script ;;
    start)       systemctl start "$SERVICE_NAME" && ok "已启动。" ;;
    stop)        systemctl stop "$SERVICE_NAME" && ok "已停止。" ;;
    restart)     systemctl restart "$SERVICE_NAME" && ok "已重启。" ;;
    reload)      reload_peers ;;
    status)      systemctl status "$SERVICE_NAME" --no-pager ;;
    log|logs)    journalctl -u "$SERVICE_NAME" -f ;;
    link|links)  action_show_links ;;
    users|stats) action_show_stats ;;
    uninstall)   action_uninstall ;;
    *)
        echo "用法: tsubasa [install|update|self-update|start|stop|restart|reload|status|log|link|users|uninstall]"
        echo "直接运行 tsubasa 不带参数进入交互式菜单。"
        exit 1
        ;;
esac
