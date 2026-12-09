// Convoy 手机端的后台脚本：收推送、点通知打开对应会话；页面文件网络优先，断网时用缓存先打开；字体缓存优先
const CACHE = 'convoy-v1';
const SHELL = ['/', '/app.js', '/chat.html', '/marked.umd.js', '/markdown.js', '/manifest.webmanifest', '/icon-180.png',
  '/GoogleSansFlex.woff2', '/GoogleSansCode.woff2'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).catch(() => {}));
  self.skipWaiting();
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const u = new URL(e.request.url);
  if (e.request.method !== 'GET' || u.origin !== location.origin || u.pathname.startsWith('/api/')) return;
  // 字体先用缓存，没有再下载
  if (u.pathname.endsWith('.woff2')) {
    e.respondWith(caches.match(e.request).then(hit => hit || fetch(e.request).then(r => {
      if (r.ok) { const c = r.clone(); caches.open(CACHE).then(cache => cache.put(e.request, c)); }
      return r;
    })));
    return;
  }
  e.respondWith(
    fetch(e.request).then(r => {
      if (r.ok) { const c = r.clone(); caches.open(CACHE).then(cache => cache.put(e.request, c)); }
      return r;
    }).catch(() => caches.match(e.request, { ignoreSearch: true }))
  );
});

self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (x) { d = { title: 'Convoy', body: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.showNotification(d.title || 'Convoy', {
    body: d.body || '', tag: d.sid || 'convoy', data: { sid: d.sid || null }, icon: '/icon-180.png', badge: '/icon-180.png',
  }));
});

self.addEventListener('notificationclick', e => {
  e.notification.close();
  const sid = e.notification.data && e.notification.data.sid;
  e.waitUntil((async () => {
    const all = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of all) {
      await c.focus();
      if (sid) c.postMessage({ open: sid });
      return;
    }
    await self.clients.openWindow(sid ? '/?s=' + encodeURIComponent(sid) : '/');
  })());
});
