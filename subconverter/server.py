#!/usr/bin/env python3
# subconverter — 订阅转换服务 v5.1 (Python, 零依赖)
# 从 config.json 读取原始 VLESS/Hysteria2 链接 (至少一个), 按客户端 User-Agent 返回 sing-box / Clash / v2rayN 配置
# 用法: python3 server.py  (监听 127.0.0.1:31001)
#
# v6.0 (2026-12-14) 只保留规则集模式(硬编码全部剔除, 零硬编码):
#   - 域名分流全部走 mirror 自托管 rule_set(.srs/.mrs) / rule-provider, 顺序对齐 CF worker sub-rules
#   - DNS: dns-proxy=1.1.1.1 DoH 走代理隧道, final=dns-proxy (防污染)
#   - fakeip 掩码 198.18.0.0/16, 7890 mixed 入站, 支持 VLESS/HY2 双节点
#   - /rules 或 ?mode=rules 老链接仍可访问(输出与默认完全一致)
#   - 小火箭规则配置: ?target=conf(或 shadowrocket)返回内嵌固定配置(见 SHADOWROCKET_CONF 注释)
#
# v5.3 (2026-09-28) sing-box 输出写法对齐 CF worker(sub-rules) + IPv6 开关:
#   ① **关 v6 的做法(默认)**: tun 只配 v4 地址 + dns 里 AAAA 一律回 NOERROR 空答案 +
#      dns.strategy=ipv4_only; clash 侧 ipv6:false。⚠️ **不再用「route 里 ip_version:6 → reject」**——
#      2026-09-28 在 iOS 上实测那会让设备以为有 v6、App 去试 v6 后被拒 → 断网(见官方 issue #4434);
#      单栈节点必须关, 否则客户端解析到真 v6 地址后绕开隧道直连, 表现为"打开用不了"。
#      **双栈节点加 `?v6=on`** 打开(该变体按需现算, 不占缓存)。
#   ② 键序/写法一律照 **sing-box 自己序列化出来的样子**(Go 结构体顺序 / Listable 单项写标量 /
#      Go 时长写法), 所以 `sing-box format` 的输出与本服务输出逐字节相同, 用户对比不会有差异。
#   ③ 去掉 tun 的 mtu/stack —— stack 官方 1.15 弃用、1.17 移除(迁移 = 直接删该字段);
#      auto_redirect 官方只要求 Linux + auto_route, 不依赖 stack。
#
# v5.4 (2026-10-10) 小火箭规则配置改「内嵌固定配置」(修 DNS 泄漏):
#   老版实时拉 John Shall lazy.conf 去注释返回, 上游那份的 DNS 会泄漏(明文国内 DoH + 裸 IP +
#   ipv6=true), 我们只是转发、一字未改。现内嵌用户 2026-10-10 定稿的配置(基底同上游, 改了 5 处,
#   见 SHADOWROCKET_CONF 上方注释)。
#   ⚠️ 与 CF worker sub-rules 的 SHADOWROCKET_CONF 逐字节一致, 两边必须一起改。
#   ⚠️ raw=1 与默认输出不再有区别; 不再往 conf 注入节点行(节点走 base64 订阅导入, 本来就是两条链接分开用)。
#
# v5 (2026-08-21) 新增 Hysteria2 (HY2) 支持, 纯加法分支, VLESS-only 行为不变:
#   - config.json 可加可选 rawHy2Url (hysteria2:// 或 hy2://)
#   - HY2 支持端口跳跃: 单端口 / 端口段 a-b / 逗号混合 (sing-box: server_ports+hop_interval; clash: ports+hop-interval)
#   - 有 HY2 时输出双节点 selector (VLESS + HY2 可切换); 没填 HY2 时输出与 v4 逐字节一致
#
# v5.1 (2026-08-21) 支持仅 Hysteria2 (rawVlessUrl 可缺省), 服务名去掉 VLESS 改称"订阅转换服务"
import http.server, json, base64, os, re, time, urllib.request
from urllib.parse import urlparse, parse_qs, unquote
NL = chr(10)  # newline

CONFIG_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'config.json')

# ── 规则目录 (单源, 对应 hk /opt/fetch-rules.sh 拉取的 MetaCubeX + DustinWin) ──
# singbox 没有 fallback DNS,因为本来就不支持,多个dns组会增加问题,实测singbox引用去广告会导致路由器侧出问题

DNS = {
    # bootstrap 只用来解析 mirror/节点名(拉规则集之前)。2026-11-21 换成 119.29.29.29(腾讯 DNSPod 公共 DNS)。
    # 原来用的火山引擎公共 DNS 对权威在 Cloudflare/AWS 上的域名(cloudflare.com、本域)冷查询一律超时
    # → 客户端启动时报 'lookup mirror.pixl.xin: context deadline exceeded'。
    'bootstrap': '119.29.29.29', 'remote': '8.8.8.8',
    'adgServer': 'dns.alidns.com', 'adgPort': 443, 'adgPath': '/dns-query',
}
DASHBOARD_URL = 'https://mirror.pixl.xin/download/singbox-ui.zip'
RULE_SERVER = 'https://mirror.pixl.xin/rules'  # GEOIP 兜底库(自托管, IP→国家映射, 相对稳定)

# ─────────────────────────────────────────────────────────────
# 规则集模式(唯一模式; 硬编码已全部剔除)
# 集清单对齐 CF worker sub-rules(~/rule.worker.js): geosite 10 + geoip 3 + special 2。
# 🔒 不含 google-cn: 该集错误收录 mtalk.google.com/fonts.googleapis.com 等解析到全局
#    Google IP 的域名, 国内直连必超时(GCM 推送实测 i/o timeout); Google 整系走代理。
RULES_META_GEOSITE = ['private', 'cn', 'geolocation-!cn', 'category-ads-all',
                      'google', 'apple', 'microsoft', 'github', 'openai', 'telegram']
RULES_META_GEOIP = ['private', 'cn', 'telegram']
RULES_DUSTIN_SPECIAL = ['microsoft-cn', 'apple-cn']
RULES_SING_SKIP_GEOSITE = {'category-ads-all'}  # sing-box 侧不挂 ads 集(与 rule.worker.js 一致)
RULES_PROXY_DOMAIN_SETS = ['github', 'openai', 'telegram']   # 单项即标量: sing-box 序列化就是这么写的

