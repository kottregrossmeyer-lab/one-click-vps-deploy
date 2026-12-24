// convert.js — serverless subscription converter (panel)
// 从机场订阅（base64 链接列表 / 纯文本链接 / Clash YAML / sing-box JSON）里剥出
// VLESS + Hysteria2 节点，套上我们的规则集模板输出 Clash / sing-box / 分享链接。
// 纯函数、不做 I/O（拉取 URL 由 index.js 做）。规则集清单与 CF worker sub-rules 同源。

import yaml from 'js-yaml';

const RULE_SERVER = 'https://mirror.pixl.xin/rules';
const DASHBOARD_URL = 'https://mirror.pixl.xin/download/singbox-ui.zip';
const META_GEOSITE = ['private', 'cn', 'geolocation-!cn', 'category-ads-all', 'google', 'apple', 'microsoft', 'github', 'openai', 'telegram'];
const META_GEOIP = ['private', 'cn', 'telegram'];
const DUSTIN_SPECIAL = ['microsoft-cn', 'apple-cn'];

// ---------- shared helpers ----------
const decodeSafe = (v) => { try { return decodeURIComponent(v); } catch { return v; } };

function parsePortList(portPart) {
  const tokens = String(portPart || '443').split(',').map((x) => x.trim()).filter(Boolean);
  if (!tokens.length) throw new Error('empty port');
  const firstTok = tokens[0];
  const firstPort = Number(firstTok.includes('-') ? firstTok.split('-')[0] : firstTok);
  if (!Number.isInteger(firstPort) || firstPort < 1 || firstPort > 65535) throw new Error('invalid port');
  for (const token of tokens) {
    const m = /^(\d+)(?:-(\d+))?$/.exec(token);
    if (!m) throw new Error('invalid port');
    const a = Number(m[1]), b = m[2] ? Number(m[2]) : a;
    if (a < 1 || a > 65535 || b < 1 || b > 65535 || b < a) throw new Error('invalid port');
  }
  const hasRange = tokens.some((x) => x.includes('-'));
  const hasMultiple = tokens.length > 1;
  const serverPorts = hasRange || hasMultiple ? tokens.map((x) => x.replace('-', ':')) : null;
  return { firstPort, serverPorts, rawPorts: tokens };
}

function parseHostPort(rawHostPort) {
  const hp = String(rawHostPort || '').replace(/\/$/, '');
  if (hp.startsWith('[')) {
    const end = hp.indexOf(']');
    if (end === -1) throw new Error('bad IPv6');
    const host = hp.slice(1, end);
    const portPart = hp.slice(end + 1).replace(/^:/, '') || '443';
    return { server: host, portPart };
  }
  const colon = hp.lastIndexOf(':');
  if (colon === -1) return { server: hp, portPart: '443' };
  return { server: hp.slice(0, colon), portPart: hp.slice(colon + 1) || '443' };
}

function goDur(raw, fallback) {
  let s = String(raw == null ? '' : raw).trim();
  if (!s) s = String(fallback || '5m0s');
  const m = /^(\d+)(s|m|h)?$/.exec(s);
  if (!m) return s;
  let sec = Number(m[1]) * ({ s: 1, m: 60, h: 3600 }[m[2] || 's']);
  const h = Math.floor(sec / 3600); sec -= h * 3600;
  const mi = Math.floor(sec / 60);
  return `${h ? h + 'h' : ''}${h || mi ? mi + 'm' : ''}${sec - mi * 60}s`;
}

function sanitizeTag(tag, fallback) {
  const x = String(tag == null ? '' : tag).replace(/[\u0000-\u001f\u007f-\u009f]/g, '').replace(/[,=\\]/g, '').trim();
  return Array.from(x).slice(0, 64).join('') || String(fallback || 'node');
}
const RESERVED_TAGS = new Set(['proxy', 'direct', 'block', 'global', 'dns', 'dns-out', 'PROXY', 'DIRECT', 'REJECT', 'GLOBAL', 'MATCH']);
function uniqueTag(base, used) {
  let t = RESERVED_TAGS.has(base) ? `${base}-node` : base;
  const root = t; let k = 1;
  while (used.has(t)) t = `${root}-${++k}`;
  used.add(t);
  return t;
}
const one = (v) => (Array.isArray(v) && v.length === 1 ? v[0] : v);

