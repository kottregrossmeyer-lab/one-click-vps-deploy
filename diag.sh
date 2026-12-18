#!/bin/bash
# Notebase 服务器只读诊断脚本 (read-only, 不修改任何配置)
# 用法: curl -fsSL https://mirror.notebase.cn/download/diag.sh | bash
# 面板任务失败后也会自动调用它，把结论和修复建议打出来。
set +e
export LC_ALL=C 2>/dev/null || true

ISSUES=0
FIX=()
ok()   { printf '[OK]  %s\n' "$*"; }
info() { printf '[--]  %s\n' "$*"; }
warn() { printf '[!]   %s\n' "$*"; }
bad()  { printf '[X]   %s\n' "$*"; ISSUES=$((ISSUES+1)); }
addfix(){ FIX+=("$1"); }

have(){ command -v "$1" >/dev/null 2>&1; }

echo "=============================================="
echo " Notebase 服务器诊断报告  $(date '+%F %T %Z')"
echo "=============================================="

# ---------- 1. 系统 ----------
echo ""
echo "== 系统 =="
if [ -r /etc/os-release ]; then
  OS_NAME=$(. /etc/os-release; printf '%s %s' "${NAME:-?}" "${VERSION_ID:-}")
  info "系统: $OS_NAME ($(uname -m), kernel $(uname -r))"
else
  info "系统: $(uname -srm)"
fi
if have timedatectl; then
  TSYNC=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
  if [ "$TSYNC" = "no" ]; then
    bad "系统时间未同步 (timedatectl NTPSynchronized=no)"
    addfix "时间不同步会导致 TLS/Reality 失败: systemctl enable --now chronyd || systemctl enable --now systemd-timesyncd"
  else
    info "时间同步: ${TSYNC:-unknown}"
  fi
fi

# ---------- 2. 镜像 / 网络 ----------
echo ""
echo "== 镜像可达性 =="
if have curl; then
  CODE=$(curl -s -m 8 -o /dev/null -w '%{http_code}' https://mirror.notebase.cn/download/setup.sh 2>/dev/null)
  if [ "$CODE" = "200" ]; then ok "mirror.notebase.cn 可达 (HTTP 200)"
  else
    warn "mirror.notebase.cn 不可达 (HTTP ${CODE:-000})"
    addfix "检查本机 DNS/出网; 临时代理或换网络: curl -v https://mirror.notebase.cn/download/setup.sh"
  fi
else
  bad "缺少 curl"; addfix "安装 curl: (dnf install -y curl || apt-get install -y curl)"
fi

# ---------- 2.5 DNS 解析 ----------
echo ""
echo "== DNS 解析 =="
if [ -r /etc/resolv.conf ]; then
  NS_LIST=$(grep -E '^[[:space:]]*nameserver' /etc/resolv.conf | awk '{print $2}' | tr '\n' ' ')
  info "resolv.conf nameserver: ${NS_LIST:-无}"
fi
DNS_DOMAINS="mirror.notebase.cn"
if [ -r /etc/os-release ]; then
  . /etc/os-release 2>/dev/null
  case "${ID:-}" in
    rocky|rhel|almalinux|centos|ol|fedora) DNS_DOMAINS="$DNS_DOMAINS mirrors.rockylinux.org" ;;
    ubuntu) DNS_DOMAINS="$DNS_DOMAINS archive.ubuntu.com" ;;
    debian) DNS_DOMAINS="$DNS_DOMAINS deb.debian.org" ;;
  esac
fi
DNS_FAIL=""
for d in $DNS_DOMAINS; do
  if getent hosts "$d" >/dev/null 2>&1 || getent ahostsv4 "$d" >/dev/null 2>&1; then
    ok "DNS 解析正常: $d"
  else
    bad "DNS 解析失败: $d"
    DNS_FAIL="$DNS_FAIL $d"
  fi
done
if [ -n "$DNS_FAIL" ]; then
  addfix "修 DNS: 在 /etc/resolv.conf 加 nameserver 223.5.5.5 / 119.29.29.29 / 1.1.1.1 (或 systemctl restart NetworkManager), 重试 getent hosts<域名>"
fi

