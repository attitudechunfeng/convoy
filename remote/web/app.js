'use strict';
// Convoy 手机端：配对、会话列表、通知；对话页复用 Convoy 的 chat.html（放在 iframe 里）。
// 和 Mac 之间只经过中继：一条 SSE 收、POST 发；内容 AES-GCM 端到端加密。

const $ = id => document.getElementById(id);
const LS = {
  get(k) { try { return JSON.parse(localStorage.getItem('convoy.' + k)); } catch (e) { return null; } },
  set(k, v) { try { v == null ? localStorage.removeItem('convoy.' + k) : localStorage.setItem('convoy.' + k, JSON.stringify(v)); } catch (e) {} },
};
const STANDALONE = navigator.standalone === true || matchMedia('(display-mode: standalone)').matches;
let pair = LS.get('pair');                 // { key, token, name, relay }
let info = LS.get('info') || {};           // Mac 发来的：名字、语言、推送公钥
window.AD_LANG = info.lang || (/^zh/i.test(navigator.language || '') ? 'zh' : 'en');
window.AD_TZ = Intl.DateTimeFormat().resolvedOptions().timeZone;
const tr = (zh, en) => (window.AD_LANG === 'en' ? en : zh);
document.documentElement.lang = tr('zh-CN', 'en');

// ---------- 加密 ----------
const te = new TextEncoder(), td = new TextDecoder();
const b64 = {
  enc(u8) { let s = ''; for (let i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000)); return btoa(s); },
  dec(s) { const b = atob(s), u = new Uint8Array(b.length); for (let i = 0; i < b.length; i++) u[i] = b.charCodeAt(i); return u; },
};
const b64url = u8 => b64.enc(u8).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
const unb64url = s => b64.dec(s.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((s.length + 3) % 4));
async function sha256hex(s) {
  const h = new Uint8Array(await crypto.subtle.digest('SHA-256', te.encode(s)));
  return [...h].map(x => x.toString(16).padStart(2, '0')).join('');
}
async function pipe(u8, stream) {
  const r = new Response(new Blob([u8]).stream().pipeThrough(stream));
  return new Uint8Array(await r.arrayBuffer());
}
let aesKey = null, room = '';
async function setupKey() {
  aesKey = await crypto.subtle.importKey('raw', b64.dec(pair.key), 'AES-GCM', false, ['encrypt', 'decrypt']);
  room = (await sha256hex('convoy-room:' + pair.key)).slice(0, 32);
}
async function seal(obj) {
  let body = te.encode(JSON.stringify(obj)), flag = 0;
  if (body.length > 600 && window.CompressionStream) {
    try { const z = await pipe(body, new CompressionStream('deflate-raw')); if (z.length < body.length) { body = z; flag = 1; } } catch (e) {}
  }
  const plain = new Uint8Array(body.length + 1);
  plain[0] = flag; plain.set(body, 1);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, aesKey, plain));
  const out = new Uint8Array(12 + ct.length);
  out.set(iv); out.set(ct, 12);
  return b64.enc(out);
}
async function unseal(s) {
  const u = b64.dec(s);
  const p = new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: u.subarray(0, 12) }, aesKey, u.subarray(12)));
  const body = p[0] === 1 ? await pipe(p.subarray(1), new DecompressionStream('deflate-raw')) : p.subarray(1);
  return JSON.parse(td.decode(body));
}
const api = (path, extra) => `/api/${path}?room=${room}&role=phone&t=${encodeURIComponent(pair.token)}${extra || ''}`;