# ─────────────────────────────────────────────────────────────
# 小火箭(Shadowrocket)规则配置(2026-09-11 新增旁路, ?target=conf)
# 🔴 2026-10-10 起为「内嵌固定配置」, 不再实时拉 John Shall lazy.conf:
#    老版是拉上游 lazy.conf 去注释后原样返回 —— 规则一个字都不是我们写的, 所以上游那份的
#    DNS 泄漏(明文国内 DoH + 裸 IP + ipv6=true)一字不差地传给了客户端。
#    内嵌这份的基底同样是上游 lazy.conf 去注释版, 按用户 2026-10-10 定稿改了 5 处:
#      ① DNS 防泄漏四行(direct-dns-server / DoT dns-server / DoT fallback / ipv6=false)
#      ② skip-proxy 后缀写法 *.x → .x  ③ [Rule] 开头两条直连(perfops/byte-test)
#      ④ [URL Rewrite] 补单引号  ⑤ 去掉 [Proxy] 与 [Proxy Group] 空段
#    ⚠️ 必须与 CF worker sub-rules(~/rule.worker.js 的 SHADOWROCKET_CONF)**逐字节一致** ——
#       同一天改的, 以后两边一起改; 校验 = 比对两边生成的小火箭配置 md5。
#    ⚠️ `raw` 参数保留兼容: 现在与默认返回同一份(老 raw=1 = 上游原文 + 注入节点行)。
LEGACY_CONF = NL.join([
    "[General]",
    "direct-dns-server = https://dns.alidns.com/dns-query,https://doh.pub/dns-query",
    "skip-proxy = 192.168.0.0/16,10.0.0.0/8,172.16.0.0/12,localhost,.local,captive.apple.com,.ccb.com,.abchina.com.cn,.psbc.com,www.baidu.com,www.163.com",
    "tun-excluded-routes = 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.88.99.0/24, 192.168.0.0/16, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 255.255.255.255/32, 239.255.255.250/32, ff02::fb/128",
    "dns-server = tls://1.1.1.1,tls://8.8.8.8",
    "fallback-dns-server = tls://8.8.4.4,tls://1.0.0.1",
    "ipv6 = false",
    "prefer-ipv6 = false",
    "dns-direct-system = false",
    "icmp-auto-reply = true",
    "always-reject-url-rewrite = false",
    "private-ip-answer = true",
    "dns-direct-fallback-proxy = true",
    "hijack-dns = 8.8.8.8:53,8.8.4.4:53",
    "udp-policy-not-supported-behaviour = REJECT",
    "block-quic = all-proxy",
    "",
    "[Rule]",
    "DOMAIN-SUFFIX,perfops.cloudflareperf.com,DIRECT",
    "DOMAIN-SUFFIX,byte-test.com,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/iab0x00/ProxyRules/main/Rule/AI.txt,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/YouTube/YouTube.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Netflix/Netflix.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Disney/Disney.list,PROXY",
    "DOMAIN-SUFFIX,litix.io,PROXY",
    "DOMAIN-SUFFIX,discomax.com,PROXY",
    "DOMAIN-SUFFIX,brightline.tv,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/HBO/HBO.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Spotify/Spotify.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Telegram/Telegram.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/PayPal/PayPal.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Twitter/Twitter.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Facebook/Facebook.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Amazon/Amazon.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Sony/Sony.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Nintendo/Nintendo.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Epic/Epic.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/SteamCN/SteamCN.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Steam/Steam.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Game/Game.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/GitHub/GitHub.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Microsoft/Microsoft.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Google/Google.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/QuantumultX/Apple/Apple.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/BiliBili/BiliBili.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/NetEaseMusic/NetEaseMusic.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Baidu/Baidu.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/DouBan/DouBan.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/QuantumultX/WeChat/WeChat.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Sina/Sina.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Zhihu/Zhihu.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/XiaoHongShu/XiaoHongShu.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/DouYin/DouYin.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/TikTok/TikTok.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/QuantumultX/Global/Global.list,PROXY",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/QuantumultX/China/China.list,DIRECT",
    "RULE-SET,https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Shadowrocket/Lan/Lan.list,DIRECT",
    "GEOIP,CN,DIRECT",
    "FINAL,PROXY",
    "",
    "[Host]",
    "*.apple.com = server:system",
    "*.icloud.com = server:system",
    "localhost = 127.0.0.1",
    "",
    "[URL Rewrite]",
    "'^https?://(www.)?g.cn' 'https://www.google.com' 302",
    "'^https?://(www.)?google.cn' 'https://www.google.com' 302",
    "",
    "[MITM]",
    "hostname = *.google.cn"
]) + NL
SHADOWROCKET_CONF = '[General]\ndirect-dns-server = https://dns.alidns.com/dns-query,https://doh.pub/dns-query\nskip-proxy = 192.168.0.0/16,10.0.0.0/8,172.16.0.0/12,localhost,.local,captive.apple.com,.ccb.com,.abchina.com.cn,.psbc.com,www.baidu.com,www.163.com\ntun-excluded-routes = 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.88.99.0/24, 192.168.0.0/16, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 255.255.255.255/32, 239.255.255.250/32, ff02::fb/128\ndns-server = tls://1.1.1.1,tls://8.8.8.8\nfallback-dns-server = tls://8.8.4.4,tls://1.0.0.1\nipv6 = false\nprefer-ipv6 = false\ndns-direct-system = false\nicmp-auto-reply = true\nalways-reject-url-rewrite = false\nprivate-ip-answer = true\ndns-direct-fallback-proxy = true\nhijack-dns = 8.8.8.8:53,8.8.4.4:53\nudp-policy-not-supported-behaviour = REJECT\nblock-quic = all-proxy\n\n[Rule]\nDOMAIN,mirror.pixl.xin,DIRECT\nDOMAIN,page.pixl.xin,DIRECT\nDOMAIN,mirrors.pixl.xin,DIRECT\nDOMAIN-SUFFIX,perfops.cloudflareperf.com,DIRECT\nDOMAIN-SUFFIX,byte-test.com,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/private.list,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/microsoft-cn.list,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/apple-cn.list,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/apple.list,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/google-play.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/google.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/youtube.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/openai.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/anthropic.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/category-ai-chat-!cn.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/github.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/docker.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/telegram.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/discord.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/twitter.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/facebook.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/instagram.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/microsoft.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/netflix.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/disney.list,PROXY\nDOMAIN-SUFFIX,litix.io,PROXY\nDOMAIN-SUFFIX,discomax.com,PROXY\nDOMAIN-SUFFIX,brightline.tv,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/hbo.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/spotify.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/tiktok.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/paypal.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/steam-cn.list,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/steam.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/epicgames.list,PROXY\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/bilibili.list,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/cn.list,DIRECT\nGEOIP,CN,DIRECT\nRULE-SET,https://mirror.pixl.xin/rules/shadowrocket/geolocation-!cn.list,PROXY\nFINAL,PROXY\n\n[Host]\n*.apple.com = server:system\n*.icloud.com = server:system\nlocalhost = 127.0.0.1\n'
SHADOWROCKET_CACHE_TTL = 3600


