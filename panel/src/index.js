// vps-deploy-panel: stateless Worker that SSHes into a VPS (edgeport, cloudflare:sockets)
// and runs one of 3 whitelisted deploy scripts detached; poll/stream the log by job id.
// No password/key/link is ever logged or stored server-side. State the browser needs to resume
// is returned as an AES-GCM "ticket" (key = Worker secret TICKET_KEY, expires in 6h).
import { connect } from 'edgeport/ssh';
import { connect as tcpConnect } from 'cloudflare:sockets';
import PAGE from './page.html';
import { SHADOWROCKET_CONF, LEGACY_CONF } from './shadowrocket-conf.js';
import { convertInput } from './convert.js';

// Where the three scripts are downloaded from. Anyone deploying their own copy can point
// these at their own mirror with SETUP_URL / NEXUS_URL / HY2_URL, or move the whole set with
// SCRIPT_BASE. Defaults = the public repo on GitHub.
const DEFAULT_BASE = 'https://raw.githubusercontent.com/kottregrossmeyer-lab/one-click-vps-deploy/main';
const SCRIPTS = {
  setup: { path: '/subconverter/setup.sh', label: 'setup.sh', env: 'SETUP_URL' },
  hy2: { path: '/hy2-bundle/hy2.sh', label: 'hy2.sh', env: 'HY2_URL' },
};
const scriptUrl = (env, key) => env[SCRIPTS[key].env] || (env.SCRIPT_BASE || DEFAULT_BASE) + SCRIPTS[key].path;
const TICKET_TTL = 6 * 3600 * 1000;
// Public mode: no token needed, but every IP gets N job starts per UTC day (owner token = unlimited).
const isPublic = (env) => env.PUBLIC_MODE === '1';
const dayLimit = (env) => Number(env.DAILY_LIMIT) || 5;
const globalLimit = (env) => Number(env.GLOBAL_DAILY) || 300;
const convertLimit = (env) => Number(env.CONVERT_DAILY_LIMIT) || 30;
const convertGlobalLimit = (env) => Number(env.CONVERT_GLOBAL_DAILY) || 1000;
const SUB_TTL_MS = 90 * 24 * 3600 * 1000;
const dayKey = () => new Date(Date.now() + 8 * 3600e3).toISOString().slice(0, 10); // quota resets at 00:00 Beijing
const dec = (b) => (typeof b === 'string' ? b : new TextDecoder().decode(b || new Uint8Array()));
const enc = new TextEncoder();
const jsonL = (lang, o, st = 200) => new Response(JSON.stringify(o && o.error ? { ...o, error: tr(o.error, lang) } : o), { status: st, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } });
const shq = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;
const rootsh = (cmd) => `if [ "$(id -u)" -eq 0 ]; then sh -c ${shq(cmd)}; else sudo -n sh -c ${shq(cmd)}; fi`;

const ZH = {
  'ticket expired': '凭证已过期（有效期 6 小时），请重新运行',
  'invalid ticket': '凭证无效',
  'invalid host (IPv4 or domain only)': '主机无效（仅支持 IPv4 或域名）',
  'private/reserved address not allowed': '不允许使用内网/保留地址',
  'internal hostname not allowed': '不允许使用内部主机名',
  'invalid port': '端口无效（1-65535）',
  'bad body': '请求格式错误',
  'port 25 is blocked': '端口 25 被屏蔽',
  'invalid user': '用户名无效',
  'password or private key required': '请填写密码或私钥',
  'password too long': '密码过长',
  'key must be a PKCS8 PEM (PRIVATE KEY header); convert OpenSSH keys with: ssh-keygen -p -m PKCS8 -f key': '私钥必须是 PKCS8 PEM 格式（以 PRIVATE KEY 头开始）；OpenSSH 格式可用 ssh-keygen -p -m PKCS8 -f 私钥文件 转换',
  'unknown script': '未知脚本',
  'node link must start with vless:// or hysteria2:// (no spaces)': '节点链接必须以 vless:// 或 hysteria2:// 开头（不能含空格）',
  'invalid public IP': '公网 IP 无效',
  'invalid answers': '预设回答无效（最多 60 行，每行不超过 300 字符，不含控制字符）',
  'setup.sh needs a node link (vless:// or hysteria2://)': 'setup.sh 需要填写节点链接（vless:// 或 hysteria2://）',
  'SSH connect/login timed out (20s) - check host, port, firewall, credentials': 'SSH 连接/登录超时（20 秒）——请检查主机、端口、防火墙和账号密码',
  'job not found on host (cleaned up?)': '在目标机器上找不到该任务（可能已被清理）',
  'POST only': '仅支持 POST',
  'server not configured': '服务端未配置',
  'rate limited': '请求过于频繁，请稍后再试',
  'forbidden': '访问令牌错误',
  'bad json': '请求不是合法的 JSON',
  'too many job starts, wait a minute': '启动任务过于频繁，请等待一分钟',
  'daily limit reached': '这个 IP 今天的免费次数用完了，明天再来，或者自己部署一份',
  'not found': '接口不存在',
  'human check failed': '人机验证没通过，请再点一次',
  'internal error': '内部错误',
  'empty input': '请先填入订阅链接或节点链接',
  'input too large': '输入内容太长（最多 20 万字符）',
  'invalid URL': '订阅链接无效',
  'fetch timeout': '拉取订阅超时（15 秒）',
  'fetch failed': '拉取订阅失败（可能被机场拦截/链接过期）—— 可以直接把订阅内容贴进来',
  'response too large': '订阅内容太大（超过 2MB）',
  'no supported nodes': '没找到支持的节点（目前只支持 VLESS / Hysteria2）',
  'daily convert limit reached': '这个 IP 今天转换次数用完了，明天再来，或者用部署者令牌',
};
function tr(m, lang) {
  if (lang !== 'zh') return m;
  if (ZH[m]) return ZH[m];
  let r;
  if ((r = /^SSH connect\/login failed: (.*)$/s.exec(m))) return 'SSH 连接/登录失败：' + r[1].replace('authentication failed', '认证失败（账号或密码/私钥错误）');
  if ((r = /^fetch failed: (.*)$/s.exec(m))) return '拉取订阅失败：' + r[1] + ' —— 可以直接把订阅内容贴进来';
  if ((r = /^launch failed on remote \(exit (.*)\)$/.exec(m))) return '在目标机器上启动任务失败（退出码 ' + r[1] + '）';
  return m;
}
const T = (lang, zh, en) => (lang === 'zh' ? zh : en);
class UserError extends Error {}
const bad = (m) => { throw new UserError(m); };

