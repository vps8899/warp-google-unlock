#!/usr/bin/env bash
# ==============================================================================
# warp-google.sh - 独立版 VPS WARP Google / Gemini / Antigravity 智能解锁脚本
# 核心引擎: Sing-box WireGuard 用户态出站 + Split DNS + 本地 .srs 规则集 + 防送中自愈
# 支持环境: Debian / Ubuntu / CentOS / AlmaLinux / Rocky (纯 IPv4 与双栈 VPS)
# ==============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
PLAIN='\033[0m'

print_ok()   { echo -e "${GREEN}[OK]${PLAIN} $1"; }
print_err()  { echo -e "${RED}[ERROR]${PLAIN} $1" >&2; }
print_info() { echo -e "${BLUE}[INFO]${PLAIN} $1"; }
print_warn() { echo -e "${YELLOW}[WARN]${PLAIN} $1"; }
print_sep()  { echo -e "${CYAN}========================================================${PLAIN}"; }

INSTALL_DIR="/usr/local/warp-unlock"
SB_BIN="$INSTALL_DIR/bin/sing-box"
SB_VERSION="1.9.3"
SCRIPT_INSTALLED="$INSTALL_DIR/warp-google.sh"
BIN_LINK="/usr/local/bin/warp-google"

CONF_DIR="/etc/warp-unlock"
WARP_CONF="$CONF_DIR/warp.json"
SB_CONF="$CONF_DIR/config.json"
RULES_DIR="$CONF_DIR/rules"
LOG_FILE="$CONF_DIR/warp-checker.log"
SB_LOG="$CONF_DIR/sing-box.log"
LOCK_FILE="/run/warp-unlock.lock"

WARP_PEER_PUBKEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
PROXY_SOCKS_PORT=40000
PROXY_HTTP_PORT=40001
TEST_SOCKS_PORT=40002

if [[ $EUID -ne 0 ]]; then
    print_err "请使用 root 权限运行此脚本！"
    exit 1
fi

# 检查包管理器与架构
detect_env() {
    if [[ -f /etc/os-release ]]; then
        source /etc/os-release
        OS=$ID
    else
        print_err "无法识别操作系统！"
        exit 1
    fi

    case "$OS" in
        debian|ubuntu)
            PKG_MANAGER="apt"
            PKG_INSTALL="apt-get install -y"
            PKG_UPDATE="apt-get update -y"
            ;;
        centos|almalinux|rocky|rhel|fedora)
            PKG_MANAGER="yum"
            PKG_INSTALL="yum install -y"
            command -v dnf >/dev/null 2>&1 && PKG_INSTALL="dnf install -y"
            PKG_UPDATE="true"
            ;;
        *)
            print_err "不支持的操作系统: $OS"
            exit 1
            ;;
    esac

    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64|amd64) ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *)
            print_err "不支持的 CPU 架构: $ARCH"
            exit 1
            ;;
    esac
}

install_dependencies() {
    local deps=(curl jq tar gzip python3 iproute2)
    local pkgs=()

    for d in "${deps[@]}"; do
        local cmd="$d"
        [[ "$d" == "iproute2" ]] && cmd="ip"
        if ! command -v "$cmd" >/dev/null 2>&1; then
            if [[ "$d" == "iproute2" && "$PKG_MANAGER" != "apt" ]]; then
                pkgs+=(iproute)
            else
                pkgs+=("$d")
            fi
        fi
    done

    if ! command -v flock >/dev/null 2>&1; then
        pkgs+=(util-linux)
    fi

    if [[ ${#pkgs[@]} -gt 0 ]]; then
        print_info "正在安装基础依赖: ${pkgs[*]} ..."
        [[ "$PKG_MANAGER" == "apt" ]] && $PKG_UPDATE >/dev/null 2>&1
        $PKG_INSTALL "${pkgs[@]}" >/dev/null 2>&1 || true

        # CentOS / Rocky / Alma 若缺少 jq，补充安装 epel-release 后重试
        if ! command -v jq >/dev/null 2>&1 && [[ "$PKG_MANAGER" != "apt" ]]; then
            $PKG_INSTALL epel-release >/dev/null 2>&1 || true
            $PKG_INSTALL jq >/dev/null 2>&1 || true
        fi
    fi

    local missing=()
    for req in curl jq python3 tar; do
        command -v "$req" >/dev/null 2>&1 || missing+=("$req")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        print_err "关键依赖安装失败: ${missing[*]}，请检查系统软件源后重试！"
        exit 1
    fi
}

# 互斥锁：防止手动安装/刷新与每小时定时巡检同时修改配置或重启服务
acquire_op_lock() {
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 8>"$LOCK_FILE"
    if ! flock -w 30 8; then
        exec 8>&- 2>/dev/null || true
        print_err "另一个 warp-google 任务正在后台运行，请稍后重试。"
        return 1
    fi
}

release_op_lock() {
    flock -u 8 2>/dev/null || true
    exec 8>&- 2>/dev/null || true
}

generate_random_string() {
    local length=${1:-16}
    tr -dc 'a-zA-Z0-9' </dev/urandom | head -c "$length"
}

check_port_free() {
    local port=$1
    if command -v ss >/dev/null 2>&1; then
        if ss -tulpn 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"; then
            return 1
        fi
    fi
    return 0
}

alloc_free_port() {
    local p=$1
    while ! check_port_free "$p"; do
        ((p++))
    done
    echo "$p"
}

# 实测宿主机物理公网 IPv4 / IPv6 连通性 (严格排除 warp-tun 防止 TUN 模式下误判双栈，同进程缓存避免重复耗时探测)
detect_vps_stack() {
    local force=${1:-0}
    if [[ $force -eq 0 && "${VPS_STACK_DETECTED:-0}" == "1" ]]; then
        return 0
    fi
    VPS_HAS_V4="false"
    VPS_HAS_V6="false"
    local has_tun=0
    ip link show warp-tun >/dev/null 2>&1 && has_tun=1

    local def_if4 def_if6
    def_if4=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!="warp-tun" && $(i+1)!~/^tun/) {print $(i+1); exit}}')
    def_if6=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!="warp-tun" && $(i+1)!~/^tun/) {print $(i+1); exit}}')

    if [[ -n "$def_if4" ]]; then
        if curl -s4 --interface "$def_if4" -m 4 "https://1.1.1.1/cdn-cgi/trace" >/dev/null 2>&1; then
            VPS_HAS_V4="true"
        elif [[ $has_tun -eq 0 ]] && curl -s4 -m 4 "https://1.1.1.1/cdn-cgi/trace" >/dev/null 2>&1; then
            VPS_HAS_V4="true"
        fi
    elif [[ $has_tun -eq 0 ]] && curl -s4 -m 4 "https://1.1.1.1/cdn-cgi/trace" >/dev/null 2>&1; then
        VPS_HAS_V4="true"
    fi

    if [[ -n "$def_if6" ]]; then
        if curl -s6 --interface "$def_if6" -m 4 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1; then
            VPS_HAS_V6="true"
        fi
    elif [[ $has_tun -eq 0 ]] && ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1; then
        if curl -s6 -m 4 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1; then
            VPS_HAS_V6="true"
        fi
    fi
    VPS_STACK_DETECTED=1
    export VPS_HAS_V4 VPS_HAS_V6 VPS_STACK_DETECTED
}