# ── 缓存 ──
_cache = {'mtime': 0, 'singbox': None, 'singbox_router': None, 'singbox_no_ui': None, 'singbox_router_no_ui': None, 'clash': None, 'raw_vless': None, 'node_name': 'node'}


def _url_fragment(raw):
    """取链接 # 后的节点显示名(如 vless://…#node → 'node'),无 # 返回 ''"""
    if not raw:
        return ''
    i = raw.find('#')
    return raw[i + 1:] if i >= 0 else ''


def parse_vless(raw_url):
    u = urlparse(raw_url)
    qs = parse_qs(u.query)
    return {
        'address': u.hostname, 'port': u.port or 443,
        'uuid': u.username, 'flow': qs.get('flow', ['xtls-rprx-vision'])[0],
        'sni': qs.get('sni', [''])[0], 'pbk': qs.get('pbk', [''])[0],
        'sid': qs.get('sid', [''])[0], 'spx': qs.get('spx', [''])[0],
        'encryption': qs.get('encryption', ['none'])[0],
    }


def parse_hysteria2(raw, fallback_name='node'):
    """解析 hysteria2:// 或 hy2:// 链接。支持端口跳跃: 单端口 / 端口段 a-b / 逗号混合。

    返回 dict: {type, name, address, port, server_ports, hop_interval,
                password, obfs, obfs_password, sni, insecure, alpn}
    server_ports 为 None (单端口) 或 ['20000:30000', '40000', ...] 形态 (端口段转冒号)。
    """
    if raw.startswith('hy2://'):
        scheme_len = 6
    elif raw.startswith('hysteria2://'):
        scheme_len = 12
    else:
        raise ValueError('无效 Hysteria2 URL (必须以 hysteria2:// 或 hy2:// 开头)')

    without_scheme = raw[scheme_len:]
    hash_idx = without_scheme.find('#')
    without_hash = without_scheme[:hash_idx] if hash_idx >= 0 else without_scheme
    hash_part = without_scheme[hash_idx + 1:] if hash_idx >= 0 else ''
    q_idx = without_hash.find('?')
    before_query = without_hash[:q_idx] if q_idx >= 0 else without_hash
    query = without_hash[q_idx + 1:] if q_idx >= 0 else ''
    qs = parse_qs(query)

    at = before_query.rfind('@')
    if at <= 0:
        raise ValueError('Hysteria2 URL 缺少 password@host')
    password = before_query[:at]
    host_port = before_query[at + 1:]

    # host[:portpart] 解析 (支持 IPv6 [::1])
    hp = host_port.rstrip('/')
    if hp.startswith('['):
        end = hp.find(']')
        if end == -1:
            raise ValueError('IPv6 地址缺少 ]')
        server = hp[1:end]
        port_part = hp[end + 1:].lstrip(':') or '443'
    else:
        colon = hp.rfind(':')
        if colon == -1:
            server, port_part = hp, '443'
        else:
            server, port_part = hp[:colon], hp[colon + 1:] or '443'

    # 端口列表/段 → server_ports (['20000:30000', '40000'])
    tokens = [t for t in port_part.split(',') if t]
    if not tokens:
        raise ValueError('Hysteria2 URL 缺少端口')
    first_port = None
    server_ports = None
    norm = []
    has_range_or_multi = False
    for token in tokens:
        m = re.match(r'^(\d+)(?:-(\d+))?$', token)
        if not m:
            raise ValueError(f'无效端口/端口段: {token}')
        a, b = int(m.group(1)), int(m.group(2)) if m.group(2) else None
        b = b if b is not None else a
        if not (1 <= a <= 65535 and 1 <= b <= 65535 and b >= a):
            raise ValueError(f'无效端口/端口段: {token}')
        if first_port is None:
            first_port = a
        if m.group(2):
            has_range_or_multi = True
            norm.append(f'{a}:{b}')
        else:
            if len(tokens) > 1:
                has_range_or_multi = True
            norm.append(str(a))
    if has_range_or_multi:
        server_ports = norm

    name = unquote(hash_part) if hash_part else fallback_name
    obfs_type = qs.get('obfs', [''])[0]
    alpn_raw = qs.get('alpn', ['h3'])[0]
    alpn = [s.strip() for s in alpn_raw.split(',') if s.strip()]

    return {
        'type': 'hysteria2',
        'name': name,
        'address': server,
        'port': first_port,
        'server_ports': server_ports,
        'hop_interval': qs.get('hop-interval', ['300s'])[0],
        'password': password,
        'obfs': obfs_type,
        'obfs_password': qs.get('obfs-password', [''])[0],
        'sni': qs.get('sni', [''])[0] or server,
        'insecure': qs.get('insecure', [''])[0] == '1',
        'alpn': alpn,
    }


# singbox 不生成 ads 规则集(广告拦截由自建 DoH/AGH 处理, 且 singbox 规则未引用)

def _vless_outbound(node):
    """VLESS 出站 (键序与 v4 完全一致, 保证 VLESS-only 逐字节不变)"""
    return {
        'type': 'vless',
        'tag': node['name'],
        'server': node['address'],
        'server_port': int(node['port']),
        'uuid': node['uuid'],
        'flow': node['flow'],
        'tls': {
            'enabled': True,
            'server_name': node['sni'],
            'utls': {'enabled': True, 'fingerprint': 'chrome'},
            'reality': {'enabled': True, 'public_key': node['pbk'], 'short_id': node['sid']},
        },
    }


