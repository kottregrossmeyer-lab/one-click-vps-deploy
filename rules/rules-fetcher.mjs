// rules-fetcher — CF 自己每天从上游拉规则写 R2(不依赖 hk)
// 2026-08-24 修复: 原版每批 25 规则 = 50 subrequest + manifest 2 = 52 超上限,
//   且 DustinWin release 下载带 302 重定向(3 subrequest/规则), 导致部分规则每天拉取失败、长期陈旧。
//   修复: 每批 15 规则(最坏 15*3+2=47 < 50), 每天轮换起始位置, 全部规则每 ~2 天覆盖一次。
const META_GEOSITE = [
  'private','cn','geolocation-!cn','category-ads-all','google','youtube','github','openai',
  'anthropic','category-ai-chat-!cn','microsoft','apple','netflix','disney','hbo','spotify',
  'twitter','facebook','instagram','telegram','discord','tiktok','steam','epicgames','reddit',
  'pixiv','line','whatsapp','signal','category-games','category-scholar-!cn','onedrive',
  'amazon','paypal','bahamut','biliintl',
];
const META_GEOIP = ['private','cn','telegram','netflix','google','facebook','twitter'];
const DUSTIN_SPECIAL = [
  'ads','private','trackerslist','microsoft-cn','apple-cn','google-cn','games-cn','games',
  'netflix','disney','max','primevideo','appletv','youtube','tiktok','bilibili','spotify','media','ai',
];

const META_RAW = 'https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat';
const DUSTIN_SING = 'https://github.com/DustinWin/ruleset_geodata/releases/download/sing-box-ruleset';
const DUSTIN_MIHOMO = 'https://github.com/DustinWin/ruleset_geodata/releases/download/mihomo-ruleset';
const CONC = 4;
const FETCH_TIMEOUT = 11000;
const N_BATCH = 5;        // 免费层 5 cron 上限
const BATCH_SIZE = 15;    // 每批 15 规则: 最坏(全 DustinWin)15*3 + manifest 2 = 47 < 50 subrequest 上限
const DAY_MS = 86400000;

const CRON_BATCH = {
  '3 2 * * *': 0,
  '8 2 * * *': 1,
  '13 2 * * *': 2,
  '18 2 * * *': 3,
  '23 2 * * *': 4,
};

function buildJobs() {
  const jobs = [];
  for (const n of META_GEOSITE) jobs.push({ key: `sing/geosite/${n}.srs`, url: `${META_RAW}/sing/geo/geosite/${n}.srs` });
  for (const n of META_GEOIP) jobs.push({ key: `sing/geoip/${n}.srs`, url: `${META_RAW}/sing/geo/geoip/${n}.srs` });
  for (const n of DUSTIN_SPECIAL) jobs.push({ key: `sing/special/${n}.srs`, url: `${DUSTIN_SING}/${n}.srs` });
  for (const n of META_GEOSITE) jobs.push({ key: `mihomo/geosite/${n}.mrs`, url: `${META_RAW}/meta/geo/geosite/${n}.mrs` });
  for (const n of META_GEOIP) jobs.push({ key: `mihomo/geoip/${n}.mrs`, url: `${META_RAW}/meta/geo/geoip/${n}.mrs` });
  for (const n of DUSTIN_SPECIAL) jobs.push({ key: `mihomo/special/${n}.mrs`, url: `${DUSTIN_MIHOMO}/${n}.mrs` });
  // Spread redirect-heavy release downloads across every batch.
  const primary = jobs.filter(j=>!j.key.includes('/special/'));
  const extra = jobs.filter(j=>j.key.includes('/special/'));
  const mixed = [];
  while (primary.length || extra.length) mixed.push(...primary.splice(0,2), ...extra.splice(0,1));
  return mixed;
}

// 每天轮换起始: 一天 5 批 * 15 = 75 个, 124 个规则 → ~2 天全覆盖
function dailyOffset(total) {
  return (Math.floor(Date.now() / DAY_MS) * N_BATCH * BATCH_SIZE) % total;
}

export default {
  async scheduled(event, env, ctx) {
    const jobs = buildJobs();
    const batch = CRON_BATCH[event.cron] ?? 0;
    const start = (dailyOffset(jobs.length) + batch * BATCH_SIZE) % jobs.length;
    await Promise.all([runUpdate(env,jobs,start,BATCH_SIZE),refreshSR(env,batch)]);
  },
  async fetch(req) { return new URL(req.url).pathname==='/health'?Response.json({rules:buildJobs().length,shadowrocket:sr.length,batches:N_BATCH}):new Response('Not found',{status:404}); }
};