// ---------- ticket crypto ----------
const b64u = (u8) => btoa(String.fromCharCode(...u8)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
const unb64u = (s) => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));
async function tkey(env) {
  const raw = await crypto.subtle.digest('SHA-256', enc.encode('vps-deploy-panel/ticket/' + env.TICKET_KEY));
  return crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['encrypt', 'decrypt']);
}
async function seal(env, obj) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, await tkey(env), enc.encode(JSON.stringify(obj))));
  const out = new Uint8Array(12 + ct.length); out.set(iv); out.set(ct, 12);
  return b64u(out);
}
async function open(env, ticket) {
  try {
    const raw = unb64u(String(ticket));
    const pt = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: raw.slice(0, 12) }, await tkey(env), raw.slice(12));
    const o = JSON.parse(dec(new Uint8Array(pt)));
    if (!o.exp || Date.now() > o.exp) bad('ticket expired');
    return o;
  } catch (e) { if (e instanceof UserError) throw e; bad('invalid ticket'); }
}

// ---------- input validation ----------
const HOST_RE = /^(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}|(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63})$/i;
function validHost(h) {
  if (typeof h !== 'string' || !HOST_RE.test(h)) bad('invalid host (IPv4 or domain only)');
  const m = /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(h);
  if (m) {
    const [a, b] = [+m[1], +m[2]];
    if (m.slice(1).some(part=>String(+part)!==part) || a === 0 || a === 10 || a === 127 || a >= 224 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127))
      bad('private/reserved address not allowed');
  } else if (/(^|\.)(localhost|local|internal|lan)$/i.test(h)) bad('internal hostname not allowed');
  return h;
}
const port = (v, d) => {
  if (v === undefined || v === null || v === '') return d;
  const n = Number(v); if (!Number.isInteger(n) || n < 1 || n > 65535) bad('invalid port');
  return n;
};
const USER_RE = /^[a-z_][a-z0-9_.-]{0,31}$/i;
const LINK_RE = /^(vless|hysteria2|hy2):\/\/[\x21-\x7e]{4,1900}$/;
function validateStart(b) {
  if (!b || typeof b !== 'object') bad('bad body');
  const o = {};
  o.host = validHost(b.host);
  o.port = port(b.port, 22); if (o.port === 25) bad('port 25 is blocked');
  o.user = b.user || 'root'; if (!USER_RE.test(o.user)) bad('invalid user');
  o.password = typeof b.password === 'string' ? b.password : '';
  o.key = typeof b.key === 'string' ? b.key.trim() : '';
  if (!o.password && !o.key) bad('password or private key required');
  if (o.password.length > 256) bad('password too long');
  if (o.key && (!/^-----BEGIN (?:PRIVATE|RSA PRIVATE|EC PRIVATE) KEY-----/.test(o.key) || o.key.length > 8000)) bad('key must be a PKCS8 PEM (PRIVATE KEY header); convert OpenSSH keys with: ssh-keygen -p -m PKCS8 -f key');
  o.script = b.script; if (o.script !== 'diag' && !Object.hasOwn(SCRIPTS,o.script)) bad('unknown script');
  o.dry = !!b.dry;
  const a = b.args || {};
  o.link = (a.link || '').trim(); o.link2 = (a.link2 || '').trim();
  for (const l of [o.link, o.link2]) if (l && !LINK_RE.test(l)) bad('node link must start with vless:// or hysteria2:// (no spaces)');
  o.publicIp = (a.publicIp || '').trim(); if (o.publicIp && !/^\d{1,3}(\.\d{1,3}){3}$/.test(o.publicIp)) bad('invalid public IP');
  o.httpsPort = a.httpsPort ? String(port(a.httpsPort)) : ''; o.httpPort = a.httpPort ? String(port(a.httpPort)) : '';
  o.answers = (Array.isArray(a.answers) ? a.answers : String(a.answers || '').split('\n')).map((x) => String(x).replace(/[\r\n\t]/g, ' '));
  if (o.answers.length > 60 || o.answers.some((x) => typeof x !== 'string' || x.length > 300 || /[\x00-\x08\x0b-\x1f\x7f]/.test(x))) bad('invalid answers');
  if (o.httpsPort && o.httpsPort===o.httpPort) bad('HTTP and HTTPS ports must differ');
  if (o.script === 'setup' && !o.dry && !o.link && !o.link2) bad('setup.sh needs a node link (vless:// or hysteria2://)');
  return o;
}

// ---------- ssh ----------
function sshOpts(o) {
  const x = { hostname: o.host, port: o.port, username: o.user };
  if (o.key) x.privateKey = { pem: o.key };
  if (o.password) {
    x.password = o.password;
    // Debian/云镜像经常关掉 password 方法，只留 keyboard-interactive。终端能登是因为 OpenSSH 会接着试。
    x.onKeyboardInteractive = async (prompts) => (prompts || []).map(() => o.password);
  }
  return x;
}
async function sshConnect(o) {
  const t = new Promise((_, rej) => setTimeout(() => rej(new UserError('SSH connect/login timed out (20s) - check host, port, firewall, credentials')), 20000));
  try { return await Promise.race([connect(sshOpts(o)), t]); }
  catch (e) { if (e instanceof UserError) throw e; bad('SSH connect/login failed: ' + String(e && e.message || e).slice(0, 200)); }
}