def _one(v):
    """sing-box 的 Listable 字段只有一项时会序列化成标量 —— 照它的写法输出, 两边逐字一致。"""
    return v[0] if isinstance(v, list) and len(v) == 1 else v


def _go_dur(raw, fallback='5m0s'):
    """时长写 Go 的 Duration 写法('300s'→'5m0s') —— sing-box 序列化出来就是这个样子。"""
    s = str(raw or '').strip() or fallback
    m = re.fullmatch(r'(\d+)([smh])', s)
    if not m:
        return s
    sec = int(m.group(1)) * {'s': 1, 'm': 60, 'h': 3600}[m.group(2)]
    h, rem = divmod(sec, 3600)
    mi, se = divmod(rem, 60)
    return (f'{h}h' if h else '') + (f'{mi}m' if h or mi else '') + f'{se}s'


def _hy2_outbound(node):
    """Hysteria2 出站 (支持端口跳跃: server_ports + hop_interval)。键序 = sing-box 序列化顺序。"""
    ob = {
        'type': 'hysteria2',
        'tag': node['name'],
        'server': node['address'],
        'server_port': node['port'],
    }
    if node.get('server_ports'):
        ob['server_ports'] = _one(node['server_ports'])
        ob['hop_interval'] = _go_dur(node.get('hop_interval'))
    if node.get('obfs'):
        ob['obfs'] = {'type': node['obfs'], 'password': node.get('obfs_password') or ''}
    ob['password'] = node['password']
    tls = {'enabled': True, 'server_name': node.get('sni') or node['address']}
    if node.get('insecure'):
        tls['insecure'] = True
    if node.get('alpn'):
        tls['alpn'] = _one(node['alpn'])
    ob['tls'] = tls
    return ob


def _singbox_skeleton(nodes, router_mode=False, v6_on=False, with_ui=True):
    """sing-box 配置骨架(节点 outbounds / tun / DNS servers / http_clients / experimental)。
    分流规则由 build_singbox 注入规则集版(dns.rules / route.rules / route.rule_set)。"""
    proxy_tag = 'proxy'

    outbounds = []
    for n in nodes:
        outbounds.append(_vless_outbound(n) if n.get('type') != 'hysteria2' else _hy2_outbound(n))
    node_tags = [o['tag'] for o in outbounds]
    outbounds.append({'type': 'selector', 'tag': proxy_tag, 'outbounds': node_tags, 'default': node_tags[0]})
    outbounds.append({'type': 'direct', 'tag': 'direct'})

    # 默认(v6_on=False): 只配 v4 —— 设备「没有 v6」, 系统判定无 IPv6, App 老实走 v4(见 VERSIONS ⑨)。
    #   不写 dns_address: 官方语义 = 从 address 里第一个 IPv4 后面那个地址派生, 只有 v4 时必然就是 172.19.0.2。
    # ?v6=on(双栈节点): 把 v6 地址加回 tun —— 设备重新「有 v6」, v6 流量进隧道按规则走(国内直连/国外走代理);
    #   同时**显式把接口 DNS 写回 v4**: address 里有 v6 时官方会多派生一条 v6 DNS(fdfe:dcba:9876::2),
    #   那是以前 Windows nslookup 报 No response 的坑源。键序照 sing-box 序列化(address → dns_address → auto_route)。
    tun = {'type': 'tun', 'tag': 'tun-in', 'interface_name': 'singbox',
           'address': _one(['172.19.0.1/30', 'fdfe:dcba:9876::1/126'] if v6_on else ['172.19.0.1/30']),
           **({'dns_address': _one(['172.19.0.2'])} if v6_on else {}),
           'auto_route': True}
    if not router_mode:
        tun['strict_route'] = True      # 键序: sing-box 里 auto_redirect 排在 strict_route 前
    # 不写 mtu/stack = 走 sing-box 默认。⚠️ 路由模式**不能**再写 stack: sing-box 1.15 弃用、
    # 1.17 移除(官方迁移 = 直接删掉该字段, 改用 sing-tun 自带协议栈); auto_redirect 官方只要求
    # Linux + auto_route, 不依赖 stack, 所以只留 auto_redirect。
    if router_mode:
        tun['auto_redirect'] = True
        tun['strict_route'] = True

    cfg = {
        'log': {'level': 'warn', 'timestamp': True},
        'dns': {
            'servers': [
                # 注意:1.12+ 里 DNS server 不带 detour 即默认走空 direct,显式写 'detour': 'direct' 会报
                # "detour to an empty direct outbound makes no sense" 直接 fatal。dns-bootstrap/dns-direct 保持无 detour。
                {'type': 'udp', 'tag': 'dns-bootstrap', 'server': DNS['bootstrap']},
                {'type': 'https', 'tag': 'dns-direct', 'domain_resolver': 'dns-bootstrap',
                 'server': DNS['adgServer'], 'server_port': DNS['adgPort'], 'path': DNS['adgPath']},
                # dns-proxy 用 DoH(1.1.1.1) 走隧道: TCP传输VLESS也稳 + 加密 + 防污染(与 sub-rules 对齐)
                {'type': 'https', 'tag': 'dns-proxy', 'detour': proxy_tag, 'server': '1.1.1.1',
                 'server_port': 443, 'path': '/dns-query'},
                {'type': 'fakeip', 'tag': 'dns-fakeip', 'inet4_range': '198.18.0.0/16'},
            ],
            'rules': [],
            'final': 'dns-proxy',
        },
        # 1.14+: 远程规则集下载走直连(download_detour 已弃用, 1.16 移除)。⚠️ 不能写 'detour':'direct'
        # —— 规则集下载发生在 outbound 初始化前, direct 还是空的, 会 fatal "detour to an empty
        # direct outbound makes no sense"(同 DNS 坑, 实测复现); 不带 detour 的 http_client 默认即直连。
        # version 2 = 新版 HTTP 客户端实现(与用户手头配置一致)
        'http_clients': [{'tag': 'direct-client', 'version': 2}],
        'inbounds': [
            tun,
            {'type': 'mixed', 'tag': 'mixed-in', 'listen': '0.0.0.0', 'listen_port': 7890},
        ],
        'outbounds': outbounds,
        'route': {
            'rules': [],
            'rule_set': [],
            'final': proxy_tag,
            'auto_detect_interface': True,
            'default_domain_resolver': 'dns-bootstrap',
            'default_http_client': 'direct-client',
        },
        'experimental': {
            'cache_file': {'enabled': True, 'store_fakeip': True},
            'clash_api': {
                'external_controller': '0.0.0.0:9090',
                # 手机(尤其 SFA/SFI)不需要面板且 UI zip 近 10MB, 启动时去下会拖慢甚至卡住;
                # 按 UA 只给路由器/桌面返回 external_ui 字段 (with_ui=False 时去掉这三个)
                **({'external_ui': 'ui',
                    'external_ui_download_url': DASHBOARD_URL,
                    'external_ui_download_detour': 'direct'} if with_ui else {}),
                'default_mode': 'rule',
                'access_control_allow_private_network': True,
            },
        },
    }
    if not v6_on:
        # 关 v6 之二: DNS 只解析 A(键序排在 final 之后 = sing-box 序列化顺序; 不是"拒")
        cfg['dns'] = {**cfg['dns'], 'strategy': 'ipv4_only'}
    return cfg