function parseHysteria2(raw, fallbackName = 'Hysteria2') {
  if (!raw.startsWith('hysteria2://') && !raw.startsWith('hy2://')) throw new Error('invalid hysteria2 url');
  const withoutScheme = raw.slice(raw.startsWith('hy2://') ? 6 : 12);
  const hi = withoutScheme.indexOf('#');
  const withoutHash = hi >= 0 ? withoutScheme.slice(0, hi) : withoutScheme;
  const hash = hi >= 0 ? withoutScheme.slice(hi + 1) : '';
  const qi = withoutHash.indexOf('?');
  const beforeQuery = qi >= 0 ? withoutHash.slice(0, qi) : withoutHash;
  const query = qi >= 0 ? withoutHash.slice(qi + 1) : '';
  const q = new URLSearchParams(query);
  let password, server, portPart;
  const at = beforeQuery.lastIndexOf('@');
  if (at > 0) {
    password = decodeSafe(beforeQuery.slice(0, at));
    ({ server, portPart } = parseHostPort(beforeQuery.slice(at + 1)));
  } else {
    ({ server, portPart } = parseHostPort(beforeQuery));
    password = q.get('auth') || q.get('password') || '';
  }
  const name = decodeSafe(hash || fallbackName);
  const portsParam = q.get('mport') || q.get('ports');
  const { firstPort, serverPorts, rawPorts } = parsePortList(portsParam || portPart);
  const obfsType = q.get('obfs') || '';
  const obfsPassword = q.get('obfs-password') || '';
  const alpn = (q.get('alpn') || 'h3').split(',').map((s) => s.trim()).filter(Boolean);
  const node = {
    type: 'hysteria2', name, server, server_port: firstPort,
    password,
    tls: { enabled: true, server_name: q.get('sni') || server, ...(q.get('insecure') === '1' ? { insecure: true } : {}), alpn },
    _rawPorts: rawPorts,
  };
  if (serverPorts) { node.server_ports = serverPorts; node.hop_interval = goDur(q.get('hop-interval')); }
  if (obfsType) node.obfs = { type: obfsType, password: obfsPassword };
  return node;
}

function parseVless(raw, fallbackName = 'VLESS') {
  if (!raw.startsWith('vless://')) throw new Error('invalid vless url');
  const url = new URL(raw);
  const uuid = decodeSafe(url.username);
  const server = url.hostname;
  const serverPort = Number(url.port || '443');
  if (!uuid || !server || !Number.isInteger(serverPort) || serverPort < 1 || serverPort > 65535) throw new Error('invalid vless url');
  const p = url.searchParams;
  const transportType = (p.get('type') || p.get('network') || 'tcp').toLowerCase();
  const security = (p.get('security') || 'tls').toLowerCase();
  const name = decodeSafe(url.hash ? url.hash.slice(1) : fallbackName);
  const transport = {};
  if (transportType === 'ws') {
    transport.type = 'ws';
    transport.path = p.get('path') || '/';
    const host = p.get('host');
    if (host) transport.headers = { Host: host };
    const earlyData = Number(p.get('ed') || p.get('maxEarlyData') || 0);
    const eh = p.get('eh') || p.get('earlyDataHeaderName') || '';
    if (Number.isInteger(earlyData) && earlyData > 0) transport.max_early_data = earlyData;
    if (eh) transport.early_data_header_name = eh;
  } else if (transportType === 'grpc') {
    transport.type = 'grpc';
    transport.service_name = p.get('serviceName') || p.get('service_name') || '';
  } else if (transportType === 'http' || transportType === 'h2') {
    transport.type = 'http';
    transport.path = p.get('path') || '/';
    const host = p.get('host');
    if (host) transport.host = [host];
  } else if (transportType !== 'tcp') {
    throw new Error('unsupported vless transport');
  }
  const node = {
    type: 'vless', name, server, server_port: serverPort, uuid,
    ...(p.get('flow') ? { flow: p.get('flow') } : {}),
    ...(p.get('encryption') && p.get('encryption') !== 'none' ? { encryption: p.get('encryption') } : {}),
    ...(p.get('packet-encoding') ? { packet_encoding: p.get('packet-encoding') } : {}),
    _transportType: transportType === 'h2' ? 'http' : transportType,
  };
  if (!['none', 'tls', 'reality'].includes(security)) throw new Error('unsupported vless security');
  if (security !== 'none') {
    const tls = {
      enabled: true,
      server_name: p.get('sni') || p.get('host') || server,
      ...(p.get('allowInsecure') === '1' || p.get('insecure') === '1' ? { insecure: true } : {}),
      ...(p.get('alpn') ? { alpn: p.get('alpn').split(',').map((s) => s.trim()).filter(Boolean) } : {}),
    };
    let fp = p.get('fp') || p.get('fingerprint') || '';
    if (security === 'reality' && !fp) fp = 'chrome';
    if (fp) tls.utls = { enabled: true, fingerprint: fp };
    if (security === 'reality') {
      const pbk = p.get('pbk');
      if (!pbk) throw new Error('vless reality missing pbk');
      const sid = p.get('sid') || p.get('shortId') || '';
      tls.reality = { enabled: true, public_key: pbk, ...(sid ? { short_id: sid } : {}) };
    }
    node.tls = tls;
  }
  if (Object.keys(transport).length) node.transport = transport;
  return node;
}

