#!/usr/bin/env bash
# ==============================================================================
# tsubasa 服务端 & 多服务器入口中转 一键安装与交互式管理脚本（仿 3x-ui 菜单风格）
# 上游项目:
#   - 落地服务端: https://github.com/AFK-in-RL/tsubasa  (tsubasa-tun)
#   - 入口中转端: https://github.com/AFK-in-RL/yamabiko + https://github.com/go-gost/gost
# 说明: 外挂封装官方 Release 二进制，不修改源码；仅供非商业个人/学习用途使用
# ==============================================================================

set -u

# -------------------------- 常量与路径定义 ------------------------------------
REPO="AFK-in-RL/tsubasa"
YAMABIKO_REPO="AFK-in-RL/yamabiko"
GOST_REPO="go-gost/gost"
SCRIPT_REPO="lgdglgc/tsubasa"
SCRIPT_RAW_URL="https://raw.githubusercontent.com/${SCRIPT_REPO}/main/tsubasa-manager/tsubasa-mgr.sh"

DEFAULT_VER="314.03"
DEFAULT_YB_VER="314.03"
DEFAULT_GOST_VER="3.3.3"

INSTALL_BIN_DIR="/usr/local/bin"
SHORTCUT_PATH="/usr/local/bin/tsubasa"
CONF_DIR="/etc/tsubasa"
EXIT_TOML="${CONF_DIR}/exit.toml"
PEERS_TOML="${CONF_DIR}/peers.toml"
ENV_FILE="${CONF_DIR}/tun.env"
PANEL_CONF="${CONF_DIR}/panel.conf"

# 落地服务端 systemd
SERVICE_NAME="tsubasa-tun"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
CONTROL_SOCK="/run/tsubasa.sock"
MAX_CLIENTS=64

# 入口中转端（多服务器）目录与模板 systemd
RELAYS_DIR="${CONF_DIR}/relays"
RELAY_YB_UNIT="/etc/systemd/system/tsubasa-relay-yb@.service"
RELAY_GOST_UNIT="/etc/systemd/system/tsubasa-relay-gost@.service"

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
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
            err "不支持的 CPU 架构: $m（仅支持 linux-amd64 / linux-arm64）"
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

get_latest_tag_for_repo() {
    local repo="$1" fallback="$2" tag=""
    tag=$(curl -fsS --max-time 8 -H "User-Agent: tsubasa-mgr" \
        "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\?\([^"]*\)".*/\1/p' | head -n1)
    if [[ -n "$tag" ]]; then
        echo "$tag"
    else
        echo "$fallback"
    fi
}

get_latest_version() { get_latest_tag_for_repo "$REPO" "$DEFAULT_VER"; }

is_installed()      { [[ -x "${INSTALL_BIN_DIR}/tsubasa-tun" ]]; }
is_running()        { systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; }
is_relay_env_ready(){ [[ -x "${INSTALL_BIN_DIR}/yamabiko" && -x "${INSTALL_BIN_DIR}/gost" ]]; }

get_installed_version_line() {
    if is_installed; then
        "${INSTALL_BIN_DIR}/tsubasa-tun" -version 2>/dev/null | head -n1
    else
        echo "未安装"
    fi
}

# 读取 TOML 简单键值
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

gh_prefix() {
    load_panel_conf
    local p="${GH_PROXY}"
    if [[ -n "$p" && "${p: -1}" != "/" ]]; then
        p="${p}/"
    fi
    echo "$p"
}

prompt_gh_proxy_once() {
    load_panel_conf
    echo ""
    read -rp "如需 GitHub 加速前缀请输入（如 https://ghfast.top/，输 none 清除，回车保持）[当前: ${GH_PROXY:-无}]: " in_proxy
    if [[ "$in_proxy" == "none" ]]; then
        GH_PROXY=""
        save_panel_conf
    elif [[ -n "$in_proxy" ]]; then
        GH_PROXY="$in_proxy"
        save_panel_conf
    fi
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
    local url tmp
    url="$(gh_prefix)${SCRIPT_RAW_URL}"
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
    local url tmp
    url="$(gh_prefix)${SCRIPT_RAW_URL}"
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

# 校验中转目标地址（禁止 127.0.0.1，因为 tsubasa-tun -streams 会拒绝回环地址）
validate_relay_target() {
    local target="$1" host port
    if [[ "$target" != *:* ]]; then
        err "目标地址必须包含端口，格式为 IP:端口（如 10.9.0.1:443 或 落地IP:443）。"
        return 1
    fi
    port="${target##*:}"
    host="${target%:*}"
    host="${host#[}"
    host="${host%]}"
    if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        err "目标端口不合法：${port}"
        return 1
    fi
    if [[ "$host" == "127.0.0.1" || "$host" == "localhost" || "$host" == "::1" || "$host" == "0.0.0.0" ]]; then
        err "目标地址不能填 ${host}！tsubasa-tun -streams 会拒绝访问落地机回环地址。"
        warn "请改填落地机隧道内网 IP（通常为 10.9.0.1:${port}）或落地机公网 IP:${port}，并确保 VLESS 监听在 0.0.0.0:${port}。"
        return 1
    fi
    return 0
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
        faketcp|tcp) proto_list=("tcp") ;;
        auto|both|tcp+udp) proto_list=("udp" "tcp") ;;
        *)           proto_list=("udp") ;;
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
        ok "iptables 已尝试放行 ${port_colon} (${proto_list[*]})"
    else
        warn "未检测到活动的 ufw/firewalld，请手动放行端口 ${port_part} (${proto_list[*]})。"
    fi
    info "如使用云主机，请同步在【云安全组】放行端口 ${port_part} (${proto_list[*]})！"
}

# ==============================================================================
# 模块 A：落地服务端 (tsubasa-tun 独立部署)
# ==============================================================================

download_and_install_binaries() {
    local ver="$1" arch tmpdir tar_name sum_name base_url
    arch=$(check_arch) || return 1
    tar_name="tsubasa-${ver}-linux-${arch}.tar.gz"
    sum_name="SHA256SUMS-${ver}"
    base_url="$(gh_prefix)https://github.com/${REPO}/releases/download/v${ver}"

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
    ok "落地服务端程序与 systemd 文件已安装至 ${INSTALL_BIN_DIR}/"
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

control_api() {
    local method="$1" path="$2"
    [[ -S "$CONTROL_SOCK" ]] || return 1
    curl -fsS --max-time 5 --unix-socket "$CONTROL_SOCK" -X "$method" "http://localhost${path}" 2>/dev/null
}

reload_peers() {
    if ! is_running; then
        warn "落地服务当前未运行，配置已保存，下次启动时生效。"
        return 0
    fi
    local res
    if res=$(control_api POST "/v1/reload"); then
        ok "已热重载用户列表（不影响其他在线设备）。"
        echo -e "${CYAN}返回结果:${PLAIN} ${res}"
    else
        systemctl reload "$SERVICE_NAME" 2>/dev/null && ok "已发送热重载信号。" || err "热重载失败，请检查日志。"
    fi
}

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
    [[ -f "$PEERS_TOML" ]] || { echo 0; return; }
    list_peers_raw | grep -c '|' || true
}