// ---------- 连接：SSE 收，POST 发；断了自动续上 ----------
const net = { es: null, last: LS.get('last') || '', open: false, peer: false, lastData: 0, everOpen: false, denied: false };
function connect() {
  if (!pair || net.denied) return;
  if (net.es) net.es.close();
  net.open = false; renderNet();
  const es = new EventSource(api('events', net.last ? '&since=' + encodeURIComponent(net.last) : ''));
  net.es = es;
  es.onopen = () => {
    net.open = true; net.everOpen = true; net.lastData = Date.now(); renderNet();
    send({ type: 'hello', sid: cur });
    send({ type: 'vis', visible: !document.hidden });
  };
  es.onmessage = e => {
    net.lastData = Date.now();
    if (e.lastEventId) { net.last = e.lastEventId; saveLast(); }
    inChain = inChain.then(() => unseal(e.data)).then(handle, () => {});
  };
  es.addEventListener('presence', e => { net.lastData = Date.now(); try { net.peer = JSON.parse(e.data).peer; } catch (x) {} renderNet(); });
  es.addEventListener('ping', () => { net.lastData = Date.now(); });
  es.addEventListener('revoked', () => denied());
  es.onerror = () => {
    net.open = false; renderNet();   // 浏览器自己会带着 Last-Event-ID 重连
    // 连接被直接拒绝（不会再自动重连）：问一下中继是不是授权没了
    if (es.readyState === 2) fetch(api('whoami'), { cache: 'no-store' }).then(r => { if (r.status === 403) denied(); }).catch(() => {});
  };
}
// 中继不再认这台手机（授权被收回、或 Mac 换了口令）：停下来，提示重新配对
function denied() {
  net.denied = true; net.open = false;
  if (net.es) net.es.close();
  renderNet();
}
let inChain = Promise.resolve(), saveTimer = 0;
function saveLast() { clearTimeout(saveTimer); saveTimer = setTimeout(() => LS.set('last', net.last), 500); }
// 看门狗：中继每 15 秒一次心跳，40 秒没动静就重连；回到前台、网络恢复时马上检查
setInterval(() => { if (pair && !document.hidden && Date.now() - net.lastData > 40000) connect(); }, 5000);
document.addEventListener('visibilitychange', () => {
  if (!pair) return;
  if (!document.hidden && (!net.es || net.es.readyState === 2 || Date.now() - net.lastData > 20000)) connect();
  send({ type: 'vis', visible: !document.hidden });
});
window.addEventListener('online', () => pair && connect());
window.addEventListener('pageshow', e => { if (e.persisted && pair) connect(); });

const outq = [];
let outChain = Promise.resolve(), posting = false;
function send(obj) {
  if (!pair) return;
  outChain = outChain.then(async () => { outq.push(await seal(obj)); pump(); });
}
async function pump() {
  if (posting || !outq.length) return;
  posting = true;
  const n = outq.length;
  try {
    const r = await fetch(api('send'), { method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ m: outq.slice(0, n).map(c => ({ c })) }) });
    if (!r.ok) throw new Error(r.status);
    outq.splice(0, n);
    posting = false;
    pump();
  } catch (e) {
    posting = false;
    setTimeout(pump, 2000);
  }
}
// 对话页（chat.html）发来的操作：转给 Mac
window.convoyPost = m => {
  if (m.type === 'ready') { frameReady = true; flushFrame(); }
  if (m.type === 'debug') return;
  send(m);
};

// ---------- Mac 发来的 ----------
let sessions = LS.get('sessions') || [], cur = LS.get('cur') || null, frameReady = false, pendingFrame = [];
function handle(msg) {
  if (!msg || !msg.fn) return;
  if (msg.fn === 'sessions') { sessions = msg.args[0]; LS.set('sessions', sessions); renderList(); return; }
  if (msg.fn === 'usage') { usage = msg.args[0]; LS.set('usage', usage); renderList(); return; }
  if (msg.fn === 'info') {
    info = msg.args[0]; LS.set('info', info);
    // 界面语言跟 Mac 上的 Convoy 一致
    if (info.lang && info.lang !== window.AD_LANG) {
      window.AD_LANG = info.lang;
      staticText(); renderList(); renderNet();
      if (frameReady) { frameReady = false; $('frame').contentWindow.location.reload(); }
    }
    $('macName').textContent = info.name || 'Convoy';
    renderSettings();
    return;
  }
  // 对话页的推送：不是当前会话的丢掉（切会话时中继里可能还有上一条会话的快照）
  if (msg.sid && msg.sid !== cur) return;
  if (!cur) return;
  pendingFrame.push(msg);
  flushFrame();
}
function flushFrame() {
  if (!frameReady) return;
  const AD = $('frame').contentWindow.AD;
  if (!AD) return;
  while (pendingFrame.length) {
    const m = pendingFrame.shift();
    if (m.sid && m.sid !== cur) continue;
    try { if (typeof AD[m.fn] === 'function') AD[m.fn](...m.args); } catch (e) { console.error(m.fn, e); }
  }
}

