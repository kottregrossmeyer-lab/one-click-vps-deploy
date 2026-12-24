#!/bin/bash
# 新VPS一键部署脚本:交互式配置 -> 建用户 -> 装sing-box -> 证书(HY2自签/LE;VLESS免证书) -> 防火墙 -> SSH加固 -> 吐分享链接
# 支持协议: Hysteria2(UDP+端口跳跃) / VLESS+Reality(TCP免证书);支持 Debian/Ubuntu(apt+ufw) 与 RHEL系 Alma/Rocky(dnf+firewalld)
set -euo pipefail

[[ $EUID -ne 0 ]] && { echo "请用 root 运行" >&2; exit 1; }


command -v flock >/dev/null || { echo "需要 util-linux (flock)" >&2; exit 1; }
exec 9>/run/pixl-node.lock
flock -n 9 || { echo "已有 node 任务正在运行，请稍后再试。" >&2; exit 1; }
WORK=$(mktemp -d /tmp/pixl-node.XXXXXXXX)
trap 'rm -rf -- "$WORK"' EXIT

if [[ -e /etc/sing-box/config.json && ${PIXL_REPLACE:-0} != 1 ]]; then
  echo "已检测到 sing-box 配置。为保留已有节点，停止重复部署。手动重装可指定 PIXL_REPLACE=1。" >&2; exit 1
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 颜色(用 $'...' 存真实 ESC, 让 read -p 和 echo -e 都能正确显示)
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
MAGENTA=$'\033[0;35m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
NC=$'\033[0m'

# ========== 发行版检测 ==========
# ⚠️ 末尾的 || true 不能删: Debian 的 /etc/os-release **没有 ID_LIKE 这行**, grep 返回 1,
# 在 set -e + pipefail 下赋值失败 → 脚本**一个字都不打就退出**(2026-10-29 实测: Debian 12 全军覆没)。
# 同理, 任何"允许取不到值"的 命令替换 | 管道 都必须带 || true。
OS_ID=$(grep -E '^ID=' /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' | head -1 || true)
OS_LIKE=$(grep -E '^ID_LIKE=' /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' | head -1 || true)
if [[ -z "$OS_ID" ]]; then
    echo "!! 读不到 /etc/os-release 的 ID 字段, 无法识别发行版" >&2
    echo "   需要 Debian/Ubuntu 系或 RHEL 系(带 systemd 与包管理器)的新一点系统" >&2
    exit 1
fi
case "$OS_ID" in
    debian|ubuntu) OS_FAMILY="debian"; ADMIN_GROUP="sudo" ;;
    rhel|almalinux|rocky|ol|centos|fedora) OS_FAMILY="rhel"; ADMIN_GROUP="wheel" ;;
    *)
        # ID 不在名单里 → 按 ID_LIKE 归族(2026-09-28)。RHEL 衍生版(os-release 里 ID_LIKE="rhel fedora",
        # 如 openEuler/anoli/alinux)以前会被直接判"不支持", 但它们跟 RHEL 9 系没区别 —— 放行。
        case " ${OS_LIKE} " in
            *" debian "*|*" ubuntu "*) OS_FAMILY="debian"; ADMIN_GROUP="sudo" ;;
            *" rhel "*|*" fedora "*|*" centos "*) OS_FAMILY="rhel"; ADMIN_GROUP="wheel" ;;
            *)
                echo "不支持的系统: ${OS_ID:-未知} (ID_LIKE=${OS_LIKE:-无})" >&2
                echo "  支持: Debian/Ubuntu 系 与 RHEL 系(含 ID_LIKE 声明 rhel/fedora 的衍生版, 如 openEuler)。" >&2
                exit 1 ;;
        esac
        echo -e "${YELLOW}>> 注意: ${OS_ID} 不在已验证列表, 按 ID_LIKE(\"${OS_LIKE}\") 当作 ${OS_FAMILY} 系继续 —— 遇到问题请自行排查${NC}"
        ;;
esac
echo -e "${CYAN}>> 系统: ${OS_ID} (${OS_FAMILY} 系)${NC}"

# 网络抖一下、镜像临时 5xx，重试几次再放弃。次数用尽才把失败交回去。
retry_cmd() {
    local tries="$1" i=1
    shift
    while true; do
        if "$@"; then return 0; fi
        if [[ "$i" -ge "$tries" ]]; then return 1; fi
        echo "!! 没成功，$((i*3)) 秒后重试 (${i}/${tries})"
        sleep $((i*3))
        i=$((i+1))
    done
}

# DNS 兜底(2026-12-18): 新开机云镜像偶发 resolv.conf 只有 8.8.8.8/8.8.4.4 且解析超时 →
# dnf 报 "Could not resolve host: mirrors.rockylinux.org" 直接退出。解析失败时临时补公共 DNS 再试。
ensure_dns() {
    local host="$1" i ns ok=0
    for i in 1 2 3; do
        if getent hosts "$host" >/dev/null 2>&1 || getent ahostsv4 "$host" >/dev/null 2>&1; then ok=1; break; fi
        sleep 2
    done
    [ "$ok" = "1" ] && return 0
    echo ">> DNS 解析 $host 失败, 临时补公共 DNS (223.5.5.5 / 119.29.29.29 / 1.1.1.1) 重试..."
    for ns in 223.5.5.5 119.29.29.29 1.1.1.1; do
        grep -qE "^[[:space:]]*nameserver[[:space:]]+${ns}([[:space:]]|$)" /etc/resolv.conf 2>/dev/null || echo "nameserver $ns" >> /etc/resolv.conf
    done
    for i in 1 2 3 4 5; do
        if getent hosts "$host" >/dev/null 2>&1 || getent ahostsv4 "$host" >/dev/null 2>&1; then
            echo ">> DNS 已恢复 (能解析 $host)"; return 0
        fi
        sleep 2
    done
    echo "!! DNS 仍解析不了 $host (检查 /etc/resolv.conf / 网络)" >&2
    return 1
}

# 镜像上按架构放的静态程序。系统源没有、或者装起来很慢时用这个，不跟发行版走。
fetch_url() {
    local url="$1" dest="$2" i=1
    while [[ $i -le 3 ]]; do
        rm -f "${dest}.part"
        if curl -fSL --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 120 -o "${dest}.part" "$url" \
           && [[ -s "${dest}.part" ]]; then
            mv -f "${dest}.part" "$dest"
            return 0
        fi
        rm -f "${dest}.part"
        echo "!! 下载没完成，再试 ($i/3)"
        sleep $((i*2))
        i=$((i+1))
    done
    return 1
}
ensure_jq() {
    command -v jq >/dev/null 2>&1 && return 0
    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) echo "!! 没有 jq，也不认识这个架构: $(uname -m)" >&2; return 1 ;;
    esac
    echo ">> 系统里没有 jq，从镜像拿静态版 (${arch})"
    fetch_url "https://mirror.pixl.xin/bundle/tools/jq-linux-${arch}" "$WORK"/jq.bin || return 1
    install -m 755 "$WORK"/jq.bin /usr/local/bin/jq
    rm -f "$WORK"/jq.bin
    command -v jq >/dev/null 2>&1
}
issue_le() {
    local src home=/root/.acme.sh
    echo -e "${GREEN}>> 从镜像安装 acme.sh 申请证书（不依赖系统里的 certbot）${NC}"
    rm -rf "$WORK"/acme.sh-src "$WORK"/acme.sh.tar.gz
    mkdir -p "$WORK"/acme.sh-src
    fetch_url "https://mirror.pixl.xin/bundle/tools/acme.sh.tar.gz" "$WORK"/acme.sh.tar.gz || return 1
    tar tzf "$WORK"/acme.sh.tar.gz >/dev/null 2>&1 || return 1
    tar xzf "$WORK"/acme.sh.tar.gz -C "$WORK"/acme.sh-src --no-same-owner || return 1
    src=$(find "$WORK"/acme.sh-src -name acme.sh -type f | head -1 || true)
    [[ -n "$src" ]] || return 1
    # --install 只在当前目录找 acme.sh，必须先进入解压目录
    ( cd "$(dirname "$src")" && ./acme.sh --install --home "$home" --accountemail "$LE_EMAIL" ) || return 1
    mkdir -p "/etc/letsencrypt/live/$NODE_HOST"
    "$home/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
    "$home/acme.sh" --issue --standalone -d "$NODE_HOST" --server letsencrypt || return 1
    "$home/acme.sh" --install-cert -d "$NODE_HOST" \
        --fullchain-file "/etc/letsencrypt/live/$NODE_HOST/fullchain.pem" \
        --key-file "/etc/letsencrypt/live/$NODE_HOST/privkey.pem" \
        --reloadcmd "systemctl try-restart sing-box"
}