# 清理老版本 warp-google.sh (dnsmasq / ipset / iptables / wg-quick warp0) 历史残留
cleanup_legacy_warp() {
    local has_legacy=0
    if ip link show warp0 >/dev/null 2>&1 || \
       [[ -f /etc/dnsmasq.d/warp_unlock.conf ]] || \
       [[ -f /usr/local/bin/warp-route-apply.sh ]] || \
       [[ -f /etc/wireguard/warp0.conf ]]; then
        has_legacy=1
    fi

    if [[ $has_legacy -eq 0 ]]; then
        return 0
    fi

    print_info "检测到旧版系统规则残留 (warp0/dnsmasq/ipset)，正在安全清理..."

    if [[ -f /etc/wireguard/warp-account.conf ]]; then
        local old_id old_tok
        old_id=$(awk -F= '/^DEV_ID=/{print $2}' /etc/wireguard/warp-account.conf 2>/dev/null)
        old_tok=$(awk -F= '/^TOKEN=/{print $2}' /etc/wireguard/warp-account.conf 2>/dev/null)
        if [[ -n "$old_id" && -n "$old_tok" ]]; then
            curl -4 -s -m 3 -X DELETE -H "Authorization: Bearer $old_tok" \
                "https://api.cloudflareclient.com/v0a2158/reg/$old_id" >/dev/null 2>&1 || true
        fi
    fi

    chattr -i /etc/resolv.conf 2>/dev/null || true
    if [[ -s /etc/resolv.conf.warp.bak ]]; then
        cp -f /etc/resolv.conf.warp.bak /etc/resolv.conf
        rm -f /etc/resolv.conf.warp.bak
    elif grep -q "^nameserver 127.0.0.1$" /etc/resolv.conf 2>/dev/null; then
        printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > /etc/resolv.conf
    fi

    systemctl stop warp-unlock.service 2>/dev/null || true
    systemctl disable warp-unlock.service 2>/dev/null || true
    if [[ -f /etc/dnsmasq.d/warp_unlock.conf || -f /etc/dnsmasq.d/warp-google.conf ]]; then
        systemctl stop dnsmasq 2>/dev/null || true
    fi
    command -v wg-quick >/dev/null 2>&1 && wg-quick down warp0 2>/dev/null || true
    ip link set dev warp0 down 2>/dev/null || true
    ip link del dev warp0 2>/dev/null || true

    if command -v iptables >/dev/null 2>&1; then
        while iptables -t mangle -D OUTPUT -m set --match-set warp_unlock dst -j MARK --set-mark 51820 2>/dev/null; do :; done
        while iptables -t mangle -D PREROUTING -m set --match-set warp_unlock dst -j MARK --set-mark 51820 2>/dev/null; do :; done
        while iptables -t mangle -D POSTROUTING -p tcp --tcp-flags SYN,RST SYN -o warp0 -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
        while iptables -t nat -D POSTROUTING -o warp0 -j MASQUERADE 2>/dev/null; do :; done
        while iptables -t filter -D FORWARD -p udp --dport 443 -m set --match-set warp_unlock dst -j REJECT --reject-with icmp-port-unreachable 2>/dev/null; do :; done
        while iptables -t filter -D OUTPUT -p udp --dport 443 -m set --match-set warp_unlock dst -j REJECT --reject-with icmp-port-unreachable 2>/dev/null; do :; done
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        while ip6tables -t mangle -D OUTPUT -m set --match-set warp_unlock6 dst -j MARK --set-mark 51820 2>/dev/null; do :; done
        while ip6tables -t mangle -D PREROUTING -m set --match-set warp_unlock6 dst -j MARK --set-mark 51820 2>/dev/null; do :; done
        while ip6tables -t nat -D POSTROUTING -o warp0 -j MASQUERADE 2>/dev/null; do :; done
        while ip6tables -t filter -D FORWARD -p udp --dport 443 -m set --match-set warp_unlock6 dst -j REJECT --reject-with icmp-port-unreachable 2>/dev/null; do :; done
        while ip6tables -t filter -D OUTPUT -p udp --dport 443 -m set --match-set warp_unlock6 dst -j REJECT --reject-with icmp-port-unreachable 2>/dev/null; do :; done
    fi

    while ip rule del fwmark 51820 lookup 51820 2>/dev/null; do :; done
    while ip -6 rule del fwmark 51820 lookup 51820 2>/dev/null; do :; done
    ip route flush table 51820 2>/dev/null || true
    ip -6 route flush table 51820 2>/dev/null || true

    if command -v ipset >/dev/null 2>&1; then
        ipset destroy warp_unlock 2>/dev/null || true
        ipset destroy warp_unlock6 2>/dev/null || true
    fi

    rm -f /etc/dnsmasq.d/warp_unlock.conf \
          /etc/dnsmasq.d/warp-google.conf \
          /usr/local/bin/warp-route-apply.sh \
          /etc/wireguard/warp0.conf* \
          /etc/wireguard/warp-account.conf* \
          /etc/warp-unlock/wgcf-profile.conf 2>/dev/null || true

    # 若之前停用了 systemd-resolved，尝试恢复
    if systemctl list-unit-files 2>/dev/null | grep -q "^systemd-resolved.service"; then
        systemctl enable --now systemd-resolved >/dev/null 2>&1 || true
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    print_ok "旧版残留清理完成，系统 DNS 与路由已恢复纯净。"
}

# 安装独立 Sing-box 内核 (与系统中已有任何其他 sing-box 完全隔离)
install_singbox_core() {
    mkdir -p "$INSTALL_DIR/bin" "$CONF_DIR" "$RULES_DIR"
    chmod 700 "$CONF_DIR"
    if [[ -x "$SB_BIN" ]] && "$SB_BIN" version >/dev/null 2>&1; then
        return 0
    fi

    # 若系统刚好有同版本可用 sing-box，可直接复用拷贝一份到隔离目录
    if command -v sing-box >/dev/null 2>&1; then
        local sys_ver
        sys_ver=$(sing-box version 2>/dev/null | awk '/sing-box version/ {print $3}')
        if [[ "$sys_ver" == "$SB_VERSION" ]]; then
            cp -f "$(command -v sing-box)" "$SB_BIN"
            chmod +x "$SB_BIN"
            print_ok "已复用本机 Sing-box v${SB_VERSION} 到隔离目录。"
            return 0
        fi
    fi

    print_info "正在下载独立 Sing-box v${SB_VERSION} 核心..."
    local dl_url="https://github.com/SagerNet/sing-box/releases/download/v${SB_VERSION}/sing-box-${SB_VERSION}-linux-${ARCH}.tar.gz"
    local urls=(
        "$dl_url"
        "https://ghfast.top/${dl_url}"
        "https://ghproxy.net/${dl_url}"
    )

    local tmp_tgz
    tmp_tgz=$(mktemp /tmp/warp-sb.XXXXXX.tar.gz)
    local ok=0
    for u in "${urls[@]}"; do
        if curl -fsSL -m 45 -o "$tmp_tgz" "$u" 2>/dev/null; then
            if tar -tzf "$tmp_tgz" >/dev/null 2>&1; then
                ok=1
                break
            fi
        fi
    done

    if [[ $ok -ne 1 ]]; then
        rm -f "$tmp_tgz"
        print_err "Sing-box 下载失败，请检查 VPS 网络连接！"
        return 1
    fi

    local tmp_dir
    tmp_dir=$(mktemp -d /tmp/warp-sb-ext.XXXXXX)
    tar -xzf "$tmp_tgz" -C "$tmp_dir"
    mv "${tmp_dir}/sing-box-${SB_VERSION}-linux-${ARCH}/sing-box" "$SB_BIN"
    chmod +x "$SB_BIN"
    rm -rf "$tmp_tgz" "$tmp_dir"

    if ! "$SB_BIN" version >/dev/null 2>&1; then
        rm -f "$SB_BIN"
        print_err "Sing-box 二进制校验失败！"
        return 1
    fi
    print_ok "Sing-box 核心安装成功。"
}

# 内置 Google / AI 生态兜底域名后缀
get_builtin_google_domains_json() {
    cat <<'EOF'
[
  "google.com",
  "google.com.hk",
  "google.com.tw",
  "google.co.jp",
  "google.co.uk",
  "googleapis.com",
  "gstatic.com",
  "googleusercontent.com",
  "googlevideo.com",
  "youtube.com",
  "youtu.be",
  "yt.be",
  "ytimg.com",
  "ggpht.com",
  "gvt1.com",
  "gvt2.com",
  "gvt3.com",
  "xn--ngstr-lra8j.com",
  "android.com",
  "googleplay.com",
  "g.co",
  "goo.gl",
  "withgoogle.com",
  "gmail.com",
  "googlemail.com",
  "appspot.com",
  "firebaseio.com",
  "gemini.google.com",
  "aistudio.google.com",
  "ai.google.dev",
  "makersuite.google.com",
  "generativelanguage.googleapis.com",
  "alkalimakersuite-pa.clients6.google.com",
  "proactivebackend-pa.googleapis.com",
  "labs.google",
  "notebooklm.google.com",
  "jules.google.com",
  "deepmind.com",
  "deepmind.google",
  "antigravity.google",
  "antigravity.dev"
]
EOF
}

get_builtin_ai_extra_domains_json() {
    cat <<'EOF'
[
  "openai.com",
  "chatgpt.com",
  "oaistatic.com",
  "oaiusercontent.com",
  "claude.ai",
  "anthropic.com"
]
EOF
}

is_valid_srs_file() {
    local file=$1
    [[ ! -s "$file" ]] && return 1
    local size
    size=$(stat -c%s "$file" 2>/dev/null || wc -c < "$file" 2>/dev/null || echo 0)
    [[ "$size" -lt 100 ]] && return 1
    local head_chars
    head_chars=$(head -c 16 "$file" 2>/dev/null | tr -d '\0')
    if [[ "$head_chars" == *"<html"* || "$head_chars" == *"<!DOC"* || "$head_chars" == *"404:"* ]]; then
        return 1
    fi
    if [[ -x "$SB_BIN" ]]; then
        local chk_out
        chk_out=$("$SB_BIN" rule-set match -f binary "$file" "gemini.google.com" 2>&1 || true)
        if [[ "$chk_out" == *"FATAL"* || "$chk_out" == *"unsupported version"* ]]; then
            return 1
        fi
    fi
    return 0
}

download_single_srs() {
    local filename=$1
    local repo_path=$2
    local dest="$RULES_DIR/$filename"
    local curl_flag="-4"
    detect_vps_stack
    [[ "$VPS_HAS_V4" != "true" && "$VPS_HAS_V6" == "true" ]] && curl_flag="-6"

    local urls=(
        "https://raw.githubusercontent.com/${repo_path}"
        "https://testingcf.jsdelivr.net/gh/${repo_path/\/rule-set\//@rule-set\/}"
        "https://ghfast.top/https://raw.githubusercontent.com/${repo_path}"
    )

    local tmp_file
    tmp_file=$(mktemp -p "$RULES_DIR")
    for u in "${urls[@]}"; do
        if curl -fsSL $curl_flag -m 15 -o "$tmp_file" "$u" 2>/dev/null && is_valid_srs_file "$tmp_file"; then
            mv "$tmp_file" "$dest"
            return 0
        fi
    done
    rm -f "$tmp_file"
    is_valid_srs_file "$dest"
}