async function fetchRule(job,cache) {
 const headers={'user-agent':'pixl-rules/3.0'};
 const get=(url,extra={})=>fetch(url,{headers:{...headers,...extra},signal:AbortSignal.timeout(FETCH_TIMEOUT)});
 if(!job.key.includes('/special/'))return get(job.url);
 const tag=job.url.split('/').at(-2);
 const filename=job.url.split('/').at(-1);
 // Use the official GitHub release API. The browser download URL is a fallback.
 try{
  if(!cache.has(tag))cache.set(tag,(async()=>{
   const r=await get('https://api.github.com/repos/DustinWin/ruleset_geodata/releases/tags/'+tag);
   if(!r.ok)throw Error('release '+r.status);
   return (await r.json()).assets;
  })());
  const asset=(await cache.get(tag)).find(a=>a.name===filename);
  if(!asset||!/^https:\/\/api.github.com\/repos\/DustinWin\/ruleset_geodata\/releases\/assets\/\d+$/.test(asset.url))throw Error('invalid asset');
  const resp=await get(asset.url,{accept:'application/octet-stream'});
  if(resp.ok){
    const buf=await resp.arrayBuffer();
    if(asset.digest?.startsWith('sha256:')){
      const sha=Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',buf)),x=>x.toString(16).padStart(2,'0')).join('');
      if(asset.digest!=='sha256:'+sha)throw Error('digest mismatch');
    }
    if(buf.byteLength===asset.size)return new Response(buf);
  }
 }catch{}
 return get(job.url);
}
async function runUpdate(env, jobs, start, count) {
  const cache=new Map();
  const total = jobs.length;
  let ok = 0;
  const fail = [];
  // 循环取 count 个(支持跨末尾环绕)
  for (let i = 0; i < count; i += CONC) {
    const group = [];
    for (let j = i; j < Math.min(i + CONC, count); j++) group.push((start + j) % total);
    await Promise.all(group.map(async (idx) => {
      const j = jobs[idx];
      try {
        let res;
        try {res=await fetchRule(j,cache)}catch(e){if(!j.key.includes('/special/'))throw e}
        if(!res?.ok&&j.key.includes('/special/')){
          const candidate=await env.RULES.get('staging/dustin/'+j.key.replace('/special/','/'));
          if(candidate && Date.now()-candidate.uploaded.getTime() < 72*3600000){
            res=new Response(await candidate.arrayBuffer(),{headers:{'x-pixl-stage':String(candidate.uploaded.getTime())}});
          }
        }
        if(!res)throw Error('source timeout');
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const buf = await res.arrayBuffer();
        const magic = j.key.endsWith('.mrs') ? [40,181,47,253] : [83,82,83];
        if (!magic.every((b,i)=>new Uint8Array(buf)[i]===b) || buf.byteLength<32 || buf.byteLength>12582912) throw Error('bad header/size');
        await publish(env.RULES, 'rules/'+j.key,buf,Number(res.headers.get('x-pixl-stage')||0));
        ok++;
      } catch (e) {
        fail.push(`${j.key}: ${e.message}`);
      }
    }));
  }
  // 更新 CF manifest(记录各批进度; 失败不阻塞)
  try {
    const prevRaw = await env.RULES.get('rules/MANIFEST-cf.json');
    const prev = prevRaw ? JSON.parse(await prevRaw.text()) : { batches: {}, ok_total: 0, fail_total: [] };
    prev.batches = prev.batches || {};
    prev.ok_total = prev.ok_total || 0;
    prev.fail_total = prev.fail_total || [];
    prev.batches[`${start}-${(start + count) % total || total}`] = { ok, fail: fail.length };
    prev.ok_total = (prev.ok_total || 0) + ok;
    prev.fail_total = (prev.fail_total || []).concat(fail).slice(-200);
    prev.last_run = new Date().toISOString();
    prev.last_batch = {start,count,ok,fail};
    await env.RULES.put('rules/MANIFEST-cf.json', JSON.stringify(prev, null, 2));
  } catch (e) { /* manifest 更新失败不阻塞 */ }
  return { start, count, ok, fail, total };
}

// https://github.com/MetaCubeX/meta-rules-dat, meta/geo/geosite
export function render(name,source){
  const text=source.trim();
  if(!text || text.length>5000000 || /[^a-z0-9.\-+\n]/i.test(text) ||
     /^(?!([+]\.)?[a-z0-9.-]+$)/im.test(text)) throw Error('invalid list');
  const out=text.replace(/^\+\./gm,'DOMAIN-SUFFIX,').replace(/^(?!DOMAIN-SUFFIX,)/gm,'DOMAIN,')+'\n';
  const must={google:['google.com','googleapis.com'],apple:['apple.com','icloud.com'],
    'google-play':['play.google.com','play.googleapis.com'],cn:['baidu.com'],github:['github.com'],openai:['openai.com']};
  for(const key of must[name]||[])if(!out.includes(','+key+'\n'))throw Error('missing anchor '+key);
  return out;
}