# ========== 交互式配置 ==========
echo -e "${CYAN}${BOLD}========================================${NC}"
echo -e "${CYAN}${BOLD}   sing-box 一键部署脚本 (HY2 / VLESS)${NC}"
echo -e "${CYAN}${BOLD}========================================${NC}"
echo ""
echo "[提示] 较老的系统(如 Debian 9 / Ubuntu 18 / CentOS 7-8 等已 EOL 的发行版)可能在装包阶段报错 —— 多为软件源已下线所致, 请自行排查; 建议 Debian 11+ / Ubuntu 20.04+ / RHEL 9 系。"

read -p "创建新用户? (${YELLOW}y=创建, 回车=跳过${NC}): " CREATE_USER
CREATE_USER=${CREATE_USER:-N}
NEW_USER=""
if [[ "$CREATE_USER" =~ ^[Yy]$ ]]; then
    while [[ -z "$NEW_USER" ]]; do
        read -p "用户名: " NEW_USER
        NEW_USER=$(echo "$NEW_USER" | xargs)
        if [[ -z "$NEW_USER" ]]; then
            echo "用户名不能为空" >&2
        elif ! [[ "$NEW_USER" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
            echo "用户名格式不正确(小写字母/数字/-_开头)" >&2
            NEW_USER=""
        fi
    done
    while true; do
        read -sp "新用户密码: " NEW_PASSWORD
        echo ""
        [[ -n "$NEW_PASSWORD" ]] && break
        echo "密码不能为空"
    done
fi

echo ""
echo -e "协议 (${YELLOW}回车=hy2, 2=vless${NC}):"
echo "  hy2   = Hysteria2 (UDP + 端口跳跃)"
echo "  vless = VLESS + Reality (TCP 免证书)"
read -p "> " PROTO
PROTO=${PROTO:-1}
case "${PROTO,,}" in
    hy2|hysteria|hysteria2) PROTO=1 ;;
    vless|reality) PROTO=2 ;;
esac

# 端口输入辅助函数: 校验数字/范围/占用, 非法或占用自动重输
port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tulnp 2>/dev/null | grep -qE "[:.]${port}( |$)"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tulnp 2>/dev/null | grep -qE "[:.]${port}( |$)"
    else
        return 1   # 无法检测, 放行
    fi
}
port_in_use_desc() {
    local port="$1" line="" name="" pid=""
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tulnp 2>/dev/null | grep -E "[:.]${port}( |$)" | head -1 || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tulnp 2>/dev/null | grep -E "[:.]${port}( |$)" | head -1 || true)
    fi
    if [ -n "$line" ]; then
        name=$(printf '%s' "$line" | sed -n 's/.*users:(("\([^"]*\)".*/\1/p')
        pid=$(printf '%s' "$line" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')
        if [ -n "$name" ] && [ -n "$pid" ]; then printf '%s(pid=%s)' "$name" "$pid"; return 0; fi
        if [ -n "$name" ]; then printf '%s' "$name"; return 0; fi
    fi
    printf '占用进程未知(用 root 跑 ss -tulnp | grep ":%s")' "$port"
}
input_port() {
    local prompt="$1" default="$2"
    local -n out="$3"
    local min="${4:-0}"
    local val
    while true; do
        read -p "$prompt (${YELLOW}回车=$default${NC}): " val
        val=${val:-$default}
        if [[ ! "$val" =~ ^[0-9]+$ ]]; then
            echo "  [X] 端口必须是数字, 收到的是: '$val'" >&2
            if [[ ! -t 0 ]]; then echo "  [X] 非交互运行(面板/管道)无法重新询问, 请检查面板填的端口" >&2; exit 1; fi
            echo "  重新输入" >&2
            continue
        fi
        if (( val < 1 || val > 65535 )); then
            echo "  [X] 端口必须在 1-65535 之间, 收到: $val" >&2
            if [[ ! -t 0 ]]; then echo "  [X] 非交互运行(面板/管道)无法重新询问, 请检查面板填的端口" >&2; exit 1; fi
            continue
        fi
        if (( val < min )); then
            echo "  [X] 端口不能小于 $min, 收到: $val" >&2
            if [[ ! -t 0 ]]; then echo "  [X] 非交互运行(面板/管道)无法重新询问, 请检查面板填的端口" >&2; exit 1; fi
            continue
        fi
        if port_in_use "$val"; then
            echo "  [X] 端口 $val 已被占用: $(port_in_use_desc "$val")" >&2
            if [[ ! -t 0 ]]; then
                echo "  [X] 非交互运行(面板/管道)无法重新询问 —— 请在面板把端口换成空闲端口后重试" >&2
                echo "  (查占用: ss -tulnp | grep ':${val} '; 停掉占用服务或换端口)" >&2
                exit 1
            fi
            echo "  请换一个端口 (查占用: ss -tulnp | grep ':${val} '; 停掉占用服务或换端口)" >&2
            continue
        fi
        out=$val
        return 0
    done
}

# ── 节点名自动检测国家(2026-09-28) ──
# 🔴 教训(09-28 当天就被用户抓到): **单一数据源不可信** —— 实测 `ifconfig.co` 把一台日本 IP 判成
# "United States"(同一台机器上 ip-api 和 ipinfo 都判 JP)。所以改成**三个源各给国家码, 取多数**。
# 名字优先用"与胜出码一致"的那份英文名, 拿不到就用国家码本身(如 JP)。
# 任何一个源超时/返回垃圾都只是少一票; **三票全挂则回退 node** —— 绝不退出脚本。
detect_country_name() {
    local a b c ca cb cc code nm
    a=$(curl -s -m 6 "http://ip-api.com/json/?fields=country,countryCode" 2>/dev/null) || a=""
    b=$(curl -s -m 6 https://ipinfo.io/country 2>/dev/null) || b=""
    c=$(curl -s -m 6 https://ifconfig.co/country-iso 2>/dev/null) || c=""
    ca=$(printf '%s' "$a" | sed -n 's/.*"countryCode"[[:space:]]*:[[:space:]]*"\([A-Za-z][A-Za-z]\)".*/\1/p' | tr 'a-z' 'A-Z')
    cb=$(printf '%s' "$b" | tr -d '\r\n[:space:]' | tr 'a-z' 'A-Z')
    cc=$(printf '%s' "$c" | tr -d '\r\n[:space:]' | tr 'a-z' 'A-Z')
    case "$cb" in [A-Z][A-Z]) ;; *) cb="" ;; esac
    case "$cc" in [A-Z][A-Z]) ;; *) cc="" ;; esac
    # 三票取多数; 无多数(或不足三票)时按 ip-api > ipinfo > ifconfig 取第一个有效的
    if   [[ -n "$ca" && ( "$ca" == "$cb" || "$ca" == "$cc" ) ]]; then code="$ca"
    elif [[ -n "$cb" && "$cb" == "$cc" ]]; then code="$cb"
    else code="${ca:-${cb:-$cc}}"; fi
    [[ -n "$code" ]] || { printf ''; return 0; }
    # 英文名: 只有当 ip-api 的码就是胜出码时才用它的名字, 否则退回用国家码
    nm=$(printf '%s' "$a" | sed -n 's/.*"country"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    [[ "$ca" == "$code" ]] || nm="$code"
    [[ -n "$nm" ]] || nm="$code"
    nm=$(printf '%s' "$nm" | tr -d '\r\n' | tr -s ' ' | sed 's/^ *//; s/ *$//')
    case "$nm" in
        ''|*[!A-Za-z\ .-]*) printf ''; return 0 ;;   # 含非白名单字符 → 视为不可信, 丢弃
    esac
    [ "${#nm}" -gt 40 ] && { printf ''; return 0; }
    printf '%s' "$nm"
}