download_warp_rulesets() {
    local include_ai=${1:-false}
    mkdir -p "$RULES_DIR"
    local ok_count=0
    download_single_srs "geosite-google.srs" "SagerNet/sing-geosite/rule-set/geosite-google.srs" && ((ok_count++))
    download_single_srs "geosite-google-gemini.srs" "SagerNet/sing-geosite/rule-set/geosite-google-gemini.srs" && ((ok_count++))
    if [[ "$include_ai" == "true" ]]; then
        download_single_srs "geosite-openai.srs" "SagerNet/sing-geosite/rule-set/geosite-openai.srs" || true
        download_single_srs "geosite-anthropic.srs" "SagerNet/sing-geosite/rule-set/geosite-anthropic.srs" || true
    fi
    [[ $ok_count -gt 0 ]]
}

# 注册 Cloudflare WARP 设备凭证
register_warp_account() {
    local keypair priv_key pub_key
    keypair=$("$SB_BIN" generate wg-keypair 2>/dev/null)
    priv_key=$(echo "$keypair" | awk '/PrivateKey:/ {print $2}')
    pub_key=$(echo "$keypair" | awk '/PublicKey:/ {print $2}')
    if [[ -z "$priv_key" || -z "$pub_key" ]]; then
        return 1
    fi

    local install_id fcm_token tos payload resp
    install_id=$(generate_random_string 22)
    fcm_token="${install_id}:APA91b$(generate_random_string 134)"
    tos=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")

    payload=$(jq -nc \
        --arg key "$pub_key" \
        --arg iid "$install_id" \
        --arg fcm "$fcm_token" \
        --arg tos "$tos" \
        '{key: $key, install_id: $iid, fcm_token: $fcm, tos: $tos, model: "PC", type: "Android", serial_number: $iid, locale: "en_US"}')

    local curl_flag="-4"
    detect_vps_stack
    [[ "$VPS_HAS_V4" != "true" && "$VPS_HAS_V6" == "true" ]] && curl_flag="-6"

    resp=$(curl -s $curl_flag -m 15 -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
        -H "User-Agent: okhttp/3.12.1" \
        -H "CF-Client-Version: a-6.10-2158" \
        -H "Content-Type: application/json" \
        -d "$payload" 2>/dev/null)

    if ! echo "$resp" | jq -e '.config.interface.addresses.v4' >/dev/null 2>&1; then
        return 1
    fi

    local v4 v6 peer_pub client_id reserved_json
    v4=$(echo "$resp" | jq -r '.config.interface.addresses.v4')
    v6=$(echo "$resp" | jq -r '.config.interface.addresses.v6 // empty')
    peer_pub=$(echo "$resp" | jq -r '.config.peers[0].public_key // empty')
    client_id=$(echo "$resp" | jq -r '.config.client_id // empty')
    [[ -z "$peer_pub" ]] && peer_pub="$WARP_PEER_PUBKEY"

    if [[ -n "$client_id" ]]; then
        reserved_json=$(python3 -c '
import base64, json, sys
s = sys.argv[1].strip()
s += "=" * ((4 - len(s) % 4) % 4)
raw = base64.b64decode(s)
print(json.dumps(list(raw[:3])))
' "$client_id" 2>/dev/null)
    fi
    if [[ -z "$reserved_json" ]] || ! echo "$reserved_json" | jq -e 'length == 3' >/dev/null 2>&1; then
        reserved_json="[0,0,0]"
    fi

    jq -nc \
        --arg priv "$priv_key" \
        --arg pub "$pub_key" \
        --arg peer "$peer_pub" \
        --arg v4 "${v4}/32" \
        --arg v6 "${v6:+${v6}/128}" \
        --argjson reserved "$reserved_json" \
        '{
            private_key: $priv,
            public_key: $pub,
            peer_public_key: $peer,
            v4: $v4,
            v6: $v6,
            reserved: $reserved
        }'
}

get_warp_endpoint_candidates() {
    detect_vps_stack
    local candidates=()
    if [[ "$VPS_HAS_V4" == "true" ]]; then
        candidates+=(
            "162.159.192.1|2408"
            "162.159.193.10|2408"
            "162.159.195.1|2408"
            "188.114.96.1|2408"
            "188.114.97.1|500"
            "188.114.98.1|4500"
            "188.114.99.1|854"
            "162.159.192.6|1701"
            "162.159.193.5|894"
            "188.114.96.5|908"
        )
    fi
    if [[ "$VPS_HAS_V6" == "true" ]]; then
        candidates+=(
            "2606:4700:d0::a29f:c001|2408"
            "2606:4700:d1::a29f:c101|2408"
            "2606:4700:d0::a29f:c005|500"
        )
    fi
    printf '%s\n' "${candidates[@]}"
}

update_warp_conf_fields() {
    local jq_expr=$1
    shift
    [[ ! -f "$WARP_CONF" ]] && return 1
    local tmp
    tmp=$(mktemp -p "$CONF_DIR")
    if jq "$@" "$jq_expr" "$WARP_CONF" > "$tmp" 2>/dev/null && jq -e . "$tmp" >/dev/null 2>&1; then
        chmod 600 "$tmp"
        mv "$tmp" "$WARP_CONF"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# 核心通用 Google / Gemini 送中与可用性检测 (可用于直连或指定 socks5 代理，命中受限区即快速短路)
probe_google_exit() {
    local proxy_opt=$1 # 例如 "--socks5-hostname 127.0.0.1:40002" 或 "--interface eth0"
    local ua="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    local trace_resp exit_ip cf_loc warp_flag
    trace_resp=$(curl -sL $proxy_opt -m 8 "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null)
    exit_ip=$(echo "$trace_resp" | awk -F= '/^ip=/{print $2}' | tr -cd '0-9a-fA-F.:')
    cf_loc=$(echo "$trace_resp" | awk -F= '/^loc=/{print $2}' | tr -cd 'A-Z')
    warp_flag=$(echo "$trace_resp" | awk -F= '/^warp=/{print $2}' | tr -cd 'a-z')

    PROBE_IP="$exit_ip"
    PROBE_CF_LOC="$cf_loc"
    PROBE_WARP="$warp_flag"
    PROBE_REGION=""
    PROBE_GEMINI_OK=1

    if [[ -z "$exit_ip" ]]; then
        return 2
    fi

    # 1. 最权威快速检查：Google 政策引擎 (policies.google.com/terms)
    local policy_html policy_region="" policy_country_text=""
    policy_html=$(curl -sL $proxy_opt -m 10 -A "$ua" -H "Accept-Language: en-US,en;q=0.9" "https://policies.google.com/terms?hl=en" 2>/dev/null)
    policy_region=$(echo "$policy_html" | grep -oE '"Vcenbf":"[A-Z]{2}"' | head -n 1 | cut -d'"' -f4)
    policy_country_text=$(echo "$policy_html" | grep -A 3 'data-name="country-version"' | tr '\n' ' ')
    case "$policy_country_text" in
        *China*) policy_region="CN" ;;
        *"Hong Kong"*) policy_region="HK" ;;
        *Macao*|*Macau*) policy_region="MO" ;;
        *Russia*) policy_region="RU" ;;
        *Belarus*) policy_region="BY" ;;
        *Iran*) policy_region="IR" ;;
        *"North Korea"*) policy_region="KP" ;;
        *Syria*) policy_region="SY" ;;
        *Cuba*) policy_region="CU" ;;
    esac

    # 快速短路：policies.google.com 已明确判为受限区时无需浪费后续 3 次 HTTPS 请求
    case "$policy_region" in
        CN|HK|MO|RU|BY|IR|KP|SY|CU)
            PROBE_REGION="$policy_region"
            return 1
            ;;
    esac

    local yt_html yt_region=""
    yt_html=$(curl -sL $proxy_opt -m 10 -A "$ua" -H "Accept-Language: en-US,en;q=0.9" "https://www.youtube.com/" 2>/dev/null)
    yt_region=$(echo "$yt_html" | grep -oE '"countryCode":"[A-Z]{2}"' | head -n 1 | cut -d'"' -f4)

    PROBE_REGION="${policy_region:-${yt_region:-$cf_loc}}"

    case "$yt_region" in
        CN|HK|MO|RU|BY|IR|KP|SY|CU)
            PROBE_REGION="$yt_region"
            return 1
            ;;
    esac

    local g_hdr
    g_hdr=$(curl -sI $proxy_opt -m 8 -A "$ua" "https://www.google.com/" 2>/dev/null)
    if echo "$g_hdr" | grep -qiE "google\.cn|sorry/index"; then
        PROBE_REGION="CN"
        return 1
    fi

    local hdr_file body_file meta_out gemini_code eff_url
    hdr_file=$(mktemp)
    body_file=$(mktemp)
    meta_out=$(curl -sL $proxy_opt -m 12 -A "$ua" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -D "$hdr_file" -o "$body_file" -w "%{http_code}|%{url_effective}" \
        "https://gemini.google.com/app" 2>/dev/null)
    gemini_code="${meta_out%%|*}"
    eff_url="${meta_out#*|}"

    if [[ "$gemini_code" == "000" || "$gemini_code" == "403" || "$gemini_code" == "429" ]]; then
        PROBE_GEMINI_OK=0
    fi
    if [[ "$eff_url" == *"gemini.google.com/faq"* || "$eff_url" == *"unsupported_country"* ]]; then
        PROBE_GEMINI_OK=0
    fi
    if grep -qiE "unsupported_country|sorry/index" "$hdr_file" 2>/dev/null; then
        PROBE_GEMINI_OK=0
    fi
    if grep -qiE "isn't currently supported in your country|not available in your country|Gemini isn't available" "$body_file" 2>/dev/null; then
        PROBE_GEMINI_OK=0
    fi
    rm -f "$hdr_file" "$body_file"

    local blocked=0
    for reg in "$PROBE_REGION" "$policy_region" "$yt_region"; do
        case "$reg" in
            CN|HK|MO|RU|BY|IR|KP|SY|CU) blocked=1 ;;
        esac
    done
    [[ $PROBE_GEMINI_OK -eq 0 ]] && blocked=1

    [[ $blocked -eq 0 ]] && return 0 || return 1
}

