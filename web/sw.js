const VERSION = '270.0';
const CACHE = `mess-v${VERSION}`;
const APP = '__APP__'; // название подставляет сервер из настроек
const STATIC = [
  '/', '/netcore.js', '/icon.svg', '/manifest.json',
  '/external/tailwind.min.js', '/external/vue.global.prod.min.js',
  '/external/boxicons.min.css', '/external/marked.min.js', '/external/purify.min.js',
  '/external/beep_short.ogg', '/external/digital_watch_alarm_long.ogg',
  '/external/css2.css', '/external/fonts/boxicons.ttf', '/external/fonts/boxicons.woff',
  '/external/fonts/boxicons.woff2', '/external/icon.png', '/external/fonts/spacemono-400.woff2',
  '/external/fonts/spacemono-700.woff2'
];

// ── Значок и IndexedDB ──
const badge = (method, ...a) => {
  const t = method in self ? self : self.navigator;
  if (method in t) t[method](...a).catch(() => {});
};

const initIDB = () => new Promise((resolve, reject) => {
  const req = indexedDB.open('sw_store', 1);
  req.onupgradeneeded = e => e.target.result.createObjectStore('kv');
  req.onsuccess = e => resolve(e.target.result);
  req.onerror = e => reject(e.target.error);
});
const idbPut = async (k, v) => {
  try {
    const db = await initIDB();
    await new Promise(r => {
      const tx = db.transaction('kv', 'readwrite');
      tx.objectStore('kv').put(v, k);
      tx.oncomplete = tx.onerror = () => { db.close(); r(); };
    });
  } catch (e) {}
};
const idbGet = async k => {
  try {
    const db = await initIDB();
    return await new Promise(r => {
      const q = db.transaction('kv').objectStore('kv').get(k);
      q.onsuccess = () => { db.close(); r(q.result || null); };
      q.onerror = () => { db.close(); r(null); };
    });
  } catch (e) { return null; }
};

let _swToken = null;
const getToken = async () => _swToken || (_swToken = await idbGet('token'));
const serverBase = async () => (await idbGet('net'))?.base || '';

// Основной домен недоступен и файла нет в кеше: берём с запасного
async function fallback(req) {
  const net = await idbGet('net'), u = new URL(req.url);
  if (net) for (const b of [net.base, ...(net.domains || []).map(d => 'https://' + d)]) {
    if (!b || b === u.origin) continue;
    try {
      const r = await fetch(b + u.pathname + u.search, { mode: 'cors', signal: AbortSignal.timeout(6000) });
      if (r.ok) {
        const copy = r.clone(); // копия до того, как тело начнут читать
        caches.open(CACHE).then(c => c.put(req, copy));
        return r;
      }
    } catch (e) {}
  }
  return Response.error();
}

// ── Жизненный цикл ──
self.addEventListener('install', e => {
  e.waitUntil(
    caches.open(CACHE)
      .then(c => c.addAll(STATIC).then(() => c.add('/external/fix-webm-duration.js').catch(() => {})))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', e => {
  e.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE && k !== 'mess-data').map(k => caches.delete(k))))
      .then(() => clients.claim())
  );
});

// ── Запросы: сначала кеш, в фоне обновление ──
self.addEventListener('fetch', e => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || /^\/(api\/|ws|admin|media\/)/.test(url.pathname)) return;

  e.respondWith(
    caches.match(e.request, { ignoreSearch: e.request.mode === 'navigate' }).then(cached => {
      const fresh = fetch(e.request).then(res => {
        if (res.ok) {
          const copy = res.clone();
          caches.open(CACHE).then(c => c.put(e.request, copy));
        }
        return res;
      }).catch(() => null);
      return cached || fresh.then(r => r || fallback(e.request));
    })
  );
});

// ── Сообщения от страницы ──
self.addEventListener('message', e => {
  if (e.data?.type === 'set_token' && e.data.token) {
    _swToken = e.data.token;
    e.waitUntil(idbPut('token', e.data.token));
  }
  if (e.data?.type === 'set_net') e.waitUntil(idbPut('net', { base: e.data.base, domains: e.data.domains }));
  if (e.data?.type === 'app_focused') {
    self.registration.getNotifications().then(list => list.forEach(n => n.close()));
    badge('clearAppBadge');
  }
});