peer_exists() {
    local target="$1"
    list_peers_raw | awk -F'|' -v t="$target" '$1 == t { found=1 } END { exit !found }'
}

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
            [[ -n "$refuse" ]] && echo "refuse = \"${refuse}\""
            echo ""
        } >> "$tmp"
    done
    chmod 600 "$tmp"
    mv "$tmp" "$PEERS_TOML"
}

action_install_landing() {
    echo -e "${BOLD}${CYAN}========== 安装落地服务端 (tsubasa-tun) ==========${PLAIN}"

    if [[ ! -e /dev/net/tun ]]; then
        err "未检测到 /dev/net/tun 设备！tsubasa-tun 必须开启 TUN/TAP 才能运行。"
        warn "请先在 VPS 控制面板开启 TUN/TAP 后重试。"
        return 1
    fi
    ensure_base_tools || return 1

    echo "请选择安装方式："
    echo -e "  ${GREEN}1.${PLAIN} 极速默认安装（推荐：自动最新稳定版、8端口选路 15300-15307、UDP+FakeTCP 自动切换、streams+fec）"
    echo -e "  ${GREEN}2.${PLAIN} 完整自定义安装（自选版本、端口、QUIC伪装、IPv6、限速等）"
    read -rp "请选择 [1-2，默认 1]: " install_mode
    install_mode="${install_mode:-1}"

    local latest ver auto_ip host listen_port transport_mode disguise_choice look_site max_rate enable_v6 tun_addr init_user
    auto_ip=$(detect_public_ip)

    if [[ "$install_mode" == "1" ]]; then
        latest=$(get_latest_version)
        ver="$latest"
        read -rp "服务器对外公网 IP 或域名 [默认 ${auto_ip:-需手动输入}]: " host
        host="${host:-$auto_ip}"
        SERVER_HOST="$host"
        save_panel_conf
        listen_port=":15300-15307"
        transport_mode="auto"
        disguise_choice="1"
        look_site=""
        enable_v6="n"
        tun_addr="10.9.0.1/24"
        max_rate=""
        init_user="admin"
        info "使用极速默认方案：v${ver} · 端口 ${listen_port} · 传输 ${transport_mode} · 混淆 obfs=tls"
    else
        prompt_gh_proxy_once
        latest=$(get_latest_version)
        read -rp "请输入要安装的版本号 [默认最新 ${latest}]: " ver
        ver="${ver:-$latest}"
        ver="${ver#v}"

        read -rp "服务器对外公网 IP 或域名 [默认 ${auto_ip:-需手动输入}]: " host
        host="${host:-$auto_ip}"
        SERVER_HOST="$host"
        save_panel_conf

        echo "监听端口支持单端口（如 15300）或端口段（最多 64 个端口，如 15300-15307）"
        while true; do
            read -rp "请输入监听端口或端口段 [默认 15300-15307]: " listen_port
            listen_port="${listen_port:-15300-15307}"
            [[ "$listen_port" == *:* ]] || listen_port=":${listen_port}"
            validate_listen_port "$listen_port" && break
        done

        echo "传输模式：1) udp  2) auto (UDP+FakeTCP，推荐)  3) faketcp"
        read -rp "请选择 [1-3，默认 2]: " t_choice
        case "${t_choice:-2}" in
            1) transport_mode="udp" ;;
            3) transport_mode="faketcp" ;;
            *) transport_mode="auto" ;;
        esac

        echo "流量伪装：1) 默认混淆 obfs=tls  2) Chrome QUIC 伪装 (建议端口 443)"
        read -rp "请选择 [1-2，默认 1]: " disguise_choice
        look_site=""
        if [[ "${disguise_choice:-1}" == "2" ]]; then
            read -rp "真实 HTTP/3 回落站点 host:port [默认 www.cloudflare.com:443]: " look_site
            look_site="${look_site:-www.cloudflare.com:443}"
        fi

        read -rp "是否开启隧道内 IPv6 双栈 (fd09::1/64)？[y/N]: " enable_v6
        [[ "${enable_v6,,}" == "y" ]] && tun_addr="10.9.0.1/24,fd09::1/64" || tun_addr="10.9.0.1/24"

        read -rp "出口带宽上限 max-rate（如 100M / 500M，回车不限）: " max_rate
        read -rp "首个初始用户名 [默认 admin]: " init_user
        init_user="${init_user:-admin}"
    fi

    if is_running; then
        info "先停止旧版落地服务..."
        systemctl stop "$SERVICE_NAME"
    fi

    download_and_install_binaries "$ver" || return 1
    install_self_shortcut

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
    [[ -n "$max_rate" ]] && echo "max-rate = \"${max_rate}\"" >> "$EXIT_TOML"
    chmod 644 "$EXIT_TOML"

    cat > "$ENV_FILE" <<EOF
TSUBASA_FLAGS=-config ${EXIT_TOML}
EOF
    chmod 600 "$ENV_FILE"

    if [[ ! -f "$PEERS_TOML" || $(count_peers) -eq 0 ]]; then
        [[ "$init_user" =~ ^[a-zA-Z0-9_-]+$ ]] || init_user="admin"
        local init_pw init_ips
        init_pw=$(gen_password)
        [[ "${enable_v6,,}" == "y" ]] && init_ips='["10.9.0.2", "fd09::2"]' || init_ips='["10.9.0.2"]'
        printf "%s|%s|%s|\n" "$init_user" "$init_pw" "$init_ips" | write_peers_from_stdin
        ok "已创建初始用户 [${init_user}]，分配内网 IP ${init_ips}"
    else
        info "检测到已有 ${PEERS_TOML}，保留现有用户列表。"
    fi

    open_firewall_ports "$listen_port" "$transport_mode"
    systemctl enable --now "$SERVICE_NAME"
    sleep 1
    if is_running; then
        ok "落地服务端 tsubasa-tun 启动成功并已设为开机自启！"
        echo ""
        action_show_links
    else
        err "服务启动失败！最近日志如下："
        journalctl -u "$SERVICE_NAME" -n 25 --no-pager
        return 1
    fi
    echo ""
    ok "快捷命令已注册：随时输入 ${BOLD}tsubasa${PLAIN} 呼出管理面板！"
}

action_landing_control() {
    while true; do
        clear 2>/dev/null || true
        local st_str
        is_running && st_str="${GREEN}运行中${PLAIN}" || st_str="${RED}已停止${PLAIN}"
        echo -e "${BOLD}${CYAN}========== 落地服务端控制 (tsubasa-tun) ==========${PLAIN}"
        echo -e "  当前状态: ${st_str}   版本: $(get_installed_version_line)"
        echo ""
        echo "  1. 启动落地服务"
        echo "  2. 停止落地服务"
        echo "  3. 重启落地服务"
        echo "  4. 查看状态与实时日志"
        echo "  5. 升级 tsubasa 核心到最新版本"
        echo "  0. 返回主菜单"
        echo ""
        read -rp "请选择 [0-5]: " ch
        case "$ch" in
            1) systemctl start "$SERVICE_NAME" && ok "已启动落地服务。" || err "启动失败。"; pause ;;
            2) systemctl stop "$SERVICE_NAME" && ok "已停止落地服务。" || err "停止失败。"; pause ;;
            3) systemctl restart "$SERVICE_NAME" && ok "已重启落地服务。" || err "重启失败。"; pause ;;
            4)
                systemctl status "$SERVICE_NAME" --no-pager || true
                echo ""
                read -rp "是否跟踪实时日志 (Ctrl+C 退出)？[y/N]: " fl
                [[ "${fl,,}" == "y" ]] && journalctl -u "$SERVICE_NAME" -f
                pause
                ;;
            5) action_update_landing; pause ;;
            0) return 0 ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