def _clash_vless_lines(node, q):
    """VLESS clash proxy 块 (与 v4 逐字节一致)"""
    return [
        f'  - name: {q(node["name"])}',
        '    type: vless',
        f'    server: {q(node["address"])}',
        f'    port: {node["port"]}',
        f'    uuid: {q(node["uuid"])}',
        '    udp: true',
        '    network: tcp',
        f'    flow: {q(node["flow"])}',
        '    tls: true',
        f'    servername: {q(node["sni"])}',
        '    client-fingerprint: chrome',
        '    reality-opts:',
        f'      public-key: {q(node["pbk"])}',
        f'      short-id: {q(node["sid"])}',
    ]


def _clash_hy2_lines(node, q):
    """Hysteria2 clash proxy 块 (支持端口跳跃: ports + hop-interval)"""
    lines = [
        f'  - name: {q(node["name"])}',
        '    type: hysteria2',
        f'    server: {q(node["address"])}',
    ]
    if node.get('server_ports'):
        ports_str = ','.join(p.replace(':', '-') for p in node['server_ports'])
        lines.append(f'    ports: {q(ports_str)}')
        lines.append('    hop-interval: 300')
    else:
        lines.append(f'    port: {node["port"]}')
    lines.append(f'    password: {q(node["password"])}')
    if node.get('obfs'):
        lines.append(f'    obfs: {q(node["obfs"])}')
        lines.append(f'    obfs-password: {q(node.get("obfs_password") or "")}')
    lines.append(f'    sni: {q(node.get("sni") or node["address"])}')
    if node.get('insecure'):
        lines.append('    skip-cert-verify: true')
    if node.get('alpn'):
        lines.append(f'    alpn: {json.dumps(node["alpn"])}')
    lines.append('    udp: true')
    return lines


def _clash_skeleton(nodes, v6_on=False):
    q = lambda s: json.dumps(str(s), ensure_ascii=False)
    proxy = []
    for n in nodes:
        if n.get('type') == 'hysteria2':
            proxy += _clash_hy2_lines(n, q)
        else:
            proxy += _clash_vless_lines(n, q)
    node_names = [n['name'] for n in nodes]
    dns_lines = [
        '  use-hosts: true',
        '  cache-algorithm: arc',
        '  prefer-h3: false',
        '  use-system-hosts: true',
        '  respect-rules: false',
        '  default-nameserver:',
        '    - 223.5.5.5',
        f'    - {DNS["bootstrap"]}',
        '  nameserver:',
        '    - "https://1.1.1.1/dns-query#PROXY"',
        '    - "https://8.8.8.8/dns-query#PROXY"',
        '  nameserver-policy:',
        '    "rule-set:cn":',
        '      - "https://doh.pub/dns-query"',
        '      - "https://dns.alidns.com/dns-query"',
        '    "rule-set:private":',
        '      - "https://doh.pub/dns-query"',
        '    "rule-set:dw-microsoft-cn":',
        '      - "https://doh.pub/dns-query"',
        '    "rule-set:dw-apple-cn":',
        '      - "https://doh.pub/dns-query"',
        '  proxy-server-nameserver:',
        '    - "https://doh.pub/dns-query"',
        '  direct-nameserver:',
        '    - "https://doh.pub/dns-query"',
        '    - "https://dns.alidns.com/dns-query"',
        '  direct-nameserver-follow-policy: false',
    ]
    lines = [
        'mixed-port: 7890',
        'allow-lan: true',
        "bind-address: '*'",
        'mode: rule',
        'log-level: info',
        f'ipv6: {"true" if v6_on else "false"}',
        'unified-delay: true',
        'profile:',
        '  store-selected: true',
        '  store-fake-ip: true',
        'dns:',
        '  enable: true',
        f'  ipv6: {"true" if v6_on else "false"}',
        '  enhanced-mode: fake-ip',
        '  fake-ip-range: 198.18.0.1/16',
        *dns_lines,
        '  fake-ip-filter:',
        '    - "*.lan"',
        '    - localhost.ptlogin2.qq.com',
        '    - dns.msftncsi.com',
        '    - "*.srv.nintendo.net"',
        '    - "*.stun.playstation.net"',
        '    - "*.xboxlive.com"',
        '    - "*.battle.net"',
        '    - "*.steamserver.net"',
        'proxies:',
    ]
    lines.extend(proxy)
    lines += [
        'proxy-groups:',
        '  - name: PROXY',
        '    type: select',
        f'    proxies: [{", ".join(q(x) for x in node_names)}]',
        '  - name: GLOBAL',
        '    type: select',
        '    proxies: ["PROXY", "DIRECT", "REJECT"]',
        'rules:',
    ]
    return NL.join(lines) + NL