// ---------- Clash YAML parsing (js-yaml) ----------
function flattenInto(obj, prefix, out) {
  for (const [k, v] of Object.entries(obj || {})) {
    const key = prefix ? prefix + '.' + k : k;
    if (v && typeof v === 'object' && !Array.isArray(v)) flattenInto(v, key, out);
    else out[key] = v;
  }
  return out;
}
function parseClashProxies(text) {
  let doc;
  try { doc = yaml.load(text); } catch { return null; }
  if (!doc || typeof doc !== 'object' || !Array.isArray(doc.proxies)) return null;
  const nodes = []; const ignored = {};
  for (const p of doc.proxies) {
    if (!p || typeof p !== 'object') continue;
    const flat = flattenInto(p, '', {});
    const type = String(flat.type || '').toLowerCase();
    let node = null;
    try {
      if (type === 'vless') node = vlessFromClashFlat(flat);
      else if (type === 'hysteria2' || type === 'hy2') node = hy2FromClashFlat(flat);
    } catch { node = null; }
    if (node) nodes.push(node);
    else { const k = type || 'unknown'; ignored[k] = (ignored[k] || 0) + 1; }
  }
  return { nodes, ignored };
}
const arrVal = (v) => Array.isArray(v) ? v.map(String) : (v == null || v === '' ? [] : String(v).split(',').map((x) => x.trim()).filter(Boolean));
function vlessFromClashFlat(f) {
  const server = String(f.server || ''); const uuid = String(f.uuid || '');
  if (!server || !uuid) return null;
  const port = Number(f.port) || 443;
  const network = String(f.network || 'tcp').toLowerCase();
  if (!['tcp', 'ws', 'grpc', 'http', 'h2'].includes(network)) return null;
  const node = {
    type: 'vless', name: String(f.name || 'VLESS'), server, server_port: port, uuid,
    _transportType: network === 'h2' ? 'http' : network,
  };
  if (f.flow) node.flow = String(f.flow);
  if (f.encryption && f.encryption !== 'none') node.encryption = String(f.encryption);
  if (f['packet-encoding']) node.packet_encoding = String(f['packet-encoding']);
  const tlsOn = f.tls === true || f.tls === 'true' || f.servername || f.sni || f['reality-opts.public-key'];
  if (tlsOn) {
    const tls = { enabled: true, server_name: String(f.servername || f.sni || server) };
    if (f['skip-cert-verify'] === true || f['skip-cert-verify'] === 'true') tls.insecure = true;
    const alpn = arrVal(f.alpn); if (alpn.length) tls.alpn = alpn;
    const fp = f['client-fingerprint']; if (fp) tls.utls = { enabled: true, fingerprint: String(fp) };
    if (f['reality-opts.public-key']) {
      tls.reality = { enabled: true, public_key: String(f['reality-opts.public-key']) };
      if (f['reality-opts.short-id'] !== undefined) tls.reality.short_id = String(f['reality-opts.short-id']);
      if (!tls.utls) tls.utls = { enabled: true, fingerprint: 'chrome' };
    }
    node.tls = tls;
  }
  if (network === 'ws') {
    const t = { type: 'ws', path: String(f['ws-opts.path'] || f['ws-path'] || '/') };
    const hostHeader = f['ws-opts.headers.Host'] || f['ws-opts.headers.host'] || f['ws-headers.Host'] || f['ws-headers.host'];
    if (hostHeader) t.headers = { Host: String(hostHeader) };
    if (f['ws-opts.max-early-data']) t.max_early_data = Number(f['ws-opts.max-early-data']);
    if (f['ws-opts.early-data-header-name']) t.early_data_header_name = String(f['ws-opts.early-data-header-name']);
    node.transport = t;
  } else if (network === 'grpc') {
    node.transport = { type: 'grpc', service_name: String(f['grpc-opts.grpc-service-name'] || '') };
  } else if (network === 'http' || network === 'h2') {
    const t = { type: 'http', path: String(f['http-opts.path'] || f.path || '/') };
    const h = f['http-opts.headers.Host'] || f['http-opts.headers.host'] || f.host;
    if (h) t.host = [String(h)];
    node.transport = t;
  }
  return node;
}
function hy2FromClashFlat(f) {
  const server = String(f.server || '');
  if (!server) return null;
  let firstPort = 443; let serverPorts = null;
  const portsRaw = (f.ports !== undefined && f.ports !== '') ? f.ports : f.mport;
  if (portsRaw !== undefined && portsRaw !== '') {
    const pl = parsePortList(String(portsRaw)); firstPort = pl.firstPort; serverPorts = pl.serverPorts;
  } else firstPort = Number(f.port) || 443;
  const tls = { enabled: true, server_name: String(f.sni || f.servername || server) };
  if (f['skip-cert-verify'] === true || f['skip-cert-verify'] === 'true') tls.insecure = true;
  const alpn = arrVal(f.alpn); tls.alpn = alpn.length ? alpn : ['h3'];
  const node = { type: 'hysteria2', name: String(f.name || 'HY2'), server, server_port: firstPort, password: String(f.password || f.auth || ''), tls };
  if (serverPorts) {
    node.server_ports = serverPorts;
    node.hop_interval = goDur(f['hop-interval'] ? String(f['hop-interval']) + 's' : undefined);
  }
  if (f.obfs) node.obfs = { type: String(f.obfs), password: String(f['obfs-password'] || '') };
  return node;
}

