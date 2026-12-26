/* ICE PHOTOS — atalho responsivo v2.1
   HTML: network-first (sempre a versão nova quando online; cache só offline).
   Estáticos: cache-first com atualização em background. */
const CACHE = "ice-photos-v4";
const CORE = ["./", "index.html", "manifest.webmanifest",
              "icons/icon-192.png", "icons/icon-512.png", "icons/apple-touch-icon.png"];

self.addEventListener("install", event => {
  event.waitUntil(caches.open(CACHE).then(c => c.addAll(CORE)).then(() => self.skipWaiting()));
});
self.addEventListener("activate", event => {
  event.waitUntil(
    caches.keys().then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});
self.addEventListener("fetch", event => {
  const { request } = event;
  if (request.method !== "GET" || !request.url.startsWith(self.location.origin)) return;
  if (request.mode === "navigate") {
    event.respondWith(
      fetch(request).then(response => {
        const copy = response.clone();
        caches.open(CACHE).then(cache => cache.put("index.html", copy));
        return response;
      }).catch(() => caches.match("index.html", { ignoreSearch: true }))
    );
    return;
  }
  event.respondWith(
    caches.match(request, { ignoreSearch: true }).then(cached => {
      const network = fetch(request).then(response => {
        if (response.ok) { const copy = response.clone(); caches.open(CACHE).then(c => c.put(request, copy)); }
        return response;
      }).catch(() => cached);
      return cached || network;
    })
  );
});