// ---------- 界面 ----------
function show(id) { document.querySelectorAll('.view').forEach(v => v.classList.toggle('on', v.id === id)); }

function renderNet() {
  const ok = net.open && net.peer, d = $('netDot'), b = $('banner');
  d.className = 'dot ' + (ok ? 'ok' : net.open ? 'warn' : '');
  $('netText').textContent = net.denied ? tr('授权已失效', 'Access revoked') : !net.open ? (net.everOpen ? tr('重连中…', 'Reconnecting…') : tr('连接中…', 'Connecting…'))
    : net.peer ? tr('电脑在线', 'Mac online') : tr('电脑离线', 'Mac offline');
  const msg = !pair ? '' : net.denied ? tr('中继不再认这台手机：授权可能被收回了，或电脑换了口令。请到 ⋯ 里取消配对，再在 Mac 上重新配对。',
    'The relay no longer accepts this phone: access may have been revoked, or the Mac’s token changed. Unpair in ⋯ and pair again from your Mac.')
    : !net.open ? (net.everOpen ? tr('网络断了，正在重连，消息不会丢', 'Connection lost, reconnecting. Nothing will be lost.') : '')
    : !net.peer ? tr('电脑不在线（休眠或 Convoy 没开），发的消息会在它上线后送到', 'Your Mac is offline (asleep or Convoy closed). Messages will be delivered when it’s back.') : '';
  b.textContent = msg;
  b.classList.toggle('on', !!msg && document.querySelector('.view.on')?.id !== 'pairv');
}