// ---------- sing-box JSON ----------
function parseSingboxJson(obj) {
  const outs = Array.isArray(obj) ? obj : (obj && Array.isArray(obj.outbounds) ? obj.outbounds : null);
  if (!outs) return null;
  const nodes = []; const ignored = {};
  for (const o of outs) {
    if (!o || typeof o !== 'object') continue;
    const type = String(o.type || '').toLowerCase();
    if (type === 'vless' || type === 'hysteria2') {
      const { tag, ...rest } = o;
      const node = { ...rest, type, name: String(tag || o.name || (type === 'vless' ? 'VLESS' : 'HY2')) };
      delete node.tag;
      if (type === 'vless' && !node._transportType) node._transportType = node.transport?.type || 'tcp';
      if (type === 'hysteria2') {
        if (!node.tls) node.tls = { enabled: true, server_name: node.server };
        if (!node.tls.server_name) node.tls = { ...node.tls, server_name: node.server };
        if (!Array.isArray(node.tls.alpn)) node.tls = { ...node.tls, alpn: node.tls.alpn ? [String(node.tls.alpn)] : ['h3'] };
      }
      nodes.push(node);
    } else if (!['direct', 'block', 'selector', 'urltest', 'dns'].includes(type)) {
      const k = type || 'unknown'; ignored[k] = (ignored[k] || 0) + 1;
    }
  }
  return { nodes, ignored };
}

// ---------- URI list ----------
const IGNORED_SCHEMES = new Set(['vmess', 'trojan', 'ss', 'ssr', 'tuic', 'anytls', 'hysteria', 'wireguard', 'wg', 'socks', 'http', 'https']);
function parseUriText(text) {
  const nodes = []; const ignored = {};
  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    const low = line.toLowerCase();
    try {
      if (low.startsWith('vless://')) nodes.push(parseVless(line));
      else if (low.startsWith('hysteria2://') || low.startsWith('hy2://')) nodes.push(parseHysteria2(line));
      else {
        const m = /^([a-z0-9+.-]+):\/\//i.exec(line);
        if (m) { const k = m[1].toLowerCase(); ignored[k] = (ignored[k] || 0) + 1; }
        else if (IGNORED_SCHEMES.has(low)) { const k = low; ignored[k] = (ignored[k] || 0) + 1; }
      }
    } catch { ignored.invalid = (ignored.invalid || 0) + 1; }
  }
  return { nodes, ignored };
}

function tryB64(text) {
  const compact = text.replace(/\s+/g, '');
  if (compact.length < 16 || !/^[A-Za-z0-9+/=_-]+$/.test(compact)) return null;
  try {
    const std = compact.replace(/-/g, '+').replace(/_/g, '/');
    const padded = std + '='.repeat((4 - (std.length % 4)) % 4);
    const bin = atob(padded);
    const bytes = Uint8Array.from(bin, (c) => c.charCodeAt(0));
    return new TextDecoder('utf-8', { fatal: false }).decode(bytes);
  } catch { return null; }
}

export function parseInputText(input) {
  const text = String(input || '').replace(/^\uFEFF/, '').trim();
  if (!text) throw new Error('empty input');
  if (text.length > 200000) throw new Error('input too large');
  if (text[0] === '{' || text[0] === '[') {
    try {
      const parsed = parseSingboxJson(JSON.parse(text));
      if (parsed) return parsed;
    } catch { /* not JSON */ }
  }
  if (/(^|\n)\s*proxies\s*:/.test(text)) {
    const p = parseClashProxies(text);
    if (p) return p;
  }
  let body = text;
  const dec = tryB64(text);
  if (dec && dec !== text && dec.includes('://')) body = dec;
  if (/(^|\n)\s*proxies\s*:/.test(body)) {
    const p = parseClashProxies(body);
    if (p) return p;
  }
  return parseUriText(body);
}