// ---------- job script generation (fixed templates; user input only as quoted data) ----------
function buildPayload(env, id, o, lang) {
  const D = `/tmp/dp-${id}`, EOB = `__EOB_${id}__`;
  const body = [];
  body.push(`rm -f "$0"`, `D=${D}`);
  body.push(`umask 022`, `set -e`);
  body.push(`SUDO=""; if [ "$(id -u)" -ne 0 ]; then SUDO="sudo -n -E"; fi`);
  if (o.script === 'diag') {
    body.push(`echo ">> [panel] ${T(lang, '只读诊断', 'read-only diagnosis')} ${id} @ $(hostname) / $(id -un)"`);
    body.push(`if command -v curl >/dev/null 2>&1; then S=$(curl -fsSL --retry 2 --connect-timeout 10 --max-time 30 https://mirror.pixl.xin/download/diag.sh) && [ -n "$S" ] && printf '%s\\n' "$S" | $SUDO bash || echo "[X] ${T(lang, '无法下载诊断脚本 (mirror 不可达?)', 'failed to download diag.sh')}"; else echo "[X] ${T(lang, '目标机缺少 curl', 'curl missing on host')}"; fi`);
  } else {
  const S = SCRIPTS[o.script], SRC = scriptUrl(env, o.script);
  body.push(`echo ">> [panel] ${T(lang, '任务', 'job')} ${id}: ${S.label}${o.dry ? T(lang, '（试运行：仅下载并检查语法）', ' (DRY RUN: download + syntax check only)') : ''} @ $(hostname) / $(id -un)"`);
  body.push(`curl -fsSL --retry 5 --retry-delay 2 --connect-timeout 20 --max-time 180 -o $D/script.sh ${shq(SRC)} || { echo "[panel] ${T(lang, '下载失败：', 'download failed: ')}${SRC}"; exit 1; }`);
  body.push(`echo ">> [panel] ${T(lang, '已下载', 'downloaded')} $(wc -c < $D/script.sh) bytes, md5 $(md5sum < $D/script.sh | cut -c1-12)"`);
  if (o.dry) {
    body.push(`bash -n $D/script.sh || exit 1; echo ">> [panel] ${T(lang, '语法检查通过', 'syntax OK')}"`, `head -c 400 $D/script.sh | head -8`);
    body.push(`echo ">> [panel] ${T(lang, '脚本里的交互提问（源码顺序）：', 'interactive prompts found in the script:')}"`, `grep -nE 'read -[a-z]* ?"|box_input "' $D/script.sh | sed 's/^/   /' | head -40 || true`);
    if (o.script === 'hy2') body.push(`curl -fsSI --max-time 20 https://mirror.pixl.xin/bundle/hy2-bundle.tar.gz | head -4`);
    body.push(`echo ">> [panel] ${T(lang, '试运行结束，未执行任何脚本内容', 'dry run finished, nothing was executed')}"`);
  } else {
    let ans;
    if (o.script === 'setup') {
      if (o.link) body.push(`export SUB_LINK=${shq(o.link)}`);
      if (o.link2) body.push(`export SUB_LINK2=${shq(o.link2)}`);
      // prompts of deploy.sh: access mode (blank=public IP), public IP (blank=auto), HTTPS port, HTTP port
      // setup.sh re-prompts forever if its auto-detect fails, so hand it an explicit IP when we have one.
      const ipv4 = /^\d{1,3}(\.\d{1,3}){3}$/.test(o.host) && !/^(10\.|127\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(o.host);
      ans = ['', o.publicIp || (ipv4 ? o.host : ''), o.httpsPort, o.httpPort];
    } else ans = o.answers;
    body.push(`export TERM=xterm DEBIAN_FRONTEND=noninteractive`);
    body.push(`printf '%s\\n' ${ans.map(shq).join(' ')} | $SUDO bash $D/script.sh`);
  }
  }
  const outer = [
    '#!/bin/bash',
    `rm -f "$0"`,
    `D=${D}`,
    `cat > $D/body.sh <<'${EOB}'`,
    body.join('\n'),
    EOB,
    `chmod 700 $D/body.sh`,
    `setsid timeout -k 30 3600 bash $D/body.sh </dev/null &`,
    `BP=$!; echo $BP > $D/pid; wait $BP; echo $? > $D/exit; rm -f "$D/script.sh"; (sleep 21600; rm -f "$D/log" "$D/pid" "$D/exit"; rmdir "$D") </dev/null >/dev/null 2>&1 &`,
    '',
  ].join('\n');
  return outer;
}
const launchCmd = (id) => `D=/tmp/dp-${id}; umask 077; mkdir -m 700 $D && cat > $D/run.sh && chmod 700 $D/run.sh && : > $D/log && (setsid nohup bash $D/run.sh </dev/null >> $D/log 2>&1 &) && echo launched`;

async function startJob(env, o, lang) {
  const id = [...crypto.getRandomValues(new Uint8Array(6))].map((x) => x.toString(16).padStart(2, '0')).join('');
  await using ssh = await sshConnect(o);
  await using ch = await ssh.execStream(launchCmd(id));
  await ch.write(buildPayload(env, id, o, lang));
  await ch.eof();
  const rd = ch.stdout.getReader(); let out = '';
  for (;;) { const { value, done } = await rd.read(); if (done) break; out += dec(value); }
  const ex = await ch.exit;
  if (!/launched/.test(out)) bad('launch failed on remote (exit ' + (ex && ex.code) + ')');
  const ticket = await seal(env, { h: o.host, po: o.port, u: o.user, pw: o.password, k: o.key, id, s: o.script, dry: o.dry, exp: Date.now() + TICKET_TTL });
  return { id, ticket, script: o.script, host: o.host, dry: o.dry, expires: Date.now() + TICKET_TTL };
}
const fromTicket = (t) => ({ host: t.h, port: t.po, user: t.u, password: t.pw, key: t.k });
const CHUNK = 200000;
async function status(t, off) {
  await using ssh = await sshConnect(fromTicket(t));
  const D = `/tmp/dp-${t.id}`;
  const ex = await ssh.exec(rootsh(`cat ${D}/exit 2>/dev/null; [ -d ${D} ] && echo DIR || echo NODIR`)); // exit BEFORE log read: no lost tail
  const e = dec(ex.stdout).trim().split('\n');
  if (e[e.length - 1] === 'NODIR') bad('job not found on host (cleaned up?)');
  const code = e.length > 1 && e[0] !== '' ? parseInt(e[0], 10) : null;
  const r = await ssh.exec(rootsh(`tail -c +${off + 1} ${D}/log 2>/dev/null | head -c ${CHUNK}`));
  let bytes = r.stdout instanceof Uint8Array ? r.stdout : enc.encode(dec(r.stdout));
  let end = bytes.length;
  for (let i = end - 1, n = 0; i >= 0 && n < 4; i--, n++) { // do not cut a UTF-8 char in half
    const c = bytes[i];
    if ((c & 0xc0) === 0x80) continue; // continuation byte, keep looking back for the lead byte
    const need = c >= 0xf0 ? 4 : c >= 0xe0 ? 3 : c >= 0xc0 ? 2 : 1;
    if (end - i < need) end = i;
    break;
  }
  const text = new TextDecoder('utf-8').decode(bytes.slice(0, end)); // non-fatal: invalid bytes become U+FFFD
  return { text, next: off + end, done: code !== null && bytes.length < CHUNK, code };
}
async function diagnose(t, lang) {
  await using ssh = await sshConnect(fromTicket(t));
  const cmd = rootsh(`if command -v curl >/dev/null 2>&1; then S=$(curl -fsSL --retry 2 --connect-timeout 10 --max-time 25 https://mirror.pixl.xin/download/diag.sh) && [ -n "$S" ] && printf '%s\\n' "$S" | bash || echo "[X] 无法下载诊断脚本 (mirror.pixl.xin 不可达?)"; else echo "[X] 目标机缺少 curl，无法下载诊断脚本"; fi`);
  const r = await ssh.exec(cmd);
  return { text: (dec(r.stdout) + dec(r.stderr)).trim() };
}
async function cancel(t) {
  await using ssh = await sshConnect(fromTicket(t));
  const D = `/tmp/dp-${t.id}`;
  const r = await ssh.exec(rootsh(`[ -f ${D}/pid ] && kill -TERM -- -$(cat ${D}/pid) 2>&1 && echo killed || echo nothing-to-kill`));
  return { result: dec(r.stdout).trim() };
}


async function turnstileOk(env, token, ip, hostname) {
  if (typeof token !== 'string' || token.length < 10 || token.length > 2048) return false;
  try {
    const r = await fetch('https://challenges.cloudflare.com/turnstile/v0/siteverify', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ secret: env.TURNSTILE_SECRET, response: token, remoteip: ip }),
    });
    const j = await r.json();
    return !!j.success && j.hostname===hostname && (!j.action || j.action==='submit');
  } catch { return false; }
}