# 端口提示按协议区分: HY2 问监听+跳跃结束两个口; VLESS 只问监听
if [[ "$PROTO" == "2" ]]; then
    input_port "VLESS 监听端口" 443 LISTEN_PORT ""
else
    input_port "Hysteria2 监听端口" 20001 LISTEN_PORT ""
    input_port "端口跳跃结束端口" 35000 PORT_END "$LISTEN_PORT"
fi

if [[ "$PROTO" == "2" ]]; then
    NODE_UUID=$(cat /proc/sys/kernel/random/uuid)
    echo "已生成 VLESS UUID: $NODE_UUID"
    read -p "Reality 目标网站 (${YELLOW}回车=www.microsoft.com${NC}): " REALITY_TARGET
    REALITY_TARGET=${REALITY_TARGET:-www.microsoft.com}
    REALITY_SID=$(openssl rand -hex 4)
    echo "已生成 Reality short_id: $REALITY_SID"
else
    read -p "节点密码 (${YELLOW}回车=自动生成${NC}): " NODE_PASSWORD
    if [[ -z "$NODE_PASSWORD" ]]; then
        NODE_PASSWORD=$(openssl rand -base64 16 | tr -d "=+/" | cut -c1-16)
        echo "已生成节点密码"
    fi
    read -p "混淆密码 (${YELLOW}回车=自动生成${NC}): " OBFS_PASSWORD
    if [[ -z "$OBFS_PASSWORD" ]]; then
        OBFS_PASSWORD=$(openssl rand -base64 16 | tr -d "=+/" | cut -c1-16)
        echo "已生成混淆密码"
    fi
fi

read -p "节点名称 (${YELLOW}回车=自动检测国家${NC}): " NODE_NAME
if [[ -z "$NODE_NAME" ]]; then
    # 回车 = 自动检测国家(英文名); 查不到就静默回退 node, 不影响后续任何步骤
    NODE_NAME=$(detect_country_name)
    if [[ -n "$NODE_NAME" ]]; then
        echo "已自动检测到地区: ${GREEN}${NODE_NAME}${NC}"
    else
        echo "未检测到地区(网络不通/接口不可用), 沿用默认名: node"
    fi
fi
NODE_NAME=${NODE_NAME:-node}
mkdir -p /etc/sing-box /var/backups

# Back up only application files that this installer owns. Never remove a system directory.
snap=$(mktemp -d /var/backups/pixl-sing-box.XXXXXXXX)
paths=(/usr/bin/sing-box /etc/systemd/system/sing-box.service /etc/sing-box/{node_name,reality_pub,port_range,node_host,self.crt,self.key,config.json})
for p in "${paths[@]}"; do
  if [[ -e "$p" || -L "$p" ]]; then mkdir -p "$snap$(dirname "$p")"; cp -a "$p" "$snap$p"; fi
done
active=0; systemctl is-active --quiet sing-box && active=1
enabled=0; systemctl is-enabled --quiet sing-box && enabled=1
restore_app() {
  local rc=$?
  trap - EXIT
  set +e
  if ((rc)); then
    echo "部署失败，恢复 sing-box 配置。备份 $snap" >&2
    ((active)) || systemctl stop sing-box
    ((enabled)) || systemctl disable sing-box
    for p in "${paths[@]}"; do
      if [[ -e "$snap$p" || -L "$snap$p" ]]; then
        cp -a --remove-destination "$snap$p" "$p" || echo "请手动恢复 $p" >&2
      else
        rm -f -- "$p"
      fi
    done
    systemctl daemon-reload
    ((active)) && systemctl restart sing-box
    :
  fi
  rm -rf -- "$WORK"
  exit "$rc"
}
trap restore_app EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo "部署前备份 $snap"
echo "$NODE_NAME" > /etc/sing-box/node_name 2>/dev/null || true   # 落盘: 便于以后改名/其它脚本复用

# ========== 连接地址 ==========
SERVER_IP=$(curl -s -m 5 -4 ifconfig.me 2>/dev/null || curl -s -m 5 -4 ipinfo.io/ip 2>/dev/null || hostname -I | awk '{print $1}')

CERT_MODE="none"
if [[ "$PROTO" == "2" ]]; then
    # VLESS Reality 免证书,只需连接地址
    read -p "节点地址 (${YELLOW}回车=自动检测 $SERVER_IP, 可用域名${NC}): " NODE_HOST
    NODE_HOST=${NODE_HOST:-$SERVER_IP}
else
    echo ""
    echo -e "连接方式 (${YELLOW}回车=ip直连, 2=域名${NC}):"
    echo "  ip    = IP 直连 (自签证书, 客户端导入自动跳过校验)"
    echo "  域名  = 自动申请 LE 真证书 (需域名已解析到本机)"
    read -p "> " CONNECT_MODE
    CONNECT_MODE=${CONNECT_MODE:-1}
    case "${CONNECT_MODE,,}" in
        ip|iplink|直连) CONNECT_MODE=1 ;;
        域名|domain|dns) CONNECT_MODE=2 ;;
    esac

    CERT_MODE="self"
    if [[ "$CONNECT_MODE" == "2" ]]; then
        read -p "域名 (如 node.notebase.cn): " NODE_HOST
        NODE_HOST=$(echo "$NODE_HOST" | xargs)
        [[ -n "$NODE_HOST" ]] || { echo "域名不能为空" >&2; exit 1; }

        if [[ "$NODE_HOST" =~ ^[0-9.]+$ || "$NODE_HOST" =~ ^[0-9a-fA-F:]+$ ]]; then
            echo "!! 输入的是 IP,按 IP 直连处理(自签证书)"
            CERT_MODE="self"
        else
            [[ "$NODE_HOST" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]] || { echo "域名格式不正确" >&2; exit 1; }
            CERT_MODE="le"

            echo -e "${RED}⚠️  请先将 ${NODE_HOST} 的 A 记录指向本机 IP: ${SERVER_IP}${NC}"
            # || true: getent 解析不到时返回非 0, pipefail 下会直接静默退出(下面本来就要处理"解析不到")
            RESOLVED=$(getent hosts "$NODE_HOST" 2>/dev/null | awk '{print $1}' | head -1 || true)
            if [[ -n "$RESOLVED" && "$RESOLVED" != "$SERVER_IP" ]]; then
                echo -e "${RED}⚠️  警告: ${NODE_HOST} 当前解析到 ${RESOLVED},与本机 ${SERVER_IP} 不一致,证书申请会失败${NC}"
                read -p "继续? (${YELLOW}回车=否, y=强续${NC}): " FORCE
                FORCE=${FORCE:-N}
                [[ "$FORCE" =~ ^[Yy]$ ]] || { echo "已取消"; exit 1; }
            elif [[ -z "$RESOLVED" ]]; then
                echo -e "${RED}⚠️  警告: ${NODE_HOST} 当前解析不到任何地址,证书申请会失败${NC}"
                read -p "继续? (${YELLOW}回车=否, y=强续${NC}): " FORCE
                FORCE=${FORCE:-N}
                [[ "$FORCE" =~ ^[Yy]$ ]] || { echo "已取消"; exit 1; }
            else