// ---------- sing-box builder (rules-only, same output shape as sub-rules) ----------
function buildOutbounds(nodes) {
  const used = new Set();
  const translated = nodes.map((n, i) => {
    const tag = uniqueTag(sanitizeTag(n.name, `node-${i + 1}`), used);
    const { name, tag: _tag, _rawPorts, _transportType, type, ...rest } = n;
    const out = { type, tag, ...rest };
    if (Array.isArray(out.server_ports)) out.server_ports = one(out.server_ports);
    if (out.tls && Array.isArray(out.tls.alpn)) out.tls = { ...out.tls, alpn: one(out.tls.alpn) };
    return out;
  });
  const nodeTags = translated.map((n) => n.tag);
  const outbounds = [...translated];
  outbounds.push({ type: 'selector', tag: 'proxy', outbounds: nodeTags, default: nodeTags[0] });
  outbounds.push({ type: 'direct', tag: 'direct' });
  return { translated, outbounds };
}
const rsUrl = (server, kind, name, ext) => `${server}/${kind}/${name}.${ext}`;
const SINGBOX_SKIP_GEOSITE = new Set(['category-ads-all']);
function singRuleSets(ruleServer) {
  const rules = [];
  for (const name of META_GEOSITE) {
    if (SINGBOX_SKIP_GEOSITE.has(name)) continue;
    rules.push({ type: 'remote', tag: name, url: rsUrl(ruleServer, 'sing/geosite', name, 'srs'), update_interval: '24h0m0s' });
  }
  for (const name of META_GEOIP) rules.push({ type: 'remote', tag: `geoip-${name}`, url: rsUrl(ruleServer, 'sing/geoip', name, 'srs'), update_interval: '24h0m0s' });
  for (const name of DUSTIN_SPECIAL) rules.push({ type: 'remote', tag: `dw-${name}`, url: rsUrl(ruleServer, 'sing/special', name, 'srs'), update_interval: '24h0m0s' });
  return rules;
}
function clashRuleProviders(ruleServer) {
  const providers = {};
  for (const name of META_GEOSITE) providers[name] = { type: 'http', behavior: 'domain', format: 'mrs', interval: 86400, url: rsUrl(ruleServer, 'mihomo/geosite', name, 'mrs'), path: `./ruleset/${name}.mrs` };
  for (const name of META_GEOIP) providers[`geoip-${name}`] = { type: 'http', behavior: 'ipcidr', format: 'mrs', interval: 86400, url: rsUrl(ruleServer, 'mihomo/geoip', name, 'mrs'), path: `./ruleset/geoip-${name}.mrs` };
  for (const name of DUSTIN_SPECIAL) providers[`dw-${name}`] = { type: 'http', behavior: 'domain', format: 'mrs', interval: 86400, url: rsUrl(ruleServer, 'mihomo/special', name, 'mrs'), path: `./ruleset/dw-${name}.mrs` };
  return providers;
}
function literalIpCidr(address) {
  const a = String(address || '').trim();
  if (/^\d{1,3}(?:\.\d{1,3}){3}$/.test(a)) return `${a}/32`;
  if (a.includes(':')) return `[${a}]/128`;
  return null;
}
export function buildSingboxFromNodes(nodes, opts = {}) {
  const withUi = opts.ui !== false;
  const { outbounds } = buildOutbounds(nodes);
  const proxyTag = 'proxy';
  const ruleServerHost = new URL(RULE_SERVER).hostname;
  const nodeHosts = [...new Set(nodes.map((n) => n.server).filter(Boolean))];
  const nodeIpCidrs = [...new Set(nodeHosts.map(literalIpCidr).filter(Boolean))];
  const proxyDomainSets = ['github', 'openai', 'telegram'];
  const dnsRules = [
    { query_type: 'AAAA', action: 'predefined', rcode: 'NOERROR' },
    { clash_mode: 'direct', server: 'dns-direct' },
    { clash_mode: 'global', server: 'dns-proxy' },
    { domain: one([ruleServerHost, ...nodeHosts]), server: 'dns-bootstrap' },
    { rule_set: 'private', server: 'dns-direct' },
    { rule_set: ['dw-microsoft-cn', 'dw-apple-cn'], server: 'dns-direct' },
    { rule_set: 'apple', server: 'dns-direct' },
    { query_type: 'A', rule_set: 'google', server: 'dns-fakeip' },
    { rule_set: 'google', server: 'dns-proxy' },
    { query_type: 'A', rule_set: 'microsoft', server: 'dns-fakeip' },
    { rule_set: 'microsoft', server: 'dns-proxy' },
    ...proxyDomainSets.map((rs) => ({ query_type: 'A', rule_set: rs, server: 'dns-fakeip' })),
    ...proxyDomainSets.map((rs) => ({ rule_set: rs, server: 'dns-proxy' })),
    { rule_set: 'cn', server: 'dns-direct' },
    { query_type: 'A', rule_set: 'geolocation-!cn', server: 'dns-fakeip' },
    { rule_set: 'geolocation-!cn', server: 'dns-proxy' },
  ];
  const routeRules = [
    { action: 'sniff' },
    { protocol: 'dns', action: 'hijack-dns' },
    { clash_mode: 'direct', outbound: 'direct' },
    { clash_mode: 'global', outbound: proxyTag },
    { domain: one([ruleServerHost, ...nodeHosts]), outbound: 'direct' },
    ...nodeIpCidrs.length ? [{ ip_cidr: one(nodeIpCidrs), outbound: 'direct' }] : [],
    { rule_set: 'private', outbound: 'direct' },
    { rule_set: ['dw-microsoft-cn', 'dw-apple-cn'], outbound: 'direct' },
    { rule_set: 'apple', outbound: 'direct' },
    { rule_set: 'geoip-private', outbound: 'direct' },
    { rule_set: 'google', outbound: proxyTag },
    { rule_set: 'microsoft', outbound: proxyTag },
    ...proxyDomainSets.map((rule_set) => ({ rule_set, outbound: proxyTag })),
    { rule_set: 'geoip-telegram', outbound: proxyTag },
    { rule_set: 'cn', outbound: 'direct' },
    { rule_set: 'geoip-cn', outbound: 'direct' },
    { rule_set: 'geolocation-!cn', outbound: proxyTag },
    { ip_is_private: true, outbound: 'direct' },
  ];
  const tun = {
    type: 'tun', tag: 'tun-in', interface_name: 'singbox',
    address: one(['172.19.0.1/30']), auto_route: true, strict_route: true,
  };
  const mixedIn = { type: 'mixed', tag: 'mixed-in', listen: '0.0.0.0', listen_port: 7890 };
  return {
    log: { level: 'warn', timestamp: true },
    dns: {
      servers: [
        { type: 'udp', tag: 'dns-bootstrap', server: '119.29.29.29' },
        { type: 'https', tag: 'dns-direct', domain_resolver: 'dns-bootstrap', server: 'dns.alidns.com', server_port: 443, path: '/dns-query' },
        { type: 'https', tag: 'dns-proxy', detour: proxyTag, server: '1.1.1.1', server_port: 443, path: '/dns-query' },
        { type: 'fakeip', tag: 'dns-fakeip', inet4_range: '198.18.0.0/16' },
      ],
      rules: dnsRules, final: 'dns-proxy', strategy: 'ipv4_only',
    },
    http_clients: [{ tag: 'direct-client', version: 2 }],
    inbounds: [tun, mixedIn],
    outbounds,
    route: {
      rules: routeRules,
      rule_set: singRuleSets(RULE_SERVER),
      final: proxyTag,
      auto_detect_interface: true,
      default_domain_resolver: 'dns-bootstrap',
      default_http_client: 'direct-client',
    },
    experimental: {
      cache_file: { enabled: true, store_fakeip: true },
      clash_api: {
        external_controller: '0.0.0.0:9090',
        ...(withUi ? { external_ui: 'ui', external_ui_download_url: DASHBOARD_URL, external_ui_download_detour: 'direct' } : {}),
        default_mode: 'rule',
        access_control_allow_private_network: true,
      },
    },
  };
}