action_update_landing() {
    if ! is_installed; then
        warn "尚未安装落地服务端，请先执行安装。"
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
    [[ "$was_running" == "1" ]] && systemctl stop "$SERVICE_NAME"
    if download_and_install_binaries "$ver"; then
        ok "升级完成！当前版本: $(get_installed_version_line)"
        if [[ "$was_running" == "1" ]]; then
            systemctl start "$SERVICE_NAME"
            sleep 1
            is_running && ok "服务已重启。" || { err "重启失败！"; journalctl -u "$SERVICE_NAME" -n 20 --no-pager; }
        fi
    else
        err "升级失败。"
        [[ "$was_running" == "1" ]] && systemctl start "$SERVICE_NAME"
    fi
}

action_edit_config() {
    if [[ ! -f "$EXIT_TOML" ]]; then
        err "未找到配置文件 ${EXIT_TOML}，请先安装落地服务端。"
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

        echo -e "${BOLD}${CYAN}========== 修改落地服务端配置 (${EXIT_TOML}) ==========${PLAIN}"
        echo -e "  1. 修改监听端口/端口段      [当前: ${GREEN}${cur_listen}${PLAIN}]"
        echo -e "  2. 切换传输模式 (udp/auto)  [当前: ${GREEN}${cur_trans}${PLAIN}]"
        echo -e "  3. 切换伪装模式 (obfs/quic) [当前: ${GREEN}${cur_look:-obfs(默认)} ${cur_site}${PLAIN}]"
        echo -e "  4. 设置出口带宽上限 max-rate [当前: ${GREEN}${cur_rate}${PLAIN}]"
        echo -e "  5. 切换客户端互通 c2c       [当前: ${GREEN}${cur_c2c}${PLAIN}]"
        echo -e "  6. 切换隧道 IPv6 双栈       [当前: ${GREEN}${cur_tun}${PLAIN}]"
        echo -e "  7. 修改对外公网 IP / 域名   [当前: ${GREEN}${SERVER_HOST:-未设置}${PLAIN}]"
        echo -e "  8. 手动编辑 exit.toml"
        echo -e "  0. 返回主菜单"
        echo -e "${CYAN}========================================================${PLAIN}"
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
                echo "  1) 默认混淆 (obfs=tls)   2) Chrome QUIC 伪装"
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
                read -rp "带宽上限（如 100M、500M，输入 0 或回车取消）: " mr
                [[ -z "$mr" || "$mr" == "0" ]] && toml_set "$EXIT_TOML" "max-rate" "" || toml_set "$EXIT_TOML" "max-rate" "$mr"
                need_restart=1
                ;;
            5)
                if [[ "$cur_c2c" == "true" ]]; then
                    toml_set "$EXIT_TOML" "client-to-client" "false" 1
                    ok "已关闭客户端互通。"
                else
                    toml_set "$EXIT_TOML" "client-to-client" "true" 1
                    ok "已开启客户端互通。"
                fi
                need_restart=1
                ;;
            6)
                if has_ipv6_enabled; then
                    toml_set "$EXIT_TOML" "tun-addr" "10.9.0.1/24"
                    ok "已切换为仅 IPv4。"
                else
                    toml_set "$EXIT_TOML" "tun-addr" "10.9.0.1/24,fd09::1/64"
                    ok "已开启双栈 IPv4 + IPv6。"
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
            8) "${EDITOR:-vi}" "$EXIT_TOML"; need_restart=1 ;;
            0) return 0 ;;
            *) warn "无效选项" ;;
        esac

        if [[ "$need_restart" == "1" ]]; then
            read -rp "配置已修改，是否立即重启落地服务生效？[Y/n]: " rs
            if [[ "${rs,,}" != "n" ]]; then
                systemctl restart "$SERVICE_NAME"
                sleep 1
                is_running && ok "落地服务已重启。" || { err "重启失败！"; journalctl -u "$SERVICE_NAME" -n 20 --no-pager; }
            fi
        fi
        pause
    done
}