def build_clash(nodes, v6_on=False):
    """规则集模式 clash(config.yaml): 规则集(mrs) + RULE-SET 规则, 顺序对齐 rule.worker.js。"""
    q = lambda s: json.dumps(str(s), ensure_ascii=False)
    lines = _clash_skeleton(nodes, v6_on).rstrip(NL).split(NL)
    out = lines[:lines.index('rules:')] + ['rule-providers:']
    for name, behavior, url, path in _rules_clash_providers():
        out += ['  ' + q(name) + ':',
                '    type: http',
                '    behavior: ' + behavior,
                '    format: mrs',
                '    url: ' + q(url),
                '    path: ' + q(path),
                '    interval: 86400']
    rules = ['RULE-SET,category-ads-all,REJECT',
             'RULE-SET,private,DIRECT',
             'RULE-SET,dw-microsoft-cn,DIRECT',
             'RULE-SET,dw-apple-cn,DIRECT',
             'RULE-SET,apple,DIRECT']
    for name in ['google', 'github', 'openai', 'microsoft', 'telegram', 'geoip-telegram']:
        rules.append('RULE-SET,' + name + ',PROXY')
    rules += ['RULE-SET,cn,DIRECT',
              'RULE-SET,geoip-cn,DIRECT',
              'RULE-SET,geoip-private,DIRECT',
              'RULE-SET,geolocation-!cn,PROXY',
              'MATCH,PROXY']
    out.append('rules:')
    for r in rules:
        out.append('  - ' + q(r))
    return NL.join(out) + NL


def _rules_rule_server_host():
    try:
        return urlparse(RULE_SERVER).hostname or ''
    except Exception:
        return ''


def _literal_ip_cidr(address):
    a = str(address or '').strip()
    if re.match(r'^\d{1,3}(?:\.\d{1,3}){3}$', a):
        return a + '/32'
    if ':' in a:
        return '[' + a + ']/128'
    return None


def _rules_sing_rule_sets():
    """14 个远程规则集(9 geosite + 3 geoip + 2 special), 全走 mirror 自托管。"""
    out = []
    for name in RULES_META_GEOSITE:
        if name in RULES_SING_SKIP_GEOSITE:
            continue
        out.append({'type': 'remote', 'tag': name,
                    'url': RULE_SERVER + '/sing/geosite/' + name + '.srs', 'update_interval': '24h0m0s'})
    for name in RULES_META_GEOIP:
        out.append({'type': 'remote', 'tag': 'geoip-' + name,
                    'url': RULE_SERVER + '/sing/geoip/' + name + '.srs', 'update_interval': '24h0m0s'})
    for name in RULES_DUSTIN_SPECIAL:
        out.append({'type': 'remote', 'tag': 'dw-' + name,
                    'url': RULE_SERVER + '/sing/special/' + name + '.srs', 'update_interval': '24h0m0s'})
    return out


def _rules_clash_providers():
    """clash(mihomo) 的 mrs rule-providers: geosite 10 + geoip 3 + special 2 = 15。"""
    out = []
    for name in RULES_META_GEOSITE:
        out.append((name, 'domain', RULE_SERVER + '/mihomo/geosite/' + name + '.mrs',
                    './ruleset/' + name + '.mrs'))
    for name in RULES_META_GEOIP:
        out.append(('geoip-' + name, 'ipcidr', RULE_SERVER + '/mihomo/geoip/' + name + '.mrs',
                    './ruleset/geoip-' + name + '.mrs'))
    for name in RULES_DUSTIN_SPECIAL:
        out.append(('dw-' + name, 'domain', RULE_SERVER + '/mihomo/special/' + name + '.mrs',
                    './ruleset/dw-' + name + '.mrs'))
    return out


def build_singbox(nodes, router_mode=False, v6_on=False, with_ui=True):
    """规则集模式 sing-box: 复用 _singbox_skeleton 的骨架(outbounds/tun/DNS servers/http_clients/
    experimental 全同), 填 dns.rules / route.rules / route.rule_set 三段(顺序对齐 rule.worker.js)。
    顺序铁律: private/dw-*-cn/apple 直连排最前 → google/microsoft/域名代理 → cn/geoip-cn 国内兜底 →
    geolocation-!cn 境外兜底。关 v6 的做法见 _singbox_skeleton 文档串。"""
    cfg = _singbox_skeleton(nodes, router_mode, v6_on, with_ui)
    proxy_tag = 'proxy'
    node_hosts = list(dict.fromkeys(n['address'] for n in nodes))  # 去重(双节点常同域)
    node_ip_cidrs = [x for x in (_literal_ip_cidr(h) for h in node_hosts) if x]
    bootstrap_hosts = [h for h in [_rules_rule_server_host()] + node_hosts if h]
    qtypes = ['A', 'AAAA'] if v6_on else 'A'

    dns_rules = [
        # 关 v6 之一: AAAA 一律回 NOERROR 空答案
        *([] if v6_on else [{'query_type': 'AAAA', 'action': 'predefined', 'rcode': 'NOERROR'}]),
        {'clash_mode': 'direct', 'server': 'dns-direct'},
        {'clash_mode': 'global', 'server': 'dns-proxy'},
        {'domain': _one(bootstrap_hosts), 'server': 'dns-bootstrap'},
        {'rule_set': 'private', 'server': 'dns-direct'},
        {'rule_set': ['dw-microsoft-cn', 'dw-apple-cn'], 'server': 'dns-direct'},
        {'rule_set': 'apple', 'server': 'dns-direct'},
        {'query_type': qtypes, 'rule_set': 'google', 'server': 'dns-fakeip'},
        {'rule_set': 'google', 'server': 'dns-proxy'},
        {'query_type': qtypes, 'rule_set': 'microsoft', 'server': 'dns-fakeip'},
        {'rule_set': 'microsoft', 'server': 'dns-proxy'},
    ]
    for rs in RULES_PROXY_DOMAIN_SETS:
        dns_rules.append({'query_type': qtypes, 'rule_set': rs, 'server': 'dns-fakeip'})
    for rs in RULES_PROXY_DOMAIN_SETS:
        dns_rules.append({'rule_set': rs, 'server': 'dns-proxy'})
    dns_rules += [
        {'rule_set': 'cn', 'server': 'dns-direct'},
        {'query_type': qtypes, 'rule_set': 'geolocation-!cn', 'server': 'dns-fakeip'},
        {'rule_set': 'geolocation-!cn', 'server': 'dns-proxy'},
    ]

    route_rules = [
        # ⚠️ DNS 劫持排在 clash_mode 之前(同上)
        {'action': 'sniff'},
        {'protocol': 'dns', 'action': 'hijack-dns'},
        # v6 不在这里「拒」了(2026-09-28): 拒会回 RST, 系统反而以为 v6 可用、App 继续试 v6;
        #   改成「不给 tun 配 v6 地址」→ 系统判定没有 IPv6 → App 老实走 v4(issue #4434)
        {'clash_mode': 'direct', 'outbound': 'direct'},
        {'clash_mode': 'global', 'outbound': proxy_tag},
        {'domain': _one(bootstrap_hosts), 'outbound': 'direct'},
    ]
    if node_ip_cidrs:
        route_rules.append({'ip_cidr': _one(node_ip_cidrs), 'outbound': 'direct'})
    route_rules += [
        {'rule_set': 'private', 'outbound': 'direct'},
        {'rule_set': ['dw-microsoft-cn', 'dw-apple-cn'], 'outbound': 'direct'},
        {'rule_set': 'apple', 'outbound': 'direct'},
        {'rule_set': 'geoip-private', 'outbound': 'direct'},
        {'rule_set': 'google', 'outbound': proxy_tag},
        {'rule_set': 'microsoft', 'outbound': proxy_tag},
    ]
    for rs in RULES_PROXY_DOMAIN_SETS:
        route_rules.append({'rule_set': rs, 'outbound': proxy_tag})
    route_rules += [
        {'rule_set': 'geoip-telegram', 'outbound': proxy_tag},
        {'rule_set': 'cn', 'outbound': 'direct'},
        {'rule_set': 'geoip-cn', 'outbound': 'direct'},
        {'rule_set': 'geolocation-!cn', 'outbound': proxy_tag},
        {'ip_is_private': True, 'outbound': 'direct'},
    ]

    cfg['dns']['rules'] = dns_rules
    cfg['route']['rules'] = route_rules
    cfg['route']['rule_set'] = _rules_sing_rule_sets()
    return cfg


