// Service worker (installable app). Store data is never cached: every page and API call goes to the network, so
// a lost phone keeps no customer list. Only the offline page, the icons and the fonts are kept.
const CACHE = 'shell-v6-pos-requests';
const KEEP = ['/pos-local/register.html', '/pos-local/register.js', '/pos-local/register.css', '/offline.html', '/icons/icon-192.png', '/fonts/vazirmatn-arabic-wght-normal.woff2', '/fonts/estedad-arabic-wght-normal.woff2'];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(KEEP)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', (e) => {
  e.waitUntil(caches.keys().then((ks) => Promise.all(ks.filter((k) => k !== CACHE).map((k) => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  if (req.mode === 'navigate') {
    // no network: a plain page saying so (nothing of the store is shown)
    e.respondWith(fetch(req).catch(() => caches.match(['/pos','/pos/','/pos-local/register.html'].includes(url.pathname) ? '/pos-local/register.html' : '/offline.html')));
    return;
  }
  if (KEEP.includes(url.pathname)) e.respondWith(caches.match(req).then((r) => r ?? fetch(req)));
});
