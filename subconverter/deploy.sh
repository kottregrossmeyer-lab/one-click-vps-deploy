#!/usr/bin/env bash
# ============================================================
#  订阅转换服务 · 一键部署脚本  v5.1 (Python, 零依赖)
#  支持 Debian/Ubuntu (apt) 与 RedHat/CentOS/Rocky/Alma (yum/dnf)
#  交互式流程:
#    1) 选择节点类型: 回车/1=仅 VLESS  2=仅 Hysteria2  3=双节点
#       (也可直接传链接跳过本步: bash deploy.sh 'vless://...' ['hysteria2://...']
#        或 SUB_LINK/SUB_LINK2 环境变量, 自动识别协议类型)
#    2) 选择访问方式:
#       1=域名+HTTP-01(正式证书,需开80)  2=公网IP(HTTP+HTTPS双端点)
#       3=域名+DNS-01(正式证书,不用开80,需交互添加TXT记录)
#    3) 选择 HTTPS 端口(默认51200), 交互确认 HTTP 端口
#    4) 自动生成随机 base64 路径(防扫描)
#    5) 安装依赖(仅 nginx, Python3 系统自带) → 签发证书 → 部署
#    6) 打印 HTTP+HTTPS 双订阅地址
#  用法:  sudo bash deploy.sh
#  配套:  server.py (本脚本同目录)
# ============================================================

set -euo pipefail
export PATH="/usr/local/bin:/usr/local/sbin:$PATH"

# 颜色($'...' 存真实 ESC, read -p / echo -e 都能用)
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
MAGENTA=$'\033[0;35m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
NC=$'\033[0m'

if [ "$(id -u)" -ne 0 ]; then
  echo "[X] 请用 root 运行:  sudo bash deploy.sh"
  echo "    (系统里没有 sudo 的话: su - 切到 root 后重跑本脚本)"
  exit 1
fi


command -v flock >/dev/null || { echo "需要 util-linux (flock)" >&2; exit 1; }
exec 8>/run/pixl-subscription.lock
flock -n 8 || { echo "已有 subscription 任务正在运行，请稍后再试。" >&2; exit 1; }
WORK=$(mktemp -d /tmp/pixl-subscription.XXXXXXXX)
trap 'rm -rf -- "$WORK"' EXIT

if [[ -e /etc/nginx/conf.d/subscription.conf && ${PIXL_REPLACE:-0} != 1 ]]; then
 echo "已有订阅服务，本次未覆盖。确认更换地址后可手动指定 PIXL_REPLACE=1。" >&2
 exit 1
fi
APP_DIR=/opt/subconverter
SRV_PORT=31001       # 后端内部端口(仅 127.0.0.1)
WEB_PORT=51200       # 对外 HTTPS 端口(可交互修改, 默认避开 443 网站冲突)
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---------- 0. 包管理器检测 ----------
detect_pm() {
  if   command -v apt-get >/dev/null 2>&1; then PM=apt;  PM_INSTALL="apt-get install -y"; PM_UPDATE="apt-get update -y"
  elif command -v dnf    >/dev/null 2>&1; then PM=dnf;  PM_INSTALL="dnf install -y";      PM_UPDATE="dnf check-update -y"
  elif command -v yum    >/dev/null 2>&1; then PM=yum;  PM_INSTALL="yum install -y";      PM_UPDATE="yum check-update -y"
  else echo "[X] 无法识别包管理器 (需要 apt/dnf/yum 之一)"; exit 1; fi
}
detect_pm

# 进度输出走 stderr (无缓冲, 不会因 SSH 管道卡住不显示)
log_progress() { echo "$*" >&2; }

# ── 端口占用诊断(2026-12-14): 端口被占时给清楚的一句话 + 谁占的 + 怎么解 ──
port_listen_line() {   # 输出 tcp 监听该端口的那行(无则返回 1)
  local p="$1" line=""
  line=$(ss -tlnp 2>/dev/null | grep -E "[:.]${p}[[:space:]]" | head -1 || true)
  [ -n "$line" ] && { printf '%s' "$line"; return 0; }
  return 1
}
port_owner_desc() {
  local p="$1" line="" name="" pid=""
  line=$(port_listen_line "$p" || true)
  if [ -n "$line" ]; then
    name=$(printf '%s' "$line" | sed -n 's/.*users:(("\([^"]*\)".*/\1/p')
    pid=$(printf '%s' "$line" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')
    if [ -n "$name" ] && [ -n "$pid" ]; then printf '%s(pid=%s)' "$name" "$pid"; return 0; fi
    if [ -n "$name" ]; then printf '%s' "$name"; return 0; fi
  fi
  printf '占用进程未知(用 root 跑 ss -tlnp | grep ":%s")' "$p"
}
port_conflict_msg() {
  local p="$1" owner
  owner=$(port_owner_desc "$p")
  echo -e "${RED}[X] 端口 ${p}/tcp 已被占用: ${owner}${NC}" >&2
  echo -e "    请先停掉占用 ${p} 的服务或换一个端口, 再重跑本脚本。查占用: ss -tlnp | grep ':${p} '" >&2
}

# Debian 11 这类已过期系统，阿里云安全源的 deb 会 404。安装失败时整份换成归档源再试一次。
use_debian_archive() {
  [ "$PM" = "apt" ] || return 1
  # 安全源的 deb 404 时，不要改去国外归档站（国内云主机上 apt update 会停很久）。
  # 主源一般还在，把安全源注释掉再装主源里的版本。
  log_progress "      >> 安全源的包装不上，关掉安全源，改用主源里的版本"
  local f
  shopt -s nullglob
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*; do
    [ -f "$f" ] || continue
    sed -i -E '/debian-security|[[:space:]][a-z]+-security[[:space:]]/s/^(deb(-src)?)[[:space:]]/# \1 /' "$f"
  done
  shopt -u nullglob
  apt-get update -qq || return 1
}

# ---------- 包安装 (去 >/dev/null, 输出可见, 超时600s) ----------
pkg_install() {
  local pkgs="$1" n=0 holder rc PMOPTS=""
  local _archive_tried=0
  if [ "$PM" = "apt" ]; then
    PMOPTS="-o Acquire::Retries=2 -o Acquire::http::Timeout=45 -o Acquire::https::Timeout=45"
  else
    PMOPTS="--setopt=timeout=45 --setopt=retries=2"
  fi
  # 预检: 所有包都已安装则直接返回
  _all_ok=1
  for _pkg in $pkgs; do
    case "$_pkg" in
      nginx)   [ -x /usr/sbin/nginx ] || [ -x /usr/bin/nginx ] || { _all_ok=0; break; } ;;
      certbot) [ -x /usr/bin/certbot ] || [ -x /usr/local/bin/certbot ] || { _all_ok=0; break; } ;;
      *)       command -v "$_pkg" >/dev/null 2>&1 || { _all_ok=0; break; } ;;
    esac
  done
  if [ "$_all_ok" = "1" ]; then
    log_progress "      $pkgs 已安装, 跳过"; return 0
  fi

  # 上一轮如果卡在 archive.debian.org 的 update 上，锁会一直不放，后面就会报找不到 nginx。
  if pgrep -f 'Acquire::Check-Valid-Until=false update' >/dev/null 2>&1; then
    log_progress "      >> 停掉上次没结束的软件源更新"
    pkill -f 'Acquire::Check-Valid-Until=false update' || true
    sleep 1
  fi
  if [ -f /etc/apt/sources.list ] && grep -q 'archive.debian.org' /etc/apt/sources.list; then
    codename=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
    if [ -n "$codename" ]; then
      mirror=http://deb.debian.org/debian
      if curl -fsS --max-time 2 http://100.100.100.200/latest/meta-data/instance-id >/dev/null 2>&1; then
        mirror=http://mirrors.cloud.aliyuncs.com/debian
      fi
      log_progress "      >> 软件源被改到了国外归档站，改回主源（不含已下架的安全源）"
      printf 'deb %s/ %s main contrib non-free\ndeb %s/ %s-updates main contrib non-free\n' "$mirror" "$codename" "$mirror" "$codename" > /etc/apt/sources.list
      apt-get update -qq || true
    fi
  fi

  local wait_s=0
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1; do
    if ((wait_s>=180)); then echo "包管理器锁等待超时，请稍后重试" >&2; return 1; fi
    sleep 2
    wait_s=$((wait_s+2))
  done
  log_progress "      (下载+安装中, 视网速可能需要1-10分钟...)"
  while [ "$n" -lt 8 ]; do
    n=$((n+1))
    rc=0; timeout 600 $PM_INSTALL $PMOPTS $pkgs </dev/null || rc=$?
    # 安装后直接检查二进制是否存在 (不用 command -v, sudo PATH 可能不含 sbin)
    PKG_OK=1
    for _pkg in $pkgs; do
      _bin="$_pkg"
      # nginx 在 Debian 装在 /usr/sbin, command -v 受 sudo PATH 影响可能找不到
      [ "$_pkg" = "nginx" ] && { [ -x /usr/sbin/nginx ] || [ -x /usr/bin/nginx ]; } && continue
      [ "$_pkg" = "certbot" ] && { [ -x /usr/bin/certbot ] || [ -x /usr/local/bin/certbot ]; } && continue
      command -v "$_pkg" >/dev/null 2>&1 || { PKG_OK=0; break; }
    done
    if [ "$PKG_OK" = "1" ]; then
      log_progress "      $pkgs 安装完成"
      # 恢复之前暂停的服务
      :
      return 0
    fi
    if [ "$rc" -eq 124 ]; then
      log_progress "[X] 包管理器安装超时: $pkgs (镜像源不可达或网络差)"
      log_progress "   解决: 手动 apt-get update / dnf makecache 后重跑"
      return 1
    fi
    holder=$(pgrep -af "unattended-upgrade|apt-get|dpkg|dnf|yum" 2>/dev/null | grep -v "$$" | head -1 | cut -c1-90)
    if [ -z "$holder" ]; then
      if [ "${_archive_tried:-0}" = "0" ] && use_debian_archive; then
        _archive_tried=1
        log_progress "      >> 已关掉坏掉的安全源，再装一次"
        continue
      fi
      log_progress "[X] 安装失败: $pkgs (非锁占用, 多为软件源错误或包不可用)"
      log_progress "   解决: 手动 apt-get update / dnf makecache 看具体报错"
      return 1
    fi
    log_progress "   (包管理器被占用: ${holder}, 等锁 $n/8 ...)"
    sleep 10
  done
  log_progress "[X] 安装失败: $pkgs (锁持续被占用)"
  return 1
}