# ---------- 3. 端口占用 ----------
echo ""
echo "== 监听端口 =="
if have ss; then
  ss -tulnp 2>/dev/null | grep -E 'LISTEN|UNCONN' | awk '{print "  " $1, $5, $7}' | sort -u | head -20
  for p in 80 443 51200 51201; do
    LINE=$(ss -tlnp 2>/dev/null | grep -E "[:.]${p}[[:space:]]" | head -1)
    if [ -n "$LINE" ]; then
      PROC=$(printf '%s' "$LINE" | grep -o '("[^"]*",pid=[0-9]*' | head -1 | tr -d '"')
      info "端口 ${p}/tcp 监听中: ${PROC:-进程未知}"
    fi
  done
else
  warn "缺少 ss 命令 (iproute2)，跳过端口检测"
fi

# ---------- 4. nginx ----------
echo ""
echo "== nginx =="
NGX_OK=0
if have nginx; then
  if systemctl is-active --quiet nginx 2>/dev/null; then
    ok "nginx 运行中"
    NGX_OK=1
  else
    bad "nginx 未运行"
    addfix "看 nginx 报错: journalctl -u nginx -n 30 --no-pager; 常见原因是 80/443 被占用或配置错误"
  fi
  if NGX_OUT=$(nginx -t 2>&1); then
    ok "nginx 配置检查通过"
  else
    bad "nginx 配置检查失败: $(printf '%s' "$NGX_OUT" | tail -2 | tr '\n' ' ')"
    addfix "修配置后重载: nginx -t && systemctl reload nginx"
  fi
  if [ -r /etc/nginx/nginx.conf ]; then
    ROOTS=$(grep -E '^\s*root\s+' /etc/nginx/nginx.conf /etc/nginx/conf.d/*.conf 2>/dev/null | awk '{print $NF}' | tr -d ';' | sort -u | tr '\n' ' ')
    [ -n "$ROOTS" ] && info "nginx root: $ROOTS"
  fi
  if [ "$NGX_OK" = "1" ]; then
    C80=$(curl -s -m 4 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null)
    info "本机 80 端口响应: HTTP ${C80:-000}"
  fi
else
  warn "未安装 nginx"
fi

# ---------- 5. 防火墙 ----------
echo ""
echo "== 防火墙 =="
if have ufw; then
  U=$(ufw status 2>/dev/null)
  if printf '%s' "$U" | grep -qi "Status: active"; then
    info "ufw 已启用:"
    printf '%s\n' "$U" | grep -E "^(To|--|[0-9]+|Anywhere|[0-9]+/tcp|80/tcp|443/tcp)" | head -12 | sed 's/^/  /'
    printf '%s' "$U" | grep -q "80/tcp" || { warn "ufw 未放行 80/tcp (申请/续期证书需要)"; addfix "放行 80: ufw allow 80/tcp"; }
  else
    info "ufw 未启用"
  fi
fi
if have firewall-cmd && systemctl is-active --quiet firewalld 2>/dev/null; then
  info "firewalld 已启用:"
  firewall-cmd --list-all 2>/dev/null | grep -E "^(ports|services|forward-ports)" | sed 's/^/  /' | head -8
  if have nginx; then
    firewall-cmd --list-all 2>/dev/null | grep -q "80/tcp" || warn "firewalld 可能未放行 80/tcp"
  fi
fi
if have getenforce; then
  SE=$(getenforce 2>/dev/null)
  [ "$SE" = "Enforcing" ] && info "SELinux: Enforcing (nginx 反代可能受限)"
fi

# ---------- 6. 证书 & 续签 ----------
echo ""
echo "== 证书 & 续签 =="
FOUND_CERT=0
NOW=$(date +%s)
for crt in /etc/nginx/ssl/ip.crt /etc/nginx/ssl/sub.crt /etc/letsencrypt/live/*/fullchain.pem; do
  [ -f "$crt" ] || continue
  FOUND_CERT=1
  END=$(openssl x509 -in "$crt" -noout -enddate 2>/dev/null | cut -d= -f2-)
  END_TS=$(date -d "$END" +%s 2>/dev/null || echo 0)
  LEFT=$(( (END_TS - NOW) / 86400 ))
  SUBJ=$(openssl x509 -in "$crt" -noout -subject 2>/dev/null | tr -d '\n')
  ISS=$(openssl x509 -in "$crt" -noout -issuer 2>/dev/null | cut -d= -f2- | tr -d '\n ')
  SUBCHK=$(openssl x509 -in "$crt" -noout -subject 2>/dev/null | cut -d= -f2- | tr -d '\n ')
  if [ "$END_TS" -le "$NOW" ]; then
    bad "证书已过期: $crt (到期 $END)"
    addfix "立即续签: /root/.acme.sh/acme.sh --renew -d <域名/IP> --force  (或重跑部署脚本)"
  elif [ "$LEFT" -lt 2 ]; then
    warn "证书即将过期: $crt (剩余 ${LEFT} 天, 到期 $END)"
  else
    ok "证书有效: $crt (剩余 ${LEFT} 天)"
  fi
  info "  $SUBJ"
  [ -n "$ISS" ] && [ "$ISS" = "$SUBCHK" ] && info "  (自签证书，不是 LE 真证书；客户端需跳过校验 insecure / skip-cert-verify)"
done
[ "$FOUND_CERT" = "0" ] && warn "未找到常见路径的证书文件 (/etc/nginx/ssl/ip.crt 等)"

if [ -d /root/.acme.sh ]; then
  FOUND_CONF=0
  for conf in /root/.acme.sh/*/*.conf; do
    [ -f "$conf" ] || continue
    grep -q '^Le_Domain=' "$conf" || continue
    FOUND_CONF=1
    DOM=$(grep '^Le_Domain=' "$conf" | head -1 | cut -d= -f2- | tr -d "'\"")
    WR=$(grep '^Le_Webroot=' "$conf" | head -1 | cut -d= -f2- | tr -d "'\"")
    NEXT=$(grep '^Le_NextRenewTimeStr=' "$conf" | head -1 | cut -d= -f2- | tr -d "'\"")
    info "acme.sh 记录: $DOM  webroot='${WR:-}'  下次续签='${NEXT:-?}'"
    if [ "$WR" = "no" ] || [ "$WR" = "dns" ] || [ -z "$WR" ]; then
      if [ "$WR" = "dns" ]; then
        info "  (DNS-01 模式，不需要 80 端口)"
      else
        bad "acme.sh 的 Le_Webroot='${WR:-}' → 续签走 standalone 会抢占 80 端口，撞上常驻 nginx 必失败!"
        addfix "把续签改成 webroot: 找到 nginx 80 端口的 root(如 nginx -T | grep root), 建好 .well-known/acme-challenge, 改 ${conf} 里 Le_Webroot 为该目录, 然后: /root/.acme.sh/acme.sh --renew -d $DOM --force"
      fi
    else
      if [ -d "$WR" ]; then
        mkdir -p "$WR/.well-known/acme-challenge" 2>/dev/null
        [ -w "$WR/.well-known/acme-challenge" ] && ok "  webroot 目录存在且可写: $WR" || warn "  webroot 不可写: $WR"
      else
        bad "acme webroot 目录不存在: $WR"
        addfix "创建目录: mkdir -p $WR/.well-known/acme-challenge; 或把 nginx 80 端口 root 配成它"
      fi
    fi
  done
  if [ "$FOUND_CONF" = "0" ]; then
    bad "找到 /root/.acme.sh 但没有 LE 证书配置 → 之前申请失败了(现在可能是自签)"
    addfix "查 webroot 是否对外开放: nginx 80 端口的 root(如 /var/www/html 或 /usr/share/nginx/html) 及下面 .well-known/acme-challenge 要 chmod 755; 修好后重跑部署脚本或 acme.sh --issue --server letsencrypt --cert-profile shortlived --days 3 -d <IP> -w <webroot>"
  fi
  if crontab -l 2>/dev/null | grep -q 'acme.sh'; then
    ok "acme.sh 自动续签 cron 存在"
  else
    bad "没有 acme.sh 续签 cron"
    addfix "加 cron: (crontab -l 2>/dev/null; echo '49 4,10,16,22 * * * \"/root/.acme.sh\"/acme.sh --cron --home \"/root/.acme.sh\" > /dev/null') | crontab -"
  fi
else
  info "无 /root/.acme.sh (没走 acme.sh 证书或未部署)"
fi

# ---------- 7. sing-box ----------
echo ""
echo "== sing-box =="
if have sing-box; then
  info "版本: $(sing-box version 2>/dev/null | head -1)"
  if systemctl is-active --quiet sing-box 2>/dev/null; then ok "sing-box 运行中"
  else
    bad "sing-box 未运行"
    addfix "看日志: journalctl -u sing-box -n 30 --no-pager; 改完配置记得 systemctl restart sing-box"
  fi
  if [ -f /etc/sing-box/config.json ]; then
    if sing-box check -c /etc/sing-box/config.json >/dev/null 2>&1; then ok "sing-box 配置检查通过"
    else
      bad "sing-box 配置检查失败:"
      sing-box check -c /etc/sing-box/config.json 2>&1 | tail -3 | sed 's/^/    /'
      addfix "按上面报错修 /etc/sing-box/config.json 后重启: systemctl restart sing-box"
    fi
    LP=$(grep -o '"listen_port"[^0-9]*[0-9]*' /etc/sing-box/config.json 2>/dev/null | grep -o '[0-9]*$' | head -1)
    [ -n "$LP" ] && info "配置监听端口: $LP"
  else
    warn "没有 /etc/sing-box/config.json"
  fi
  ss -lunp 2>/dev/null | grep -q sing-box && info "UDP 监听: $(ss -lunp 2>/dev/null | grep sing-box | awk '{print $5}' | tr '\n' ' ')"
  ss -tlnp 2>/dev/null | grep -q sing-box && info "TCP 监听: $(ss -tlnp 2>/dev/null | grep sing-box | awk '{print $4}' | tr '\n' ' ')"
  if [ -f /etc/sing-box/share_link ]; then
    info "节点链接存在: /etc/sing-box/share_link ($(wc -c < /etc/sing-box/share_link) 字节)"
  fi
else
  info "未安装 sing-box"
fi

# ---------- 8. 订阅转换服务 ----------
echo ""
echo "== 订阅转换服务 =="
if [ -d /opt/subconverter ]; then
  if systemctl is-active --quiet subconverter 2>/dev/null; then ok "subconverter 运行中"
  else
    bad "subconverter 未运行"
    addfix "看日志: journalctl -u subconverter -n 30 --no-pager; systemctl restart subconverter"
  fi
  if [ -f /opt/subconverter/config.json ]; then
    SP=$(grep -o '"port"[^0-9]*[0-9]*' /opt/subconverter/config.json 2>/dev/null | grep -o '[0-9]*$' | head -1)
    if [ -n "$SP" ]; then
      HC=$(curl -s -m 4 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${SP}/health" 2>/dev/null)
      [ "$HC" = "200" ] && ok "subconverter 本机健康检查 200 (port $SP)" || warn "subconverter 健康检查失败 (port $SP, HTTP ${HC:-000})"
    fi
  fi
else
  info "未安装 /opt/subconverter"
fi

# ---------- 最近面板任务日志线索 ----------
echo ""
echo "== 最近任务日志线索 =="
CLUE_FOUND=0
for logf in $(ls -dt /tmp/dp-*/log 2>/dev/null | head -8); do
  [ -f "$logf" ] || continue
  grep -q '只读诊断\|read-only diagnosis' "$logf" 2>/dev/null && continue
  CLUE=$(grep -aE "Could not resolve host|Couldn't resolve|Temporary failure in name resolution|Failed to download metadata|Curl error|Connection (refused|timed out)|No route to host|Network is unreachable|\[X\]|错误|失败" "$logf" 2>/dev/null | tail -5)
  if [ -n "$CLUE" ]; then
    CLUE_FOUND=1
    info "最近一次失败任务 ($logf) 的报错:"
    printf '%s\n' "$CLUE" | sed 's/^/  /'
    if printf '%s' "$CLUE" | grep -qiE "resolve|name resolution"; then
      bad "最近任务失败原因: DNS 解析失败 (Could not resolve host)"
      addfix "修 DNS 后重跑: 在 /etc/resolv.conf 加 nameserver 223.5.5.5 / 119.29.29.29 / 1.1.1.1; 或 systemctl restart NetworkManager; 验证 getent hosts<域名>"
    elif printf '%s' "$CLUE" | grep -qiE "Failed to download metadata|Curl error"; then
      bad "最近任务失败原因: 软件源访问失败 (dnf/apt 拉元数据失败)"
      addfix "检查 DNS 与网络可达性; 稍后重跑脚本 (脚本已带 DNS 兜底重试)"
    elif printf '%s' "$CLUE" | grep -qiE "Timeout|timed out"; then
      bad "最近任务失败原因: 网络超时"
      addfix "检查本机出网/云安全组/DNS 后重跑"
    fi
  fi
  break
done
[ "$CLUE_FOUND" = "0" ] && info "没有找到失败任务日志线索"

# ---------- 结论 ----------
echo ""
echo "=============================================="
if [ "$ISSUES" -eq 0 ]; then
  echo " 结论: 未发现明显问题"
else
  echo " 结论: 发现 ${ISSUES} 个问题，修复建议:"
  n=0
  for f in "${FIX[@]}"; do
    n=$((n+1)); printf '  %d) %s\n' "$n" "$f"
  done
fi
echo "=============================================="
exit 0