# 检测当前 VPS 原生直连出口是否送中
check_native_songzhong() {
    if [[ -f "$WARP_CONF" ]] && [[ "$(jq -r '.mode // ""' "$WARP_CONF" 2>/dev/null)" == "tun" ]] && systemctl is-active warp-unlock.service >/dev/null 2>&1; then
        print_info "当前正处于 TUN 透明分流运行中，跳过原生出口探测以免被 TUN 规则劫持。"
        return 1
    fi

    print_info "正在探测当前 VPS 原生出口的 Google / Gemini 真实归属..."
    detect_vps_stack
    local def_if iface_opt="-4"
    if [[ "$VPS_HAS_V4" != "true" && "$VPS_HAS_V6" == "true" ]]; then
        iface_opt="-6"
        def_if=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!="warp-tun" && $(i+1)!~/^tun/) {print $(i+1); exit}}')
        [[ -n "$def_if" ]] && iface_opt="-6 --interface $def_if"
    else
        def_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!="warp-tun" && $(i+1)!~/^tun/) {print $(i+1); exit}}')
        [[ -n "$def_if" ]] && iface_opt="-4 --interface $def_if"
    fi

    local rc=0
    probe_google_exit "$iface_opt" || rc=$?
    print_sep
    echo -e "原生出口 IP:         ${YELLOW}${PROBE_IP:-未知}${PLAIN}"
    echo -e "Google 真实判定地区: ${YELLOW}${PROBE_REGION:-未知}${PLAIN}"
    if [[ $rc -eq 0 ]]; then
        echo -e "原生解锁状态:        ${GREEN}未送中 (Google / Gemini 正常可用)${PLAIN}"
        print_sep
        return 1
    else
        echo -e "原生解锁状态:        ${RED}已送中或 Gemini 受限 (强烈建议启用 WARP 解锁)${PLAIN}"
        print_sep
        return 0
    fi
}

# 构建独立的 Sing-box 配置并校验
_build_standalone_singbox_config() {
    local out_file=$1
    local use_srs=${2:-1}

    [[ ! -f "$WARP_CONF" ]] && return 1

    local mode include_ai ep_ip ep_port warp_stack priv_key peer_pub w_v4 w_v6 reserved_json
    local socks_port http_port test_port
    mode=$(jq -r '.mode // "proxy"' "$WARP_CONF")
    include_ai=$(jq -r '.include_ai // false' "$WARP_CONF")
    ep_ip=$(jq -r '.endpoint_ip' "$WARP_CONF" | tr -d '[]')
    ep_port=$(jq -r '.endpoint_port // 2408' "$WARP_CONF")
    warp_stack=$(jq -r '.stack // "ipv4_only"' "$WARP_CONF")
    priv_key=$(jq -r '.private_key' "$WARP_CONF")
    peer_pub=$(jq -r '.peer_public_key // "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="' "$WARP_CONF")
    w_v4=$(jq -r '.v4' "$WARP_CONF")
    w_v6=$(jq -r '.v6 // empty' "$WARP_CONF")
    reserved_json=$(jq -c '.reserved // [0,0,0]' "$WARP_CONF")
    socks_port=$(jq -r ".socks_port // $PROXY_SOCKS_PORT" "$WARP_CONF")
    http_port=$(jq -r ".http_port // $PROXY_HTTP_PORT" "$WARP_CONF")
    test_port=$(jq -r ".test_port // $TEST_SOCKS_PORT" "$WARP_CONF")

    detect_vps_stack
    local direct_strategy="ipv4_only"
    if [[ "$VPS_HAS_V4" != "true" && "$VPS_HAS_V6" == "true" ]]; then
        direct_strategy="ipv6_only"
    elif [[ "$VPS_HAS_V6" == "true" ]]; then
        direct_strategy="prefer_ipv4"
    fi

    local local_addrs_json
    if [[ -n "$w_v6" ]]; then
        local_addrs_json=$(jq -nc --arg v4 "$w_v4" --arg v6 "$w_v6" '[$v4, $v6]')
    else
        local_addrs_json=$(jq -nc --arg v4 "$w_v4" '[$v4]')
    fi

    # 组装入站列表
    local inbounds_json
    inbounds_json=$(jq -nc \
        --argjson sp "$socks_port" \
        --argjson hp "$http_port" \
        --argjson tp "$test_port" \
        '[
          { type: "socks", tag: "socks-in", listen: "127.0.0.1", listen_port: $sp, sniff: true, sniff_override_destination: true },
          { type: "http",  tag: "http-in",  listen: "127.0.0.1", listen_port: $hp, sniff: true, sniff_override_destination: true },
          { type: "socks", tag: "warp-test-in", listen: "127.0.0.1", listen_port: $tp }
        ]')

    if [[ "$mode" == "tun" ]]; then
        local v6_disabled
        v6_disabled=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)
        local tun_inbound
        if [[ "$v6_disabled" == "0" ]]; then
            tun_inbound=$(jq -nc '{
              type: "tun",
              tag: "tun-in",
              interface_name: "warp-tun",
              inet4_address: "172.19.0.1/30",
              inet6_address: "fdfe:dcba:9876::1/126",
              mtu: 1400,
              auto_route: true,
              strict_route: false,
              stack: "mixed",
              sniff: true,
              sniff_override_destination: true
            }')
        else
            tun_inbound=$(jq -nc '{
              type: "tun",
              tag: "tun-in",
              interface_name: "warp-tun",
              inet4_address: "172.19.0.1/30",
              mtu: 1400,
              auto_route: true,
              strict_route: false,
              stack: "mixed",
              sniff: true,
              sniff_override_destination: true
            }')
        fi
        inbounds_json=$(echo "$inbounds_json" | jq -c --argjson tun "$tun_inbound" '[$tun] + .')
    fi

    # 域名列表与本地 .srs 规则集
    local builtin_domains
    builtin_domains=$(get_builtin_google_domains_json)
    if [[ "$include_ai" == "true" ]]; then
        local extra_ai
        extra_ai=$(get_builtin_ai_extra_domains_json)
        builtin_domains=$(jq -nc --argjson a "$builtin_domains" --argjson b "$extra_ai" '$a + $b')
    fi

    local rule_sets_json="[]"
    local rule_set_tags_json="[]"
    if [[ "$use_srs" -eq 1 ]]; then
        local srs_items=("geosite-google|geosite-google.srs" "geosite-google-gemini|geosite-google-gemini.srs")
        if [[ "$include_ai" == "true" ]]; then
            srs_items+=("geosite-openai|geosite-openai.srs" "geosite-anthropic|geosite-anthropic.srs")
        fi
        for item in "${srs_items[@]}"; do
            local rtag="${item%|*}"
            local rfile="${RULES_DIR}/${item#*|}"
            if is_valid_srs_file "$rfile"; then
                rule_sets_json=$(echo "$rule_sets_json" | jq -c --arg t "$rtag" --arg p "$rfile" \
                    '. + [{ type: "local", tag: $t, format: "binary", path: $p }]')
                rule_set_tags_json=$(echo "$rule_set_tags_json" | jq -c --arg t "$rtag" '. + [$t]')
            fi
        done
    fi

    local has_srs=0
    [[ "$(echo "$rule_set_tags_json" | jq 'length')" -gt 0 ]] && has_srs=1

    local dns_rules_json route_rules_json
    if [[ $has_srs -eq 1 ]]; then
        dns_rules_json=$(jq -nc \
            --argjson rtags "$rule_set_tags_json" \
            --argjson bdoms "$builtin_domains" \
            '[
              { outbound: "any", server: "dns_direct" },
              { inbound: ["warp-test-in"], server: "dns_warp" },
              { rule_set: $rtags, server: "dns_warp" },
              { domain_suffix: $bdoms, server: "dns_warp" }
            ]')
        route_rules_json=$(jq -nc \
            --argjson rtags "$rule_set_tags_json" \
            --argjson bdoms "$builtin_domains" \
            --arg mode "$mode" \
            '(if $mode == "tun" then [{ protocol: "dns", outbound: "dns-out" }, { ip_is_private: true, outbound: "direct" }] else [{ protocol: "dns", outbound: "direct" }] end) +
            [
              { inbound: ["warp-test-in"], outbound: "warp" },
              { network: "udp", port: 443, rule_set: $rtags, outbound: "block" },
              { network: "udp", port: 443, domain_suffix: $bdoms, outbound: "block" },
              { rule_set: $rtags, outbound: "warp" },
              { domain_suffix: $bdoms, outbound: "warp" }
            ]')
    else
        dns_rules_json=$(jq -nc \
            --argjson bdoms "$builtin_domains" \
            '[
              { outbound: "any", server: "dns_direct" },
              { inbound: ["warp-test-in"], server: "dns_warp" },
              { domain_suffix: $bdoms, server: "dns_warp" }
            ]')
        route_rules_json=$(jq -nc \
            --argjson bdoms "$builtin_domains" \
            --arg mode "$mode" \
            '(if $mode == "tun" then [{ protocol: "dns", outbound: "dns-out" }, { ip_is_private: true, outbound: "direct" }] else [{ protocol: "dns", outbound: "direct" }] end) +
            [
              { inbound: ["warp-test-in"], outbound: "warp" },
              { network: "udp", port: 443, domain_suffix: $bdoms, outbound: "block" },
              { domain_suffix: $bdoms, outbound: "warp" }
            ]')
    fi

    jq -n \
        --argjson inbounds "$inbounds_json" \
        --arg d_strat "$direct_strategy" \
        --arg w_strat "$warp_stack" \
        --arg ep_ip "$ep_ip" \
        --argjson ep_port "$ep_port" \
        --argjson laddrs "$local_addrs_json" \
        --arg priv "$priv_key" \
        --arg peer "$peer_pub" \
        --argjson reserved "$reserved_json" \
        --argjson dns_rules "$dns_rules_json" \
        --argjson route_sets "$rule_sets_json" \
        --argjson route_rules "$route_rules_json" \
        --arg sb_log "$SB_LOG" \
        '{
          log: {
            disabled: false,
            level: "error",
            output: $sb_log,
            timestamp: true
          },
          dns: {
            servers: [
              { tag: "dns_direct", address: "local", strategy: $d_strat, detour: "direct" },
              { tag: "dns_warp", address: "1.1.1.1", strategy: $w_strat, detour: "warp" }
            ],
            rules: $dns_rules,
            final: "dns_direct"
          },
          inbounds: $inbounds,
          outbounds: [
            { type: "direct", tag: "direct", domain_strategy: $d_strat },
            {
              type: "wireguard",
              tag: "warp",
              server: $ep_ip,
              server_port: $ep_port,
              local_address: $laddrs,
              private_key: $priv,
              peer_public_key: $peer,
              reserved: $reserved,
              mtu: 1280,
              domain_strategy: $w_strat
            },
            { type: "dns", tag: "dns-out" },
            { type: "block", tag: "block" }
          ],
          route: (
            {
              auto_detect_interface: true,
              rules: $route_rules,
              final: "direct"
            } +
            (if ($route_sets | length) > 0 then { rule_set: $route_sets } else {} end)
          )
        }' > "$out_file"
}