const sr=[{"name": "private", "base": "private", "policy": "DIRECT", "len": 4256}, {"name": "microsoft@cn", "base": "microsoft-cn", "policy": "DIRECT", "len": 6254}, {"name": "apple-cn", "base": "apple-cn", "policy": "DIRECT", "len": 5250}, {"name": "apple", "base": "apple", "policy": "DIRECT", "len": 53344}, {"name": "google-play", "base": "google-play", "policy": "PROXY", "len": 291}, {"name": "google", "base": "google", "policy": "PROXY", "len": 26830}, {"name": "youtube", "base": "youtube", "policy": "PROXY", "len": 4911}, {"name": "openai", "base": "openai", "policy": "PROXY", "len": 961}, {"name": "anthropic", "base": "anthropic", "policy": "PROXY", "len": 627}, {"name": "category-ai-chat-!cn", "base": "category-ai-chat-!cn", "policy": "PROXY", "len": 7619}, {"name": "github", "base": "github", "policy": "PROXY", "len": 2538}, {"name": "docker", "base": "docker", "policy": "PROXY", "len": 240}, {"name": "telegram", "base": "telegram", "policy": "PROXY", "len": 546}, {"name": "discord", "base": "discord", "policy": "PROXY", "len": 869}, {"name": "twitter", "base": "twitter", "policy": "PROXY", "len": 658}, {"name": "facebook", "base": "facebook", "policy": "PROXY", "len": 11892}, {"name": "instagram", "base": "instagram", "policy": "PROXY", "len": 2336}, {"name": "microsoft", "base": "microsoft", "policy": "PROXY", "len": 22360}, {"name": "netflix", "base": "netflix", "policy": "PROXY", "len": 743}, {"name": "disney", "base": "disney", "policy": "PROXY", "len": 6710}, {"name": "hbo", "base": "hbo", "policy": "PROXY", "len": 1738}, {"name": "spotify", "base": "spotify", "policy": "PROXY", "len": 911}, {"name": "tiktok", "base": "tiktok", "policy": "PROXY", "len": 1278}, {"name": "paypal", "base": "paypal", "policy": "PROXY", "len": 7586}, {"name": "steam@cn", "base": "steam-cn", "policy": "DIRECT", "len": 556}, {"name": "steam", "base": "steam", "policy": "PROXY", "len": 2024}, {"name": "epicgames", "base": "epicgames", "policy": "PROXY", "len": 890}, {"name": "bilibili", "base": "bilibili", "policy": "DIRECT", "len": 1410}, {"name": "cn", "base": "cn", "policy": "DIRECT", "len": 2892149}, {"name": "geolocation-!cn", "base": "geolocation-!cn", "policy": "PROXY", "len": 767798}];

async function publish(bucket,key,buf,staged=0){
 const old=await bucket.get(key);
 if(!old)throw Error('seed required');
 if(buf.byteLength<old.size*.72 || buf.byteLength>old.size*2.5)throw Error('size anomaly');
 const prior=await old.arrayBuffer();
 const hash=x=>crypto.subtle.digest('SHA-256',x).then(d=>Array.from(new Uint8Array(d)).join(','));
 if(await hash(prior)===await hash(buf))return;
 if(staged && staged<=old.uploaded.getTime())throw Error('older fallback');
 await bucket.put('rollback/'+key,prior);
 const saved=await bucket.put(key,buf,{onlyIf:{etagMatches:old.etag}});
 if(!saved)throw Error('concurrent update');
}
async function refreshSR(env,batch){
 const report={updated:new Date().toISOString(),ok:[],failed:[]};
 for(const [i,item] of sr.entries()){
   if(i%5!==batch)continue;
   try{
     const r=await fetch(META_RAW+'/meta/geo/geosite/'+item.name+'.list',{signal:AbortSignal.timeout(15000)});
     if(!r.ok)throw Error('HTTP '+r.status);
     const buf=new TextEncoder().encode(render(item.name,await r.text()));
     await publish(env.RULES,'rules/shadowrocket/'+item.base+'.list',buf);
     report.ok.push(item.base);
   }catch(e){report.failed.push([item.base,String(e).slice(0,90)])}
 }
 await env.RULES.put('rules/shadowrocket/status-'+batch+'.json',JSON.stringify(report));
}