// ---------- daily quota (public mode) ----------
async function quota(env, ip, consume, opt = {}) {
  if (!env.QUOTA) throw Error('quota unavailable');
  const stub = env.QUOTA.get(env.QUOTA.idFromName('v1'));
  const r = await stub.fetch('https://quota.internal/', { method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ day: dayKey(), ip, limit: opt.limit ?? dayLimit(env), global: opt.global ?? globalLimit(env), consume, scope: opt.scope || 'job' }) });
  if(!r.ok) throw Error("quota unavailable");
  return r.json();
}

// ---------- rate limit / auth ----------
async function limited(env, name, key) {
  const b = env[name]; if (!b) return true;
  try { const { success } = await b.limit({ key }); return !success; } catch { return true; }
}
const ctEq = (a, b) => { if (a.length !== b.length) return false; let r = 0; for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i); return r === 0; };
function cookieVal(req, name) {
  const raw = req.headers.get('cookie') || '';
  for (const part of raw.split(';')) {
    const s = part.trim();
    const i = s.indexOf('=');
    if (i > 0 && s.slice(0, i) === name) return s.slice(i + 1);
  }
  return '';
}
async function humanSign(env, exp) {
  const key = await crypto.subtle.importKey('raw', enc.encode(env.TICKET_KEY), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const mac = new Uint8Array(await crypto.subtle.sign('HMAC', key, enc.encode(String(exp))));
  return String(exp) + '.' + b64u(mac);
}
async function humanOk(env, token) {
  if (!env.TICKET_KEY || !token) return false;
  const i = token.lastIndexOf('.');
  if (i <= 0) return false;
  const exp = Number(token.slice(0, i));
  if (!exp || Date.now() > exp) return false;
  return ctEq(token, await humanSign(env, exp));
}


// ---------- serverless subscription convert (2026-12-14) ----------
const MAX_CONVERT_INPUT = 200000, MAX_SUB_BYTES = 2 * 1024 * 1024;
function privateHostname(h) {
  h = String(h || '').toLowerCase().replace(/^\[|\]$/g, '');
  if (!h || h==='::' || /^(ff|fe[c-f]|2001:db8:|64:ff9b:)/i.test(h) && h.includes(':'))return true;
  h=h.replace(/\.$/,'');
  if (h === 'localhost' || /\.(localhost|local|internal|lan|home\.arpa)$/.test(h)) return true;
  if (/^\d+\.\d+\.\d+\.\d+$/.test(h)) {
    const p = h.split('.').map(Number);
    if (p[0] === 0 || p[0] === 10 || p[0] === 127 || p[0] >= 224 || (p[0] === 169 && p[1] === 254) ||
        (p[0] === 172 && p[1] >= 16 && p[1] <= 31) || (p[0] === 192 && p[1] === 168) || (p[0] === 100 && p[1] >= 64 && p[1] <= 127)) return true;
  }
  if (h.includes(':')) {
    if (h === '::1' || /^fe[89ab]/i.test(h) || /^f[cd]/i.test(h) || /^::ffff:/i.test(h)) return true;
  }
  return false;
}
const isIpv4Literal = (h) => /^\d{1,3}(\.\d{1,3}){3}$/.test(String(h || ''));
function b64text(str) {
  const bytes = enc.encode(String(str || ''));
  let bin = '';
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(bin);
}
const randToken = (n = 16) => b64u(crypto.getRandomValues(new Uint8Array(n)));
async function subStore(env, token, data) {
  if (!env.SUBS) return false;
  await env.SUBS.put('s/' + token, JSON.stringify(data));
  return true;
}
async function subLoad(env, token) {
  if (!env.SUBS) return null;
  try {
    const obj = await env.SUBS.get('s/' + token);
    if (!obj) return null;
    if (typeof obj === 'string') { try { return JSON.parse(obj); } catch { return null; } }
    if (typeof obj.json === 'function') { try { return await obj.json(); } catch { return null; } }
    return null;
  } catch { return null; }
}
function dechunk(bytes) {
  const parts = []; let i = 0;
  while (i < bytes.length) {
    let j = i;
    while (j < bytes.length - 1 && !(bytes[j] === 13 && bytes[j + 1] === 10)) j++;
    const size = parseInt(new TextDecoder().decode(bytes.subarray(i, j)).split(';')[0].trim(), 16);
    if (!Number.isFinite(size) || size === 0) break;
    const start = j + 2;
    parts.push(bytes.subarray(start, Math.min(start + size, bytes.length)));
    i = start + size + 2;
  }
  let total = 0; for (const c of parts) total += c.length;
  const out = new Uint8Array(total); let off = 0;
  for (const c of parts) { out.set(c, off); off += c.length; }
  return out;
}
// CF Workers fetch() 不允许直接请求 IP 字面量(Known issues)，IP:端口 的订阅用 TCP/TLS socket 手动发 HTTP/1.1 兜底
function checkDest(u){
  if(!/^https?:$/.test(u.protocol)||u.username||u.password||u.href.length>8192)bad('invalid URL');
  if(privateHostname(u.hostname)||['22','25','110','143','3306','5432','6379'].includes(u.port))bad('private/reserved address not allowed');
}
async function readLimit(r,max){
  if(Number(r.headers.get('content-length'))>max)bad('response too large');
  const reader=r.body?.getReader(); if(!reader)return '';
  const decoder=new TextDecoder(); let result='',size=0;
  for(;;){
    const {value,done}=await reader.read();if(done)break;
    size+=value.length;
    if(size>max){await reader.cancel();bad('response too large')}
    result+=decoder.decode(value,{stream:true});
  }
  return result+decoder.decode();
}
const proofHash=async s=>b64u(new Uint8Array(await crypto.subtle.digest('SHA-256',enc.encode(s))));
function randomPath(){
  const chars='abcdefghijklmnopqrstuvwxyz0123456789';
  let result='';
  while(result.length<64){
    for(const x of crypto.getRandomValues(new Uint8Array(80))){
      if(x<252)result+=chars[x%36];
      if(result.length===64)break;
    }
  }
  return result;
}
async function fetchViaSocket(rawUrl, ua) {
  let cur;
  try { cur = new URL(rawUrl); } catch { bad('invalid URL'); }
  for (let hop = 0; hop < 4; hop++) {
    checkDest(cur);
    const port = Number(cur.port || (cur.protocol === 'https:' ? 443 : 80));
    let socket;
    try {
      socket = tcpConnect({ hostname: cur.hostname, port }, { secureTransport: cur.protocol === 'https:' ? 'on' : 'off' });
    } catch { throw new Error('fetch failed'); }
    let timer = null;
    try {
      const writer = socket.writable.getWriter();
      await writer.write(enc.encode(
        `GET ${cur.pathname}${cur.search} HTTP/1.1\r\nHost: ${cur.hostname}${cur.port ? ':' + cur.port : ''}\r\n` +
        `User-Agent: ${ua}\r\nAccept: */*\r\nConnection: close\r\n\r\n`));
      writer.releaseLock();
      const reader = socket.readable.getReader();
      const chunks = []; let total = 0;
      const timeout = new Promise((_, rej) => { timer = setTimeout(() => { try { socket.close(); } catch {} rej(new Error('fetch timeout')); }, 15000); });
      const readAll = (async () => {
        for (;;) {
          const { value, done } = await reader.read();
          if (done) break;
          if (value && value.byteLength) {
            total += value.byteLength;
            if (total > MAX_SUB_BYTES + 65536) bad('response too large');
            chunks.push(value);
          }
        }
      })();
      await Promise.race([readAll, timeout]);
      clearTimeout(timer); timer = null;
      const merged = new Uint8Array(total); let off = 0;
      for (const c of chunks) { merged.set(c, off); off += c.byteLength; }
      const headText = new TextDecoder('latin1').decode(merged);
      const sep = headText.indexOf('\r\n\r\n');
      if (sep < 0) throw new Error('fetch failed');
      const lines = headText.slice(0, sep).split('\r\n');
      const m = /^HTTP\/\d(?:\.\d)?\s+(\d{3})/.exec(lines[0] || '');
      const status = m ? Number(m[1]) : 0;
      const headers = {};
      for (const ln of lines.slice(1)) {
        const i = ln.indexOf(':');
        if (i > 0) headers[ln.slice(0, i).trim().toLowerCase()] = ln.slice(i + 1).trim();
      }
      let body = merged.subarray(sep + 4);
      if ((headers['transfer-encoding'] || '').toLowerCase().includes('chunked')) body = dechunk(body);
      else if (headers['content-length']) {
        const n = Number(headers['content-length']);
        if (Number.isFinite(n)) body = body.subarray(0, Math.min(n, body.length));
      }
      if (status >= 300 && status < 400 && headers['location']) {
        cur = new URL(headers['location'], cur);
        continue;
      }
      if (status < 200 || status >= 300) throw new Error('fetch failed');
      if (body.byteLength > MAX_SUB_BYTES) bad('response too large');
      return new TextDecoder('utf-8', { fatal: false }).decode(body);
    } finally {
      if (timer) clearTimeout(timer);
      try { socket.close(); } catch {}
    }
  }
  throw new Error('fetch failed');
}
function errDetail(e) {
  if (!e) return 'network error';
  if (e.status) return 'HTTP ' + e.status;
  if (e.name === 'AbortError') return 'timeout';
  let m = String(e.message || 'network error').replace(/https?:\/\/\S+/gi, '[url]').replace(/\s+/g, ' ').trim();
  if (/timeout/i.test(m)) return 'timeout';
  return m.slice(0, 160) || 'network error';
}
async function fetchSubscription(rawUrl, env) {
  let u;
  try { u = new URL(rawUrl); } catch { bad('invalid URL'); }
  if (!/^https?:$/.test(u.protocol)) bad('invalid URL');
  checkDest(u);
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), 15000);
  const tryUa = async (ua) => {
    if (isIpv4Literal(u.hostname)) return await fetchViaSocket(u.toString(), ua);
    try {
      let cur=u;
      for(let hop=0;hop<4;hop++){
        checkDest(cur);
        const r=await fetch(cur, {headers:{'user-agent':ua,'accept':'*/*'},redirect:'manual',signal:ctl.signal});
        if(r.status>=300&&r.status<400&&r.headers.has('location')){
          await r.body?.cancel();cur=new URL(r.headers.get('location'),cur);continue;
        }
        if(!r.ok){const e=Error('HTTP '+r.status);e.status=r.status;throw e}
        return await readLimit(r, MAX_SUB_BYTES);
      }
      bad('too many redirects');
    } catch (e) {
      if (e instanceof UserError) throw e;
      if (e && (e.name === 'AbortError'||e.status)) throw e;
      // CF fetch 失败/受限（同 zone Worker、证书、端口等）→ 用 cloudflare:sockets 自己发 HTTP 兜底
      return await fetchViaSocket(u.toString(), ua);
    }
  };
  try {
    let firstText = null, firstErr = null, last = null;
    try { firstText = await tryUa('v2rayN/6.0'); } catch (e) { firstErr = e; }
    if (firstText !== null) {
      try { last = convertInput(firstText); } catch (e) { last = { count: 0 }; }
      if (last && last.count) return last;
    }
    // 有些机场只认 Clash UA（返回 Clash YAML）→ 换 UA 再拉一次
    try {
      const secondText = await tryUa('clash.meta');
      let second = null;
      try { second = convertInput(secondText); } catch (e) { second = { count: 0 }; }
      if (second && second.count) return second;
      if (last && last.count) return last;
      if (second) last = second;
    } catch (e) { if (!firstErr) firstErr = e; }
    if (last) return last;
    throw firstErr || new Error('fetch failed');
  } catch (e) {
    if (e instanceof UserError) throw e;
    const detail = e && e.name === 'AbortError' ? 'timeout' : errDetail(e);

    if (detail === 'timeout') bad('fetch timeout');
    bad('fetch failed');
  } finally { clearTimeout(timer); }
}