# ---------- certbot 辅助 ----------
certbot_ge_53() {
  local cb v major minor
  cb=$(command -v certbot 2>/dev/null || true)
  [ -x "$cb" ] || cb=/usr/local/bin/certbot
  [ -x "$cb" ] || return 1
  v=$("$cb" --version 2>/dev/null | awk '{print $2}')
  [ -n "$v" ] || return 1
  major="${v%%.*}"; minor="${v#*.}"; minor="${minor%%.*}"
  [ "$major" -gt 5 ] || { [ "$major" -eq 5 ] && [ "$minor" -ge 3 ]; }
}
install_certbot_pip() {
  local PY=python3
  # certbot 5.x 需要 Python>=3.10; RHEL 默认 3.9, 先补装 python3.11
  if [ "$PM" = "dnf" ] || [ "$PM" = "yum" ]; then
    if ! command -v python3.11 >/dev/null 2>&1; then
      log_progress "      (安装 python3.11, certbot 5.x 需要 Python>=3.10...)"
      timeout 180 $PM_INSTALL python3.11 python3.11-pip </dev/null || true
    fi
    command -v python3.11 >/dev/null 2>&1 && PY=python3.11
  fi
  # Ubuntu python3<3.10(如 20.04=3.8)时, 需要额外 python3.11 才能装 certbot 5.x
  if [ "$PM" = "apt" ]; then
    if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)' >/dev/null 2>&1; then
      if ! command -v python3.11 >/dev/null 2>&1 && [ ! -x /opt/python3.11/bin/python3.11 ]; then
        log_progress "      (Ubuntu python3 过旧, 尝试 deadsnakes PPA 装 python3.11...)"
        timeout 180 $PM_INSTALL software-properties-common </dev/null || true
        timeout 120 add-apt-repository -y ppa:deadsnakes/ppa </dev/null || true
        timeout 180 $PM_UPDATE </dev/null || true
        timeout 180 $PM_INSTALL python3.11 python3.11-venv python3.11-distutils </dev/null || true
      fi
      if command -v python3.11 >/dev/null 2>&1; then
        PY=python3.11
      elif [ ! -x /opt/python3.11/bin/python3.11 ]; then
        log_progress "      (deadsnakes 不可用, 下载预编译 python3.11...)"
        timeout 120 $PM_INSTALL jq curl </dev/null || true
        local SB_VER SB_ASSET
        SB_VER=$(curl -fsSL --max-time 30 https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest 2>/dev/null | jq -r .tag_name 2>/dev/null)
        SB_ASSET=$(curl -fsSL --max-time 30 https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest 2>/dev/null | jq -r ".assets[].name" 2>/dev/null | grep -E "^cpython-3\.11\..*x86_64-unknown-linux-gnu-install_only\.tar\.gz$" | head -1)
        if [ -n "$SB_ASSET" ]; then
          curl -fSL --max-time 300 -o "$WORK"/py311.tgz "https://github.com/astral-sh/python-build-standalone/releases/download/$SB_VER/$SB_ASSET" 2>/dev/null || true
          mkdir -p /opt/python3.11 && tar xzf "$WORK"/py311.tgz -C /opt/python3.11 --strip-components=1 2>/dev/null || true
          rm -f "$WORK"/py311.tgz
        fi
        [ -x /opt/python3.11/bin/python3.11 ] && PY=/opt/python3.11/bin/python3.11
      fi
      # 清理 python3.8 的坏 certbot(版本不兼容会崩), 避免残留干扰
      if [ "$PY" != "python3" ]; then
        rm -f /usr/local/bin/certbot
        rm -rf /usr/local/lib/python3.8/dist-packages/certbot* /usr/local/lib/python3.8/dist-packages/acme* 2>/dev/null || true
      fi
    fi
  fi
  { command -v pip3 >/dev/null 2>&1 || { log_progress "      (安装 pip3...)"; timeout 120 $PM_INSTALL python3-pip </dev/null || true; }; } || true
  # 确保选中的解释器有 pip 模块(包名按解释器区分; Ubuntu 系统 python3 通常是 3.10/3.12, 够 certbot 5.x)
  if ! $PY -m pip --version >/dev/null 2>&1; then
    if [[ "$PY" == *python3.11* ]]; then
      timeout 120 $PM_INSTALL python3.11-pip </dev/null || true
      $PY -m ensurepip --upgrade >/dev/null 2>&1 || true   # deadsnakes/standalone 等无 pip 包时兜底
    else
      timeout 120 $PM_INSTALL python3-pip </dev/null || true
    fi
  fi
  # 逐个尝试: 清华优先(国内快), 各带/不带 --break-system-packages(兼容 Ubuntu 24.04 PEP668 外管环境 和 老 pip)
  timeout 90 $PY -m pip install --break-system-packages -q -i https://pypi.tuna.tsinghua.edu.cn/simple "certbot>=5.3" >/dev/null 2>&1 || \
  timeout 90 $PY -m pip install -q -i https://pypi.tuna.tsinghua.edu.cn/simple "certbot>=5.3" >/dev/null 2>&1 || \
  timeout 90 $PY -m pip install --break-system-packages -q -i https://pypi.org/simple "certbot>=5.3" >/dev/null 2>&1 || \
  timeout 90 $PY -m pip install -q -i https://pypi.org/simple "certbot>=5.3" >/dev/null 2>&1 || \
  timeout 90 $PY -m pip install --break-system-packages -q "certbot>=5.3" >/dev/null 2>&1 || true
  # pip 可能装了包但没生成 CLI 脚本(偶发), 校验/强制重装补脚本
  local cb="$(command -v certbot 2>/dev/null || true)"
  [ -x "$cb" ] || cb=/usr/local/bin/certbot
  if [ ! -x "$cb" ]; then
    log_progress "      (certbot 脚本未生成, force-reinstall 重试...)"
    timeout 120 $PY -m pip install --force-reinstall -q -i https://pypi.tuna.tsinghua.edu.cn/simple certbot >/dev/null 2>&1 || true
  fi
  # 预编译 python(绝对路径) 的 certbot 在它的 bin 下, 软链到 PATH
  if [[ "$PY" == /* ]] && [ -x "$(dirname "$PY")/certbot" ]; then
    ln -sf "$(dirname "$PY")/certbot" /usr/local/bin/certbot 2>/dev/null || true
  fi
  return 0
}
setup_renew_timer() {
  local cbin; cbin="$(command -v certbot)"
  tee /etc/systemd/system/certbot-renew.service >/dev/null <<EOF
[Unit]
Description=Renew Let's Encrypt short-lived certificates
[Service]
Type=oneshot
ExecStart=$cbin renew --quiet --deploy-hook "systemctl reload nginx"
EOF
  tee /etc/systemd/system/certbot-renew.timer >/dev/null <<EOF
[Unit]
Description=Twice-daily Let's Encrypt renewal
[Timer]
OnCalendar=*-*-* 03,15:23:00
RandomizedDelaySec=1800
Persistent=true
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now certbot-renew.timer >/dev/null 2>&1
}

# ============================================================
echo "======================================================"
echo "   订阅转换服务 · 一键部署   [包管理器: $PM]"
echo "======================================================"
echo "  [!] 建议先手动更新包管理器, 避免安装超时:"
echo "      Debian/Ubuntu:  sudo apt-get update"
echo "      RHEL/AlmaLinux: sudo dnf makecache"
echo "      首次运行如遇超时, 更新后重跑即可。"
echo ""

# ---------- 1. 节点类型 (参数/环境变量优先, 否则交互菜单) ----------
# 支持: bash deploy.sh 'vless://...' ['hysteria2://...']
#       或 SUB_LINK / SUB_LINK2 环境变量; 自动识别协议类型
is_vless_url() { [[ "$1" == vless://* ]]; }
is_hy2_url()   { [[ "$1" == hysteria2://* ]] || [[ "$1" == hy2://* ]]; }

# ---------- 选项4: 自动检测 /etc/sing-box/config.json 出分享链接 ----------
# 仅 singbox 客户端; 健壮性: 检测不到/缺 jq 只提示, 绝不 exit, 回菜单手动粘贴
auto_detect_links() {
  command -v jq >/dev/null 2>&1 || { echo -e "   ${YELLOW}[!]${NC} 未安装 jq, 无法自动检测, 请手动粘贴链接"; return 1; }

  local CONFIG=""
  for c in /etc/sing-box/config.json /etc/sing-box/*.json; do
    [ -f "$c" ] || continue
    if jq -e '.inbounds[] | select(.type=="hysteria2" or .type=="vless")' "$c" >/dev/null 2>&1; then
      CONFIG="$c"; break
    fi
  done
  [ -n "$CONFIG" ] || { echo -e "   ${YELLOW}[!]${NC} 在 /etc/sing-box/ 下未找到 hysteria2/vless 节点配置, 请手动粘贴链接"; return 1; }
  echo -e "   ${GREEN}[OK]${NC} 找到节点配置: $CONFIG"

  local NODE_HOST="$(cat /etc/sing-box/node_host 2>/dev/null || true)"

  # ---- Hysteria2 inbound ----
  local HY2_JSON
  HY2_JSON="$(jq -c '.inbounds[] | select(.type=="hysteria2")' "$CONFIG" 2>/dev/null | head -1 || true)"
  if [ -n "$HY2_JSON" ]; then
    local HPORT HPASS HSNI HALPN HOBFS HOBFSPASS PRANGE HPORT_PART
    HPORT=$(echo "$HY2_JSON" | jq -r '.listen_port' 2>/dev/null || echo "")
    HPASS=$(echo "$HY2_JSON" | jq -r '.users[0].password' 2>/dev/null || echo "")
    HSNI=$(echo "$HY2_JSON" | jq -r '.tls.server_name' 2>/dev/null || echo "")
    HALPN=$(echo "$HY2_JSON" | jq -r '.tls.alpn[0] // "h3"' 2>/dev/null || echo "h3")
    HOBFS=$(echo "$HY2_JSON" | jq -r '.obfs.type // empty' 2>/dev/null || echo "")
    HOBFSPASS=$(echo "$HY2_JSON" | jq -r '.obfs.password // empty' 2>/dev/null || echo "")
    # 端口跳跃: 优先 /etc/sing-box/port_range(hy2 安装时存, 红帽 firewalld 用), 其次 iptables 探测
    PRANGE="$(cat /etc/sing-box/port_range 2>/dev/null || true)"
    if [ -z "$PRANGE" ] && command -v iptables >/dev/null 2>&1; then
      PRANGE="$(iptables -t nat -L PREROUTING -n 2>/dev/null | grep -E "udp.*dpts:[0-9]+:[0-9]+.*redir ports ${HPORT}" | head -1 | grep -oE 'dpts:[0-9]+:[0-9]+' | head -1 | cut -d: -f2 || true)"
    fi
    HPORT_PART="${PRANGE:-$HPORT}"
    if [ -n "$HOBFS" ]; then
      RAW_HY2="hysteria2://${HPASS}@${NODE_HOST:-$HSNI}:${HPORT_PART}/?sni=${HSNI}&alpn=${HALPN}&obfs=${HOBFS}&obfs-password=${HOBFSPASS}#node"
    else
      RAW_HY2="hysteria2://${HPASS}@${NODE_HOST:-$HSNI}:${HPORT_PART}/?sni=${HSNI}&alpn=${HALPN}#node"
    fi
    echo -e "   ${GREEN}[OK]${NC} 自动检测到 Hysteria2 节点${PRANGE:+ (端口跳跃 $PRANGE)}"
  fi

  # ---- VLESS (Reality) inbound ----
  local VLESS_JSON
  VLESS_JSON="$(jq -c '.inbounds[] | select(.type=="vless")' "$CONFIG" 2>/dev/null | head -1 || true)"
  if [ -n "$VLESS_JSON" ]; then
    local VPORT VUUID VFLOW VSNI VSID VPUB
    VPORT=$(echo "$VLESS_JSON" | jq -r '.listen_port' 2>/dev/null || echo "")
    VUUID=$(echo "$VLESS_JSON" | jq -r '.users[0].uuid' 2>/dev/null || echo "")
    VFLOW=$(echo "$VLESS_JSON" | jq -r '.users[0].flow // "xtls-rprx-vision"' 2>/dev/null || echo "xtls-rprx-vision")
    VSNI=$(echo "$VLESS_JSON" | jq -r '.tls.server_name // .tls.reality.handshake.server // ""' 2>/dev/null || echo "")
    VSID=$(echo "$VLESS_JSON" | jq -r '.tls.reality.short_id[0] // .tls.reality.short_id // ""' 2>/dev/null || echo "")
    VPUB="$(cat /etc/sing-box/reality_pub 2>/dev/null || true)"
    if [ -n "$VPUB" ] && [ -n "$VSNI" ] && [ -n "$VUUID" ]; then
      RAW_VLESS="vless://${VUUID}@${NODE_HOST:-$VSNI}:${VPORT}?encryption=none&security=reality&sni=${VSNI}&fp=chrome&pbk=${VPUB}&sid=${VSID}&type=tcp&flow=${VFLOW}#node"
      echo -e "   ${GREEN}[OK]${NC} 自动检测到 VLESS 节点"
    else
      echo -e "   ${YELLOW}[!]${NC} 检测到 VLESS 但缺 Reality 公钥(/etc/sing-box/reality_pub), 该节点请手动粘贴"
    fi
  fi

  [ -n "$RAW_HY2" ] || [ -n "$RAW_VLESS" ] || { echo -e "   ${YELLOW}[!]${NC} 未能生成任何链接, 请手动粘贴"; return 1; }
  return 0
}

RAW_VLESS=""
RAW_HY2=""
# 收集候选链接: 命令行参数优先, 缺省用 SUB_LINK/SUB_LINK2 环境变量
if [ -n "${1:-}" ]; then
  LINK_A="$1"; LINK_B="${2:-}"
else
  LINK_A="${SUB_LINK:-}"; LINK_B="${SUB_LINK2:-}"
fi

if is_vless_url "$LINK_A" && is_hy2_url "$LINK_B"; then
  RAW_VLESS="$LINK_A"; RAW_HY2="$LINK_B"
  echo -e "${CYAN}[1]${NC} 已识别双节点 (VLESS + Hysteria2)"
elif is_hy2_url "$LINK_A" && is_vless_url "$LINK_B"; then
  RAW_VLESS="$LINK_B"; RAW_HY2="$LINK_A"
  echo -e "${CYAN}[1]${NC} 已识别双节点 (VLESS + Hysteria2)"
elif is_vless_url "$LINK_A"; then
  RAW_VLESS="$LINK_A"
  echo -e "${CYAN}[1]${NC} 已识别 VLESS 节点"
elif is_hy2_url "$LINK_A"; then
  RAW_HY2="$LINK_A"
  echo -e "${CYAN}[1]${NC} 已识别 Hysteria2 节点"
elif [ -n "$LINK_A" ]; then
  echo "[!] 链接 '$LINK_A' 无法识别 (需 vless:// 或 hysteria2:// 开头), 进入交互选择"
fi

if [ -z "$RAW_VLESS" ] && [ -z "$RAW_HY2" ]; then
  echo ""
  echo -e "${CYAN}[1]${NC} 节点类型 (${YELLOW}回车=vless, 2=hy2, 3=双, 4=自动${NC}):"
  echo -e "    ${BLUE}1) 仅 VLESS${NC}"
  echo -e "    ${BLUE}2) 仅 Hysteria2${NC} (支持端口跳跃)"
  echo -e "    ${BLUE}3) 双节点${NC} (VLESS + Hysteria2)"
  echo -e "    ${BLUE}4) 自动检测${NC} (读取 /etc/sing-box/config.json, 仅 singbox 客户端)"
  while [ -z "$RAW_VLESS" ] && [ -z "$RAW_HY2" ]; do
    read -rp "   ${CYAN}> ${NC}${YELLOW}(回车/1=vless, 2=hy2, 3=双)${NC}: " NODE_SEL
    case "$NODE_SEL" in
      ""|1)
        read -rp "   ${CYAN}>${NC} 粘贴 VLESS 链接: " RAW_VLESS
        if is_vless_url "$RAW_VLESS"; then
          echo -e "   ${GREEN}[OK]${NC} 仅 VLESS"
        else
          echo -e "   ${RED}[X]${NC} VLESS 链接必须以 vless:// 开头, 重来"; RAW_VLESS=""
        fi
        ;;
      2)
        read -rp "   ${CYAN}>${NC} 粘贴 Hysteria2 链接 (端口跳跃如 host:20000-30000): " RAW_HY2
        if is_hy2_url "$RAW_HY2"; then
          echo -e "   ${GREEN}[OK]${NC} 仅 Hysteria2"
        else
          echo -e "   ${RED}[X]${NC} Hysteria2 链接必须以 hysteria2:// 或 hy2:// 开头, 重来"; RAW_HY2=""
        fi
        ;;
      3)
        read -rp "   ${CYAN}>${NC} 粘贴 VLESS 链接: " RAW_VLESS
        if ! is_vless_url "$RAW_VLESS"; then
          echo -e "   ${RED}[X]${NC} VLESS 链接必须以 vless:// 开头, 重来"; RAW_VLESS=""; continue
        fi
        read -rp "   请粘贴 Hysteria2 链接 (端口跳跃如 host:20000-30000): " RAW_HY2
        if is_hy2_url "$RAW_HY2"; then
          echo "   [OK] 双节点 (VLESS + Hysteria2), 客户端内可切换"
        else
          echo "   [X] Hysteria2 链接必须以 hysteria2:// 或 hy2:// 开头, 重来"; RAW_VLESS=""; RAW_HY2=""
        fi
        ;;
      4)
        echo -e "   ${BLUE}→ 自动检测 /etc/sing-box/config.json${NC}"
        if auto_detect_links; then
          if [ -n "$RAW_VLESS" ] && [ -n "$RAW_HY2" ]; then
            echo "   [OK] 自动检测到双节点 (VLESS + Hysteria2)"
          elif [ -n "$RAW_HY2" ]; then
            echo "   [OK] 自动检测到 Hysteria2"
          elif [ -n "$RAW_VLESS" ]; then
            echo "   [OK] 自动检测到 VLESS"
          fi
        else
          echo "   [i] 检测未成功, 请手动粘贴链接 (或重选菜单)"
        fi
        ;;
      *) echo "   [X] 无效选择 (回车/1=VLESS, 2=HY2, 3=双节点, 4=自动检测)" ;;
    esac
  done
fi

# ---------- 2. 访问方式 ----------
echo ""
echo -e "${CYAN}[2]${NC} 访问方式 (${YELLOW}回车=公网IP, 1/3=域名${NC}):"
echo -e "    ${BLUE}1) 域名 + HTTP-01${NC} (正式证书, 需域名已解析且开放80)"
echo -e "    ${BLUE}2) 公网 IP${NC} (HTTP+HTTPS 双端点, 真证书失败自动回退自签) ${YELLOW}<-- 回车默认${NC}"
echo -e "    ${BLUE}3) 域名 + DNS-01${NC} (正式证书, 不用开80, 需添加 TXT 记录)"
MODE=""
while [ -z "$MODE" ]; do
  read -rp "   ${CYAN}>${NC} ${YELLOW}(回车=公网IP, 1/3=域名)${NC}: " ACCESS
  case "$ACCESS" in
    ""|2)
      read -rp "   ${CYAN}>${NC} 本机公网 IP (${YELLOW}回车=自动检测${NC}): " PUBIP
      if [ -z "$PUBIP" ]; then
        echo "   (正在自动检测公网 IP...)"
        PUBIP=$(curl -s --max-time 8 https://api.ipify.org 2>/dev/null || curl -s --max-time 8 ifconfig.me 2>/dev/null || true)
      fi
      if [[ "$PUBIP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        MODE=2
      else
        echo -e "   ${RED}[X]${NC} 未取得有效 IP (得到: '$PUBIP'), 请手动输入"
      fi
      ;;
    1|3)
      read -rp "   ${CYAN}>${NC} 域名 (如 sub.example.com): " DOMAIN
      if [[ "$DOMAIN" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?\.[a-zA-Z]{2,}$ ]]; then
        MODE="$ACCESS"
      else
        echo -e "   ${RED}[X]${NC} 域名格式不对, 重来"
      fi
      ;;
    *) echo -e "   ${RED}[X]${NC} 无效选择, 回车=公网IP / 1或3=域名" ;;
  esac
done

# ---------- 3. HTTPS 端口 (交互确认, 检测占用) ----------
echo ""
while true; do
  read -rp "${CYAN}[3]${NC} HTTPS 端口 (${YELLOW}回车=51200${NC}): " PORT_INPUT
  if [ -n "$PORT_INPUT" ]; then
    if [[ "$PORT_INPUT" =~ ^[0-9]+$ ]] && [ "$PORT_INPUT" -ge 1 ] && [ "$PORT_INPUT" -le 65535 ]; then
      WEB_PORT="$PORT_INPUT"
    else
      echo -e "   ${RED}[X]${NC} 端口无效 (1-65535), 重来"
      continue
    fi
  fi
  if port_listen_line "$WEB_PORT" >/dev/null || netstat -tlnp 2>/dev/null | grep -q ":${WEB_PORT} "; then
    port_conflict_msg "$WEB_PORT"
    if [ ! -t 0 ]; then
      echo "    (非交互/面板运行: 无法重新询问 —— 请在面板把「HTTPS 端口」改为空闲端口后重试)" >&2
      exit 1
    fi
    echo "   [!] 端口 $WEB_PORT 已被占用(可能是网站), 请换一个"
  else
    break
  fi
done

# ---------- HTTP 端口 (交互确认, 检测占用) ----------
HTTP_PORT=$((WEB_PORT + 1))
echo ""
echo -e "   HTTP 端点端口 (${YELLOW}回车=$HTTP_PORT${NC}) ${CYAN}(自签证书直接用此端口导入, 无需跳过验证)${NC}:"
while true; do
  read -rp "   ${CYAN}>${NC} ${YELLOW}(回车=默认)${NC}: " HTTP_INPUT
  if [ -n "$HTTP_INPUT" ]; then
    if [[ "$HTTP_INPUT" =~ ^[0-9]+$ ]] && [ "$HTTP_INPUT" -ge 1 ] && [ "$HTTP_INPUT" -le 65535 ]; then
      HTTP_PORT="$HTTP_INPUT"
    else
      echo -e "   ${RED}[X]${NC} 端口无效 (1-65535), 重来"
      continue
    fi
  fi
  if port_listen_line "$HTTP_PORT" >/dev/null || netstat -tlnp 2>/dev/null | grep -q ":${HTTP_PORT} "; then
    port_conflict_msg "$HTTP_PORT"
    if [ ! -t 0 ]; then
      echo "    (非交互/面板运行: 无法重新询问 —— 请在面板把「HTTP 端口」改为空闲端口后重试)" >&2
      exit 1
    fi
    echo -e "   ${YELLOW}[!]${NC} 端口 $HTTP_PORT 已被占用, 请换一个"
  else
    break
  fi
done
echo -e "   ${GREEN}HTTPS: $WEB_PORT${NC}  |  ${GREEN}HTTP: $HTTP_PORT${NC}"

# ---------- 3.5 80 端口预检(2026-12-14): 被占时提前说清楚 + 能绕就绕, 不让 nginx 装完启动失败一脸懵 ----------
SKIP_80=0
if port_listen_line 80 >/dev/null && ! systemctl is-active --quiet nginx 2>/dev/null; then
  OWNER80=$(port_owner_desc 80)
  if [ "$MODE" = "1" ]; then
    echo -e "${RED}[X] 80/tcp 已被占用: ${OWNER80}${NC}" >&2
    echo "    方式1(域名+HTTP-01) 需要独占 80 做证书验证, 没法继续。" >&2
    echo "    解决办法: ①先停掉占用 80 的服务(ss -tlnp | grep ':80 ' 看是谁)再重跑;" >&2
    echo "             ②或改选 2(公网IP, 80 被占会自动改用自签证书) / 3(域名+DNS-01, 不依赖 80)" >&2
    exit 1
  elif [ "$MODE" = "2" ]; then
    SKIP_80=1
    echo -e "${YELLOW}[!] 80/tcp 已被占用: ${OWNER80}${NC}"
    echo "    -> 自动跳过 80 和 LE 真证书, 改用自签证书 + 只监听 $HTTP_PORT/$WEB_PORT (照样能用, 客户端走 HTTP 订阅地址)"
    echo "    (想要 LE 真证书: 先停掉占用 80 的服务后重跑本脚本)"
  else
    SKIP_80=1
    echo -e "${YELLOW}[!] 80/tcp 已被占用: ${OWNER80}${NC}"
    echo "    -> 方式3 用 DNS 验证, 不依赖 80; 本次不监听 80"
  fi
fi

# ---------- 4. 随机 base64 路径 ----------
# Generate a uniform 64-character token after Python is ready.
echo ""
echo -e "${CYAN}[4]${NC} 准备生成独立订阅地址${NC}"

# ---------- 5. 依赖 (仅 nginx + python3) ----------
echo ""
echo -e "${CYAN}[5]${NC} 安装依赖 (仅 nginx, Python3 系统自带无需安装)..."
export DEBIAN_FRONTEND=noninteractive

# 修复之前可能因超时残留的破损包 (仅 Debian)
if [ "$PM" = "apt" ]; then
  dpkg --configure -a 2>/dev/null || true
fi

# 更新包列表
log_progress "  -> 更新包列表..."
timeout 120 $PM_UPDATE || log_progress "  [!] 包列表更新超时, 继续尝试..."

# RedHat: 先启用 EPEL
if [ "$PM" = "dnf" ] || [ "$PM" = "yum" ]; then
  rpm -q epel-release >/dev/null 2>&1 || { log_progress "  -> 安装 EPEL..."; timeout 60 $PM_INSTALL epel-release || true; }
fi

# 安装 nginx (唯一需要装的包)
if ! command -v nginx >/dev/null 2>&1; then
  log_progress "  -> 安装 nginx (唯一依赖, 约2MB, 视网速需1-5分钟)..."
  pkg_install nginx || { echo "[X] nginx 安装失败, 部署中止"; exit 1; }
  log_progress "  [OK] nginx 安装完毕"
else
  log_progress "  [OK] nginx 已就绪"
fi

# 选择 Python: server.py 需要 >=3.7 (ThreadingHTTPServer); EL8 默认 python3=3.6 会崩
# 优先 python3.11(install_certbot_pip 也会装它), 其次满足 3.7+ 的 python3, 都没有则补装
if command -v python3.11 >/dev/null 2>&1; then
  PYTHON_BIN="$(command -v python3.11)"
elif python3 -c 'import http.server; assert hasattr(http.server, "ThreadingHTTPServer")' >/dev/null 2>&1; then
  PYTHON_BIN="$(command -v python3)"
else
  log_progress "  -> 安装 python3.11 (server.py 需要 Python>=3.7, 当前 python3 过旧/缺失)..."
  timeout 180 $PM_INSTALL python3.11 python3.11-pip </dev/null || true
  PYTHON_BIN="$(command -v python3.11 || command -v python3 || true)"
fi
if [ -z "$PYTHON_BIN" ]; then
  echo "[X] 找不到可用的 python3 (需 >=3.7)" >&2
  exit 1
fi
B64PATH=$("$PYTHON_BIN" -c 'import secrets,string; print("".join(secrets.choice(string.ascii_lowercase+string.digits) for _ in range(64)))')
[[ "$B64PATH" =~ ^[a-z0-9]{64}$ ]] || exit 1
mkdir -p /var/backups

# Back up only application files that this installer owns. Never remove a system directory.
snap=$(mktemp -d /var/backups/pixl-subconverter.XXXXXXXX)
paths=(/opt/subconverter/server.py /opt/subconverter/config.json /etc/systemd/system/subconverter.service /etc/nginx/conf.d/subscription.conf /etc/nginx/conf.d/sub-acme.conf /etc/nginx/ssl/{ip,sub}.{crt,key} /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf)
for p in "${paths[@]}"; do
  if [[ -e "$p" || -L "$p" ]]; then mkdir -p "$snap$(dirname "$p")"; cp -a "$p" "$snap$p"; fi
done
active=0; systemctl is-active --quiet subconverter && active=1
enabled=0; systemctl is-enabled --quiet subconverter && enabled=1
restore_app() {
  local rc=$?
  trap - EXIT
  set +e
  if ((rc)); then
    echo "部署失败，恢复 subconverter 配置。备份 $snap" >&2
    ((active)) || systemctl stop subconverter
    ((enabled)) || systemctl disable subconverter
    for p in "${paths[@]}"; do
      if [[ -e "$snap$p" || -L "$snap$p" ]]; then
        cp -a --remove-destination "$snap$p" "$p" || echo "请手动恢复 $p" >&2
      else
        rm -f -- "$p"
      fi
    done
    systemctl daemon-reload
    ((active)) && systemctl restart subconverter
    nginx -t && systemctl reload nginx
  fi
  rm -rf -- "$WORK"
  exit "$rc"
}
trap restore_app EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo "部署前备份 $snap"
log_progress "  [OK] 基础环境就绪 (nginx + $PYTHON_BIN)"

# nginx 运行目录兜底(2026-09-28): 精简镜像/云主机常缺 /var/log/nginx, 于是 nginx 起不来并报
#   nginx: [emerg] open() "/var/log/nginx/error.log" failed (2: No such file or directory)
# 目录缺 ≠ 环境坏 —— 这里只**按需补建 + 给 nginx 用户属主**, 补齐后继续, 不退出。
NGINX_RUN_USER=""
if id -u nginx >/dev/null 2>&1; then NGINX_RUN_USER=nginx
elif id -u www-data >/dev/null 2>&1; then NGINX_RUN_USER=www-data
fi
ensure_nginx_dirs() {
  local d
  for d in /var/log/nginx /var/lib/nginx /var/lib/nginx/tmp /var/cache/nginx /run/nginx; do
    [ -d "$d" ] && continue
    if mkdir -p "$d" 2>/dev/null; then
      log_progress "  [OK] 补建缺失目录 $d"
      [ -n "$NGINX_RUN_USER" ] && chown -R "$NGINX_RUN_USER:$NGINX_RUN_USER" "$d" 2>/dev/null || true
    fi
  done
  return 0
}
ensure_nginx_dirs

# 启动 nginx
if [ "$SKIP_80" = "1" ]; then
  # 80 被别的程序占着: 停用 nginx 包自带的 default 站(它监听 80), 免得抢端口起不来
  rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf 2>/dev/null || true
fi
log_progress "  -> 启动 nginx..."
systemctl enable --now nginx >/dev/null 2>&1 || true
sleep 1
if ! systemctl is-active nginx >/dev/null 2>&1; then
  # 起不来先按最常见的"运行目录缺失"兜一次, 再判定失败
  log_progress "  -> nginx 未起来, 补建运行目录后重试一次..."
  ensure_nginx_dirs
  systemctl restart nginx >/dev/null 2>&1 || true
  sleep 1
fi
if ! systemctl is-active nginx >/dev/null 2>&1; then
  NGX_ERR=$(journalctl -u nginx -n 15 --no-pager 2>&1 || true)
  echo "[X] nginx 启动失败, 日志如下:" >&2
  printf '%s\n' "$NGX_ERR" >&2
  if printf '%s' "$NGX_ERR" | grep -q "Address already in use"; then
    BADPORT=$(printf '%s' "$NGX_ERR" | grep -E 'Address already in use' | grep -oE 'bind\(\) to [^ ]+:([0-9]+)' | grep -oE '[0-9]+$' | head -1 || true)
    echo "" >&2
    echo -e "${RED}[X] 原因: 端口 ${BADPORT:-?}/tcp 已被别的程序占用, nginx 起不来。${NC}" >&2
    if [ -n "${BADPORT:-}" ]; then echo "    占用者: $(port_owner_desc "$BADPORT")" >&2; fi
    echo "    解决: ①停掉占用端口 ${BADPORT:-?} 的服务(ss -tlnp | grep ':${BADPORT:-?} ')后重跑;" >&2
    echo "          ②如果 80 被占用, 改选 [2] 公网IP 会自动改用自签证书避开 80。" >&2
  else
    echo "    提示: 若日志里是 open() \"/var/log/nginx/...\" failed, 说明该镜像缺目录(本脚本已自动补建);" >&2
    echo "          仍失败请把上面几行日志发给作者。" >&2
  fi
  echo "[X] 部署中止 (nginx 未运行, 订阅无法工作)" >&2
  exit 1
fi

# ---------- 6. 应用目录 ----------
mkdir -p "$APP_DIR"
install -m 644 "$SCRIPT_DIR/server.py" "$APP_DIR/server.py"
RAW_VLESS="$RAW_VLESS" RAW_HY2="$RAW_HY2" "$PYTHON_BIN" - "$APP_DIR" "$SRV_PORT" <<'PYCFG'
import json,sys,os,tempfile
os.chdir(sys.argv[1])
fd,name=tempfile.mkstemp(dir='.')
with os.fdopen(fd,'w') as out:
    json.dump(dict(rawVlessUrl=os.environ['RAW_VLESS'],rawHy2Url=os.environ['RAW_HY2'],port=int(sys.argv[2])),out)
try:
    import server
    server.CONFIG_PATH=name
    server.get_configs()
    os.replace(name,'config.json')
finally:
    if os.path.exists(name): os.unlink(name)
PYCFG
# ---------- 6.5 提前放行 80 端口 (LE HTTP-01 验证需要; 否则首次部署证书必失败) ----------
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null 2>&1
  log_progress "   (已提前放行 80/tcp 供证书验证)"
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port=80/tcp >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  log_progress "   (已提前放行 80/tcp 供证书验证)"
fi

# ---------- 7. 证书 ----------
# 不再装 certbot。5.3 以上要 pip + Python>=3.10，旧系统上经常装失败。
# acme.sh 是一个 shell 脚本，域名和公网 IP 都能申请。
ACME=/root/.acme.sh/acme.sh
ensure_acme() {
  local src
  if [ -x "$ACME" ]; then
    return 0
  fi
  log_progress "   (从镜像安装 acme.sh)"
  rm -rf "$WORK"/acme.sh-src "$WORK"/acme.sh.tar.gz
  mkdir -p "$WORK"/acme.sh-src
  curl -fSL --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 120 \
    -o "$WORK"/acme.sh.tar.gz https://mirror.pixl.xin/bundle/tools/acme.sh.tar.gz || return 1
  tar tzf "$WORK"/acme.sh.tar.gz >/dev/null 2>&1 || return 1
  tar xzf "$WORK"/acme.sh.tar.gz -C "$WORK"/acme.sh-src --no-same-owner || return 1
  src=$(find "$WORK"/acme.sh-src -name acme.sh -type f | head -1 || true)
  [ -n "$src" ] || return 1
  # --install 只在当前目录找 acme.sh，必须先进入解压目录
  ( cd "$(dirname "$src")" && ./acme.sh --install --home /root/.acme.sh ) || return 1
  [ -x "$ACME" ]
}
save_issued() {
  local name="$1" crt="$2" key="$3"
  mkdir -p "$(dirname "$crt")" "$(dirname "$key")"
  # ⚠️ reloadcmd 必须是 reload(2026-11-21 修): 原来写 "true" → 续签成功后 nginx 仍用旧证书,
  #    现象是"证书明明续了, 客户端还报过期"。nginx 没在跑时退化成 start, 别让 install 失败。
  "$ACME" --install-cert -d "$name" \
    --fullchain-file "$crt" --key-file "$key" \
    --reloadcmd "systemctl reload nginx 2>/dev/null || systemctl start nginx 2>/dev/null || true"
}

# 找 nginx 在 80 端口实际伺服的可写 root(2026-12-15 修):
#   原来写死 /var/www/html —— Debian 默认站 root 是 /var/www/html, 但 RHEL/Rocky/Alma 默认站
#   root 是 /usr/share/nginx/html! 写 /var/www/html → acme webroot 验证必然 404 → 脚本退回
#   standalone → acme.sh conf 变成 Le_Webroot='no' → 之后 cron 续签用 standalone 撞 nginx 的 80
#   永久失败(历史测试机 的证书 12-13 过期就是这么来的)。
detect_acme_webroot() {
  local candidate probe
  systemctl is-active --quiet nginx || systemctl start nginx >/dev/null 2>&1 || true
  sleep 1
  for candidate in $(nginx -T 2>/dev/null | awk '/^[[:space:]]*root[[:space:]]/{print $2}' | tr -d ';' | sort -u); do
    [ -d "$candidate" ] || continue
    mkdir -p "$candidate/.well-known/acme-challenge" 2>/dev/null || continue
    # 面板任务用 umask 077 跑，mkdir 出来的目录会是 700 → nginx(www-data/nginx) 进不去必 404
    chmod 755 "$candidate/.well-known" "$candidate/.well-known/acme-challenge" 2>/dev/null || true
    probe=".acme-probe-$$"
    echo ok > "$candidate/.well-known/acme-challenge/$probe" 2>/dev/null || continue
    if curl -s -m 4 "http://127.0.0.1/.well-known/acme-challenge/$probe" 2>/dev/null | grep -q '^ok$'; then
      rm -f "$candidate/.well-known/acme-challenge/$probe"
      printf '%s' "$candidate"; return 0
    fi
    rm -f "$candidate/.well-known/acme-challenge/$probe"
  done
  return 1
}

echo -e "${CYAN}[6]${NC} 准备证书..."
CERT=""; CERTKEY=""
REAL_OK=0
case "$MODE" in
  2)
    if [ "$SKIP_80" = "1" ]; then
      log_progress "   [注意] 80 被占用, 跳过 LE 真证书, 改用自签证书"
    elif ensure_acme; then
      log_progress "   (为公网 IP $PUBIP 申请证书，80 端口要能从公网访问)"
      # ⚠️ 用 **webroot** 验证, 不要再用 standalone + 停/起 nginx(2026-11-29 修, 事故教训):
      #    standalone 必须独占 80 → 只能先 `systemctl stop nginx`; 而 acme.sh 的续签 cron
      #    **每次都会先跑 pre-hook 再判断"还没到续期时间"**, 于是 skip 掉、post-hook 不执行
      #    → nginx 被停在那里再也没起来, 订阅 51200 直接 connection refused(实测 历史测试机,
      #    Nov 28 04:51 停的, 一直到 Nov 29 15:41 用户报障才发现)。
      #    webroot 让 nginx 一直活着: 只要 80 上的默认站能对外提供 /.well-known/acme-challenge/ 就行。
      systemctl start nginx >/dev/null 2>&1 || true
      ACME_WEBROOT=$(detect_acme_webroot || true)
      if [ -z "$ACME_WEBROOT" ]; then
        log_progress "   [注意] 没找到 nginx 在 80 端口伺服的可写 root, 跳过 LE 证书, 改用自签证书"
        log_progress "     (排查: nginx -T 看 80 端口的 root 路径; 80/证书问题解决后重跑本脚本)"
      else
        log_progress "   (webroot: $ACME_WEBROOT)"
        rc=0
        "$ACME" --issue --server letsencrypt --cert-profile shortlived --days 3 \
          -d "$PUBIP" -w "$ACME_WEBROOT" || rc=$?
        systemctl is-active --quiet nginx || systemctl start nginx >/dev/null 2>&1 || true
        if [ "$rc" = "0" ] || [ "$rc" = "2" ]; then
          if save_issued "$PUBIP" /etc/nginx/ssl/ip.crt /etc/nginx/ssl/ip.key \
             && openssl x509 -in /etc/nginx/ssl/ip.crt -noout -checkend 0 >/dev/null 2>&1; then
            CERT=/etc/nginx/ssl/ip.crt
            CERTKEY=/etc/nginx/ssl/ip.key
            REAL_OK=1
          fi
        else
          log_progress "   [注意] 真证书没申请到，改用自签名"
          log_progress "     (常见原因: 云安全组没放行 80，或这个 IP 从公网访问不到)"
        fi
      fi
    else
      log_progress "   [注意] acme.sh 没装上，使用自签名证书"
    fi
    if [ "$REAL_OK" != "1" ]; then
      mkdir -p /etc/nginx/ssl
      openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout /etc/nginx/ssl/sub.key -out /etc/nginx/ssl/sub.crt \
        -subj "/CN=$PUBIP" -addext "subjectAltName=IP:$PUBIP" >/dev/null 2>&1
      CERT=/etc/nginx/ssl/sub.crt
      CERTKEY=/etc/nginx/ssl/sub.key
    fi
    ;;
  1)
    mkdir -p /var/www/html/.well-known/acme-challenge
    chmod 755 /var/www/html /var/www/html/.well-known /var/www/html/.well-known/acme-challenge 2>/dev/null || true
    tee /etc/nginx/conf.d/sub-acme.conf >/dev/null <<NGX
server {
    listen 80;
    server_name $DOMAIN;
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 404; }
}
NGX
    nginx -t && systemctl reload nginx
    log_progress "   (为 $DOMAIN 申请证书...)"
    ensure_acme || { echo "[X] acme.sh 安装失败"; rm -f /etc/nginx/conf.d/sub-acme.conf; exit 1; }
    rc=0
    "$ACME" --issue --server letsencrypt -d "$DOMAIN" -w /var/www/html || rc=$?
    if [ "$rc" != "0" ] && [ "$rc" != "2" ]; then
      echo "[X] 证书申请失败 (域名解析/80端口放行?)"
      rm -f /etc/nginx/conf.d/sub-acme.conf
      exit 1
    fi
    save_issued "$DOMAIN" "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" "/etc/letsencrypt/live/$DOMAIN/privkey.pem" \
      || { echo "[X] 证书保存失败"; exit 1; }
    rm -f /etc/nginx/conf.d/sub-acme.conf
    CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
    CERTKEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
    REAL_OK=1
    ;;
  3)
    echo "   (为 $DOMAIN 申请证书，按提示添加 DNS TXT 记录后回车)"
    ensure_acme || { echo "[X] acme.sh 安装失败"; exit 1; }
    rc=0
    "$ACME" --issue --server letsencrypt --dns -d "$DOMAIN" \
      --yes-I-know-dns-manual-mode-enough-go-ahead-please || rc=$?
    if [ "$rc" != "0" ] && [ "$rc" != "2" ]; then
      echo "[X] DNS-01 申请失败, 请检查 TXT 记录"
      exit 1
    fi
    save_issued "$DOMAIN" "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" "/etc/letsencrypt/live/$DOMAIN/privkey.pem" \
      || { echo "[X] 证书保存失败"; exit 1; }
    CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
    CERTKEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
    REAL_OK=1
    ;;
esac

# ---------- 8. nginx 配置 ----------
echo -e "${CYAN}[7]${NC} 写入 nginx 配置..."
case "$MODE" in
  2)
    tee /etc/nginx/conf.d/subscription.conf >/dev/null <<EOF
limit_req_zone \$binary_remote_addr zone=subconv:10m rate=20r/m;

# HTTP (自签证书无需跳过验证, 直接用 http 导入)
server {
    listen $HTTP_PORT;
    server_name _;

    location = /$B64PATH {
        access_log off;
        limit_req zone=subconv burst=10 nodelay;
        proxy_pass http://127.0.0.1:$SRV_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
    }
    # 小火箭 conf 带名字的路径(2026-11-03): /P.conf、/P/<名字>.conf、/P.conf/<名字>; 名字不参与任何逻辑, 仅用于小火箭显示
    location ~ "^/$B64PATH(\.conf(/[^/]+)?|/[^/]+\.conf)\$" {
        access_log off;
        limit_req zone=subconv burst=10 nodelay;
        proxy_pass http://127.0.0.1:$SRV_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
    }
    location / { return 404; }
}

# HTTPS
server {
    listen $WEB_PORT ssl;
    server_name _;
    ssl_certificate     $CERT;
    ssl_certificate_key $CERTKEY;
    ssl_protocols TLSv1.2 TLSv1.3;

    location = /$B64PATH {
        access_log off;
        limit_req zone=subconv burst=10 nodelay;
        proxy_pass http://127.0.0.1:$SRV_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
    }
    # 小火箭 conf 带名字的路径(2026-11-03): /P.conf、/P/<名字>.conf、/P.conf/<名字>; 名字不参与任何逻辑, 仅用于小火箭显示
    location ~ "^/$B64PATH(\.conf(/[^/]+)?|/[^/]+\.conf)\$" {
        access_log off;
        limit_req zone=subconv burst=10 nodelay;
        proxy_pass http://127.0.0.1:$SRV_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
    }
    location / { return 404; }
}
EOF
    ;;
  1|3)
    tee /etc/nginx/conf.d/subscription.conf >/dev/null <<EOF
limit_req_zone \$binary_remote_addr zone=subconv:10m rate=20r/m;
EOF
    if [ "$SKIP_80" != "1" ]; then
      cat >> /etc/nginx/conf.d/subscription.conf <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 404; }
}
EOF
    fi
    cat >> /etc/nginx/conf.d/subscription.conf <<EOF
server {
    listen $WEB_PORT ssl;
    server_name $DOMAIN;
    ssl_certificate     $CERT;
    ssl_certificate_key $CERTKEY;
    ssl_protocols TLSv1.2 TLSv1.3;

    location = /$B64PATH {
        access_log off;
        limit_req zone=subconv burst=10 nodelay;
        proxy_pass http://127.0.0.1:$SRV_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
    }
    # 小火箭 conf 带名字的路径(2026-11-03): /P.conf、/P/<名字>.conf、/P.conf/<名字>; 名字不参与任何逻辑, 仅用于小火箭显示
    location ~ "^/$B64PATH(\.conf(/[^/]+)?|/[^/]+\.conf)\$" {
        access_log off;
        limit_req zone=subconv burst=10 nodelay;
        proxy_pass http://127.0.0.1:$SRV_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
    }
    location / { return 404; }
}
EOF
    ;;
esac

ensure_nginx_dirs   # 写配置后重启前再兜一次(同"缺目录"问题, 免得 nginx -t 就读不到 error_log)
nginx -t || exit 1
systemctl restart nginx || exit 1
sleep 1
if ! systemctl is-active nginx >/dev/null 2>&1; then
  NGX_ERR2=$(journalctl -u nginx -n 10 --no-pager 2>&1 || true)
  echo "[X] nginx 配置应用失败, 日志如下:" >&2
  printf '%s\n' "$NGX_ERR2" >&2
  if printf '%s' "$NGX_ERR2" | grep -q "Address already in use"; then
    BADPORT2=$(printf '%s' "$NGX_ERR2" | grep -E 'Address already in use' | grep -oE 'bind\(\) to [^ ]+:([0-9]+)' | grep -oE '[0-9]+$' | head -1 || true)
    echo "" >&2
    echo -e "${RED}[X] 原因: 端口 ${BADPORT2:-?}/tcp 已被别的程序占用, nginx 起不来。${NC}" >&2
    if [ -n "${BADPORT2:-}" ]; then echo "    占用者: $(port_owner_desc "$BADPORT2")" >&2; fi
    echo "    解决: 停掉占用端口 ${BADPORT2:-?} 的服务(ss -tlnp | grep ':${BADPORT2:-?} ')或换端口后重跑本脚本。" >&2
  fi
  exit 1
fi

# ---------- 9. systemd 服务 ----------
echo -e "${CYAN}[8]${NC} 配置 systemd 服务..."
tee /etc/systemd/system/subconverter.service >/dev/null <<EOF
[Unit]
Description=subconverter subscription converter (VLESS/Hysteria2, Python)
After=network.target

[Service]
WorkingDirectory=$APP_DIR
ExecStart=$PYTHON_BIN $APP_DIR/server.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
if [ ! -f /etc/systemd/system/subconverter.service ]; then
  echo "[X] subconverter.service 单元写入失败" >&2
  exit 1
fi
systemctl daemon-reload
systemctl enable --now subconverter.service >/dev/null 2>&1 || true
systemctl restart subconverter.service || exit 1
sleep 2
if ! systemctl is-active subconverter >/dev/null 2>&1; then
  echo "[X] subconverter 服务启动失败, 日志如下:" >&2
  journalctl -u subconverter -n 15 --no-pager >&2 2>&1 || true
  exit 1
fi

# ---------- 10. 防火墙 ----------
echo -e "${CYAN}[9]${NC} 防火墙处理..."
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null 2>&1
  ufw allow "$WEB_PORT/tcp" >/dev/null 2>&1
  ufw allow "$HTTP_PORT/tcp" >/dev/null 2>&1
  echo "   (ufw 已放行 80/tcp, $WEB_PORT/tcp, $HTTP_PORT/tcp)"
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port=80/tcp   >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port=$WEB_PORT/tcp >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port=$HTTP_PORT/tcp >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  echo "   (firewalld 已放行 80/tcp, $WEB_PORT/tcp, $HTTP_PORT/tcp)"
else
  echo "   (未检测到 ufw/firewalld, 请自行确认防火墙/云安全组)"
fi
if [ "$PM" = "dnf" ] || [ "$PM" = "yum" ]; then
  if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
    command -v semanage >/dev/null 2>&1 || { log_progress "      (安装 SELinux 工具...)"; timeout 120 $PM_INSTALL policycoreutils-python-utils </dev/null || true; }
    setsebool -P httpd_can_network_connect 1 2>/dev/null && echo "   (SELinux: 已允许 nginx 代理本地后端)"
    semanage port -a -t http_port_t -p tcp "$WEB_PORT" 2>/dev/null && echo "   (SELinux: 已放行 $WEB_PORT/tcp)"
    semanage port -a -t http_port_t -p tcp "$HTTP_PORT" 2>/dev/null && echo "   (SELinux: 已放行 $HTTP_PORT/tcp)"
    # SELinux 端口放行后需重载 nginx 才能绑定新端口
    nginx -t && systemctl reload nginx 2>/dev/null || true
  fi
fi

# ---------- 11. 自检 ----------
# ⚠️ 2026-09-14 修「脚本不打印最后的订阅链接就直接退到 shell」:
#   ① 本脚本是 set -euo pipefail, 而 `CHK=$(curl ...)` 是**简单命令** —— curl 连不上时退出码非 0
#      (连接被拒=7), errexit 会让脚本**当场无声退出**, 下面那个 [X] 兜底提示根本没机会打印。
#      实测后果: 日志停在 "[OK] HTTPS 端点正常" 就没了, 既没有 [X] 也没有第 12 步的链接,
#      看起来像"凭空断了"。→ 三处 curl 全部加 `|| true` 兜住退出码, 交给 if 去判, 诊断才打得出来。
#   ② HTTP 端点只有 MODE=2(公网 IP) 才建 —— 见上面 `case "$MODE" in 2)` 才有 `listen $HTTP_PORT`,
#      MODE=1|3(域名) 只有 `listen 80` + `listen $WEB_PORT ssl`。原来这里**无条件**去探 HTTP 端点,
#      于是域名模式 100% "自检失败"、白死在自检上, 第 12 步的链接永远不输出。→ 加 MODE=2 门控,
#      与下面输出段的口径对齐。
echo ""
echo -e "${CYAN}[10]${NC} 自检..."
BASE_URL="https://${DOMAIN:-$PUBIP}:${WEB_PORT}"
BASE_URL_HTTP="http://${DOMAIN:-$PUBIP}:${HTTP_PORT}"

CHK=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" -A "sing-box/1.9" "https://127.0.0.1:$WEB_PORT/$B64PATH" || true)
if [ "$CHK" = "200" ]; then
  echo "   [OK] HTTPS 端点正常 (HTTP $CHK)"
else
  echo "   [X] HTTPS 自检失败 (HTTP ${CHK:-000}), 订阅不可用, 部署中止" >&2
  echo "      (排查: systemctl status nginx / subconverter, journalctl -u subconverter -n 20)" >&2
  exit 1
fi

if [ "$MODE" = "2" ]; then
  CHK2=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -A "sing-box/1.9" "http://127.0.0.1:$HTTP_PORT/$B64PATH" || true)
  if [ "$CHK2" = "200" ]; then
    echo "   [OK] HTTP 端点正常 (HTTP $CHK2)"
  else
    echo "   [X] HTTP 自检失败 (HTTP ${CHK2:-000}), 订阅不可用, 部署中止" >&2
    exit 1
  fi
else
  echo "   [--] HTTP 端点: 域名模式不建 HTTP 订阅(只用 HTTPS), 跳过自检"
fi

CHK404=$(curl -sk --max-time 10 -o /dev/null -w "%{http_code}" "https://127.0.0.1:$WEB_PORT/" || true)
[ "$CHK404" = "404" ] && echo "   [OK] 其他路径返回 404, 防扫描生效" || echo "   [注意] 其他路径返回 ${CHK404:-000}"

curl -kfSs --max-time 8 "https://127.0.0.1:$WEB_PORT/$B64PATH/RuleGlobal.conf" -o "$WORK/check.conf"
grep -q '^FINAL,PROXY' "$WORK/check.conf" || { echo "小火箭配置自检失败" >&2; exit 1; }
# ---------- 12. 输出 ----------
echo ""
echo -e "${CYAN}${BOLD}======================================================${NC}"
echo -e "${GREEN}${BOLD}        ✓ 部署完成 ✓${NC}"
echo -e "${CYAN}${BOLD}======================================================${NC}"
echo ""
if [ "$MODE" = "2" ]; then
  echo -e "  ${GREEN}📥 HTTP 订阅地址${NC} ${YELLOW}(自签证书用这个, 无需跳过验证)${NC}:"
  echo -e "    ${MAGENTA}${BOLD}$BASE_URL_HTTP/$B64PATH${NC}"
  echo ""
  echo -e "  ${GREEN}🔒 HTTPS 订阅地址${NC}:"
  echo -e "    ${MAGENTA}${BOLD}$BASE_URL/$B64PATH${NC}"
else
  echo -e "  ${GREEN}📥 订阅地址${NC} ${YELLOW}(填入客户端, 自动识别格式)${NC}:"
  echo -e "    ${MAGENTA}${BOLD}$BASE_URL/$B64PATH${NC}"
fi

# ---------- 12.6 小火箭规则配置链接(旁路) ----------
# 同样只在真实探测 200 时打印; 失败静默跳过。
if [ "$MODE" = "2" ]; then SR_BASE="$BASE_URL_HTTP"; else SR_BASE="$BASE_URL"; fi
SR_NAME="RuleGlobal"   # 小火箭里显示的规则名(取 URL 最后一段, 需以 .conf 结尾才走 conf 路由)
SR_CODE=$(curl -sk --max-time 6 -o /dev/null -w "%{http_code}" \
  "https://127.0.0.1:$WEB_PORT/$B64PATH/$SR_NAME.conf" 2>/dev/null || true)
if [ "$SR_CODE" = "200" ]; then
  echo ""
  echo -e "  ${GREEN}📱 小火箭(Shadowrocket)规则配置${NC}:"
  echo -e "    ${MAGENTA}${BOLD}$SR_BASE/$B64PATH/$SR_NAME.conf${NC}"
  echo -e "    ${YELLOW}(小火箭要两条: 节点用上面的订阅链接导入, 规则用这条 conf, 规则名为 RuleGlobal.conf)${NC}"
fi
echo ""
echo -e "  ${CYAN}支持客户端:${NC}"
echo -e "    ${BLUE}- sing-box / SFI / SFA${NC} -> 自动返回 JSON 配置"
echo -e "    ${BLUE}- Clash / Mihomo / Stash${NC} -> 自动返回 YAML 配置"
echo -e "    ${BLUE}- v2rayN 等通用订阅${NC} -> 自动返回 base64 订阅"
echo "      (也可用 ?target=singbox 或 ?target=clash 强制指定)"
if [ -n "$RAW_VLESS" ] && [ -n "$RAW_HY2" ]; then
  echo -e "  ${GREEN}[OK]${NC} 已配置双节点 (VLESS + Hysteria2), 客户端内可切换"
elif [ -n "$RAW_HY2" ]; then
  echo -e "  ${GREEN}[OK]${NC} 已配置 Hysteria2 节点"
else
  echo -e "  ${GREEN}[OK]${NC} 已配置 VLESS 节点"
fi
echo ""
echo -e "  ${YELLOW}⚠️  请务必到云控制台安全组放行以下端口:${NC}"
echo -e "      ${BLUE}TCP $WEB_PORT${NC}   [HTTPS 订阅]"
# HTTP 端点只有 MODE=2 才建(域名模式只用 HTTPS) —— 别让用户去放行一个没人监听的端口(2026-09-14)
if [ "$MODE" = "2" ]; then
  echo -e "      ${BLUE}TCP $HTTP_PORT${NC}  [HTTP 订阅]"
fi
if [ "$MODE" = "1" ] || [ "$MODE" = "3" ] || { [ "$MODE" = "2" ] && [ "$REAL_OK" = "1" ]; }; then
  echo -e "      ${BLUE}TCP 80${NC}          [证书申请/续期]"
fi
echo ""
if [ "$MODE" = "2" ]; then
  if [ "$REAL_OK" = "1" ]; then
    echo -e "  ${GREEN}[OK]${NC} 已为公网 IP $PUBIP 申请 ${GREEN}LE 真证书${NC}, HTTPS 无需跳过验证"
    echo -e "  ${YELLOW}[注意]${NC} 证书有效期约 6.6 天, acme.sh 会自动续期"
  else
    echo -e "  ${YELLOW}[注意]${NC} 自签名证书: HTTPS 需要客户端跳过验证"
    echo -e "      sing-box: tls.insecure=true / Clash: skip-cert-verify: true"
    echo -e "      v2rayN: 勾选跳过证书验证"
    echo -e "      ${YELLOW}**或者直接用 HTTP 端点 (上面第一个链接), 无需任何额外设置**${NC}"
  fi
elif [ "$MODE" = "3" ]; then
  echo -e "  ${YELLOW}[注意]${NC} DNS-01 证书续期需要手动添加 TXT 记录"
fi
echo ""
echo -e "  ${CYAN}如需重置: 重新运行本脚本会生成新路径并覆盖配置。${NC}"
echo -e "${CYAN}${BOLD}======================================================${NC}"