echo -e "${GREEN}>> 域名已指向本机,可申请证书${NC}"
            fi

            read -p "LE 邮箱 (${YELLOW}回车=admin@$NODE_HOST${NC}): " LE_EMAIL
            LE_EMAIL=${LE_EMAIL:-"admin@$NODE_HOST"}
        fi
    else
        read -p "节点地址 (${YELLOW}回车=自动检测 $SERVER_IP${NC}): " NODE_HOST
        NODE_HOST=${NODE_HOST:-$SERVER_IP}
    fi
fi

# 证书路径(仅HY2需要)
if [[ "$CERT_MODE" == "le" ]]; then
    CERT_PATH="/etc/letsencrypt/live/$NODE_HOST/fullchain.pem"
    KEY_PATH="/etc/letsencrypt/live/$NODE_HOST/privkey.pem"
elif [[ "$CERT_MODE" == "self" ]]; then
    CERT_PATH="/etc/sing-box/self.crt"
    KEY_PATH="/etc/sing-box/self.key"
fi

# ========== SSH 登录方式选择(仅创建用户时需要) ==========
SSH_MODE=""
PUB_KEY=""
if [[ "$CREATE_USER" =~ ^[Yy]$ ]]; then
echo ""
echo -e "SSH 方式 (${YELLOW}回车=密码, 2=密钥${NC}):"
echo "  密码  = 禁止 root, 普通用户密码登录"
echo "  密钥  = 粘贴公钥, 仅密钥登录 (更安全)"
read -p "> " SSH_MODE
SSH_MODE=${SSH_MODE:-1}
case "${SSH_MODE,,}" in
    密码|pass|password) SSH_MODE=1 ;;
    密钥|key|pubkey) SSH_MODE=2 ;;
esac

if [[ "$SSH_MODE" == "2" ]]; then
    while [[ -z "$PUB_KEY" ]]; do
        read -p "粘贴 SSH 公钥 (ssh-ed25519/ssh-rsa 开头): " PUB_KEY
        PUB_KEY=$(echo "$PUB_KEY" | xargs)
        if [[ -n "$PUB_KEY" ]] && ! [[ "$PUB_KEY" =~ ^(ssh-ed25519|ssh-rsa|ssh-dss|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519|sk-ecdsa-sha2-nistp256) ]]; then
            echo "公钥格式不正确,请重新粘贴" >&2
            PUB_KEY=""
        fi
    done
echo -e "${GREEN}>> 已记录公钥${NC}"
    fi
else
    echo ">> 未创建用户,跳过 SSH 配置"
fi

echo ""
echo -e "${CYAN}========================================${NC}"
echo -e "${CYAN}${BOLD}  配置确认：${NC}"
echo -e "${CYAN}  系统: $OS_ID ($OS_FAMILY 系)${NC}"
echo -e "${CYAN}  协议: $([ "$PROTO" = "2" ] && echo "VLESS+Reality (TCP)" || echo "Hysteria2 (UDP+端口跳跃)")${NC}"
echo -e "${CYAN}  用户名: $([ -n "$NEW_USER" ] && echo "$NEW_USER" || echo "(未创建新用户)")${NC}"
echo -e "${CYAN}  监听端口: $LISTEN_PORT${NC}"
if [[ "$PROTO" == "2" ]]; then
    echo -e "${CYAN}  节点地址: $NODE_HOST${NC}"
    echo -e "${CYAN}  UUID: $NODE_UUID${NC}"
    echo -e "${CYAN}  Reality目标: $REALITY_TARGET / short_id: $REALITY_SID${NC}"
else
    echo -e "${CYAN}  端口跳跃: $LISTEN_PORT-$PORT_END${NC}"
    echo -e "${CYAN}  连接方式: $([ "$CERT_MODE" = "le" ] && echo "域名($NODE_HOST,申请LE证书)" || echo "IP直连($NODE_HOST,自签证书)")${NC}"
    echo -e "${CYAN}  节点密码: 已设置${NC}"
    echo -e "${CYAN}  混淆密码: 已设置${NC}"
fi
echo -e "${CYAN}  节点名称: $NODE_NAME${NC}"
echo -e "${CYAN}  SSH 方式: $([ -n "$SSH_MODE" ] && ([ "$SSH_MODE" = "2" ] && echo "密钥登录(已记录公钥)" || echo "密码登录") || echo "跳过(未创建用户)")${NC}"
echo -e "${CYAN}========================================${NC}"
read -p "确认? (${YELLOW}回车=继续, n=取消${NC}): " CONFIRM
CONFIRM=${CONFIRM:-Y}
[[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "已取消"; exit 1; }

# ========== 1. 创建用户 ==========
echo -e "${CYAN}===== 1. 创建新用户 =====${NC}"
USER_CREATED=0
if [[ "$CREATE_USER" =~ ^[Yy]$ ]]; then
    if ! id "$NEW_USER" &>/dev/null; then
        useradd -m -s /bin/bash "$NEW_USER"
        echo "$NEW_USER:${NEW_PASSWORD}" | chpasswd
        echo -e "${GREEN}>> 已创建用户 $NEW_USER${NC}"
    else
        echo -e "${GREEN}>> 用户 $NEW_USER 已存在,跳过创建${NC}"
    fi
    USER_CREATED=1
else
    echo ">> 跳过创建用户 (回车选择)"
fi

# ========== 2. 安装必要软件 ==========
echo -e "${CYAN}===== 2. 安装必要软件 =====${NC}"

# 自动加 swap(小内存<1G + 无swap + 磁盘够时, 防 dnf/apt makecache OOM)
ensure_swap() {
    local mem_mb disk_free_mb
    mem_mb=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}')
    # 已有 swap 或内存足够就跳过
    swapon --show 2>/dev/null | grep -q swap && return 0
    [ -n "$mem_mb" ] && [ "$mem_mb" -ge 1024 ] && return 0
    # 磁盘剩余不足 1.5G 就不建
    disk_free_mb=$(df -m / 2>/dev/null | awk 'NR==2{print $4}')
    [ -n "$disk_free_mb" ] && [ "$disk_free_mb" -lt 1536 ] && { echo ">> 磁盘剩余不足, 跳过加 swap"; return 0; }
    echo ">> 内存 ${mem_mb}MB 且无 swap, 创建 1G swapfile 防安装 OOM..."
    dd if=/dev/zero of=/swapfile bs=1M count=1024 2>/dev/null || return 1
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null 2>&1 || { rm -f /swapfile; return 1; }
    swapon /swapfile >/dev/null 2>&1 || { rm -f /swapfile; return 1; }
    # 写 fstab(幂等, 已存在不重复)
    grep -q "^/swapfile " /etc/fstab 2>/dev/null || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    echo ">> 已启用 swap"
    return 0
}
# 加 swap 失败不能把整个安装带走（小磁盘、dd 被拒都很常见）
ensure_swap || echo ">> 加 swap 失败，继续安装"