// ── Push ──
self.addEventListener('push', e => {
  let data = {};
  try { if (e.data) data = e.data.json(); } catch {}
  const payload = data.data || data || {};
  const sender = payload.sender || '';
  const type = payload.type || 'msg';
  const call_id = payload.call_id || '';

  // iOS отзывает подписку, если уведомление не показано, поэтому оно показывается всегда
  e.waitUntil((async () => {
    let title = APP, body = 'Новое сообщение', ids = [];
    const name = payload.nickname || payload.display_name || sender;

    if (type === 'call') {
      title = 'Входящий вызов';
      body = name ? `${name} звонит вам` : 'Входящий вызов';
    } else {
      if (name) title = name;
      try {
        const B = await serverBase();
        const token = await getToken();
        if (token) {
          const auth = { 'Authorization': `Bearer ${token}` };
          const res = await fetch(`${B}/api/push/latest?token=${encodeURIComponent(token)}`,
            { headers: auth, signal: AbortSignal.timeout(2500) });
          if (res.status === 401 || res.status === 403) {
            _swToken = null;
            await idbPut('token', '');
          } else if (res.ok) {
            const messages = await res.json();
            if (messages?.length) {
              const by = {};
              for (const m of messages) { (by[m.sender] = by[m.sender] || []).push(m); ids.push(m.id); }
              const senders = Object.keys(by);
              const nameOf = s => by[s][0].nickname || by[s][0].display_name || s;
              if (senders.length === 1) {
                const list = by[senders[0]];
                title = nameOf(senders[0]);
                body = list.length === 1 ? (list[0].text || 'Медиа') : `${list.length} новых сообщений`;
              } else {
                title = APP;
                body = `${messages.length} новых сообщений от ${senders.map(nameOf).join(', ')}`;
              }
              fetch(B + '/api/push/delivered', {
                method: 'POST',
                headers: { ...auth, 'Content-Type': 'application/json' },
                body: JSON.stringify({ ids })
              }).catch(() => {});
            }
          }
        }
      } catch (err) {} // сеть недоступна: покажем базовый текст
    }

    try {
      const wins = await clients.matchAll({ type: 'window', includeUncontrolled: true });
      for (const w of wins) w.postMessage({ type: 'sw_push_received', sender, pushType: type });
    } catch (err) {}

    try { if (type !== 'call') badge('setAppBadge', ids.length || 1); } catch (err) {}

    const call = type === 'call';
    return self.registration.showNotification(title, {
      body, icon: '/external/icon.png', badge: '/external/icon.png',
      tag: `${call ? 'call' : 'msg'}-${sender}`, renotify: true, requireInteraction: call,
      vibrate: call ? [500, 300, 500, 300, 500, 300, 500] : [200, 100, 200],
      data: { sender, type, call_id }, timestamp: Date.now()
    });
  })());
});

// ── Нажатие на уведомление ──
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const { sender, type, call_id } = e.notification.data || {};
  badge('clearAppBadge');

  e.waitUntil((async () => {
    const wins = await clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const w of wins) {
      if (w.url.startsWith(self.location.origin)) {
        w.focus();
        w.postMessage({ type: 'push_action', sender, callType: type, call_id, action: e.action });
        return;
      }
    }
    let url = '/';
    if (type === 'msg' && sender) url = `/?chat=${encodeURIComponent(sender)}`;
    else if (type === 'call' && sender) url = `/?call_from=${encodeURIComponent(sender)}`;
    return clients.openWindow?.(url);
  })());
});

// ── Смена push-подписки ──
self.addEventListener('pushsubscriptionchange', e => {
  e.waitUntil((async () => {
    try {
      const B = await serverBase(); // работает и через резервный домен
      const key = (await (await fetch(B + '/api/push/vapid_public_key')).text()).trim();
      const raw = atob((key + '='.repeat((4 - key.length % 4) % 4)).replace(/-/g, '+').replace(/_/g, '/'));
      const sub = await self.registration.pushManager.subscribe({
        userVisibleOnly: true,
        applicationServerKey: Uint8Array.from(raw, c => c.charCodeAt(0))
      });
      const token = await getToken();
      if (token) {
        await fetch(B + '/api/push/subscribe', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', 'Authorization': `Bearer ${token}` },
          body: JSON.stringify(sub)
        }).catch(() => {});
      }
      const wins = await clients.matchAll({ type: 'window', includeUncontrolled: true });
      wins.forEach(w => w.postMessage({ type: 'push_resubscribed', subscription: sub.toJSON() }));
    } catch (err) {
      console.error('[SW] pushsubscriptionchange failed:', err);
    }
  })());
});
