/* Rydino service worker. Keeps the app installable and shows a friendly page when there is no internet.
   Pages always come from the network first, so new versions arrive right away; cloud calls, maps and fonts are never touched. */
const V = 'rydino-v2';
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil((async () => {
  for (const k of await caches.keys()) if (k !== V) await caches.delete(k);
  await self.clients.claim();
})()));
const OFFLINE = '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Rydino</title>' +
  '<body style="margin:0;min-height:100vh;display:grid;place-items:center;font:16px/1.5 system-ui,sans-serif;background:#0a56c9;color:#fff;text-align:center;padding:24px">' +
  '<div><h1 style="margin:0 0 8px">You are offline</h1><p>Rydino needs an internet connection. Check your connection and try again.</p>' +
  '<button onclick="location.reload()" style="font:inherit;padding:10px 20px;border-radius:12px;border:0">Try again</button></div>';
self.addEventListener('fetch', e => {
  const r = e.request;
  if (r.method !== 'GET') return;
  const u = new URL(r.url);
  if (u.origin !== location.origin || r.mode !== 'navigate') return;   // only the app pages themselves
  const key = u.origin + u.pathname;
  // 'no-cache' = ask GitHub whether the page changed on every open (cheap), instead of trusting its 10-minute browser cache
  e.respondWith(fetch(u.href, { cache: 'no-cache' }).then(res => {
    if (res.ok) { const c = res.clone(); caches.open(V).then(ca => ca.put(key, c)); }
    return res;
  }).catch(async () => (await caches.match(key)) || new Response(OFFLINE, { headers: { 'Content-Type': 'text/html; charset=utf-8' } })));
});