# 等包管理器锁释放(OpenWrt 风格: 最多 N 秒, 超时才优雅停/最后手段 kill)
wait_pkg_lock() {
    local max_wait="$1" waited=0 lock_paths="$2"
echo -e "${GREEN}>> 等待包管理器锁释放 (最多 ${max_wait}s)...${NC}"
    while [[ $waited -lt $max_wait ]]; do
        if ! fuser $lock_paths 2>/dev/null; then
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    echo "包管理器仍在运行，未强制终止。请等待系统更新完成后重试。" >&2
    return 1
}

if [[ "$OS_FAMILY" == "debian" ]]; then
    wait_pkg_lock 120 "/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock"
    dpkg --configure -a 2>/dev/null || true
    export DEBIAN_FRONTEND=noninteractive
    # 一条 backports 没有 Release 文件时，apt-get update 会整次失败（Debian 11 在阿里云上就是这样）。
    # 先关掉 backports。还不行再改成归档源。需要的包都在主源里。
    relax_apt_sources() {
        local f
        shopt -s nullglob
        for f in /etc/apt/sources.list /etc/apt/sources.list.d/*; do
            [ -f "$f" ] || continue
            sed -i -E '/backports/s/^(deb(-src)?)[[:space:]]/# \1 /' "$f"
            sed -i -E '/^[[:space:]]*Suites:/s/[[:space:]]+[A-Za-z0-9.+-]*-backports//g' "$f"
        done
        shopt -u nullglob
    }
    relax_apt_sources
    if [[ "$OS_ID" == "ubuntu" ]]; then ensure_dns archive.ubuntu.com || true; else ensure_dns deb.debian.org || true; fi
    APT_COMMON=(-qq -o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
    if ! retry_cmd 3 apt-get update "${APT_COMMON[@]}"; then
        codename=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
        if [[ "$OS_ID" == "debian" && -n "$codename" ]]; then
            echo ">> 主源也更新失败，改用 archive.debian.org"
            printf 'deb http://archive.debian.org/debian %s main contrib non-free\ndeb http://archive.debian.org/debian-security %s-security main contrib non-free\n' "$codename" "$codename" > /etc/apt/sources.list
            retry_cmd 3 apt-get -o Acquire::Check-Valid-Until=false update "${APT_COMMON[@]}"
        else
            exit 1
        fi
    fi
    # 已有的包不升级。Debian 11 的安全源经常 404，一升级 openssl/sudo 就把整次安装拖死。
    deb_need=()
    command -v sudo >/dev/null 2>&1 || deb_need+=(sudo)
    command -v ufw >/dev/null 2>&1 || deb_need+=(ufw)
    command -v openssl >/dev/null 2>&1 || deb_need+=(openssl)
    if [[ ${#deb_need[@]} -gt 0 ]]; then
        echo ">> 只装缺少的包: ${deb_need[*]}"
        if ! retry_cmd 3 apt-get install -y -o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 "${deb_need[@]}"; then
            codename=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
            if [[ "$OS_ID" == "debian" && -n "$codename" ]]; then
                echo ">> 安装包 404 了，改用 archive.debian.org 再装"
                printf 'deb http://archive.debian.org/debian %s main contrib non-free\ndeb http://archive.debian.org/debian-security %s-security main contrib non-free\n' "$codename" "$codename" > /etc/apt/sources.list
                retry_cmd 3 apt-get -o Acquire::Check-Valid-Until=false update "${APT_COMMON[@]}"
                retry_cmd 3 apt-get -o Acquire::Check-Valid-Until=false install -y -o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 "${deb_need[@]}"
            else
                exit 1
            fi
        fi
    else
        echo ">> sudo、ufw、openssl 都已存在，跳过，避免去升已经下架的旧包"
    fi
    ensure_jq
else
    wait_pkg_lock 120 "/var/lib/dnf/*.lock"
    ensure_dns mirrors.rockylinux.org || true
    # 首次 dnf 元数据下载慢, 预缓存(一次性代价, 之后安装快)
echo -e "${GREEN}>> 首次刷新 dnf 仓库元数据 (视网速需 1-3 分钟, 请稍候)...${NC}"
    if ! retry_cmd 3 timeout 300 dnf -y makecache >/dev/null 2>&1; then
        echo ">> dnf 元数据刷新失败, 补公共 DNS 后重试一次..."
        for ns in 223.5.5.5 119.29.29.29 1.1.1.1; do
            grep -qE "^[[:space:]]*nameserver[[:space:]]+${ns}([[:space:]]|$)" /etc/resolv.conf 2>/dev/null || echo "nameserver $ns" >> /etc/resolv.conf
        done
        if ! retry_cmd 3 timeout 300 dnf -y makecache; then
            echo -e "${RED}[X] dnf 元数据刷新失败: 多为 DNS 解析失败/网络不通/软件源不可用${NC}" >&2
            echo "    检查: cat /etc/resolv.conf; getent hosts mirrors.rockylinux.org; 然后重跑本脚本" >&2
            exit 1
        fi
    fi
    retry_cmd 3 dnf install -y epel-release
    # EL9 启用 CRB 以满足部分 EPEL 包依赖(config-manager 缺失时忽略)
    dnf config-manager --set-enabled crb 2>/dev/null || true
    timeout 180 dnf -y makecache >/dev/null 2>&1 || true
    # openssl 已有就不装(避免升级导致 sshd OpenSSL 版本不匹配而锁死)
    command -v openssl >/dev/null 2>&1 || retry_cmd 3 dnf install -y openssl
    retry_cmd 3 dnf install -y sudo
    ensure_jq
    # 保险: 若 sshd 因 OpenSSL 版本不匹配无法启动, 自动重装 openssh-server(防止 root 被锁死)
    if ! systemctl is-active --quiet sshd; then
        systemctl start sshd 2>/dev/null || true
        if ! systemctl is-active --quiet sshd && journalctl -u sshd -n 10 --no-pager 2>/dev/null | grep -q "OpenSSL version mismatch"; then
            echo ">> sshd OpenSSL 版本不匹配, 重装 openssh-server..."
            dnf reinstall -y openssh-server
            systemctl enable --now sshd
        fi
    fi
fi

# ========== 3. 配置免密 sudo(仅创建用户时) ==========
if [[ "$USER_CREATED" == "1" ]]; then
echo -e "${CYAN}===== 3. $NEW_USER 加入 ${ADMIN_GROUP} 组 + 免密 =====${NC}"
    usermod -aG "$ADMIN_GROUP" "$NEW_USER"
    echo "$NEW_USER ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/$NEW_USER"
    chmod 440 "/etc/sudoers.d/$NEW_USER"
    visudo -cf "/etc/sudoers.d/$NEW_USER"
fi

# ========== 4. 配置命令别名(ip 原生彩色,不依赖 grc) ==========
echo -e "${CYAN}===== 4. 配置 ip 彩色别名 =====${NC}"
GRC_ALIASES="alias ip='ip -c'"

for user_home in /root "/home/$NEW_USER"; do
  BASHRC="$user_home/.bashrc"
  if [[ -f "$BASHRC" ]] && ! grep -q "alias ip='ip -c'" "$BASHRC"; then
    echo "" >> "$BASHRC"
    echo "$GRC_ALIASES" >> "$BASHRC"
echo -e "${GREEN}>> 已写入 $BASHRC${NC}"
  fi
done

# ========== 5. 写入用户 SSH 公钥(密钥登录且创建用户时) ==========
if [[ "$SSH_MODE" == "2" && "$USER_CREATED" == "1" ]]; then
echo -e "${CYAN}===== 5. 写入 SSH 公钥给 $NEW_USER =====${NC}"
  mkdir -p "/home/$NEW_USER/.ssh"
  echo "$PUB_KEY" > "/home/$NEW_USER/.ssh/authorized_keys"
  chown -R "$NEW_USER:$NEW_USER" "/home/$NEW_USER/.ssh"
  chmod 700 "/home/$NEW_USER/.ssh"
  chmod 600 "/home/$NEW_USER/.ssh/authorized_keys"
echo -e "${GREEN}>> SSH 公钥已写入 $NEW_USER${NC}"
fi

# ========== 6. 部署 sing-box ==========
echo -e "${CYAN}===== 6. 部署 sing-box =====${NC}"
mkdir -p /etc/sing-box
if [[ "$OS_FAMILY" == "rhel" ]]; then
echo -e "${GREEN}>> RHEL 在线安装 sing-box ...${NC}"
    case "$(uname -m)" in
        x86_64) SB_ARCH="amd64" ;;
        aarch64) SB_ARCH="arm64" ;;
        *) echo "不支持的架构: $(uname -m)" >&2; exit 1 ;;
    esac
    # 优先从 hk 自家域名拉(国内快);GitHub 兜底
    # ⚠️ sing-box 版本来源(2026-09-28 血泪): RHEL 系从这里拉 mirror 的
    # bundle/singbox/sing-box-linux-<arch>.tar.gz; Debian 系用下面 else 分支的**包内 bin/sing-box**
    # —— 升级时【两处都要换】, 否则两个发行版系跑的不是一个版本。
    # 教训: 包内 1.13.19 的 Reality **服务端**是坏的 —— 客户端连它一律
    # "REALITY: processed invalid connection"(客户端表现为 timeout/EOF), 同一份配置换 1.14 立刻正常。
    # 已升 1.14.2。
    fetch_sb() {
        local url="$1" tmp="$WORK"/sing-box.tar.gz.part
        rm -f "$tmp"
        curl -fSL --retry 2 --retry-delay 2 --connect-timeout 20 --max-time 180 -o "$tmp" "$url" \
          && tar tzf "$tmp" >/dev/null 2>&1 \
          && mv -f "$tmp" "$WORK"/sing-box.tar.gz
    }
    sb_ok=0
    for i in 1 2 3; do
        if fetch_sb "https://mirror.pixl.xin/bundle/singbox/sing-box-linux-${SB_ARCH}.tar.gz"; then sb_ok=1; break; fi
        echo "!! sing-box 镜像第 ${i} 次没下完整"
        sleep $((i*2))
    done
    if [[ $sb_ok -ne 1 ]]; then
echo -e "${GREEN}>> 镜像失败，改从 GitHub 下载 ...${NC}"
        SB_VERSION=$(curl -fsSL --retry 2 --connect-timeout 15 --max-time 30 https://api.github.com/repos/SagerNet/sing-box/releases/latest | jq -r .tag_name || true)
        SB_VER=${SB_VERSION#v}
        if [[ -n "${SB_VERSION:-}" && "$SB_VERSION" != "null" ]]; then
            fetch_sb "https://github.com/SagerNet/sing-box/releases/download/${SB_VERSION}/sing-box-${SB_VER}-linux-${SB_ARCH}.tar.gz" \
              || fetch_sb "https://github.com/SagerNet/sing-box/releases/download/${SB_VERSION}/sing-box-${SB_VER}-linux-${SB_ARCH}-glibc.tar.gz" \
              || true
        fi
    fi
    if ! tar tzf "$WORK"/sing-box.tar.gz >/dev/null 2>&1; then
        echo "!! sing-box 安装包下载失败（镜像和 GitHub 都没有拿到完整包）" >&2
        exit 1
    fi
    tar xzf "$WORK"/sing-box.tar.gz -C "$WORK" --no-same-owner
    # hk 包内层直接是 sing-box 二进制;GitHub 包带版本目录,find 兜底
    SBIN=$(find "$WORK" -maxdepth 3 -name sing-box -type f 2>/dev/null | head -1 || true)
    [[ -n "$SBIN" ]] || { echo "!! 未找到 sing-box 二进制" >&2; exit 1; }
    install -m 755 "$SBIN" /usr/bin/sing-box
    rm -f "$WORK"/sing-box.tar.gz
else
    install -m 755 "$SCRIPT_DIR/bin/sing-box" /usr/bin/sing-box
fi

# VLESS Reality 密钥对 + 记录连接地址
if [[ "$PROTO" == "2" ]]; then
echo -e "${GREEN}>> 生成 Reality 密钥对 ...${NC}"
    KEYPAIR=$(sing-box generate reality-keypair)
    REALITY_PRV=$(echo "$KEYPAIR" | awk '/PrivateKey/{print $2}')
    REALITY_PUB=$(echo "$KEYPAIR" | awk '/PublicKey/{print $2}')
    echo "$REALITY_PUB" > /etc/sing-box/reality_pub
else
    echo "${LISTEN_PORT}-${PORT_END}" > /etc/sing-box/port_range
fi
echo "$NODE_HOST" > /etc/sing-box/node_host

# ========== 6.5 提前放行 80 端口(LE 证书申请前) ==========
# 修复: 证书申请(certbot standalone, 80端口)在第7步, 防火墙配置在第10-12步, 顺序在后。
# 全新机器 ufw/firewalld 未启用时无影响; 但已部署过的机器上 ufw/firewalld 已启用,
# 80 未放行 → LE CA 从外网连 http://<域名>/.well-known/acme-challenge/ 超时
# ("Timeout during connect (likely firewall problem)"), 证书申请失败被迫回退自签。
# 这里在申请前先放行 80, 后续步骤10-12 再 allow 一次(幂等, 无害)。
if [[ "$CERT_MODE" == "le" ]]; then
    if [[ "$OS_FAMILY" == "debian" ]] && command -v ufw >/dev/null 2>&1; then
        ufw allow 80/tcp >/dev/null 2>&1 || true
    elif [[ "$OS_FAMILY" == "rhel" ]] && command -v firewall-cmd >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port=80/tcp >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
fi

# ========== 7. 配置证书(HY2需要;VLESS免) ==========
echo -e "${CYAN}===== 7. 配置证书 =====${NC}"
if [[ "$CERT_MODE" == "none" ]]; then
echo -e "${GREEN}>> VLESS Reality 免证书${NC}"
elif [[ "$CERT_MODE" == "le" ]]; then
    if port_in_use 80; then
        echo -e "${RED}!! 80 端口已被占用: $(port_in_use_desc 80)${NC}"
        echo -e "${RED}!! 申请 LE 证书(HTTP-01)需要独占 80, 本次直接用自签证书(链接自动带 insecure=1, 照常能用);${NC}"
        echo -e "${RED}!! 想要真证书: 先停掉占用 80 的服务(ss -tulnp | grep ':80 ')后重跑本脚本${NC}"
        CERT_MODE="self"
        CERT_PATH="/etc/sing-box/self.crt"
        KEY_PATH="/etc/sing-box/self.key"
    else
echo -e "${GREEN}>> 正在申请 Let's Encrypt 证书 ($NODE_HOST) ...${NC}"
    le_ok=0
    if issue_le; then
        le_ok=1
    else
        echo ">> 镜像里的 acme.sh 没申请到，再试系统源的 certbot"
        if [[ "$OS_FAMILY" == "debian" ]]; then apt-get install -y certbot || true; else dnf install -y certbot || true; fi
        if command -v certbot >/dev/null 2>&1 && certbot certonly --standalone --non-interactive --agree-tos -m "$LE_EMAIL" \
            -d "$NODE_HOST" --deploy-hook "systemctl try-restart sing-box"; then
            le_ok=1
        fi
    fi
    if [[ "$le_ok" == "1" ]]; then
echo -e "${GREEN}>> LE 证书已颁发: $NODE_HOST${NC}"
    else
        echo -e "${RED}!! LE 证书申请失败,回退自签证书(客户端导入链接自动跳过证书校验)${NC}"
        echo -e "${RED}!! 若失败原因为 80 端口连不上,除系统防火墙(ufw/firewalld)外,请确认云服务商安全组已放行 80/tcp 入站(证书申请通过后仅续期时需要)${NC}"
        CERT_MODE="self"
        CERT_PATH="/etc/sing-box/self.crt"
        KEY_PATH="/etc/sing-box/self.key"
    fi
    fi
fi
if [[ "$CERT_MODE" == "self" ]]; then
    if [[ "$NODE_HOST" =~ ^[0-9.]+$ || "$NODE_HOST" =~ ^[0-9a-fA-F:]+$ ]]; then
        SAN="IP:$NODE_HOST"
    else
        SAN="DNS:$NODE_HOST"
    fi
echo -e "${GREEN}>> 生成自签证书 ($SAN, 3650天) ...${NC}"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "$KEY_PATH" -out "$CERT_PATH" \
        -subj "/CN=$NODE_HOST" -addext "subjectAltName=$SAN"
fi

# ========== 8. 修改并部署 sing-box 配置 ==========
echo -e "${CYAN}===== 8. 修改并部署 sing-box 配置 =====${NC}"
if [[ "$PROTO" == "2" ]]; then
    cp "$SCRIPT_DIR/sing-box/config-vless.json" /etc/sing-box/config.json
    TMP_CONFIG=$(mktemp)
    jq --arg lp "$LISTEN_PORT" --arg uid "$NODE_UUID" --arg sn "$REALITY_TARGET" \
       --arg pk "$REALITY_PRV" --arg sid "$REALITY_SID" \
       '(.inbounds[0].listen_port) = ($lp | tonumber)
        | (.inbounds[0].users[0].uuid) = $uid
        | (.inbounds[0].tls.server_name) = $sn
        | (.inbounds[0].tls.reality.handshake.server) = $sn
        | (.inbounds[0].tls.reality.private_key) = $pk
        | (.inbounds[0].tls.reality.short_id[0]) = $sid' \
       /etc/sing-box/config.json > "$TMP_CONFIG"
    mv "$TMP_CONFIG" /etc/sing-box/config.json
else
    cp "$SCRIPT_DIR/sing-box/config.json" /etc/sing-box/config.json
    TMP_CONFIG=$(mktemp)
    jq --arg lp "$LISTEN_PORT" \
       --arg np "$NODE_PASSWORD" \
       --arg op "$OBFS_PASSWORD" \
       --arg sn "$NODE_HOST" \
       --arg cert "$CERT_PATH" \
       --arg key "$KEY_PATH" \
       '(.inbounds[0].listen_port) = ($lp | tonumber)
        | (.inbounds[0].users[0].password) = $np
        | (.inbounds[0].obfs.password) = $op
        | (.inbounds[0].tls.server_name) = $sn
        | (.inbounds[0].tls.certificate_path) = $cert
        | (.inbounds[0].tls.key_path) = $key' \
       /etc/sing-box/config.json > "$TMP_CONFIG"
    mv "$TMP_CONFIG" /etc/sing-box/config.json
fi

# ========== 9. 部署 systemd service 并启动 ==========
echo -e "${CYAN}===== 9. 部署 systemd service 并启动 =====${NC}"
chmod 600 /etc/sing-box/config.json
/usr/bin/sing-box check -c /etc/sing-box/config.json || exit 1
cp "$SCRIPT_DIR/systemd/sing-box.service" /etc/systemd/system/sing-box.service
systemctl daemon-reload
systemctl enable sing-box
sb_up=0
for i in 1 2 3; do
  systemctl restart sing-box || true
  sleep 2
  if systemctl is-active --quiet sing-box; then sb_up=1; break; fi
  echo "!! sing-box 还没起来，再试一次 ($i/3)"
done
if [[ "$sb_up" -ne 1 ]]; then
  echo "!! sing-box 启动失败，日志如下：" >&2
  journalctl -u sing-box -n 30 --no-pager
  exit 1
fi
echo -e "${GREEN}>> sing-box 已启动${NC}"

trap 'rm -rf -- "$WORK"' EXIT
# ========== 10-12. 配置防火墙 ==========
# 🔴 SSH 端口绝不能写死 22(2026-10-29 血泪: 一台 SSH 在 3791 的机器, ufw 启用后
# 新连接全部被拒 —— 只放行了 22, 当场把自己和用户锁在门外, 只能走云控制台 VNC 救)。
# 探测顺序: 当前 SSH 连接的服务器端口(最准) → sshd 实际监听端口 → sshd_config → 22
detect_ssh_port() {
    local p=""
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        p=$(awk '{print $4}' <<< "$SSH_CONNECTION" || true)
    fi
    if [[ -z "$p" ]]; then
        p=$(ss -tlnp 2>/dev/null | awk '/sshd/ {n=split($4,a,":"); print a[n]; exit}' || true)
    fi
    if [[ -z "$p" ]]; then
        p=$(grep -rhE '^[[:space:]]*Port[[:space:]]+[0-9]+' \
              /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null \
            | awk '{print $2; exit}' || true)
    fi
    [[ "$p" =~ ^[0-9]+$ ]] || p=22
    printf '%s' "$p"
}
SSH_PORT=$(detect_ssh_port)

if [[ "$OS_FAMILY" == "debian" ]]; then
echo -e "${CYAN}===== 10. 配置 ufw 端口 =====${NC}"
    ufw allow "${SSH_PORT}/tcp"
echo -e "${GREEN}>> 已放行 SSH 端口 ${SSH_PORT}/tcp (防锁死)${NC}"
    if [[ "$PROTO" == "2" ]]; then
        ufw allow "${LISTEN_PORT}/tcp"
    else
        ufw allow "${LISTEN_PORT}:${PORT_END}/udp"
        if [[ "$CERT_MODE" == "le" ]]; then
            ufw allow 80/tcp   # certbot http-01 续期需要
        fi

echo -e "${CYAN}===== 11. 写入 NAT 端口跳跃规则 =====${NC}"
        BEFORE_RULES=/etc/ufw/before.rules
        if [[ -f "$BEFORE_RULES" ]]; then
          sed -i '/^\*nat$/,/^COMMIT$/d' "$BEFORE_RULES"
        fi
        TMP=$(mktemp)
        cat << NAT_EOF > "$TMP"
*nat
:PREROUTING ACCEPT [0:0]
-A PREROUTING -p udp --dport ${LISTEN_PORT}:${PORT_END} -j REDIRECT --to-ports ${LISTEN_PORT}
COMMIT
NAT_EOF
        if [[ -f "$BEFORE_RULES" ]]; then
          cat "$TMP" "$BEFORE_RULES" > "${BEFORE_RULES}.new"
          mv "${BEFORE_RULES}.new" "$BEFORE_RULES"
        else
          cat "$TMP" "$SCRIPT_DIR/ufw/before.rules.orig" > "$BEFORE_RULES"
        fi
        rm -f "$TMP"
    fi
echo -e "${CYAN}===== 12. 启用 ufw =====${NC}"
    ufw --force enable
    ufw reload
else
echo -e "${CYAN}===== 10. 配置 firewalld =====${NC}"
    if ! systemctl is-active --quiet firewalld; then
        dnf install -y firewalld
        systemctl enable --now firewalld
    fi
    firewall-cmd --permanent --add-service=ssh   # 兜底防锁死(标准 22)
    firewall-cmd --permanent --add-port="${SSH_PORT}/tcp"   # 非 22 端口的 SSH 也要放行
    if [[ "$PROTO" == "2" ]]; then
        firewall-cmd --permanent --add-port="${LISTEN_PORT}/tcp"
    else
        # 清掉旧的 UDP 端口跳跃规则(重跑换端口时避免残留指向旧口)
        for old_rule in $(firewall-cmd --permanent --list-forward-ports 2>/dev/null | grep "proto=udp"); do
            firewall-cmd --permanent --remove-forward-port="$old_rule" >/dev/null 2>&1 || true
        done
        firewall-cmd --permanent --add-masquerade
        firewall-cmd --permanent --add-forward-port="port=${LISTEN_PORT}-${PORT_END}:proto=udp:toport=${LISTEN_PORT}"
        firewall-cmd --permanent --add-port="${LISTEN_PORT}-${PORT_END}/udp"
        firewall-cmd --permanent --add-port="${LISTEN_PORT}/udp"
        if [[ "$CERT_MODE" == "le" ]]; then
            firewall-cmd --permanent --add-port=80/tcp
        fi
    fi
    firewall-cmd --reload
fi

# ========== 13. SSH 安全加固(仅创建用户时) ==========
# 不能在脚本还没跑完时重启 sshd。面板每隔几秒用 root 重新连上来读日志，
# 立刻禁止 root 会把这次连接踢掉，网页就显示密码错误，脚本也跟着断。
# 云厂商的 sshd_config.d（例如 50-cloud-init.conf）常常先写了
# PasswordAuthentication no，主配置里再改 yes 也不生效。
# 所以等本脚本退出 20 秒后，再写一个排在最前面的 drop-in 并 reload。
if [[ "$USER_CREATED" == "1" ]]; then
echo -e "${CYAN}===== 13. SSH 安全加固 =====${NC}"
LOCK_PID=$$
if [[ "$SSH_MODE" == "2" ]]; then LOCK_PW=no; else LOCK_PW=yes; fi
LOCK_SCRIPT=$(mktemp /run/pixl-ssh.XXXXXXXX)
cat > "$LOCK_SCRIPT" << EOF
#!/bin/bash
rm -f "\$0"
while kill -0 $LOCK_PID 2>/dev/null; do sleep 2; done
sleep 20
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-hy2-lock.conf << 'CNF'
PermitRootLogin no
PasswordAuthentication $LOCK_PW
KbdInteractiveAuthentication $LOCK_PW
PubkeyAuthentication yes
CNF
if sshd -t 2>/dev/null || /usr/sbin/sshd -t 2>/dev/null; then
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || service ssh reload 2>/dev/null || true
fi
EOF
chmod 700 "$LOCK_SCRIPT"
if command -v setsid >/dev/null 2>&1; then
  setsid nohup bash "$LOCK_SCRIPT" 9>&- >/dev/null 2>&1 &
else
  nohup bash "$LOCK_SCRIPT" 9>&- >/dev/null 2>&1 &
fi
disown 2>/dev/null || true
if [[ "$SSH_MODE" == "2" ]]; then
  echo -e "${GREEN}>> SSH 加固排在脚本结束 20 秒后：禁止 root，只允许密钥登录${NC}"
else
  echo -e "${GREEN}>> SSH 加固排在脚本结束 20 秒后：禁止 root，请改用新用户 $NEW_USER 密码登录${NC}"
fi
echo "   现在不会踢掉当前连接，脚本可以跑完。"
else
    echo ">> 跳过 SSH 加固 (未创建新用户, 保持原 SSH 访问)"
fi

# ========== 14. 生成分享链接 ==========
echo -e "${CYAN}===== 14. 生成分享链接 =====${NC}"
chmod +x "$SCRIPT_DIR/get_link.sh"
SHARE_LINK=$("$SCRIPT_DIR/get_link.sh" "$NODE_NAME")
# 落盘: 关掉窗口 / 重启(/tmp 被清) 之后还能找回节点链接(2026-10-29 用户问)
#   - /etc/sing-box/share_link  = 本次生成的链接原文
#   - /usr/local/bin/get-link   = 从 /etc/sing-box 重新生成链接的工具
install -m 755 "$SCRIPT_DIR/get_link.sh" /usr/local/bin/get-link 2>/dev/null || true
printf '%s\n' "$SHARE_LINK" > /etc/sing-box/share_link 2>/dev/null || true
chmod 600 /etc/sing-box/share_link 2>/dev/null || true
echo ""
echo -e "${CYAN}${BOLD}========================================${NC}"
echo -e "${GREEN}${BOLD}        ✓ 节点部署完成 ✓${NC}"
echo -e "${CYAN}${BOLD}========================================${NC}"
echo ""
echo -e "  ${GREEN}📥 分享链接 ${YELLOW}(填入客户端, 自动识别协议)${NC}:"
echo -e "    ${MAGENTA}${BOLD}${SHARE_LINK}${NC}"
echo ""
echo -e "  ${YELLOW}以后忘了/关了窗口:${NC} cat /etc/sing-box/share_link   ${YELLOW}或${NC} get-link \"\$(cat /etc/sing-box/node_name)\""
echo ""

echo ""
echo -e "${CYAN}===== 部署完成 =====${NC}"
if [[ "$USER_CREATED" == "1" ]]; then
    echo "已设置新用户密码"
fi
echo "sing-box 状态: $(systemctl is-active sing-box)"
if [[ "$OS_FAMILY" == "debian" ]]; then
    echo "ufw 状态: $(ufw status | head -1)"
else
    echo "firewalld 状态: $(systemctl is-active firewalld)"
fi

# ========== 15. (SERVER_IP 已在连接地址处检测) ==========
SERVER_IP=${SERVER_IP:-$(curl -s -m 5 -4 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')}

# ========== 16. 询问是否生成订阅链接 ==========
echo ""
read -p "生成订阅链接? (${YELLOW}回车=是, n=否${NC}): " GEN_SUB
GEN_SUB=${GEN_SUB:-Y}

if [[ "$GEN_SUB" =~ ^[Yy]$ ]]; then
echo -e "${GREEN}>> 正在拉取并执行订阅配置脚本...${NC}"
  # 先清掉残留(旧文件/目录都会让 curl 写失败报 23)
  rm -rf "$WORK"/setup.sh
  if curl -fsSL --retry 3 --connect-timeout 12 --max-time 90 -o "$WORK"/setup.sh https://mirror.pixl.xin/download/setup.sh; then
    # setup.sh 只认位置参数 $1(不读 SUB_LINK 环境变量),按前缀自动识别协议
    # ⚠️ 本脚本开头已校验 EUID=0, 这里**不要再套 sudo**: 精简系统/root 直登的机器上
    # 可能根本没装 sudo, 套了会以 "sudo: command not found" 断在这一步(setup.sh 自己会处理权限)。
    if [[ -n "$SHARE_LINK" ]]; then
      SUB_LINK="$SHARE_LINK" bash "$WORK"/setup.sh
    else
      bash "$WORK"/setup.sh
    fi
  else
    echo "!! 节点已启动，但订阅脚本下载失败。请单独重试订阅转换。" >&2
    exit 1
  fi
fi

echo -e "${YELLOW}${BOLD}⚠️  SSH 访问提醒:${NC}"
if [[ "$USER_CREATED" == "0" ]]; then
    echo -e "${YELLOW}⚠️  未创建新用户,请用 root 或已有用户登录${NC}"
elif [[ "$SSH_MODE" == "2" ]]; then
    echo -e "${YELLOW}⚠️  密码登录已关闭,请先测试密钥登录: ssh ${NEW_USER}@${SERVER_IP}${NC}"
else
    echo -e "${YELLOW}⚠️  root 已禁止登录,请用新用户密码登录: ssh ${NEW_USER}@${SERVER_IP}${NC}"
fi
echo -e "${YELLOW}⚠️  确认能正常登录后再关闭当前会话，避免被锁在门外${NC}"