_sr_cache = {'stamp': None, 'ts': 0.0, 'body': None}


def get_shadowrocket(c, raw=False):
    """小火箭规则配置(旁路, 按需生成 + 1 小时缓存)。

    🔴 2026-10-10 起为「内嵌固定配置」, 不再实时拉 John Shall lazy.conf —— 内容与 CF worker
    sub-rules(~/rule.worker.js 的 SHADOWROCKET_CONF)逐字节一致, 两边一起改。
    老版拉上游去注释后原样返回, 自己一字未写, 所以上游的 DNS 泄漏被原样转发; 现已修。

    `raw` 参数保留兼容: 现在与默认返回同一份(老 raw=1 是懒人配置原文 + 注入节点行)。
    老实现里的 _sr_clean_conf / _sr_fetch_lazy / _sr_node_line 随内嵌一并移除。
    """
    stamp = (c.get('mtime', 0), bool(raw))
    if _sr_cache.get('stamp') == stamp and _sr_cache.get('body') is not None \
            and (time.time() - _sr_cache.get('ts', 0.0)) < SHADOWROCKET_CACHE_TTL:
        return _sr_cache['body']
    body = SHADOWROCKET_CONF
    _sr_cache['stamp'] = stamp
    _sr_cache['ts'] = time.time()
    _sr_cache['body'] = body
    return body


def _load_nodes_for_rules():
    """解析 config.json 里的原始节点链接。"""
    with open(CONFIG_PATH) as f:
        raw = json.load(f)
    raw_vless = raw.get('rawVlessUrl', '').strip()
    raw_hy2 = raw.get('rawHy2Url', '').strip()
    name = raw.get('nodeName') or _url_fragment(raw_vless) or 'node'
    nodes = []
    if raw_vless:
        if not raw_vless.startswith('vless://'):
            raise ValueError('config.json 的 rawVlessUrl 不是 vless:// 开头')
        v = parse_vless(raw_vless)
        v['name'] = name
        nodes.append(v)
    if raw_hy2:
        if not (raw_hy2.startswith('hysteria2://') or raw_hy2.startswith('hy2://')):
            raise ValueError('config.json 的 rawHy2Url 不是 hysteria2:// 或 hy2:// 开头')
        nodes.append(parse_hysteria2(raw_hy2, raw.get('hy2NodeName') or 'node'))
    if not nodes:
        raise ValueError('config.json 需要 rawVlessUrl 和/或 rawHy2Url (至少一个)')
    return nodes


def _is_sr_conf_path(path):
    """小火箭 conf 的「带名字」路径(2026-11-03), 规则与 CF worker 的 rule.worker.js 一致:
         /<P>.conf          /<P>/<名字>.conf          /<P>.conf/<名字>
    只按「后缀形态」判断, 不校验前缀 <P>(随机路径): 前缀由 nginx 的 location 把关
    (server.py 只监听 127.0.0.1, 外部到不了), 名字单段、不参与任何逻辑。
    /health、/rules 及无 .conf 的路径不受影响; ?target=conf 老写法仍然有效。"""
    parts = [x for x in path.split('?', 1)[0].split('/') if x != '']
    if len(parts) == 1:
        return parts[0].endswith('.conf') and len(parts[0]) > len('.conf')
    if len(parts) == 2:
        return (parts[1].endswith('.conf') and len(parts[1]) > len('.conf')) or \
               (parts[0].endswith('.conf') and len(parts[0]) > len('.conf'))
    return False


