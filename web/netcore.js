(()=>{
const F=window.fetch.bind(window),W=window.WebSocket,DATA='mess-data';
const list=()=>[localStorage.nc_primary?'https://'+localStorage.nc_primary:location.origin,location.origin,...JSON.parse(localStorage.nc_domains||'[]').map(d=>'https://'+d)];
{const q=new URLSearchParams(location.hash.slice(1));if(q.get('nc_tok')){if(!localStorage.an_tok)localStorage.an_tok=q.get('nc_tok');if(q.get('push'))localStorage.push_was_on='1';history.replaceState(null,'',location.pathname+location.search)}}
let base=localStorage.nc_base||location.origin,busy;
const css=document.createElement('style');
css.textContent=`#nc{position:fixed;left:50%;top:calc(10px + env(safe-area-inset-top));z-index:10000;display:flex;align-items:center;gap:12px;width:max-content;max-width:calc(100% - 24px);box-sizing:border-box;padding:11px 18px;border-radius:18px;background:rgba(36,28,23,.93);backdrop-filter:blur(14px);-webkit-backdrop-filter:blur(14px);border:1px solid rgba(249,115,22,.28);box-shadow:0 12px 32px #0007;color:#fff;font:13px/1.4 system-ui;cursor:pointer;transform:translate(-50%,-200%);opacity:0;visibility:hidden;transition:transform .45s cubic-bezier(.2,.9,.3,1.2),opacity .3s,visibility .45s,padding .25s}
#nc.on{transform:translate(-50%,0);opacity:1;visibility:visible}#nc i{flex:none;width:9px;height:9px;border-radius:50%;background:#f97316;animation:ncp 1.6s infinite}#nc.ok i{background:#22c55e;animation:none}
#nc span{min-width:0}#nc b,#nc small{display:block;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}#nc small{color:#c9b8ab}#nc.mini{padding:5px 12px;gap:8px;font-size:12px}#nc.mini small{display:none}
@keyframes ncp{0%{box-shadow:0 0 0 0 #f9731699}70%{box-shadow:0 0 0 7px #f9731600}}@media(prefers-reduced-motion:reduce){#nc,#nc i{transition:none;animation:none}}`;
const bar=document.createElement('div');bar.id='nc';bar.setAttribute('role','status');bar.innerHTML='<i></i><span><b></b><small></small></span>';
bar.onclick=()=>bar.classList.toggle('mini');
let down,timer,retry;window.ncDown=()=>!!down;
const host=b=>new URL(b).host,wait=ms=>new Promise(r=>setTimeout(r,ms)),saved='Доступны сохранённые сообщения';
const ui=(title,text,ok)=>{
  if(!document.body){document.addEventListener('DOMContentLoaded',()=>ui(title,text,ok),{once:true});return}
  if(!bar.isConnected){document.body.append(css,bar);bar.offsetWidth}
  clearTimeout(timer);bar.querySelector('b').textContent=title;bar.querySelector('small').textContent=text;
  bar.classList.toggle('ok',!!ok);bar.classList.remove('mini');bar.classList.add('on');
};
const restored=()=>{
  clearTimeout(retry);if(!down)return;down=false;
  ui(base===location.origin?'Связь восстановлена':'Подключено к резерву','Сервер: '+host(base),true);
  timer=setTimeout(()=>bar.classList.remove('on'),3000);
};
const ping=async b=>{const r=await F(b+'/api/netconfig',{cache:'no-store',signal:AbortSignal.timeout(3500)});if(!r.ok)throw 0;return[b,await r.json()]};
const pcs=new Set(),RP=window.RTCPeerConnection;
if(RP)window.RTCPeerConnection=class extends RP{constructor(...a){super(...a);pcs.add(this)}};
let live=false,moved;
// основной адрес сменился: переходим на новый, токен передаётся через #, на сервер не уходит
const announce=(host,go)=>{
  if(!css.isConnected)document.head.append(css);
  css.textContent+=`#ncm{position:fixed;inset:0;z-index:10001;display:flex;align-items:center;justify-content:center;padding:20px;background:rgba(10,7,5,.72);backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px);animation:ncf .3s}#ncm>div{width:min(360px,100%);box-sizing:border-box;text-align:center;padding:28px 24px 22px;border-radius:24px;background:#241b15;border:1px solid rgba(249,115,22,.35);box-shadow:0 24px 60px #000a;color:#fff;font:14px/1.5 system-ui;animation:ncu .45s cubic-bezier(.2,.9,.3,1.2)}#ncm .e{width:56px;height:56px;margin:0 auto 12px;border-radius:50%;display:grid;place-items:center;font-size:28px;background:linear-gradient(135deg,#f97316,#ea580c)}#ncm h3{margin:0 0 6px;font-size:20px}#ncm p{margin:0 0 12px;color:#d8c9bc}#ncm code{display:block;margin-bottom:10px;padding:10px;border-radius:12px;background:#16110d;color:#fdba74;font:600 15px ui-monospace,monospace;word-break:break-all}#ncm small{display:block;margin-bottom:14px;color:#a99887}#ncm button{width:100%;padding:12px;border:0;border-radius:14px;background:#ea580c;color:#fff;font:700 15px system-ui}@keyframes ncf{from{opacity:0}}@keyframes ncu{from{transform:translateY(24px) scale(.95);opacity:0}}`;
  const o=document.createElement('div');o.id='ncm';
  o.innerHTML='<div><div class="e">🔔</div><h3>Внимание!</h3><p>Адрес мессенджера сменился.<br>Новый адрес:</p><code></code><small></small><p style="font-size:12px;color:#a99887;margin:-4px 0 14px">Если приложение установлено на экран «Домой», установите его заново с нового адреса и включите уведомления.</p><button>Перейти сейчас</button></div>';
  o.querySelector('code').textContent=host;document.body.append(o);
  let n=6;const sm=o.querySelector('small'),tick=()=>{sm.textContent=n>0?'Автоматический переход через '+n+' с':'Переходим…'};tick();
  o.querySelector('button').onclick=go;
  const t=setInterval(()=>{if(--n<=0){tick();if(![...pcs].some(p=>p.signalingState!=='closed')){clearInterval(t);go()}}else tick()},1000);
};
// основной адрес сменился: сразу переходим на новый, токен передаётся через #, на сервер не уходит
const migrate=c=>{if(!c.primary||c.primary===location.host||moved||!live)return;moved=1;
  ping('https://'+c.primary).then(()=>announce(c.primary,()=>location.replace('https://'+c.primary+'/#nc_tok='+encodeURIComponent(localStorage.an_tok||'')+'&push='+(localStorage.push_was_on?1:'')))).catch(()=>moved=0)};
const save=([b,c],quiet)=>{
  const changed=b!==base;base=localStorage.nc_base=b;localStorage.nc_domains=JSON.stringify(c.domains||[]);localStorage.nc_primary=c.primary||'';migrate(c);
  navigator.serviceWorker?.controller?.postMessage({type:'set_net',base:b,domains:c.domains||[]});
  // после смены сервера страница обновляется сама, если не мешает звонку или набору текста
  const busyNow=[...pcs].some(p=>p.signalingState!=='closed')||document.activeElement?.value?.length>0;
  if(live&&changed&&!quiet&&!busyNow&&Date.now()-(+sessionStorage.nc_rl||0)>30000){sessionStorage.nc_rl=Date.now();location.reload()}
};
const lost=(title)=>{down=true;ui(title,saved);timer=setTimeout(()=>bar.classList.add('mini'),4000)};
const pick=()=>busy||=(async()=>{
  clearTimeout(retry);
  const first=!down,all=[...new Set([base,...list()])];
  try{
    if(!navigator.onLine){if(first)lost('Нет интернета');return}
    for(let i=0;i<all.length;i++){
      if(i&&first)ui('Нет связи','Пробую резерв: '+host(all[i]));
      try{save(await ping(all[i]));restored();return}catch{}
      if(first){down=true;if(!i)ui('Нет связи','Сервер: '+host(all[0]));await wait(1300)}
    }
    if(first)lost('Нет связи');
    retry=setTimeout(pick,8000);
  }finally{queueMicrotask(()=>busy=null)}
})();
const ready=pick();ready.then(()=>live=true);
// с резерва тихо возвращаемся на основной, когда он оживает
setInterval(()=>{if(base!==(localStorage.nc_primary?'https://'+localStorage.nc_primary:location.origin))ping(list()[0]).then(r=>save(r,true)).catch(()=>{})},60000);
const route=u=>{const x=new URL(u,location.href);return x.host===location.host&&/^\/(api|admin|media|ws)/.test(x.pathname)?base.replace(/^http/,x.protocol.startsWith('ws')?'ws':'http')+x.pathname+x.search:x.href};
window.fetch=async(u,o={})=>{
  if(typeof u!=='string')return F(u,o);
  const path=new URL(u,location.href).pathname,get=!o.method||o.method==='GET';
  const key=u.replace(/([?&])token=[^&]*/,'$1');
  if(/^\/(api|admin)/.test(path))await Promise.race([ready,wait(6000)]);
  if(path.includes('logout'))await caches.delete(DATA);
  try{
    const send=async()=>{const x=await F(route(u),get&&!o.signal?{...o,signal:AbortSignal.timeout(20000)}:o);if(get&&x.status>=502&&x.status<=504)throw new Error('server down');return x};
    let r;try{r=await send()}catch(e){await pick();if(!get)throw e;r=await send()}
    if(get&&r.ok&&path.startsWith('/api/')&&r.headers.get('content-type')?.match(/json|text\/plain/))(await caches.open(DATA)).put(key,r.clone());
    return r;
  }catch(e){const c=get&&await(await caches.open(DATA)).match(key);if(c)return c;throw e}
};
window.WebSocket=class extends W{constructor(u,p){super(route(u),p);this.addEventListener('open',restored);this.addEventListener('close',()=>{if(document.visibilityState==='visible')pick()})}};
const X=XMLHttpRequest.prototype.open;
XMLHttpRequest.prototype.open=function(m,u,...a){return X.call(this,m,route(u),...a)};
addEventListener('error',e=>{const t=e.target;if(/^(IMG|VIDEO|AUDIO)$/.test(t.tagName)&&t.src.includes('/media/')){if(!t.dataset.retry&&route(t.src)!==t.src){t.dataset.retry=1;t.src=route(t.src);return}t.title='Для просмотра подключитесь к серверу';if(t.tagName==='IMG'&&!t.src.startsWith('data:'))t.src='data:image/svg+xml,'+encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="280" height="70"><rect width="280" height="70" rx="12" fill="#2a211b"/><text x="140" y="40" fill="#fdba74" font-family="sans-serif" font-size="12" text-anchor="middle">Для просмотра подключитесь к серверу</text></svg>')}},true);
addEventListener('online',pick);addEventListener('offline',()=>lost('Нет интернета'));addEventListener('load',pick);
window.netStat=(s,call)=>{
  let p;s.forEach(r=>{if(r.type==='transport'&&r.selectedCandidatePairId)p=s.get(r.selectedCandidatePairId)});
  if(!p)s.forEach(r=>{if(r.type==='candidate-pair'&&(r.selected||r.nominated&&r.state==='succeeded'))p=r});
  if(!p)return;
  const l=s.get(p.localCandidateId),r=s.get(p.remoteCandidateId);if(!l||!r)return p;
  const relay=c=>c.candidateType==='relay',ip=c=>c.address||c.ip||'скрыт';
  let own=l;if(relay(l)){own=null;s.forEach(c=>{if(c.type==='local-candidate'&&c.candidateType==='srflx')own=c})}
  call.statL=own?ip(own):'скрыт (через TURN)';
  call.statR=relay(r)?'через TURN':ip(r);
  call.statT=relay(l)||relay(r)?'TURN':'DIRECT';
  call.statP=(l.relayProtocol||l.protocol||'udp').toUpperCase();
  return p;
};
})();