let filter = LS.get('filter') || 'all';
function ago(iso) {
  const t = Date.parse(iso), s = (Date.now() - t) / 1000;
  if (s < 60) return tr('刚刚', 'just now');
  if (s < 3600) return tr(`${Math.floor(s / 60)} 分钟前`, `${Math.floor(s / 60)}m ago`);
  if (s < 86400) return tr(`${Math.floor(s / 3600)} 小时前`, `${Math.floor(s / 3600)}h ago`);
  const d = new Date(t);
  return `${d.getMonth() + 1}/${d.getDate()}`;
}
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
function rowHTML(s) {
  const tag = s.waiting ? `<span class="tag wait${s.kind === 'antigravity' ? ' agy' : ''}">${s.asking ? tr('待回答', 'Answer') : tr('待批准', 'Approve')}</span>`
    : s.unread ? `<span class="tag unread">${tr('未读', 'Unread')}</span>` : '';
  const meta = [s.app, s.project, ago(s.updated)].filter(Boolean).join(' · ');
  return `<div class="row" data-id="${esc(s.id)}"><span class="k ${esc(s.kind)}${s.running ? ' run' : ''}"></span>
    <div class="b"><div class="t">${tag}${esc(s.title)}</div><div class="m">${s.waiting ? '' : s.running ? tr('运行中 · ', 'Running · ') : ''}${esc(meta)}</div></div></div>`;
}
// 用量：和电脑侧栏底部的「用量」一样。收起时一行摘要（每个应用用得最多的那项），展开看每项的进度和重置时间
let usage = LS.get('usage') || null, usageOpen = LS.get('usageOpen') === true;
const usageKind = app => /^claude/i.test(app) ? 'claude' : /^codex/i.test(app) ? 'codex' : /^antigravity/i.test(app) ? 'antigravity' : '';
function usageHTML() {
  if (!usage) return '';
  const apps = (usage.apps || []).filter(a => filter === 'all' || usageKind(a.app) === filter);
  if (!apps.length && !usage.loading) return '';
  const pct = u => Math.round(u * 100) + '%';
  const top = apps.map(a => {
    const us = a.items.filter(i => typeof i.used === 'number');
    if (!us.length) return '';
    return `${esc(a.app)} ${pct(us.reduce((x, y) => y.used > x.used ? y : x).used)}`;
  }).filter(Boolean).join(' · ');
  const item = (a, it) => typeof it.used === 'number'
    ? `<div class="ui"><span class="ul">${esc(it.label)}</span><span class="ub"><i class="${usageKind(a.app)}${it.used >= 0.8 ? ' hi' : ''}" style="width:${Math.max(2, Math.min(100, it.used * 100))}%"></i></span><span class="up">${pct(it.used)}</span></div>`
      + (it.note ? `<div class="unote">${esc(it.note)}</div>` : '')
    : `<div class="ui"><span class="ul">${esc(it.label)}</span><span class="uv">${esc(it.note)}</span></div>`;
  const body = usageOpen ? apps.map(a => `<div class="ua"><div class="un"><span class="k ${usageKind(a.app)}"></span>${esc(a.app)}</div>${a.items.map(it => item(a, it)).join('')}</div>`).join('') : '';
  const sub = usageOpen ? (usage.time ? tr('更新于 ', 'Updated ') + esc(usage.time) : '') : top;
  return `<div class="usage${usageOpen ? ' open' : ''}"><div class="uh" data-u="toggle"><span class="chev">›</span><b>${tr('用量', 'Usage')}</b><span class="us">${sub}</span>`
    + `<button class="ur" data-u="refresh" aria-label="${tr('刷新用量', 'Refresh usage')}">${usage.loading ? '…' : '↻'}</button></div>${body}</div>`;
}
function renderList() {
  const kinds = [...new Set(sessions.map(s => s.kind))];
  const names = { all: tr('全部', 'All'), antigravity: 'Antigravity', claude: 'Claude', codex: 'Codex' };
  if (filter !== 'all' && !kinds.includes(filter)) filter = 'all';
  $('tabs').innerHTML = ['all', ...['antigravity', 'claude', 'codex'].filter(k => kinds.includes(k))]
    .map(k => `<button data-f="${k}" class="${k === filter ? 'on' : ''}">${names[k]}</button>`).join('');
  const list = sessions.filter(s => filter === 'all' || s.kind === filter);
  const waiting = list.filter(s => s.waiting), running = list.filter(s => s.running && !s.waiting),
    unread = list.filter(s => s.unread && !s.running && !s.waiting), rest = list.filter(s => !s.waiting && !s.running && !s.unread);
  const sec = (title, arr) => arr.length ? `<div class="sec">${title}</div><div class="grp">${arr.map(rowHTML).join('')}</div>` : '';
  $('list').innerHTML = !sessions.length ? `<div class="emptyl">${net.open ? tr('还没有会话', 'No sessions yet') : tr('连接中…', 'Connecting…')}</div>`
    : usageHTML() + sec(tr('等你处理', 'Needs you'), waiting) + sec(tr('运行中', 'Running'), running) + sec(tr('未读', 'Unread'), unread) + sec(tr('最近', 'Recent'), rest.slice(0, 60));
  if (navigator.setAppBadge) { const n = sessions.filter(s => s.waiting || s.unread).length; (n ? navigator.setAppBadge(n) : navigator.clearAppBadge()).catch(() => {}); }
}
$('tabs').addEventListener('click', e => { const b = e.target.closest('[data-f]'); if (b) { filter = b.dataset.f; LS.set('filter', filter); renderList(); } });
$('list').addEventListener('click', e => {
  const u = e.target.closest('[data-u]');
  if (u) {
    if (u.dataset.u === 'refresh') { send({ type: 'usage' }); if (usage) usage.loading = true; }
    else { usageOpen = !usageOpen; LS.set('usageOpen', usageOpen); }
    renderList();
    return;
  }
  const r = e.target.closest('[data-id]'); if (r) openSession(r.dataset.id);
});

function openSession(id) {
  cur = id; LS.set('cur', id);
  pendingFrame = [];
  show('chatv'); renderNet();
  const s = sessions.find(x => x.id === id);
  const fr = $('frame');
  if (!fr.getAttribute('src')) { frameReady = false; fr.setAttribute('src', 'chat.html'); }
  // 先用列表里的信息把标题摆上，Mac 的完整内容随后就到
  if (frameReady && s) {
    try { fr.contentWindow.AD.setSession({ id: s.id, kind: s.kind, title: s.title, app: s.app, project: s.project, hint: '', model: s.model || '', perm: '',
      running: s.running, canOpen: false, canChip: true, draft: false }); } catch (e) {}
  }
  send({ type: 'select', id });
}
function closeSession() {
  cur = null; LS.set('cur', null);
  send({ type: 'select', id: null });
  show('listv'); renderNet(); renderList();
}
$('back').addEventListener('click', closeSession);
// 从屏幕左边缘往右滑也能返回
{
  let x0 = -1, y0 = 0;
  $('back').parentElement.addEventListener('touchstart', e => { const t = e.touches[0]; x0 = t.clientX < 24 ? t.clientX : -1; y0 = t.clientY; }, { passive: true });
  $('back').parentElement.addEventListener('touchend', e => { const t = e.changedTouches[0]; if (x0 >= 0 && t.clientX - x0 > 80 && Math.abs(t.clientY - y0) < 60) closeSession(); x0 = -1; });
}