apply_and_reload_service() {
    mkdir -p "$CONF_DIR"
    chmod 700 "$CONF_DIR"
    local temp
    temp=$(mktemp -p "$CONF_DIR")
    if ! _build_standalone_singbox_config "$temp" 1; then
        rm -f "$temp"
        print_err "生成 Sing-box 配置失败！"
        return 1
    fi

    if ! "$SB_BIN" check -c "$temp" >/dev/null 2>&1; then
        print_warn "检测到规则集兼容性异常，正在降级为内置域名兜底规则重校验..."
        rm -f "$RULES_DIR"/*.srs 2>/dev/null || true
        if ! _build_standalone_singbox_config "$temp" 0 || ! "$SB_BIN" check -c "$temp" >/dev/null 2>&1; then
            rm -f "$temp"
            print_err "Sing-box 配置校验未通过！"
            return 1
        fi
    fi

    chmod 600 "$temp"
    mv "$temp" "$SB_CONF"

    local unit_file="/etc/systemd/system/warp-unlock.service"
    local desired_unit
    desired_unit=$(cat <<EOF
[Unit]
Description=WARP Google/AI Smart Unlock Service (Sing-box)
After=network-online.target
Wants=network-online.target

[Service]
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStart=$SB_BIN run -c $SB_CONF
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
)

    local need_daemon_reload=0
    if [[ ! -f "$unit_file" ]] || [[ "$(cat "$unit_file" 2>/dev/null)" != "$desired_unit" ]]; then
        printf '%s\n' "$desired_unit" > "$unit_file"
        need_daemon_reload=1
    fi

    if [[ $need_daemon_reload -eq 1 ]]; then
        systemctl daemon-reload
    fi

    systemctl restart warp-unlock.service
    sleep 1
    systemctl is-active warp-unlock.service >/dev/null 2>&1
}

check_warp_health() {
    local quiet=${1:-0}
    if [[ ! -f "$WARP_CONF" ]]; then
        [[ $quiet -eq 0 ]] && print_warn "WARP 尚未安装。"
        return 2
    fi
    if ! systemctl is-active warp-unlock.service >/dev/null 2>&1; then
        [[ $quiet -eq 0 ]] && print_err "warp-unlock 服务未运行。"
        return 2
    fi

    local test_port
    test_port=$(jq -r ".test_port // $TEST_SOCKS_PORT" "$WARP_CONF" 2>/dev/null)
    local proxy="--socks5-hostname 127.0.0.1:${test_port}"

    local rc=0
    probe_google_exit "$proxy" || rc=$?

    local now_ts
    now_ts=$(date '+%Y-%m-%d %H:%M:%S')

    if [[ $rc -eq 2 || ( "$PROBE_WARP" != "on" && "$PROBE_WARP" != "plus" ) ]]; then
        update_warp_conf_fields '.last_status = "TUNNEL_DOWN" | .last_check = $ts' --arg ts "$now_ts"
        [[ $quiet -eq 0 ]] && print_err "WARP 隧道连接失败 (warp=$PROBE_WARP)。"
        return 2
    fi

    local cur_stack
    cur_stack=$(jq -r '.stack // "ipv4_only"' "$WARP_CONF" 2>/dev/null)
    if [[ "$cur_stack" != "ipv6_only" ]]; then
        local ag_code
        ag_code=$(curl -s -o /dev/null -w "%{http_code}" $proxy -m 8 -A "Mozilla/5.0" "https://antigravity.google" 2>/dev/null)
        if [[ "$ag_code" == "000" || "$ag_code" == "403" ]]; then
            PROBE_GEMINI_OK=0
            rc=1
        fi
    fi

    if [[ $rc -eq 0 ]]; then
        update_warp_conf_fields '.last_status = "OK" | .last_region = $reg | .last_exit_ip = $ip | .last_check = $ts' \
            --arg reg "$PROBE_REGION" --arg ip "$PROBE_IP" --arg ts "$now_ts"
        [[ $quiet -eq 0 ]] && print_ok "WARP 状态正常！出口 IP: ${PROBE_IP} | Google 识别地区: ${PROBE_REGION} | Gemini/Antigravity: 可用"
        return 0
    else
        update_warp_conf_fields '.last_status = "BLOCKED" | .last_region = $reg | .last_exit_ip = $ip | .last_check = $ts' \
            --arg reg "$PROBE_REGION" --arg ip "$PROBE_IP" --arg ts "$now_ts"
        [[ $quiet -eq 0 ]] && print_warn "WARP 出口受限/疑似送中！出口 IP: ${PROBE_IP} | Google 识别地区: ${PROBE_REGION} | Gemini可用: $PROBE_GEMINI_OK"
        return 1
    fi
}

apply_and_test_warp_candidate() {
    local ep_ip=$1
    local ep_port=$2
    local stack=$3

    update_warp_conf_fields '.endpoint_ip = $ip | .endpoint_port = $port | .stack = $st' \
        --arg ip "$ep_ip" --argjson port "$ep_port" --arg st "$stack"
    apply_and_reload_service >/dev/null 2>&1 || return 2
    sleep 2
    local rc=0
    check_warp_health 1 || rc=$?
    if [[ $rc -eq 2 ]]; then
        sleep 4
        rc=0
        check_warp_health 1 || rc=$?
    fi
    return $rc
}

probe_warp_endpoint() {
    local ep_ip=$1
    local ep_port=$2
    local allow_v6=${3:-1}
    local v4_ok=0 v6_ok=0

    print_info "检测入口 ${ep_ip}:${ep_port} (IPv4)..."
    if apply_and_test_warp_candidate "$ep_ip" "$ep_port" "ipv4_only"; then
        v4_ok=1
    fi

    if [[ $allow_v6 -eq 0 && $v4_ok -eq 1 ]]; then
        print_info "IPv4 检测通过，已锁定 ipv4_only。"
        return 0
    fi

    if [[ $allow_v6 -eq 1 ]]; then
        print_info "检测入口 ${ep_ip}:${ep_port} (IPv6)..."
        if apply_and_test_warp_candidate "$ep_ip" "$ep_port" "ipv6_only"; then
            v6_ok=1
        fi
    fi

    if [[ $v4_ok -eq 1 && $v6_ok -eq 1 ]]; then
        print_info "IPv4 与 IPv6 均未送中，锁定 prefer_ipv6 (兼顾全栈与 antigravity.google)..."
        apply_and_test_warp_candidate "$ep_ip" "$ep_port" "prefer_ipv6" >/dev/null 2>&1 || true
        return 0
    elif [[ $v4_ok -eq 1 ]]; then
        print_info "仅 IPv4 未送中，锁定 ipv4_only..."
        apply_and_test_warp_candidate "$ep_ip" "$ep_port" "ipv4_only" >/dev/null 2>&1 || true
        return 0
    elif [[ $v6_ok -eq 1 ]]; then
        return 10
    fi
    return 1
}

select_best_warp_config() {
    local force_rotate=${1:-0}
    local cur_ep_ip cur_ep_port
    cur_ep_ip=$(jq -r '.endpoint_ip // "162.159.192.1"' "$WARP_CONF")
    cur_ep_port=$(jq -r '.endpoint_port // 2408' "$WARP_CONF")

    local backup_conf
    backup_conf=$(cat "$WARP_CONF")

    local has_warp_v6=0
    [[ -n "$(jq -r '.v6 // empty' "$WARP_CONF")" ]] && has_warp_v6=1

    local fallback_v6_ep=""
    local prc=0

    if [[ $force_rotate -eq 0 ]]; then
        prc=0
        probe_warp_endpoint "$cur_ep_ip" "$cur_ep_port" "$has_warp_v6" || prc=$?
        if [[ $prc -eq 0 ]]; then
            return 0
        elif [[ $prc -eq 10 ]]; then
            fallback_v6_ep="${cur_ep_ip}|${cur_ep_port}"
            print_warn "该入口 IPv6 正常但 IPv4 送中，继续寻找双栈均干净的入口..."
        fi
    fi

    local cand_list=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && cand_list+=("$line")
    done < <(get_warp_endpoint_candidates)

    if [[ $force_rotate -eq 1 && ${#cand_list[@]} -gt 1 ]]; then
        if command -v shuf >/dev/null 2>&1; then
            local shuffled=()
            while IFS= read -r line; do
                [[ -n "$line" ]] && shuffled+=("$line")
            done < <(printf '%s\n' "${cand_list[@]}" | shuf)
            cand_list=("${shuffled[@]}")
        else
            # 无 shuf 时从当前入口之后循环切片，避免连续刷新在头两个节点间来回乒乓
            local cur_idx=-1 idx=0
            for line in "${cand_list[@]}"; do
                if [[ "$line" == "${cur_ep_ip}|${cur_ep_port}" ]]; then
                    cur_idx=$idx
                    break
                fi
                ((idx++))
            done
            if [[ $cur_idx -ge 0 ]]; then
                cand_list=("${cand_list[@]:$((cur_idx + 1))}" "${cand_list[@]:0:$((cur_idx + 1))}")
            fi
        fi
    fi

    local tried=0
    local cand ep_ip ep_port
    for cand in "${cand_list[@]}"; do
        [[ -z "$cand" ]] && continue
        ep_ip="${cand%|*}"
        ep_port="${cand#*|}"
        if [[ "$ep_ip" == "$cur_ep_ip" && "$ep_port" == "$cur_ep_port" ]]; then
            continue
        fi
        ((tried++))
        [[ $tried -gt 6 ]] && break

        print_info "轮换 WARP 入口测试 [${tried}/6]: ${ep_ip}:${ep_port}..."
        prc=0
        probe_warp_endpoint "$ep_ip" "$ep_port" "$has_warp_v6" || prc=$?
        if [[ $prc -eq 0 ]]; then
            return 0
        elif [[ $prc -eq 10 && -z "$fallback_v6_ep" ]]; then
            fallback_v6_ep="${ep_ip}|${ep_port}"
        fi
    done

    if [[ -n "$fallback_v6_ep" ]]; then
        ep_ip="${fallback_v6_ep%|*}"
        ep_port="${fallback_v6_ep#*|}"
        print_warn "未找到干净 IPv4 入口，已回退锁定纯 IPv6 干净出口 (${ep_ip}:${ep_port})。"
        if apply_and_test_warp_candidate "$ep_ip" "$ep_port" "ipv6_only"; then
            return 0
        fi
    fi

    print_info "尝试重新注册 Cloudflare WARP 设备凭证以获取新出口..."
    local new_acct
    new_acct=$(register_warp_account)
    if [[ -n "$new_acct" ]]; then
        local np_priv np_pub np_peer np_v4 np_v6 np_res
        np_priv=$(echo "$new_acct" | jq -r '.private_key')
        np_pub=$(echo "$new_acct" | jq -r '.public_key')
        np_peer=$(echo "$new_acct" | jq -r '.peer_public_key')
        np_v4=$(echo "$new_acct" | jq -r '.v4')
        np_v6=$(echo "$new_acct" | jq -r '.v6')
        np_res=$(echo "$new_acct" | jq -c '.reserved')
        update_warp_conf_fields '.private_key = $priv | .public_key = $pub | .peer_public_key = $peer | .v4 = $v4 | .v6 = $v6 | .reserved = $res' \
            --arg priv "$np_priv" --arg pub "$np_pub" --arg peer "$np_peer" \
            --arg v4 "$np_v4" --arg v6 "$np_v6" --argjson res "$np_res"
        sleep 4

        local new_v6_ok=0
        [[ -n "$np_v6" ]] && new_v6_ok=1
        local new_fallback_v6=""

        local retry_ep=0
        for cand in "${cand_list[@]}"; do
            [[ -z "$cand" ]] && continue
            ((retry_ep++))
            [[ $retry_ep -gt 2 ]] && break
            ep_ip="${cand%|*}"
            ep_port="${cand#*|}"
            prc=0
            probe_warp_endpoint "$ep_ip" "$ep_port" "$new_v6_ok" || prc=$?
            if [[ $prc -eq 0 ]]; then
                return 0
            elif [[ $prc -eq 10 && -z "$new_fallback_v6" ]]; then
                new_fallback_v6="${ep_ip}|${ep_port}"
            fi
        done

        if [[ -n "$new_fallback_v6" ]]; then
            ep_ip="${new_fallback_v6%|*}"
            ep_port="${new_fallback_v6#*|}"
            if apply_and_test_warp_candidate "$ep_ip" "$ep_port" "ipv6_only"; then
                return 0
            fi
        fi
    fi

    local rc=0
    check_warp_health 1 || rc=$?
    if [[ $rc -eq 2 ]]; then
        printf '%s\n' "$backup_conf" > "$WARP_CONF"
        chmod 600 "$WARP_CONF"
        apply_and_reload_service >/dev/null 2>&1 || true
        sleep 4
        check_warp_health 1 >/dev/null 2>&1 || true
    fi
    return 1
}

install_warp_timer() {
    cat > /etc/systemd/system/warp-unlock-checker.service <<EOF
[Unit]
Description=WARP Google/AI GeoIP & Gemini Health Checker
After=network-online.target warp-unlock.service

[Service]
Type=oneshot
ExecStart=/bin/bash $SCRIPT_INSTALLED auto-check
EOF

    cat > /etc/systemd/system/warp-unlock-checker.timer <<EOF
[Unit]
Description=Hourly WARP Google/AI Health Check

[Timer]
OnBootSec=3min
OnUnitActiveSec=1h
RandomizedDelaySec=120
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now warp-unlock-checker.timer >/dev/null 2>&1
    update_warp_conf_fields ".auto_check = true"
}

remove_warp_timer() {
    systemctl stop warp-unlock-checker.timer >/dev/null 2>&1 || true
    systemctl disable warp-unlock-checker.timer >/dev/null 2>&1 || true
    systemctl stop warp-unlock-checker.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/warp-unlock-checker.timer /etc/systemd/system/warp-unlock-checker.service
    systemctl daemon-reload >/dev/null 2>&1 || true
    [[ -f "$WARP_CONF" ]] && update_warp_conf_fields ".auto_check = false"
}

persist_self_script() {
    mkdir -p "$INSTALL_DIR"
    local self_path
    self_path=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)
    if [[ -f "$self_path" && "$self_path" != "$SCRIPT_INSTALLED" ]]; then
        cp -f "$self_path" "$SCRIPT_INSTALLED"
    elif [[ "$self_path" != "$SCRIPT_INSTALLED" ]]; then
        # 通过 bash <(curl ...) 运行时始终同步最新脚本到本地，保证升级即时生效
        local tmp_self
        tmp_self=$(mktemp /tmp/warp-google-self.XXXXXX.sh)
        local urls=(
            "https://raw.githubusercontent.com/vps8899/warp-google-unlock/main/warp-google.sh"
            "https://ghfast.top/https://raw.githubusercontent.com/vps8899/warp-google-unlock/main/warp-google.sh"
        )
        for u in "${urls[@]}"; do
            if curl -fsSL -m 15 -o "$tmp_self" "$u" 2>/dev/null && bash -n "$tmp_self" >/dev/null 2>&1; then
                mv -f "$tmp_self" "$SCRIPT_INSTALLED"
                break
            fi
        done
        rm -f "$tmp_self"
    fi
    if [[ -f "$SCRIPT_INSTALLED" ]]; then
        chmod +x "$SCRIPT_INSTALLED"
        ln -sf "$SCRIPT_INSTALLED" "$BIN_LINK"
    fi
}

check_tun_available() {
    [[ -c /dev/net/tun ]] && return 0
    modprobe tun >/dev/null 2>&1 || true
    [[ -c /dev/net/tun ]]
}

setup_and_enable_warp() {
    local force_mode=${1:-""}
    print_sep
    detect_env
    install_dependencies
    acquire_op_lock || return 1
    cleanup_legacy_warp
    if ! install_singbox_core; then
        release_op_lock
        return 1
    fi
    persist_self_script

    detect_vps_stack 1
    print_info "VPS 网络栈检测: IPv4=${VPS_HAS_V4}, IPv6=${VPS_HAS_V6}"

    # 选择运行模式
    local mode="$force_mode"
    if [[ -z "$mode" ]]; then
        echo ""
        echo -e "${CYAN}请选择分流接入模式:${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 系统级零配置透明分流 (${YELLOW}TUN 模式${PLAIN}) - 3x-ui/Xray/Hysteria2 等无需改任何配置，自动生效"
        echo -e " ${GREEN}2.${PLAIN} 轻量本地代理模式 (${YELLOW}SOCKS5/HTTP 模式${PLAIN}) - 仅监听 127.0.0.1:40000/40001，零路由改动，适合面板精确分流或 OpenVZ"
        read -p "请选择 [1-2, 默认 1]: " m_choice
        m_choice=${m_choice:-1}
        if [[ "$m_choice" == "2" ]]; then
            mode="proxy"
        else
            mode="tun"
        fi
    fi

    if [[ "$mode" == "tun" ]] && ! check_tun_available; then
        print_warn "当前 VPS 未开启 /dev/net/tun 设备 (常见于部分 OpenVZ 容器)，自动降级为本地代理模式 (SOCKS5/HTTP)！"
        mode="proxy"
    fi

    local include_ai="${WARP_INCLUDE_AI:-}"
    if [[ -z "$include_ai" ]]; then
        include_ai="false"
        echo ""
        read -p "是否一并将 OpenAI / ChatGPT 与 Claude 纳入 WARP 分流？[y/N]: " ai_ans
        if [[ "$ai_ans" == "y" || "$ai_ans" == "Y" ]]; then
            include_ai="true"
        fi
    fi

    # 分配空闲本地端口 (避免与现存服务冲突)
    local socks_port http_port test_port
    if [[ -f "$WARP_CONF" ]]; then
        socks_port=$(jq -r ".socks_port // $PROXY_SOCKS_PORT" "$WARP_CONF")
        http_port=$(jq -r ".http_port // $PROXY_HTTP_PORT" "$WARP_CONF")
        test_port=$(jq -r ".test_port // $TEST_SOCKS_PORT" "$WARP_CONF")
    else
        socks_port=$(alloc_free_port "$PROXY_SOCKS_PORT")
        http_port=$(alloc_free_port $((socks_port + 1)))
        test_port=$(alloc_free_port $((http_port + 1)))
    fi

    mkdir -p "$CONF_DIR"
    chmod 700 "$CONF_DIR"

    if [[ ! -f "$WARP_CONF" ]] || ! jq -e '.private_key and .v4' "$WARP_CONF" >/dev/null 2>&1; then
        print_info "正在向 Cloudflare 免费申请 WARP 设备凭证..."
        local acct
        acct=$(register_warp_account)
        if [[ -z "$acct" ]]; then
            print_err "申请 WARP 凭证失败，请检查 VPS 能否访问 api.cloudflareclient.com。"
            release_op_lock
            return 1
        fi
        local default_ep="162.159.192.1"
        [[ "$VPS_HAS_V4" != "true" && "$VPS_HAS_V6" == "true" ]] && default_ep="2606:4700:d0::a29f:c001"

        echo "$acct" | jq \
            --arg mode "$mode" \
            --argjson inc_ai "$include_ai" \
            --arg ep "$default_ep" \
            --argjson port 2408 \
            --argjson sp "$socks_port" \
            --argjson hp "$http_port" \
            --argjson tp "$test_port" \
            '. + {
                mode: $mode,
                include_ai: $inc_ai,
                endpoint_ip: $ep,
                endpoint_port: $port,
                stack: (if (.v6 // "") != "" then "ipv6_only" else "ipv4_only" end),
                socks_port: $sp,
                http_port: $hp,
                test_port: $tp,
                auto_check: true,
                last_status: "INIT",
                last_region: "",
                last_exit_ip: "",
                last_check: ""
            }' > "$WARP_CONF"
        chmod 600 "$WARP_CONF"
        print_ok "WARP 设备凭证申请成功！等待 Cloudflare 边缘同步密钥 (5 秒)..."
        sleep 5
    else
        update_warp_conf_fields '.mode = $mode | .include_ai = $inc_ai | .socks_port = $sp | .http_port = $hp | .test_port = $tp' \
            --arg mode "$mode" --argjson inc_ai "$include_ai" \
            --argjson sp "$socks_port" --argjson hp "$http_port" --argjson tp "$test_port"
    fi

    print_info "正在下载/更新本地分流规则集 (.srs)..."
    if download_warp_rulesets "$include_ai"; then
        print_ok "本地规则集就绪 (规则集 + 内置兜底域名双保障)。"
    else
        print_warn "远程 .srs 下载失败，已自动降级为内置 Google/AI 域名列表兜底。"
    fi

    print_info "正在优选未送中且同时支持 Gemini 与 Antigravity 的 WARP 出口..."
    if select_best_warp_config 0; then
        print_ok "WARP 部署并验证通过！"
    else
        print_warn "已保留连通配置，当前机房 WARP 入口暂未找到更干净出口，后台每小时会自动继续优选。"
    fi

    systemctl enable warp-unlock.service >/dev/null 2>&1
    install_warp_timer
    release_op_lock
    print_ok "已开启每小时自动检测送中与自愈服务 (warp-unlock-checker.timer)。"
    show_status
}

smart_install_flow() {
    detect_env
    install_dependencies
    cleanup_legacy_warp
    if check_native_songzhong; then
        echo -e "\n${YELLOW}检测到原生出口已送中或 Gemini 受限，自动进入 WARP 解锁部署...${PLAIN}"
        setup_and_enable_warp
    else
        echo ""
        read -p "原生 IP 检测正常，是否仍要部署 WARP 分流保护？[Y/n]: " ans
        ans=${ans:-y}
        if [[ "$ans" == "y" || "$ans" == "Y" ]]; then
            setup_and_enable_warp
        else
            print_info "已取消安装，保持原生网络。"
        fi
    fi
}

refresh_warp_ip() {
    if [[ ! -f "$WARP_CONF" ]]; then
        print_warn "请先安装并开启 WARP 解锁。"
        return 1
    fi
    acquire_op_lock || return 1
    detect_vps_stack 1
    print_info "正在刷新 WARP 出口 IP 并检测 Gemini / Google 归属..."
    if select_best_warp_config 1; then
        print_ok "WARP 出口刷新成功！"
    else
        print_warn "暂未轮换到更优出口，已保持当前可用连接。"
    fi
    release_op_lock
    show_status
}

show_logs() {
    print_sep
    echo -e "${CYAN}WARP 运行日志与定时巡检状态${PLAIN}"
    print_sep
    echo -e "${YELLOW}[1] 服务状态 (warp-unlock.service):${PLAIN}"
    systemctl status warp-unlock.service --no-pager -n 5 2>/dev/null || echo "  服务未安装"
    echo ""
    echo -e "${YELLOW}[2] 每小时巡检定时器 (warp-unlock-checker.timer):${PLAIN}"
    systemctl list-timers warp-unlock-checker.timer --no-pager 2>/dev/null || echo "  定时器未启用"
    echo ""
    echo -e "${YELLOW}[3] 最近巡检记录 ($LOG_FILE):${PLAIN}"
    if [[ -s "$LOG_FILE" ]]; then
        tail -n 20 "$LOG_FILE"
    else
        echo "  (暂无巡检记录，每小时定时器运行后自动写入)"
    fi
    echo ""
    echo -e "${YELLOW}[4] Sing-box 最近错误日志 ($SB_LOG):${PLAIN}"
    if [[ -s "$SB_LOG" ]]; then
        tail -n 20 "$SB_LOG"
    else
        echo "  (无错误记录)"
    fi
    print_sep
}

show_status() {
    print_sep
    echo -e "${CYAN}WARP Google / Gemini / Antigravity 智能解锁状态${PLAIN}"
    print_sep
    if [[ ! -f "$WARP_CONF" ]]; then
        echo -e "安装状态: ${YELLOW}未安装${PLAIN}"
        print_sep
        return
    fi

    local svc_state="未运行"
    systemctl is-active warp-unlock.service >/dev/null 2>&1 && svc_state="${GREEN}运行中${PLAIN}" || svc_state="${RED}未运行${PLAIN}"

    local mode include_ai ep_ip ep_port stack auto_check last_status last_region last_exit_ip last_check sp hp
    mode=$(jq -r '.mode // "proxy"' "$WARP_CONF")
    include_ai=$(jq -r '.include_ai // false' "$WARP_CONF")
    ep_ip=$(jq -r '.endpoint_ip // "-"' "$WARP_CONF")
    ep_port=$(jq -r '.endpoint_port // "-"' "$WARP_CONF")
    stack=$(jq -r '.stack // "-"' "$WARP_CONF")
    auto_check=$(jq -r '.auto_check // false' "$WARP_CONF")
    last_status=$(jq -r '.last_status // "-"' "$WARP_CONF")
    last_region=$(jq -r '.last_region // ""' "$WARP_CONF")
    last_exit_ip=$(jq -r '.last_exit_ip // ""' "$WARP_CONF")
    last_check=$(jq -r '.last_check // ""' "$WARP_CONF")
    sp=$(jq -r ".socks_port // $PROXY_SOCKS_PORT" "$WARP_CONF")
    hp=$(jq -r ".http_port // $PROXY_HTTP_PORT" "$WARP_CONF")
    [[ -z "$last_region" ]] && last_region="待检测"
    [[ -z "$last_exit_ip" ]] && last_exit_ip="待检测"
    [[ -z "$last_check" ]] && last_check="尚未检测"

    echo -e "服务状态: $svc_state | 运行模式: ${YELLOW}${mode}${PLAIN}"
    echo -e "分流范围: ${CYAN}Google全家桶 + Gemini + Antigravity + YouTube$([[ "$include_ai" == "true" ]] && echo " + ChatGPT/Claude")${PLAIN}"
    echo -e "本地代理: SOCKS5 ${GREEN}127.0.0.1:${sp}${PLAIN} | HTTP ${GREEN}127.0.0.1:${hp}${PLAIN}"
    echo -e "WARP 入口: ${YELLOW}${ep_ip}:${ep_port}${PLAIN} | 锁定出站栈: ${YELLOW}${stack}${PLAIN}"
    echo -e "每小时自检: $([[ "$auto_check" == "true" ]] && echo -e "${GREEN}已开启${PLAIN}" || echo -e "${YELLOW}已关闭${PLAIN}")"
    echo -e "最近出口 IP: ${CYAN}${last_exit_ip}${PLAIN} | Google 判定地区: ${CYAN}${last_region}${PLAIN}"
    echo -e "最近检查结果: ${YELLOW}${last_status}${PLAIN} (${last_check})"
    print_sep

    if [[ "$mode" == "proxy" ]]; then
        echo -e "${YELLOW}[3x-ui / Xray 对接提示]${PLAIN} 若使用本地代理模式，可在面板出站中添加:"
        echo -e "  协议: ${CYAN}socks${PLAIN} | 地址: ${CYAN}127.0.0.1${PLAIN} | 端口: ${CYAN}${sp}${PLAIN} (将 Google/AI 规则路由到此出站，或直接设为主出站——非目标流量已自动走直连)"
        print_sep
    fi
}

auto_check_warp() {
    mkdir -p "$CONF_DIR"
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        return 0
    fi
    [[ ! -f "$WARP_CONF" ]] && return 0

    if [[ -f "$LOG_FILE" ]]; then
        local sz
        sz=$(stat -c%s "$LOG_FILE" 2>/dev/null || wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
        if [[ $sz -gt 5242880 ]]; then
            tail -n 200 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
        fi
    fi

    if [[ -f "$SB_LOG" ]]; then
        local sb_sz
        sb_sz=$(stat -c%s "$SB_LOG" 2>/dev/null || wc -c < "$SB_LOG" 2>/dev/null || echo 0)
        if [[ $sb_sz -gt 10485760 ]]; then
            truncate -s 0 "$SB_LOG" 2>/dev/null || true
        fi
    fi

    local inc_ai
    inc_ai=$(jq -r '.include_ai // false' "$WARP_CONF" 2>/dev/null)
    download_warp_rulesets "$inc_ai" >/dev/null 2>&1 || true

    if check_warp_health 1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] OK region=$(jq -r '.last_region' "$WARP_CONF") ip=$(jq -r '.last_exit_ip' "$WARP_CONF")" >> "$LOG_FILE"
        return 0
    fi

    sleep 8
    if check_warp_health 1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] OK after retry region=$(jq -r '.last_region' "$WARP_CONF") ip=$(jq -r '.last_exit_ip' "$WARP_CONF")" >> "$LOG_FILE"
        return 0
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] BLOCKED/DOWN detected, rotating WARP exit..." >> "$LOG_FILE"
    if select_best_warp_config 1 >/dev/null 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] HEALED region=$(jq -r '.last_region' "$WARP_CONF") ip=$(jq -r '.last_exit_ip' "$WARP_CONF")" >> "$LOG_FILE"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN no cleaner exit found this round" >> "$LOG_FILE"
    fi
}

uninstall_all() {
    acquire_op_lock || return 1
    print_info "正在彻底卸载 warp-google-unlock 并恢复纯净网络..."
    remove_warp_timer
    systemctl stop warp-unlock.service >/dev/null 2>&1 || true
    systemctl disable warp-unlock.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/warp-unlock.service
    systemctl daemon-reload >/dev/null 2>&1 || true

    cleanup_legacy_warp
    release_op_lock
    rm -rf "$INSTALL_DIR" "$CONF_DIR" "$BIN_LINK" "$LOCK_FILE"
    print_ok "已彻底卸载并恢复纯净原生网络！(快捷命令 warp-google 也已移除)"
}

show_menu() {
    while true; do
        clear
        show_status
        echo -e " ${GREEN}1.${PLAIN} 智能运行 (清理旧版残留 + 检测送中 + 部署 WARP 解锁)"
        echo -e " ${GREEN}2.${PLAIN} 强制安装 / 切换模式 (TUN 透明分流 ↔ SOCKS5/HTTP 代理)"
        echo -e " ${GREEN}3.${PLAIN} 立即检测原生出口与当前 WARP 解锁状态"
        echo -e " ${GREEN}4.${PLAIN} 手动刷新 WARP 出口 IP (双栈优选 + 自动避开送中)"
        echo -e " ${GREEN}5.${PLAIN} 开启 / 关闭 每小时自动检测送中与自愈"
        echo -e " ${GREEN}6.${PLAIN} 查看运行日志与巡检状态"
        echo -e " ${RED}7.${PLAIN} 彻底卸载并恢复原生网络"
        echo -e " ${GREEN}0.${PLAIN} 退出"
        print_sep

        local choice
        if ! read -p "请输入选项 [0-7, 默认 1]: " choice; then
            exit 0
        fi
        choice=${choice:-1}
        case "$choice" in
            1)
                smart_install_flow
                read -p "按回车键继续..."
                ;;
            2)
                setup_and_enable_warp
                read -p "按回车键继续..."
                ;;
            3)
                check_native_songzhong || true
                check_warp_health 0 || true
                read -p "按回车键继续..."
                ;;
            4)
                refresh_warp_ip
                read -p "按回车键继续..."
                ;;
            5)
                if [[ ! -f "$WARP_CONF" ]]; then
                    print_warn "请先安装 WARP 解锁。"
                elif [[ "$(jq -r '.auto_check // false' "$WARP_CONF")" == "true" ]]; then
                    remove_warp_timer
                    print_ok "已关闭每小时自动检测。"
                else
                    install_warp_timer
                    print_ok "已开启每小时自动检测送中与自愈。"
                fi
                read -p "按回车键继续..."
                ;;
            6)
                show_logs
                read -p "按回车键继续..."
                ;;
            7)
                read -p "确定要彻底卸载 warp-google-unlock 吗？[y/N]: " c_ans
                if [[ "$c_ans" == "y" || "$c_ans" == "Y" ]]; then
                    uninstall_all
                fi
                read -p "按回车键继续..."
                ;;
            0)
                exit 0
                ;;
            *)
                print_err "无效选项，请重新输入"
                sleep 1
                ;;
        esac
    done
}

# 支持定时任务 / CLI 直接调用，也支持交互菜单
case "${1:-}" in
    install-tun)
        [[ "${2:-}" == "--with-ai" ]] && export WARP_INCLUDE_AI="true" || export WARP_INCLUDE_AI="false"
        setup_and_enable_warp "tun"
        ;;
    install-proxy)
        [[ "${2:-}" == "--with-ai" ]] && export WARP_INCLUDE_AI="true" || export WARP_INCLUDE_AI="false"
        setup_and_enable_warp "proxy"
        ;;
    auto-check)
        auto_check_warp
        ;;
    refresh)
        refresh_warp_ip
        ;;
    status)
        show_status
        ;;
    check)
        check_warp_health 0
        ;;
    logs)
        show_logs
        ;;
    uninstall)
        uninstall_all
        ;;
    *)
        show_menu
        ;;
esac