// ---------- Clash builder (rules-only) ----------
export function buildClashFromNodes(nodes) {
  const usedNames = new Set();
  const proxies = nodes.map((n, i) => {
    if (n.type === 'hysteria2') {
      const p2 = {
        name: uniqueTag(sanitizeTag(n.name, `HY2-${i + 1}`), usedNames),
        type: 'hysteria2', server: n.server, port: n.server_port, password: n.password,
        sni: n.tls?.server_name || n.server, 'skip-cert-verify': Boolean(n.tls?.insecure),
        alpn: n.tls?.alpn, udp: true,
      };
      if (n.server_ports) { p2.ports = n.server_ports.map((x) => x.replace(':', '-')).join(','); p2['hop-interval'] = 300; }
      if (n.obfs?.type) { p2.obfs = n.obfs.type; p2['obfs-password'] = n.obfs.password; }
      return p2;
    }
    const p = {
      name: uniqueTag(sanitizeTag(n.name, `VLESS-${i + 1}`), usedNames),
      type: 'vless', server: n.server, port: n.server_port, uuid: n.uuid, udp: true,
      ...(n.flow ? { flow: n.flow } : {}),
      network: n._transportType || n.transport?.type || 'tcp',
    };
    if (n.tls) {
      p.tls = true;
      p.servername = n.tls.server_name;
      p['skip-cert-verify'] = Boolean(n.tls.insecure);
      if (n.tls.alpn?.length) p.alpn = n.tls.alpn;
      if (n.tls.utls?.fingerprint) p['client-fingerprint'] = n.tls.utls.fingerprint;
      if (n.tls.reality?.enabled) {
        p['reality-opts'] = { 'public-key': n.tls.reality.public_key, ...(n.tls.reality.short_id ? { 'short-id': n.tls.reality.short_id } : {}) };
      }
    }
    if (n.transport?.type === 'ws') {
      p['ws-opts'] = {
        path: n.transport.path,
        headers: n.transport.headers || {},
        ...(n.transport.max_early_data ? { 'max-early-data': n.transport.max_early_data } : {}),
        ...(n.transport.early_data_header_name ? { 'early-data-header-name': n.transport.early_data_header_name } : {}),
      };
    } else if (n.transport?.type === 'grpc') {
      p['grpc-opts'] = { 'grpc-service-name': n.transport.service_name || '' };
    } else if (n.transport?.type === 'http') {
      p['http-opts'] = { path: n.transport.path || '/', ...(n.transport.host?.length ? { headers: { Host: n.transport.host[0] } } : {}) };
    }
    return p;
  });
  const nodeNames = proxies.map((p) => p.name);
  const groups = [
    { name: 'PROXY', type: 'select', proxies: nodeNames },
    { name: 'GLOBAL', type: 'select', proxies: ['PROXY', 'DIRECT', 'REJECT'] },
  ];
  const rules = [
    'RULE-SET,category-ads-all,REJECT',
    'RULE-SET,private,DIRECT',
    'RULE-SET,dw-microsoft-cn,DIRECT',
    'RULE-SET,dw-apple-cn,DIRECT',
    'RULE-SET,apple,DIRECT',
    'RULE-SET,google,PROXY', 'RULE-SET,github,PROXY', 'RULE-SET,openai,PROXY',
    'RULE-SET,microsoft,PROXY', 'RULE-SET,telegram,PROXY', 'RULE-SET,geoip-telegram,PROXY',
    'RULE-SET,cn,DIRECT',
    'RULE-SET,geoip-cn,DIRECT',
    'RULE-SET,geoip-private,DIRECT',
    'RULE-SET,geolocation-!cn,PROXY',
    'MATCH,PROXY',
  ];
  const q = (value) => JSON.stringify(String(value));
  const lines = [
    'mixed-port: 7890',
    'allow-lan: true',
    "bind-address: '*'",
    'mode: rule',
    'log-level: info',
    'ipv6: false',
    'unified-delay: true',
    'profile:',
    '  store-selected: true',
    '  store-fake-ip: true',
    'dns:',
    '  enable: true',
    '  ipv6: false',
    '  enhanced-mode: fake-ip',
    '  fake-ip-range: 198.18.0.1/16',
    '  use-hosts: true',
    '  cache-algorithm: arc',
    '  prefer-h3: false',
    '  use-system-hosts: true',
    '  respect-rules: false',
    '  default-nameserver:',
    '    - 223.5.5.5',
    '    - 119.29.29.29',
    '  nameserver:',
    `    - ${q('https://1.1.1.1/dns-query#PROXY')}`,
    `    - ${q('https://8.8.8.8/dns-query#PROXY')}`,
    '  nameserver-policy:',
    `    ${q('rule-set:cn')}:`,
    `      - ${q('https://doh.pub/dns-query')}`,
    `      - ${q('https://dns.alidns.com/dns-query')}`,
    `    ${q('rule-set:private')}:`,
    `      - ${q('https://doh.pub/dns-query')}`,
    `    ${q('rule-set:dw-microsoft-cn')}:`,
    `      - ${q('https://doh.pub/dns-query')}`,
    `    ${q('rule-set:dw-apple-cn')}:`,
    `      - ${q('https://doh.pub/dns-query')}`,
    '  proxy-server-nameserver:',
    `    - ${q('https://doh.pub/dns-query')}`,
    '  direct-nameserver:',
    `    - ${q('https://doh.pub/dns-query')}`,
    `    - ${q('https://dns.alidns.com/dns-query')}`,
    '  direct-nameserver-follow-policy: false',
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
  ];
  for (const p of proxies) {
    lines.push(`  - name: ${q(p.name)}`);
    lines.push(`    type: ${p.type}`);
    lines.push(`    server: ${q(p.server)}`);
    if (p.ports) lines.push(`    ports: ${q(p.ports)}`, '    hop-interval: 300');
    else lines.push(`    port: ${p.port}`);
    if (p.password) lines.push(`    password: ${q(p.password)}`);
    if (p.obfs) lines.push(`    obfs: ${q(p.obfs)}`, `    obfs-password: ${q(p['obfs-password'])}`);
    if (p.sni) lines.push(`    sni: ${q(p.sni)}`);
    if (p.servername) lines.push(`    servername: ${q(p.servername)}`);
    if (p.uuid) lines.push(`    uuid: ${q(p.uuid)}`);
    if (p.flow) lines.push(`    flow: ${q(p.flow)}`);
    if (p.tls) lines.push('    tls: true');
    if (p['skip-cert-verify']) lines.push('    skip-cert-verify: true');
    if (p['client-fingerprint']) lines.push(`    client-fingerprint: ${q(p['client-fingerprint'])}`);
    if (p['reality-opts']) {
      lines.push('    reality-opts:');
      lines.push(`      public-key: ${q(p['reality-opts']['public-key'])}`);
      if (p['reality-opts']['short-id']) lines.push(`      short-id: ${q(p['reality-opts']['short-id'])}`);
    }
    if (p.alpn) lines.push(`    alpn: ${JSON.stringify(p.alpn)}`);
    if (p.udp) lines.push('    udp: true');
    if (p.network) lines.push(`    network: ${q(p.network)}`);
    if (p['ws-opts']) {
      lines.push('    ws-opts:');
      lines.push(`      path: ${q(p['ws-opts'].path)}`);
      if (Object.keys(p['ws-opts'].headers).length) {
        lines.push('      headers:');
        for (const [k, v] of Object.entries(p['ws-opts'].headers)) lines.push(`        ${k}: ${q(v)}`);
      }
      if (p['ws-opts']['max-early-data']) lines.push(`      max-early-data: ${p['ws-opts']['max-early-data']}`);
      if (p['ws-opts']['early-data-header-name']) lines.push(`      early-data-header-name: ${q(p['ws-opts']['early-data-header-name'])}`);
    }
    if (p['grpc-opts']) lines.push(`    grpc-opts: ${JSON.stringify(p['grpc-opts'])}`);
    if (p['http-opts']) {
      lines.push('    http-opts:');
      lines.push(`      path: ${q(p['http-opts'].path)}`);
      if (p['http-opts'].headers) {
        lines.push('      headers:');
        for (const [k, v] of Object.entries(p['http-opts'].headers)) lines.push(`        ${k}: ${q(v)}`);
      }
    }
  }
  lines.push('proxy-groups:');
  for (const g of groups) {
    lines.push(`  - name: ${q(g.name)}`);
    lines.push(`    type: ${g.type}`);
    lines.push(`    proxies: ${JSON.stringify(g.proxies)}`);
  }
  lines.push('rule-providers:');
  const providers = clashRuleProviders(RULE_SERVER);
  for (const [name, p] of Object.entries(providers)) {
    lines.push(`  ${q(name)}:`);
    lines.push('    type: http');
    lines.push(`    behavior: ${p.behavior}`);
    lines.push('    format: mrs');
    lines.push(`    url: ${q(p.url)}`);
    lines.push(`    path: ${q(p.path)}`);
    lines.push(`    interval: ${p.interval}`);
  }
  lines.push('rules:');
  for (const r of rules) lines.push(`  - ${q(r)}`);
  return lines.join('\n') + '\n';
}