// ---------- 配对 ----------
function staticText() {
  document.documentElement.lang = tr('zh-CN', 'en');
  $('pairIntro').textContent = tr('在 Mac 上打开 Convoy，点侧栏顶部的手机图标，生成配对码后填在下面。只需配对一次。',
    'On your Mac, open Convoy, click the phone icon at the top of the sidebar, and get a pairing code. You only pair once.');
  $('pairSteps').innerHTML = STANDALONE ? '' : `<li>${tr('想收通知：先点 Safari 的分享按钮 →「添加到主屏幕」，再从主屏幕打开 Convoy 配对（主屏幕上的应用和 Safari 各存各的，要在那边配）',
    'For notifications: tap Safari’s Share button → “Add to Home Screen”, then open Convoy from the Home Screen and pair there (it doesn’t share data with Safari)')}</li>`;
  $('pairBtn').textContent = tr('配对', 'Pair');
  $('setTitle').textContent = tr('设置', 'Settings');
  $('connH').textContent = tr('连接', 'Connection');
  $('unpair').textContent = tr('取消配对', 'Unpair this phone');
  $('pushTest').textContent = tr('发一条测试通知', 'Send a test notification');
}
async function doPair() {
  const code = $('code').value.toUpperCase().replace(/[^0-9A-Z]/g, '');
  const msg = $('pairmsg');
  if (code.length !== 8) { msg.textContent = tr('配对码是 8 位', 'The code has 8 characters'); return; }
  $('pairBtn').disabled = true; msg.textContent = tr('正在配对…', 'Pairing…');
  try {
    const slot = (await sha256hex('convoy-slot:' + code)).slice(0, 32);
    const r = await fetch('/api/pair/' + slot, { cache: 'no-store' });
    if (r.status === 404) throw new Error(tr('配对码不对或已过期，请在 Mac 上重新生成', 'Wrong or expired code. Get a new one on your Mac.'));
    if (!r.ok) throw new Error(tr('中继出错：', 'Relay error: ') + r.status);
    const blob = new Uint8Array(await r.arrayBuffer());
    const base = await crypto.subtle.importKey('raw', te.encode(code), 'PBKDF2', false, ['deriveKey']);
    const k = await crypto.subtle.deriveKey({ name: 'PBKDF2', salt: te.encode('convoy-pair'), iterations: 100000, hash: 'SHA-256' },
      base, { name: 'AES-GCM', length: 256 }, false, ['decrypt']);
    const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: blob.subarray(0, 12) }, k, blob.subarray(12));
    const o = JSON.parse(td.decode(plain));
    pair = { key: o.key, token: o.token, name: o.name, relay: o.relay };
    LS.set('pair', pair); LS.set('last', null); net.last = '';
    info = { name: o.name }; LS.set('info', info);
    msg.textContent = '';
    await start();
  } catch (e) {
    msg.textContent = e.message || String(e);
  } finally {
    $('pairBtn').disabled = false;
  }
}
$('pairBtn').addEventListener('click', doPair);
$('code').addEventListener('keydown', e => { if (e.key === 'Enter') doPair(); });
$('code').addEventListener('input', e => {
  const v = e.target.value.toUpperCase().replace(/[^0-9A-Z]/g, '').slice(0, 8);
  e.target.value = v.length > 4 ? v.slice(0, 4) + '-' + v.slice(4) : v;
});