def get_configs(v6_on=False):
    """配置生成(唯一模式=规则集)。返回 dict: raw_vless/raw_hy2/singbox/singbox_router/clash/mtime/nodes。"""
    try:
        mtime = os.path.getmtime(CONFIG_PATH)
    except OSError:
        mtime = 0
    if mtime != _cache['mtime']:
        with open(CONFIG_PATH) as f:
            raw = json.load(f)
        raw_vless = raw.get('rawVlessUrl', '').strip()
        raw_hy2 = raw.get('rawHy2Url', '').strip()
        name = raw.get('nodeName') or _url_fragment(raw_vless) or 'node'
        nodes = _load_nodes_for_rules()
        _cache['mtime'] = mtime
        _cache['raw_vless'] = raw_vless or None
        _cache['raw_hy2'] = raw_hy2 or None
        _cache['node_name'] = name
        _cache['nodes'] = nodes
        _cache['singbox'] = json.dumps(build_singbox(nodes), indent=2, ensure_ascii=False)
        _cache['singbox_router'] = json.dumps(build_singbox(nodes, router_mode=True), indent=2, ensure_ascii=False)
        _cache['singbox_no_ui'] = json.dumps(build_singbox(nodes, with_ui=False), indent=2, ensure_ascii=False)
        _cache['singbox_router_no_ui'] = json.dumps(build_singbox(nodes, router_mode=True, with_ui=False),
                                                    indent=2, ensure_ascii=False)
        _cache['clash'] = build_clash(nodes)
    if v6_on:
        nodes = _cache.get('nodes') or []
        return dict(_cache,
                    singbox=json.dumps(build_singbox(nodes, v6_on=True), indent=2, ensure_ascii=False),
                    singbox_router=json.dumps(build_singbox(nodes, router_mode=True, v6_on=True),
                                              indent=2, ensure_ascii=False),
                    singbox_no_ui=json.dumps(build_singbox(nodes, v6_on=True, with_ui=False),
                                             indent=2, ensure_ascii=False),
                    singbox_router_no_ui=json.dumps(build_singbox(nodes, router_mode=True, v6_on=True, with_ui=False),
                                                    indent=2, ensure_ascii=False),
                    clash=build_clash(nodes, v6_on=True))
    return _cache

class Handler(http.server.BaseHTTPRequestHandler):
    def do_HEAD(self):
        """Clash 等客户端会先 HEAD 探测，返回 200 即可"""
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain;charset=utf-8')
        self.send_header('profile-update-interval', '24')
        self.end_headers()

    def do_GET(self):
        try:
            ua = self.headers.get('User-Agent', '').lower()
            qs = parse_qs(urlparse(self.path).query) if '?' in self.path else {}
            target = (qs.get('target', [''])[0] or '').lower()
            router = (qs.get('router', [''])[0] or '').lower() in ('1', 'true', 'yes')
            # IPv6: 默认关(单栈节点, 见 build_singbox 文档串); 双栈节点加 ?v6=on
            v6_on = (qs.get('v6', [''])[0] or '').lower() in ('1', 'true', 'yes', 'on')
            c = get_configs(v6_on)

            # /health
            if self.path == '/health':
                self._respond(200, 'OK', 'text/plain')
                return

            # ── 小火箭(Shadowrocket)规则配置(旁路, 2026-09-11): ?target=conf / shadowrocket ──
            # 与模式无关(两条链接都能用); ?raw=1 返回原样+注入节点行。拉不到上游会自动退回最小配置。
            if target in ('conf', 'shadowrocket') or _is_sr_conf_path(self.path):
                # Content-Disposition: 小火箭下载时用它当本地文件名(2026-09-28); 中文名走 RFC 5987:
                #   attachment; filename="RuleGlobal.conf"; filename*=UTF-8''%E7%BB%9F%E4%B8%80%E8%AE%A2%E9%98%85.conf
                legacy = urlparse(self.path).path.lower().endswith(('/shadowrocket.conf','/legacy.conf'))
                self._respond(200, LEGACY_CONF if legacy else get_shadowrocket(c, raw=(qs.get('raw', [''])[0] == '1')), 'text/plain',
                              {'Content-Disposition': 'attachment; filename="RuleGlobal.conf"'})
                return

            # sing-box (router=1 输出 auto_redirect; ⚠️ 不再写 stack —— 1.15 弃用 / 1.17 移除)
            if any(k in ua for k in ('sing-box', 'sfa', 'sfi', 'sfm')) or target == 'singbox':
                # UI 面板(近 10MB) 只给路由器/桌面(Windows)用; 手机客户端 UA 默认不带 external_ui, 避免启动去下 UI 拖慢
                ui_q = (qs.get('ui', [''])[0] or '').lower()
                is_mobile_ua = any(k in ua for k in ('sfa', 'sfi', 'sfm', 'android', 'iphone', 'ipad', 'ios'))
                if ui_q in ('0', 'false', 'off', 'no'):
                    want_ui = False
                elif ui_q in ('1', 'true', 'on', 'yes'):
                    want_ui = True
                elif router:
                    want_ui = True
                else:
                    want_ui = not is_mobile_ua
                body = c.get('singbox_router' if want_ui else 'singbox_router_no_ui') if router \
                    else c.get('singbox' if want_ui else 'singbox_no_ui')
                if not body:
                    body = c['singbox_router'] if router else c['singbox']
                self._respond(200, body, 'application/json')
                return

            # Clash
            if any(k in ua for k in ('clash', 'mihomo', 'stash', 'clashverge')) or target == 'clash':
                self._respond(200, c['clash'], 'text/yaml')
                return

            # 默认 v2rayN base64 (vless/hy2 拼原始链接, 与 worker.js buildV2rayN 一致)
            raw_urls = []
            if c.get('raw_vless'):
                raw_urls.append(c['raw_vless'].strip())
            if c.get('raw_hy2'):
                raw_urls.append(c['raw_hy2'].strip())
            body = base64.b64encode('\n'.join(raw_urls).encode()).decode()
            self._respond(200, body, 'text/plain', extra={'Cache-Control': 'no-cache, no-transform'})

        except Exception as e:
            self._respond(500, f'subconverter error: {e}', 'text/plain')

    def _respond(self, status, body, ct, extra=None):
        body = body.encode() if isinstance(body, str) else body
        self.send_response(status)
        self.send_header('Content-Type', f'{ct};charset=utf-8')
        self.send_header('profile-update-interval', '24')
        if extra:
            for k, v in extra.items():
                self.send_header(k, v)
        self.send_header('Content-Length', len(body))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass  # 静默日志


if __name__ == '__main__':
    with open(CONFIG_PATH) as f:
        cfg = json.load(f)
    port = cfg.get('port', 31001)
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', port), Handler)
    # 预热缓存
    get_configs()
    print(f'subconverter v5.1 (python) ready on 127.0.0.1:{port}')
    srv.serve_forever()