// ---------- share link serializer ----------
function hostForUri(h) {
  const s = String(h || '');
  return s.includes(':') && !s.startsWith('[') ? `[${s}]` : s;
}
export function nodeToUri(n) {
  if (n.type === 'vless') {
    const q = new URLSearchParams();
    q.set('encryption', n.encryption || 'none');
    q.set('type', n._transportType || n.transport?.type || 'tcp');
    if (n.flow) q.set('flow', n.flow);
    if (n.packet_encoding) q.set('packet-encoding', n.packet_encoding);
    if (n.tls?.enabled) {
      const reality = n.tls.reality?.enabled;
      q.set('security', reality ? 'reality' : 'tls');
      if (n.tls.server_name) q.set('sni', n.tls.server_name);
      if (n.tls.insecure) q.set('allowInsecure', '1');
      if (n.tls.alpn?.length) q.set('alpn', n.tls.alpn.join(','));
      if (n.tls.utls?.fingerprint) q.set('fp', n.tls.utls.fingerprint);
      if (reality) {
        q.set('pbk', n.tls.reality.public_key || '');
        if (n.tls.reality.short_id) q.set('sid', n.tls.reality.short_id);
      }
    } else q.set('security', 'none');
    if (n.transport?.type === 'ws') {
      q.set('path', n.transport.path || '/');
      if (n.transport.headers?.Host) q.set('host', n.transport.headers.Host);
      if (n.transport.max_early_data) q.set('ed', String(n.transport.max_early_data));
    } else if (n.transport?.type === 'grpc') q.set('serviceName', n.transport.service_name || '');
    else if (n.transport?.type === 'http') {
      if (n.transport.path) q.set('path', n.transport.path);
      if (n.transport.host?.[0]) q.set('host', n.transport.host[0]);
    }
    return `vless://${encodeURIComponent(n.uuid || '')}@${hostForUri(n.server)}:${n.server_port}?${q.toString()}#${encodeURIComponent(n.name || 'VLESS')}`;
  }
  if (n.type === 'hysteria2') {
    const q = new URLSearchParams();
    if (n.tls?.server_name) q.set('sni', n.tls.server_name);
    q.set('alpn', (n.tls?.alpn?.length ? n.tls.alpn : ['h3']).join(','));
    if (n.tls?.insecure) q.set('insecure', '1');
    if (n.obfs?.type) { q.set('obfs', n.obfs.type); q.set('obfs-password', n.obfs.password || ''); }
    if (n.hop_interval) q.set('hop-interval', String(n.hop_interval));
    const portPart = n.server_ports?.length
      ? n.server_ports.map((p) => p.replace(':', '-')).join(',')
      : String(n.server_port);
    return `hysteria2://${encodeURIComponent(n.password || '')}@${hostForUri(n.server)}:${portPart}/?${q.toString()}#${encodeURIComponent(n.name || 'HY2')}`;
  }
  return '';
}

// ---------- main entry ----------
export function convertInput(input) {
  const parsed = parseInputText(input);
  const nodes = parsed.nodes || [];
  if (nodes.length>256) throw new Error("Max 256 nodes");
  const ignored = parsed.ignored || {};
  const vless = nodes.filter((n) => n.type === 'vless').length;
  const hy2 = nodes.filter((n) => n.type === 'hysteria2').length;
  const nodeList = nodes.map((n) => ({ name: String(n.name || (n.type === 'vless' ? 'VLESS' : 'HY2')), type: n.type }));
  if (!nodes.length) return { count: 0, vless: 0, hy2: 0, ignored, nodeList, clash: '', singbox: '', links: '' };
  return {
    count: nodes.length, vless, hy2, ignored, nodeList,
    clash: buildClashFromNodes(nodes),
    singbox: JSON.stringify(buildSingboxFromNodes(nodes), null, 2),
    singboxNoUi: JSON.stringify(buildSingboxFromNodes(nodes, { ui: false }), null, 2),
    links: nodes.map(nodeToUri).filter(Boolean).join('\n') + '\n',
  };
}