export default {
  async fetch(req, env, ctx) {
    const url = new URL(req.url), p = url.pathname;
    const legacyHost=url.hostname==='page.notebase.cn';
    const prefix=['/sub/','/v1/sub/compatible/','/s/'].find(x=>p.startsWith(x));
    if(legacyHost && !prefix)return new Response('not found',{status:404});
    const ip = req.headers.get('cf-connecting-ip') || 'x';
    const LANG = req.headers.get('x-lang') === 'zh' ? 'zh' : 'en';
    const json = (o, st = 200) => jsonL(LANG, o, st);
    if ((req.method==='GET'||req.method==='HEAD')&&prefix){
      const path=p.slice(prefix.length);
      const m=/^([A-Za-z0-9_-]{16,128})(?:\.conf|\/[A-Za-z0-9_.-]{1,100}\.conf)?$/i.exec(path);
      const token=m?.[1];
      if(!token || !env.SUBS || (prefix==='/sub/'&&!/^[a-z0-9]{64}$/.test(token)))return new Response('not found',{status:404});
      if(await limited(env,'RL_API','sub:'+ip))return new Response('slow down',{status:429,headers:{'retry-after':'60'}});
      const data = await subLoad(env, token);
      if (!data) return new Response('not found', { status: 404 });
      if (data.exp && Date.now() > data.exp) {
        try { await env.SUBS.delete('s/' + token); } catch { /* ignore */ }
        return new Response('not found', { status: 404 });
      }
      const target = (url.searchParams.get('target') || '').toLowerCase();
      const ua = (req.headers.get('user-agent') || '').toLowerCase();
      // 小火箭规则 conf: /<token>/<name>.conf, /<token>.conf, ?target=conf | shadowrocket
      if (/\.conf$/i.test(p) || target === 'conf' || target === 'shadowrocket') {
        const old=/\/(Shadowrocket|legacy)\.conf$/i.test(p) || (prefix!=='/sub/'&&!p.endsWith('/RuleGlobal.conf'));
        return new Response(req.method === 'HEAD' ? null : old ? LEGACY_CONF : SHADOWROCKET_CONF, { headers: {
          'content-type': 'text/plain; charset=utf-8', 'profile-update-interval': '24', 'cache-control': 'no-store',
          'content-disposition': 'attachment; filename="RuleGlobal.conf"',
        } });
      }
      let fmt = target;
      if (!['clash', 'singbox', 'sing-box', 'b64', 'base64', 'links'].includes(fmt)) {
        if (/clash|mihomo|stash|clashverge/.test(ua)) fmt = 'clash';
        else if (/sing-box|sfa|sfi|sfm/.test(ua)) fmt = 'singbox';
        else fmt = 'b64';
      }
      const hdr = { 'profile-update-interval': '24', 'cache-control': 'no-store' };
      let body, ct;
      if (fmt === 'clash') { body = data.clash || ''; ct = 'text/yaml; charset=utf-8'; }
      else if (fmt === 'singbox' || fmt === 'sing-box') {
        const uiQ = url.searchParams.get('ui');
        let wantUi;
        if (uiQ !== null) wantUi = !['0', 'false', 'off', 'no'].includes(uiQ.toLowerCase());
        else if ((url.searchParams.get('router') || '') === '1') wantUi = true;
        else wantUi = !/sfa|sfi|sfm|android|iphone|ipad|ios/.test(ua);
        body = (wantUi ? data.singbox : (data.singbox_no_ui || data.singbox)) || '';
        ct = 'application/json; charset=utf-8';
      }
      else { body = b64text(data.links || ''); ct = 'text/plain; charset=utf-8'; }
      return new Response(req.method === 'HEAD' ? null : body, { headers: { 'content-type': ct, ...hdr } });
    }
    if (['GET','HEAD'].includes(req.method) && ['/','/deploy','/convert','/convert/server','/convert/online'].includes(p)) {
      const sitekey = String(env.TURNSTILE_SITEKEY || '').replace(/[^0-9A-Za-z_-]/g, '');
      const html = PAGE.replace('__TURNSTILE_SITEKEY__', sitekey);
      return new Response(req.method==="HEAD"?null:html, { headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store', 'x-frame-options': 'DENY', 'referrer-policy': 'no-referrer' } });
    }
    if (!p.startsWith('/api/')) return new Response('not found', { status: 404 });
    if(!p.startsWith('/api/'))return new Response('Not found',{status:404});
    if (await limited(env, 'RL_API', 'api:' + ip)) return json({ error: 'rate limited' }, 429);
    const tok = req.headers.get('x-token') || '';
    const owner = !!env.PANEL_TOKEN && ctEq(tok, env.PANEL_TOKEN);
    if (p === '/api/info') {
      if (!env.TICKET_KEY) return json({ error: 'server not configured' }, 500);
      let left = null;
      if (isPublic(env) && !owner) { try { left = (await quota(env, ip, false)).left; } catch { left = null; } }
      const human = owner || !env.TURNSTILE_SECRET || await humanOk(env, cookieVal(req, 'dp_pass'));
      return json({ public: isPublic(env), owner, daily: dayLimit(env), left, human });
    }
    if (req.method !== 'POST') return json({ error: 'POST only' }, 405);
    if (!env.TICKET_KEY || (!isPublic(env) && !env.PANEL_TOKEN)) return json({ error: 'server not configured' }, 500);
    if (!owner && !isPublic(env)) {
      if (await limited(env, 'RL_AUTH', 'auth:' + ip)) return json({ error: 'rate limited' }, 429);
      return json({ error: 'forbidden' }, 403);
    }
    const origin=req.headers.get('origin');
    if(origin && origin!==url.origin)return json({error:'forbidden'},403);
    if(!/^application\/json\b/i.test(req.headers.get('content-type')||''))return json({error:'JSON required'},415);
    if(!owner&&isPublic(env)&&!env.TURNSTILE_SECRET)return json({error:'verification unavailable'},503);
    let body; try { body = JSON.parse(await readLimit(req,p==='/api/convert'?650000:48000));if(!body||typeof body!=='object')throw Error(); } catch { return json({ error: 'bad json' }, 400); }
    try {
      if (p === '/api/human') {
        if (!env.TURNSTILE_SECRET) return json({ ok: true });
        if (!(await turnstileOk(env, body.turnstile, ip, url.hostname))) return json({ error: 'human check failed' }, 403);
        const exp = Date.now() + 30 * 60 * 1000;
        const val = await humanSign(env, exp);
        return new Response(JSON.stringify({ ok: true }), { headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', 'set-cookie': `dp_pass=${val}; HttpOnly; Secure; SameSite=Lax; Path=/; Max-Age=1800` } });
      }
      if(p==='/api/delete'){
        if(await limited(env,'RL_AUTH','delete:'+ip))return json({error:'rate limited'},429);
        if(!/^[a-z0-9]{64}$/.test(body.token)||!/^[a-z0-9]{64}$/.test(body.proof))return json({error:'invalid'},400);
        const record=await subLoad(env,body.token);
        if(!record?.deleteHash || !ctEq(record.deleteHash,await proofHash(body.proof)))return json({error:'not found'},404);
        await env.SUBS.delete('s/'+body.token);return json({ok:true});
      }
      if (p === '/api/convert') {
        if (!owner && await limited(env, 'RL_AUTH', 'conv:' + ip)) return json({ error: 'rate limited' }, 429);
        if (!owner && env.TURNSTILE_SECRET && !(await humanOk(env, cookieVal(req, 'dp_pass'))) && !(await turnstileOk(env, body.turnstile, ip, url.hostname))) return json({ error: 'human check failed' }, 403);
        const input = typeof body.input === 'string' ? body.input.trim() : '';
        if (!input) return json({ error: 'empty input' }, 400);
        if (input.length > MAX_CONVERT_INPUT) return json({ error: 'input too large' }, 400);
        try {
          if(!owner){
            const q=await quota(env,ip,true,{scope:'convert',limit:convertLimit(env),global:convertGlobalLimit(env)}).catch(()=>null);
            if(!q)return json({error:'service busy'},503);
            if(!q.ok)return json({error:'daily convert limit reached'},429);
          }
          const res = /^https?:\/\/\S+$/i.test(input) ? await fetchSubscription(input, env) : convertInput(input);
          if (!res.count) return json({ error: 'no supported nodes', ignored: res.ignored || {} }, 400);
          if (env.SUBS) {
            const token=randomPath(); res.proof=randomPath();
            const noUi = res.singboxNoUi || '';
            await subStore(env, token, { deleteHash:await proofHash(res.proof), clash: res.clash, singbox: res.singbox, singbox_no_ui: noUi, links: res.links, exp: Date.now() + SUB_TTL_MS });
            delete res.singboxNoUi;
            const origin = String(env.SUB_BASE || '').replace(/\/+$/, '') || new URL(req.url).origin;
            const subPath = '/sub/' + token;
            res.link = origin + subPath;
            res.formatLinks = {
              clash: origin + subPath + '?target=clash',
              singbox: origin + subPath + '?target=singbox',
              b64: origin + subPath + '?target=b64',
              conf: origin + subPath + '/RuleGlobal.conf',
            };
          }
          delete res.singboxNoUi;
          return json(res);
        } catch (e) {
          if (e instanceof UserError) throw e;
          return json({error:e.message==='Max 256 nodes'?e.message:'convert failed'},400);
        }
      }
      if (p === '/api/start') {
        if (!owner && await limited(env, 'RL_AUTH', 'auth:' + ip)) return json({ error: 'rate limited' }, 429);
        if (await limited(env, 'RL_START', 'start:' + ip)) return json({ error: 'too many job starts, wait a minute' }, 429);
        const o = validateStart(body);
        // 公开使用要过人机验证。部署者令牌不加这一道。没配密钥的自建副本保持原样。
        if (!owner && env.TURNSTILE_SECRET && !(await humanOk(env, cookieVal(req, 'dp_pass'))) && !(await turnstileOk(env, body.turnstile, ip, url.hostname))) return json({ error: 'human check failed' }, 403);
        if (!owner) {
          const q=await quota(env,ip,true,o.script==='diag'?{scope:'diag',limit:12,global:500}:{}).catch(()=>null);
          if(!q)return json({error:'service busy'},503);
          if(!q.ok)return json({error:'daily limit reached'},429);
        }
        return json(await startJob(env, o, LANG));
      }
      const t = await open(env, body.ticket);
      if (p === '/api/adopt') {
        if (!owner && await limited(env, 'RL_AUTH', 'auth:' + ip)) return json({ error: 'rate limited' }, 429);
        const user = String(body.user || '');
        if (!USER_RE.test(user)) bad('invalid user');
        const password = typeof body.password === 'string' ? body.password : '';
        const key = typeof body.key === 'string' ? body.key.trim() : '';
        if (password.length > 256) bad('password too long');
        if (key && (!/^-----BEGIN (?:PRIVATE|RSA PRIVATE|EC PRIVATE) KEY-----/.test(key) || key.length > 8000)) bad('key must be a PKCS8 PEM (PRIVATE KEY header); convert OpenSSH keys with: ssh-keygen -p -m PKCS8 -f key');
        if (!password && !key) bad('password or private key required');
        await using testSession = await sshConnect({ host: t.h, port: t.po, user, password, key });
        const ticket = await seal(env, { h: t.h, po: t.po, u: user, pw: password, k: key, id: t.id, s: t.s, dry: t.dry, exp: t.exp });
        return json({ ticket });
      }
      if (p === '/api/status') return json(await status(t, Math.max(0, parseInt(body.off || 0, 10) || 0)));
      if (p === '/api/diagnose') return json(await diagnose(t, LANG));
      if (p === '/api/cancel') return json(await cancel(t));
      if (p === '/api/stream') {
        const off = Math.max(0, parseInt(body.off || 0, 10) || 0);
        const { readable, writable } = new TransformStream(); const w = writable.getWriter();
        ctx.waitUntil((async () => {
          const t0 = Date.now(), D = `/tmp/dp-${t.id}`, lang = LANG;
          try {
            await using ssh = await sshConnect(fromTicket(t));
            await using ch = await ssh.execStream(rootsh(`tail -c +${off + 1} -F ${D}/log 2>/dev/null & T=$!; while [ ! -f ${D}/exit ]; do sleep 1; done; sleep 1.5; kill $T 2>/dev/null; echo; echo "${T(lang, '[panel] 任务结束，退出码', '[panel] job finished, exit=')}$(cat ${D}/exit)"`));
            const rd = ch.stdout.getReader();
            for (;;) { const { value, done } = await rd.read(); if (done) break; await w.write(value); }
          } catch (e) { await w.write(enc.encode(T(lang, '\n[panel] 实时流出错：', '\n[panel] stream error: ') + (e && e.message || e) + '\n')); }
          finally { await w.close().catch(() => {}); }
        })());
        return new Response(readable, { headers: { 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store' } });
      }
      return json({ error: 'not found' }, 404);
    } catch (e) {
      if (e instanceof UserError) return json({ error: e.message }, 400);
      return json({ error: 'internal error' }, 500); // never echo internals (could contain request data)
    }
  },
};

// Durable Object: one counter namespace, keyed by day + IP, plus a global day counter.
export class Quota {
  constructor(state) { this.state = state; }
  async fetch(req) {
    const { day, ip, limit, global, consume, scope } = await req.json();
    const pre = scope === 'convert' ? 'c' : scope==='diag'?'d':'u';
    const lastDay = await this.state.storage.get('day');
    if (lastDay !== day) {
      const all = await this.state.storage.list();
      const stale = [...all.keys()].filter((k) => {
        if (!/^[ucdg]:/.test(k)) return false;
        const parts = k.split(':');
        const d = parts[0] === 'g' ? parts[1] : (parts[1] === 'g' ? parts[2] : parts[1]);
        return d !== day;
      });
      for(let i=0;i<stale.length;i+=100)await this.state.storage.delete(stale.slice(i,i+100));
      await this.state.storage.put('day', day);
    }
    const uk = `${pre}:${day}:${ip}`, gk = pre !== 'u' ? `${pre}:g:${day}` : `g:${day}`;
    return this.state.storage.transaction(async tx=>{
    const cur = await tx.get([uk, gk]);
    let n = cur.get(uk) || 0, g = cur.get(gk) || 0;
    const ok = n < limit && g < global;
    if (consume && ok) { n++; g++; await tx.put({ [uk]: n, [gk]: g }); }
    return Response.json({ ok, n, g, left: Math.max(0, limit - n) });
    });
  }
}