show_users_table() {
    echo -e "${BOLD}${CYAN}---------- 落地用户列表 (${PEERS_TOML}) ----------${PLAIN}"
    if [[ ! -f "$PEERS_TOML" ]]; then
        warn "未找到 ${PEERS_TOML}"
        return
    fi
    printf "${BOLD}%-16s %-26s %-12s %-26s${PLAIN}\n" "用户名" "内网IP / 模式" "状态" "密码(前8位...)"
    echo "--------------------------------------------------------------------------------"
    while IFS='|' read -r name pw ips refuse; do
        [[ -z "$name" ]] && continue
        local status_str masked
        [[ -n "$refuse" ]] && status_str="${RED}已禁用${PLAIN}" || status_str="${GREEN}正常${PLAIN}"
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
    read -rp "请输入新用户名（仅字母/数字/_/-，如 laptop 或 relay_cn）: " uname
    if [[ ! "$uname" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        err "用户名格式不合法！"
        return 1
    fi
    if peer_exists "$uname"; then
        err "用户 [${uname}] 已存在！"
        return 1
    fi

    echo "客户端接入类型："
    echo "  1) 标准全功能（自动分配内网 IP，同时支持 TUN 网卡和代理/中转模式）[推荐]"
    echo "  2) 仅流代理模式（ips = \"none\"，专供国内入口中转机或 SOCKS5 代理）"
    read -rp "请选择 [1-2，默认 1]: " mode_ch
    if [[ "${mode_ch:-1}" == "2" ]]; then
        ips='"none"'
    else
        octet=$(next_free_octet) || { err "10.9.0.2~254 地址池已满！"; return 1; }
        has_ipv6_enabled && ips="[\"10.9.0.${octet}\", \"fd09::${octet}\"]" || ips="[\"10.9.0.${octet}\"]"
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
    [[ -n "$uname" ]] && peer_exists "$uname" || { err "用户不存在。"; return 1; }
    read -rp "输入新密码（回车自动生成）: " new_pw
    [[ -z "$new_pw" ]] && new_pw=$(gen_password)
    if [[ "$new_pw" == *"|"* || "$new_pw" == *'"'* ]]; then
        err "密码不能包含 | 或双引号 \"。"
        return 1
    fi
    list_peers_raw | awk -F'|' -v OFS='|' -v t="$uname" -v np="$new_pw" '$1 == t { $2 = np } { print }' | write_peers_from_stdin
    ok "已重置用户 [${uname}] 密码。"
    reload_peers
    echo ""
    show_single_user_link "$uname"
}

user_toggle_disable() {
    show_users_table
    local uname reason cur_refuse
    read -rp "请输入要禁用/启用的用户名: " uname
    [[ -n "$uname" ]] && peer_exists "$uname" || { err "用户不存在。"; return 1; }
    cur_refuse=$(list_peers_raw | awk -F'|' -v t="$uname" '$1 == t { print $4 }')
    if [[ -n "$cur_refuse" ]]; then
        list_peers_raw | awk -F'|' -v OFS='|' -v t="$uname" '$1 == t { $4 = "" } { print }' | write_peers_from_stdin
        ok "已重新启用用户 [${uname}]。"
    else
        read -rp "输入禁用原因（默认 disabled）: " reason
        reason="${reason:-disabled}"
        reason="${reason//\"/}"
        list_peers_raw | awk -F'|' -v OFS='|' -v t="$uname" -v r="$reason" '$1 == t { $4 = r } { print }' | write_peers_from_stdin
        ok "已禁用用户 [${uname}]。"
    fi
    reload_peers
}

user_delete() {
    show_users_table
    local total uname confirm
    total=$(count_peers)
    (( total <= 1 )) && { err "至少需要保留 1 个用户，不能删除最后一个用户！（可用“禁用”代替）"; return 1; }
    read -rp "请输入要删除的用户名: " uname
    [[ -n "$uname" ]] && peer_exists "$uname" || { err "用户不存在。"; return 1; }
    read -rp "确认永久删除用户 [${uname}]？[y/N]: " confirm
    [[ "${confirm,,}" == "y" ]] || return 0
    list_peers_raw | awk -F'|' -v t="$uname" '$1 != t { print }' | write_peers_from_stdin
    ok "已删除用户 [${uname}]。"
    reload_peers
}

action_manage_users() {
    if [[ ! -f "$PEERS_TOML" ]]; then
        err "未找到用户文件 ${PEERS_TOML}，请先安装落地服务端。"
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
    [[ -f "$EXIT_TOML" ]] || { err "未找到 ${EXIT_TOML}"; return 1; }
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
        echo -e "${BOLD}${GREEN}用户 [${target}] 的导入链接：${PLAIN}"
        echo -e "${YELLOW}${uri}${PLAIN}"
        command -v qrencode >/dev/null 2>&1 && { echo ""; qrencode -t ANSIUTF8 "$uri"; }
    fi
}

action_show_links() {
    echo -e "${BOLD}${CYAN}========== 落地节点导入链接 (tsubasa://) ==========${PLAIN}"
    local out
    if ! out=$(generate_links_output); then
        err "生成链接失败，请检查 ${EXIT_TOML} 与 ${PEERS_TOML}。"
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
    info "可直接粘贴到客户端 yamabiko，或在【国内入口中转机】的新增转发规则中使用。"
    if command -v qrencode >/dev/null 2>&1; then
        read -rp "如需查看指定用户的终端二维码，请输入用户名（回车跳过）: " qname
        if [[ -n "$qname" ]]; then
            local quri
            quri=$(echo "$out" | awk -v t="$qname" '$1 == t { print $2; exit }')
            [[ -n "$quri" ]] && { echo ""; qrencode -t ANSIUTF8 "$quri"; } || warn "未找到用户 [${qname}]。"
        fi
    fi
}

action_show_stats() {
    if ! is_running; then
        warn "落地服务未运行，无法获取实时统计。"
        return 1
    fi
    local users_json flows_json
    if ! users_json=$(control_api GET "/v1/users"); then
        err "无法连接控制接口 (${CONTROL_SOCK})。"
        return 1
    fi
    flows_json=$(control_api GET "/v1/flows" || echo "[]")

    echo -e "${BOLD}${CYAN}========== 落地在线用户与累计流量 ==========${PLAIN}"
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
    print(f"{'用户名':<14} {'会话数':>6} {'活跃流':>6} {'上传(入站)':>14} {'下载(出站)':>14}  {'起始时间(UTC)'}")
    print("-" * 78)
    for u in users:
        print(f"{u.get('name',''):<14} {u.get('sessions',0):>6} {u.get('flows',0):>6} "
              f"{fmt_bytes(u.get('bytes_from_client',0)):>14} {fmt_bytes(u.get('bytes_to_client',0)):>14}  "
              f"{u.get('since','')}")

print("\n========== 当前活跃流连接 (前 30 条) ==========")
if not flows:
    print("  (当前无活跃流连接)")
else:
    print(f"{'用户':<12} {'协议':<6} {'目标地址':<32} {'上传':>10} {'下载':>10}")
    print("-" * 76)
    for f in flows[:30]:
        print(f"{f.get('user',''):<12} {f.get('kind',''):<6} {str(f.get('to',''))[:32]:<32} "
              f"{fmt_bytes(f.get('bytes_from_client',0)):>10} {fmt_bytes(f.get('bytes_to_client',0)):>10}")
    if len(flows) > 30:
        print(f"  ... 共 {len(flows)} 条活跃流连接")
PYEOF
    elif command -v jq >/dev/null 2>&1; then
        echo "$users_json" | jq .
        echo "$flows_json" | jq .
    else
        echo "用户统计: $users_json"
        echo "活跃流:   $flows_json"
    fi
}

# ==============================================================================
# 模块 B：多服务器入口中转 (yamabiko + gost 转发给 VLESS/TCP/UDP 落地机)
# ==============================================================================

write_relay_systemd_templates() {
    cat > "$RELAY_YB_UNIT" <<'EOF'
[Unit]
Description=tsubasa Entry Relay Tunnel (yamabiko) [%i]
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/yamabiko -config /etc/tsubasa/relays/%i/yamabiko.toml
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW

[Install]
WantedBy=multi-user.target
EOF

    cat > "$RELAY_GOST_UNIT" <<'EOF'
[Unit]
Description=tsubasa Entry Port Forwarder (gost) [%i]
After=network-online.target tsubasa-relay-yb@%i.service
Wants=tsubasa-relay-yb@%i.service

[Service]
Type=simple
EnvironmentFile=/etc/tsubasa/relays/%i/gost.env
ExecStart=/usr/local/bin/gost $GOST_ARGS
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

install_yamabiko_bin() {
    local ver="$1" arch tmpdir tar_name sum_name base_url bin_path
    arch=$(check_arch) || return 1
    tar_name="yamabiko-${ver}-linux-${arch}.tar.gz"
    sum_name="SHA256SUMS-${ver}"
    base_url="$(gh_prefix)https://github.com/${YAMABIKO_REPO}/releases/download/v${ver}"

    tmpdir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$tmpdir'" RETURN

    info "正在下载 yamabiko v${ver} (linux-${arch})..."
    if ! curl -fL --progress-bar -o "${tmpdir}/${tar_name}" "${base_url}/${tar_name}"; then
        err "下载 yamabiko 失败: ${base_url}/${tar_name}"
        return 1
    fi
    if curl -fsSL -o "${tmpdir}/${sum_name}" "${base_url}/${sum_name}"; then
        info "正在校验 yamabiko SHA256..."
        if ! (cd "$tmpdir" && grep -E "[ *]${tar_name}$" "${sum_name}" | sha256sum -c -); then
            err "yamabiko SHA256 校验失败！"
            return 1
        fi
        ok "yamabiko SHA256 校验通过。"
    fi
    tar -xzf "${tmpdir}/${tar_name}" -C "$tmpdir"
    bin_path=$(find "$tmpdir" -type f -name "yamabiko" | head -n1)
    if [[ -z "$bin_path" ]]; then
        err "未在压缩包中找到 yamabiko 二进制。"
        return 1
    fi
    install -m755 "$bin_path" "${INSTALL_BIN_DIR}/yamabiko"
    ok "yamabiko 已安装: $(${INSTALL_BIN_DIR}/yamabiko -version 2>/dev/null | head -n1)"
}

install_gost_bin() {
    local ver="$1" arch tmpdir tar_name base_url bin_path
    arch=$(check_arch) || return 1
    tar_name="gost_${ver}_linux_${arch}.tar.gz"
    base_url="$(gh_prefix)https://github.com/${GOST_REPO}/releases/download/v${ver}"

    tmpdir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$tmpdir'" RETURN

    info "正在下载 gost v${ver} (linux_${arch})..."
    if ! curl -fL --progress-bar -o "${tmpdir}/${tar_name}" "${base_url}/${tar_name}"; then
        err "下载 gost 失败: ${base_url}/${tar_name}"
        return 1
    fi
    tar -xzf "${tmpdir}/${tar_name}" -C "$tmpdir"
    bin_path=$(find "$tmpdir" -type f -name "gost" | head -n1)
    if [[ -z "$bin_path" ]]; then
        err "未在压缩包中找到 gost 二进制。"
        return 1
    fi
    install -m755 "$bin_path" "${INSTALL_BIN_DIR}/gost"
    ok "gost 已安装: $(${INSTALL_BIN_DIR}/gost -V 2>/dev/null | head -n1)"
}

action_install_relay_env() {
    echo -e "${BOLD}${CYAN}========== 安装 / 升级入口中转环境 (yamabiko + gost) ==========${PLAIN}"
    ensure_base_tools || return 1
    prompt_gh_proxy_once

    local yb_latest gost_latest yb_ver gost_ver
    yb_latest=$(get_latest_tag_for_repo "$YAMABIKO_REPO" "$DEFAULT_YB_VER")
    gost_latest=$(get_latest_tag_for_repo "$GOST_REPO" "$DEFAULT_GOST_VER")

    read -rp "yamabiko 版本 [默认最新 ${yb_latest}]: " yb_ver
    yb_ver="${yb_ver:-$yb_latest}"; yb_ver="${yb_ver#v}"
    read -rp "gost 版本 [默认最新 ${gost_latest}]: " gost_ver
    gost_ver="${gost_ver:-$gost_latest}"; gost_ver="${gost_ver#v}"

    # 暂停所有正在运行的中转实例，避免更新二进制时 Text file busy
    local active_relays=() r
    for r in $(list_relay_names); do
        if systemctl is-active --quiet "tsubasa-relay-yb@${r}" 2>/dev/null || systemctl is-active --quiet "tsubasa-relay-gost@${r}" 2>/dev/null; then
            active_relays+=("$r")
            systemctl stop "tsubasa-relay-gost@${r}" "tsubasa-relay-yb@${r}" 2>/dev/null || true
        fi
    done

    install_yamabiko_bin "$yb_ver" || return 1
    install_gost_bin "$gost_ver" || return 1
    write_relay_systemd_templates
    install_self_shortcut
    mkdir -p "$RELAYS_DIR"

    for r in "${active_relays[@]}"; do
        systemctl start "tsubasa-relay-yb@${r}" "tsubasa-relay-gost@${r}" 2>/dev/null || true
    done

    ok "入口中转环境就绪！（yamabiko + gost + systemd 多实例模板已安装）"
    info "现在可以在【多服务器转发管理】中按需添加任意多台落地服务器的转发规则。"
}

list_relay_names() {
    [[ -d "$RELAYS_DIR" ]] || return 0
    local d
    for d in "$RELAYS_DIR"/*; do
        [[ -f "${d}/meta.conf" ]] && basename "$d"
    done
}

count_relays() {
    local n=0 r
    for r in $(list_relay_names); do
        n=$((n + 1))
    done
    echo "$n"
}

count_running_relays() {
    local n=0 r
    for r in $(list_relay_names); do
        if systemctl is-active --quiet "tsubasa-relay-yb@${r}" 2>/dev/null && \
           systemctl is-active --quiet "tsubasa-relay-gost@${r}" 2>/dev/null; then
            n=$((n + 1))
        fi
    done
    echo "$n"
}

next_free_socks_port() {
    local used="" r sp p
    for r in $(list_relay_names); do
        sp=$(grep -E '^SOCKS_PORT=' "${RELAYS_DIR}/${r}/meta.conf" 2>/dev/null | cut -d= -f2 | tr -d '"')
        [[ -n "$sp" ]] && used="${used} ${sp}"
    done
    for p in $(seq 18101 18299); do
        if [[ " ${used} " != *" ${p} "* ]]; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

write_relay_rule_files() {
    local name="$1" listen_port="$2" target_addr="$3" socks_port="$4" tsubasa_link="$5" paths="$6" max_rate="$7" proto="$8"
    local rdir="${RELAYS_DIR}/${name}"
    mkdir -p "$rdir"
    chmod 700 "$rdir"

    cat > "${rdir}/meta.conf" <<EOF
NAME="${name}"
LISTEN_PORT="${listen_port}"
TARGET_ADDR="${target_addr}"
SOCKS_PORT="${socks_port}"
TSUBASA_LINK="${tsubasa_link}"
PATHS="${paths}"
MAX_RATE="${max_rate}"
PROTO="${proto}"
EOF
    chmod 600 "${rdir}/meta.conf"

    cat > "${rdir}/yamabiko.toml" <<EOF
# 自动生成的入口中转隧道配置 [${name}] — 纯代理模式（不创建网卡、不改系统路由）
nodes        = ["${tsubasa_link}"]
mode         = "proxy"
socks-listen = "127.0.0.1:${socks_port}"
paths        = ${paths}
control      = "unix:/run/tsubasa-relay-${name}.sock"
EOF
    [[ -n "$max_rate" ]] && echo "max-rate     = \"${max_rate}\"" >> "${rdir}/yamabiko.toml"
    cat >> "${rdir}/yamabiko.toml" <<'EOF'

[fec]
enabled = true

[streams]
tcp = true
EOF
    chmod 600 "${rdir}/yamabiko.toml"

    local gost_args
    if [[ "$proto" == "tcp+udp" ]]; then
        gost_args="-L tcp://:${listen_port}/${target_addr} -L udp://:${listen_port}/${target_addr} -F socks5://127.0.0.1:${socks_port}"
    else
        gost_args="-L tcp://:${listen_port}/${target_addr} -F socks5://127.0.0.1:${socks_port}"
    fi
    cat > "${rdir}/gost.env" <<EOF
GOST_ARGS=${gost_args}
EOF
    chmod 600 "${rdir}/gost.env"
}

show_relays_table() {
    echo -e "${BOLD}${CYAN}---------- 多服务器入口转发规则列表 (${RELAYS_DIR}) ----------${PLAIN}"
    local names
    names=$(list_relay_names)
    if [[ -z "$names" ]]; then
        warn "当前尚未添加任何转发规则。"
        return
    fi
    printf "${BOLD}%-12s %-10s %-24s %-8s %-10s %-14s${PLAIN}\n" "规则名" "入口端口" "落地目标(VLESS/TCP)" "协议" "本地SOCKS" "运行状态"
    echo "--------------------------------------------------------------------------------------"
    local r yb_st gost_st st_lbl
    for r in $names; do
        local LISTEN_PORT="" TARGET_ADDR="" SOCKS_PORT="" PROTO=""
        # shellcheck disable=SC1090
        source "${RELAYS_DIR}/${r}/meta.conf"
        systemctl is-active --quiet "tsubasa-relay-yb@${r}" 2>/dev/null && yb_st=1 || yb_st=0
        systemctl is-active --quiet "tsubasa-relay-gost@${r}" 2>/dev/null && gost_st=1 || gost_st=0
        if (( yb_st == 1 && gost_st == 1 )); then
            st_lbl="${GREEN}运行中${PLAIN}"
        elif (( yb_st == 0 && gost_st == 0 )); then
            st_lbl="${RED}已停止${PLAIN}"
        else
            st_lbl="${YELLOW}部分异常${PLAIN}"
        fi
        printf "%-12s %-10s %-24s %-8s %-10s %-20b\n" "$r" ":${LISTEN_PORT}" "${TARGET_ADDR}" "${PROTO:-tcp}" "127:${SOCKS_PORT}" "$st_lbl"
    done
    echo "--------------------------------------------------------------------------------------"
}

relay_add() {
    if ! is_relay_env_ready; then
        warn "尚未安装入口中转环境 (yamabiko + gost)，现在自动为你安装..."
        action_install_relay_env || return 1
    fi

    echo -e "${BOLD}${CYAN}--- 新增一条落地服务器转发规则 ---${PLAIN}"
    local rname tlink lport taddr paths max_rate proto sport

    while true; do
        read -rp "1) 规则名称（仅字母/数字/_/-，例如 us1 / jp_vless）: " rname
        if [[ ! "$rname" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            err "规则名称不合法。"
            continue
        fi
        if [[ -f "${RELAYS_DIR}/${rname}/meta.conf" ]]; then
            err "规则 [${rname}] 已存在，请换一个名称。"
            continue
        fi
        break
    done

    while true; do
        read -rp "2) 粘贴该落地机的 tsubasa://... 链接（从落地机 sudo tsubasa link 获取）: " tlink
        tlink=$(echo "$tlink" | tr -d '[:space:]')
        if [[ "$tlink" == tsubasa://* ]]; then
            break
        fi
        err "链接必须以 tsubasa:// 开头！"
    done

    while true; do
        read -rp "3) 本机入口监听端口（如 20001，客户端 VLESS 连接此端口）: " lport
        if [[ "$lport" =~ ^[0-9]+$ ]] && (( lport >= 1 && lport <= 65535 )); then
            break
        fi
        err "请输入 1-65535 之间的有效端口号。"
    done

    echo -e "${CYAN}提示：落地目标请填 10.9.0.1:VLESS端口（推荐走落地内网）或 落地机公网IP:VLESS端口，切勿填 127.0.0.1！${PLAIN}"
    while true; do
        read -rp "4) 落地机 VLESS/TCP 目标地址:端口（例如 10.9.0.1:443）: " taddr
        if validate_relay_target "$taddr"; then
            break
        fi
    done

    read -rp "5) 转发协议 [1=仅TCP(默认，适合VLESS)  2=TCP+UDP]: " pch
    [[ "${pch:-1}" == "2" ]] && proto="tcp+udp" || proto="tcp"

    read -rp "6) 多路径并发数 paths [默认 4]: " paths
    paths="${paths:-4}"
    [[ "$paths" =~ ^[0-9]+$ ]] || paths=4

    read -rp "7) 本机上行带宽上限 max-rate（如 200M，回车不限）: " max_rate

    sport=$(next_free_socks_port) || { err "本地 SOCKS 端口池已满！"; return 1; }
    write_relay_rule_files "$rname" "$lport" "$taddr" "$sport" "$tlink" "$paths" "$max_rate" "$proto"
    open_firewall_ports ":${lport}" "$proto"

    systemctl enable --now "tsubasa-relay-yb@${rname}" "tsubasa-relay-gost@${rname}"
    sleep 2

    if systemctl is-active --quiet "tsubasa-relay-yb@${rname}" && systemctl is-active --quiet "tsubasa-relay-gost@${rname}"; then
        ok "转发规则 [${rname}] 已启动！"
        local my_ip
        my_ip=$(detect_public_ip)
        echo -e "  入口地址: ${GREEN}${my_ip:-本机公网IP}:${lport}${PLAIN}  ──▶  tsubasa 隧道  ──▶  ${YELLOW}${taddr}${PLAIN}"
        if journalctl -u "tsubasa-relay-yb@${rname}" -n 20 --no-pager 2>/dev/null | grep -q "the exit takes streams"; then
            ok "已检测到高速 TCP 流模式生效（the exit takes streams）！"
        elif journalctl -u "tsubasa-relay-yb@${rname}" -n 20 --no-pager 2>/dev/null | grep -q "PACKET MODE"; then
            warn "检测到落地机未开启 -streams，请检查落地机 exit.toml 是否设置了 streams = true！"
        else
            info "隧道正在握手中，可稍后选“查看单条规则日志”确认出现 the exit takes streams。"
        fi
    else
        err "规则 [${rname}] 启动异常，请检查日志："
        journalctl -u "tsubasa-relay-yb@${rname}" -n 15 --no-pager
        journalctl -u "tsubasa-relay-gost@${rname}" -n 10 --no-pager
    fi
}

relay_edit() {
    show_relays_table
    local rname
    read -rp "请输入要修改的规则名称: " rname
    [[ -n "$rname" && -f "${RELAYS_DIR}/${rname}/meta.conf" ]] || { err "规则不存在。"; return 1; }

    local NAME="" LISTEN_PORT="" TARGET_ADDR="" SOCKS_PORT="" TSUBASA_LINK="" PATHS="" MAX_RATE="" PROTO=""
    # shellcheck disable=SC1090
    source "${RELAYS_DIR}/${rname}/meta.conf"

    read -rp "入口端口 [当前 ${LISTEN_PORT}]: " np; LISTEN_PORT="${np:-$LISTEN_PORT}"
    read -rp "落地目标 [当前 ${TARGET_ADDR}]: " nt
    if [[ -n "$nt" ]]; then
        validate_relay_target "$nt" || return 1
        TARGET_ADDR="$nt"
    fi
    read -rp "新的 tsubasa:// 链接 [回车保持不变]: " nl
    [[ -n "$nl" ]] && TSUBASA_LINK=$(echo "$nl" | tr -d '[:space:]')
    read -rp "并发路径 paths [当前 ${PATHS:-4}]: " npaths; PATHS="${npaths:-${PATHS:-4}}"
    read -rp "上行限速 max-rate [当前 ${MAX_RATE:-不限}，输 0 清除]: " nmr
    if [[ "$nmr" == "0" ]]; then
        MAX_RATE=""
    elif [[ -n "$nmr" ]]; then
        MAX_RATE="$nmr"
    fi

    write_relay_rule_files "$rname" "$LISTEN_PORT" "$TARGET_ADDR" "$SOCKS_PORT" "$TSUBASA_LINK" "$PATHS" "$MAX_RATE" "${PROTO:-tcp}"
    open_firewall_ports ":${LISTEN_PORT}" "${PROTO:-tcp}"
    systemctl restart "tsubasa-relay-yb@${rname}" "tsubasa-relay-gost@${rname}"
    sleep 1
    ok "规则 [${rname}] 已更新并重启。"
}

relay_single_action() {
    local act="$1"
    show_relays_table
    local rname
    read -rp "请输入规则名称: " rname
    [[ -n "$rname" && -f "${RELAYS_DIR}/${rname}/meta.conf" ]] || { err "规则不存在。"; return 1; }
    case "$act" in
        start)   systemctl start "tsubasa-relay-yb@${rname}" "tsubasa-relay-gost@${rname}" && ok "已启动 [${rname}]" ;;
        stop)    systemctl stop "tsubasa-relay-gost@${rname}" "tsubasa-relay-yb@${rname}" && ok "已停止 [${rname}]" ;;
        restart) systemctl restart "tsubasa-relay-yb@${rname}" "tsubasa-relay-gost@${rname}" && ok "已重启 [${rname}]" ;;
        logs)
            echo -e "${CYAN}=== yamabiko 隧道日志 [${rname}] ===${PLAIN}"
            journalctl -u "tsubasa-relay-yb@${rname}" -n 25 --no-pager
            echo -e "\n${CYAN}=== gost 端口转发日志 [${rname}] ===${PLAIN}"
            journalctl -u "tsubasa-relay-gost@${rname}" -n 15 --no-pager
            echo ""
            read -rp "是否实时跟踪隧道日志 (Ctrl+C 退出)？[y/N]: " fl
            [[ "${fl,,}" == "y" ]] && journalctl -u "tsubasa-relay-yb@${rname}" -u "tsubasa-relay-gost@${rname}" -f
            ;;
        delete)
            read -rp "确认删除转发规则 [${rname}]？[y/N]: " cf
            [[ "${cf,,}" == "y" ]] || return 0
            systemctl disable --now "tsubasa-relay-gost@${rname}" "tsubasa-relay-yb@${rname}" 2>/dev/null || true
            rm -rf "${RELAYS_DIR}/${rname}" "/run/tsubasa-relay-${rname}.sock"
            ok "已删除规则 [${rname}]。"
            ;;
    esac
}

action_relays_batch() {
    local names
    names=$(list_relay_names)
    [[ -z "$names" ]] && { warn "当前无任何转发规则。"; return 0; }
    echo "  1) 启动全部转发规则   2) 停止全部转发规则   3) 重启全部转发规则"
    read -rp "请选择 [1-3]: " ch
    local r
    for r in $names; do
        case "$ch" in
            1) systemctl start "tsubasa-relay-yb@${r}" "tsubasa-relay-gost@${r}" ;;
            2) systemctl stop "tsubasa-relay-gost@${r}" "tsubasa-relay-yb@${r}" ;;
            3) systemctl restart "tsubasa-relay-yb@${r}" "tsubasa-relay-gost@${r}" ;;
        esac
    done
    ok "批量操作已执行完毕。"
}

action_manage_relays() {
    while true; do
        clear 2>/dev/null || true
        show_relays_table
        echo ""
        echo -e "  ${GREEN}1.${PLAIN} 新增落地服务器转发规则（支持同时转发多台 VLESS/TCP 服务器）"
        echo -e "  ${GREEN}2.${PLAIN} 编辑已有规则"
        echo -e "  ${GREEN}3.${PLAIN} 启动单条规则"
        echo -e "  ${GREEN}4.${PLAIN} 停止单条规则"
        echo -e "  ${GREEN}5.${PLAIN} 重启单条规则"
        echo -e "  ${GREEN}6.${PLAIN} 查看单条规则日志（确认流模式 & 连接状态）"
        echo -e "  ${RED}7.${PLAIN} 删除单条规则"
        echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
        echo ""
        read -rp "请选择 [0-7]: " rch
        case "$rch" in
            1) relay_add; pause ;;
            2) relay_edit; pause ;;
            3) relay_single_action start; pause ;;
            4) relay_single_action stop; pause ;;
            5) relay_single_action restart; pause ;;
            6) relay_single_action logs; pause ;;
            7) relay_single_action delete; pause ;;
            0) return 0 ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

# -------------------------- 统一防火墙与卸载 ----------------------------------
action_open_all_firewalls() {
    local did=0
    if [[ -f "$EXIT_TOML" ]]; then
        info "放行落地服务端端口..."
        open_firewall_ports "$(toml_get "$EXIT_TOML" "listen")" "$(toml_get "$EXIT_TOML" "transport")"
        did=1
    fi
    local r
    for r in $(list_relay_names); do
        local LISTEN_PORT="" PROTO=""
        # shellcheck disable=SC1090
        source "${RELAYS_DIR}/${r}/meta.conf"
        info "放行入口转发规则 [${r}] 端口 :${LISTEN_PORT} (${PROTO:-tcp})..."
        open_firewall_ports ":${LISTEN_PORT}" "${PROTO:-tcp}"
        did=1
    done
    (( did == 0 )) && warn "尚未配置落地端或任何入口转发规则。"
}

action_uninstall() {
    echo -e "${BOLD}${RED}========== 卸载管理 ==========${PLAIN}"
    echo "  1. 仅卸载落地服务端 (tsubasa-tun)"
    echo "  2. 仅卸载入口中转端 (yamabiko + gost 及全部转发规则)"
    echo "  3. 彻底卸载全部组件与快捷命令"
    echo "  0. 取消"
    read -rp "请选择 [0-3]: " uch
    case "$uch" in
        1)
            read -rp "确认卸载落地服务端？[y/N]: " c; [[ "${c,,}" == "y" ]] || return 0
            systemctl disable --now "$SERVICE_NAME" 2>/dev/null || true
            rm -f "$SERVICE_FILE" "${INSTALL_BIN_DIR}/tsubasa-tun" "${INSTALL_BIN_DIR}/tsubasa-server" \
                  "${INSTALL_BIN_DIR}/tsubasa-client" "${INSTALL_BIN_DIR}/tsubasa-middle" "$CONTROL_SOCK"
            systemctl daemon-reload 2>/dev/null || true
            read -rp "是否删除落地配置文件 (exit.toml / peers.toml / tun.env)？[y/N]: " c2
            [[ "${c2,,}" == "y" ]] && rm -f "$EXIT_TOML" "$PEERS_TOML" "$ENV_FILE"
            ok "落地服务端已卸载。"
            ;;
        2)
            read -rp "确认卸载入口中转端及全部转发规则？[y/N]: " c; [[ "${c,,}" == "y" ]] || return 0
            local r
            for r in $(list_relay_names); do
                systemctl disable --now "tsubasa-relay-gost@${r}" "tsubasa-relay-yb@${r}" 2>/dev/null || true
                rm -f "/run/tsubasa-relay-${r}.sock"
            done
            rm -f "$RELAY_YB_UNIT" "$RELAY_GOST_UNIT" "${INSTALL_BIN_DIR}/yamabiko" "${INSTALL_BIN_DIR}/gost"
            rm -rf "$RELAYS_DIR"
            systemctl daemon-reload 2>/dev/null || true
            ok "入口中转端已卸载。"
            ;;
        3)
            read -rp "确认彻底删除全部组件、配置与 tsubasa 快捷命令？[y/N]: " c; [[ "${c,,}" == "y" ]] || return 0
            systemctl disable --now "$SERVICE_NAME" 2>/dev/null || true
            local r
            for r in $(list_relay_names); do
                systemctl disable --now "tsubasa-relay-gost@${r}" "tsubasa-relay-yb@${r}" 2>/dev/null || true
                rm -f "/run/tsubasa-relay-${r}.sock"
            done
            rm -f "$SERVICE_FILE" "$RELAY_YB_UNIT" "$RELAY_GOST_UNIT" \
                  "${INSTALL_BIN_DIR}/tsubasa-tun" "${INSTALL_BIN_DIR}/tsubasa-server" \
                  "${INSTALL_BIN_DIR}/tsubasa-client" "${INSTALL_BIN_DIR}/tsubasa-middle" \
                  "${INSTALL_BIN_DIR}/yamabiko" "${INSTALL_BIN_DIR}/gost" \
                  "$CONTROL_SOCK" "$SHORTCUT_PATH"
            rm -rf "$CONF_DIR"
            systemctl daemon-reload 2>/dev/null || true
            ok "已彻底清理完毕。"
            ;;
        *) return 0 ;;
    esac
}

# -------------------------- 主菜单界面（清晰区分落地端与入口中转端） -----------
show_header() {
    clear 2>/dev/null || true
    load_panel_conf
    local landing_st listen_v trans_v peer_cnt relay_env_st relay_tot relay_run
    if ! is_installed; then
        landing_st="${YELLOW}未安装${PLAIN}"
    elif is_running; then
        landing_st="${GREEN}运行中${PLAIN}"
    else
        landing_st="${RED}已停止${PLAIN}"
    fi
    listen_v=$(toml_get "$EXIT_TOML" "listen"); listen_v="${listen_v:--}"
    trans_v=$(toml_get "$EXIT_TOML" "transport"); trans_v="${trans_v:--}"
    peer_cnt=$(count_peers)

    is_relay_env_ready && relay_env_st="${GREEN}已就绪${PLAIN}" || relay_env_st="${YELLOW}未安装${PLAIN}"
    relay_tot=$(count_relays)
    relay_run=$(count_running_relays)

    echo -e "${CYAN}╔══════════════════════════════════════════════════════════════╗${PLAIN}"
    echo -e "${CYAN}║${PLAIN}      ${BOLD}tsubasa 统一管理面板（落地独立部署 + 多服务器入口中转）${PLAIN}   ${CYAN}║${PLAIN}"
    echo -e "${CYAN}╠══════════════════════════════════════════════════════════════╣${PLAIN}"
    echo -e "${CYAN}║${PLAIN}  ${BOLD}[落地端]${PLAIN} 状态: ${landing_st} | 监听: ${listen_v} (${trans_v}) | 用户: ${peer_cnt}/${MAX_CLIENTS}"
    echo -e "${CYAN}║${PLAIN}  ${BOLD}[中转端]${PLAIN} 环境: ${relay_env_st} | 转发规则: ${GREEN}${relay_run}${PLAIN}/${relay_tot} 运行中"
    echo -e "${CYAN}║${PLAIN}  ${BOLD}[主  机]${PLAIN} 对外地址: ${SERVER_HOST:-未设置} | 加速代理: ${GH_PROXY:-无}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════════════════╝${PLAIN}"
    echo ""
    echo -e "  ${BOLD}${BLUE}▶ 模块 A：落地服务端（独立部署 tsubasa-tun，供客户端或中转机连接）${PLAIN}"
    echo -e "    ${GREEN}1.${PLAIN} 一键安装 / 重装落地服务端（支持极速默认 2 步完成）"
    echo -e "    ${GREEN}2.${PLAIN} 落地服务控制（启动 / 停止 / 重启 / 日志 / 升级）"
    echo -e "    ${GREEN}3.${PLAIN} 修改落地配置（端口段 / Fake-TCP / QUIC伪装 / IPv6 / 限速）"
    echo -e "    ${GREEN}4.${PLAIN} 落地用户管理（新增 / 改密 / 禁用 / 删除，无中断热重载）"
    echo -e "    ${GREEN}5.${PLAIN} 查看落地节点链接 (tsubasa://) & 实时在线流量"
    echo ""
    echo -e "  ${BOLD}${MAGENTA}▶ 模块 B：入口中转端（多服务器 VLESS/TCP 转发：yamabiko + gost）${PLAIN}"
    echo -e "    ${GREEN}6.${PLAIN} 一键安装 / 升级入口中转环境 (yamabiko + gost)"
    echo -e "    ${GREEN}7.${PLAIN} 多服务器转发管理（新增 / 编辑 / 启停 / 日志 / 删除）"
    echo -e "    ${GREEN}8.${PLAIN} 全部转发规则一键 启停 / 重启"
    echo ""
    echo -e "  ${BOLD}${CYAN}▶ 系统与维护${PLAIN}"
    echo -e "    ${GREEN}9.${PLAIN} 防火墙一键放行（落地端口 + 全部入口转发端口）"
    echo -e "    ${GREEN}10.${PLAIN} 更新本管理脚本 (${SCRIPT_REPO})"
    echo -e "    ${RED}11.${PLAIN} 卸载管理（可分别卸载落地端 / 中转端 / 全部）"
    echo -e "    ${GREEN}0.${PLAIN} 退出脚本"
    echo ""
}

main_menu() {
    while true; do
        show_header
        read -rp "请输入选项数字 [0-11]: " choice
        echo ""
        case "$choice" in
            1)  action_install_landing; pause ;;
            2)  action_landing_control ;;
            3)  action_edit_config ;;
            4)  action_manage_users ;;
            5)
                echo "  1) 查看节点导入链接 (tsubasa://) 与二维码"
                echo "  2) 查看实时在线用户、活跃连接与累计流量"
                read -rp "请选择 [1-2，默认 1]: " vch
                [[ "${vch:-1}" == "2" ]] && action_show_stats || action_show_links
                pause
                ;;
            6)  action_install_relay_env; pause ;;
            7)  action_manage_relays ;;
            8)  action_relays_batch; pause ;;
            9)  action_open_all_firewalls; pause ;;
            10) action_update_script; pause ;;
            11) action_uninstall; pause ;;
            0)  exit 0 ;;
            *)  warn "无效选项，请输入 0-11。"; sleep 1 ;;
        esac
    done
}

# -------------------------- 入口路由 ------------------------------------------
require_root

case "${1:-}" in
    "")          main_menu ;;
    install)     action_install_landing ;;
    relay|relays) action_manage_relays ;;
    relay-init)  action_install_relay_env ;;
    update)      action_update_landing ;;
    self-update) action_update_script ;;
    start)       systemctl start "$SERVICE_NAME" && ok "落地服务已启动。" ;;
    stop)        systemctl stop "$SERVICE_NAME" && ok "落地服务已停止。" ;;
    restart)     systemctl restart "$SERVICE_NAME" && ok "落地服务已重启。" ;;
    reload)      reload_peers ;;
    status)
        echo "=== 落地服务端 ==="
        systemctl status "$SERVICE_NAME" --no-pager 2>/dev/null || echo "(未安装或未运行)"
        echo ""
        show_relays_table
        ;;
    log|logs)    journalctl -u "$SERVICE_NAME" -f ;;
    link|links)  action_show_links ;;
    users|stats) action_show_stats ;;
    uninstall)   action_uninstall ;;
    *)
        echo "用法: tsubasa [install|relay|relay-init|update|self-update|start|stop|restart|reload|status|log|link|users|uninstall]"
        echo "直接运行 tsubasa 不带参数进入交互式分类管理菜单。"
        exit 1
        ;;
esac