// ---------- 设置和通知 ----------
let swReg = null;
async function pushState() {
  if (!('Notification' in window) || !swReg || !swReg.pushManager) return 'unsupported';
  if (Notification.permission === 'denied') return 'denied';
  const sub = await swReg.pushManager.getSubscription();
  return sub ? 'on' : 'off';
}
async function renderSettings() {
  const st = await pushState();
  $('pushH').textContent = tr('通知', 'Notifications');
  $('pushP').textContent = {
    unsupported: STANDALONE ? tr('这台设备不支持网页通知（需要 iOS 16.4 以上）', 'This device doesn’t support web notifications (needs iOS 16.4+)')
      : tr('要先「添加到主屏幕」，从主屏幕打开才能开启通知', 'Add to Home Screen and open it from there to turn on notifications'),
    denied: tr('通知被关掉了：到 iPhone 设置 → 通知 → Convoy 里打开', 'Notifications are blocked: turn them on in Settings → Notifications → Convoy'),
    on: tr('已开启：任务结束、等你批准或回答时提醒。通知由 Mac 经苹果推送服务发出。', 'On: you’ll be alerted when a task finishes or needs approval. Sent by your Mac through Apple’s push service.'),
    off: tr('任务结束、等你批准或回答时提醒你', 'Get alerted when a task finishes or needs approval or an answer'),
  }[st];
  $('pushBtn').textContent = st === 'on' ? tr('重新登记通知', 'Re-register notifications') : tr('开启通知', 'Turn on notifications');
  $('pushBtn').style.display = st === 'unsupported' || st === 'denied' ? 'none' : '';
  $('pushTest').style.display = st === 'on' ? '' : 'none';
  $('connP').textContent = [tr('电脑：', 'Mac: ') + (info.name || pair?.name || '?'), tr('中继：', 'Relay: ') + location.host,
    $('netText').textContent].join('\n');
  $('connP').style.whiteSpace = 'pre-line';
}
async function enablePush() {
  try {
    if (!info.vapid) throw new Error(tr('还没收到电脑的推送公钥，等电脑在线后再试', 'Haven’t received the Mac’s push key yet. Try again when the Mac is online.'));
    const p = await Notification.requestPermission();
    if (p !== 'granted') throw new Error(tr('没有允许通知', 'Notifications weren’t allowed'));
    const old = await swReg.pushManager.getSubscription();
    if (old) await old.unsubscribe();
    const sub = await swReg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: unb64url(info.vapid) });
    const j = sub.toJSON();
    send({ type: 'sub', endpoint: j.endpoint, p256dh: j.keys.p256dh, auth: j.keys.auth });
  } catch (e) {
    alert(e.message || String(e));
  }
  renderSettings();
}
$('pushBtn').addEventListener('click', enablePush);
$('pushTest').addEventListener('click', () => send({ type: 'testPush' }));
$('setBtn').addEventListener('click', () => { renderSettings(); show('setv'); renderNet(); });
$('setBack').addEventListener('click', () => { show('listv'); renderNet(); });
$('unpair').addEventListener('click', async () => {
  if (!confirm(tr('取消配对后要重新输入配对码才能用。确定？', 'You’ll need a new pairing code to use it again. Unpair?'))) return;
  try { const s = swReg && await swReg.pushManager.getSubscription(); if (s) await s.unsubscribe(); } catch (e) {}
  ['pair', 'info', 'last', 'sessions', 'cur'].forEach(k => LS.set(k, null));
  location.reload();
});

// 键盘弹出时把页面高度收到可见区域，输入框不被挡住
if (window.visualViewport) {
  const vv = window.visualViewport;
  const fit = () => { document.documentElement.style.setProperty('--vh', vv.height + 'px'); window.scrollTo(0, 0); };
  vv.addEventListener('resize', fit);
  fit();
}

// ---------- 启动 ----------
async function start() {
  await setupKey();
  $('macName').textContent = info.name || pair.name || 'Convoy';
  renderList();
  const want = new URLSearchParams(location.search).get('s');
  if (want) { history.replaceState(null, '', '/'); openSession(want); }
  else if (cur && sessions.some(s => s.id === cur)) openSession(cur);
  else { cur = null; show('listv'); }
  connect();
}
if ('serviceWorker' in navigator) {
  navigator.serviceWorker.register('/sw.js').then(r => { swReg = r; }).catch(() => {});
  navigator.serviceWorker.ready.then(r => { swReg = r; });
  // 点通知打开某条会话
  navigator.serviceWorker.addEventListener('message', e => { if (e.data && e.data.open && pair) openSession(e.data.open); });
}
staticText();
if (pair) start().catch(e => { console.error(e); show('pairv'); });
else show('pairv');
renderNet();
