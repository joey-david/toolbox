// Offline shell for /kanban: the page loads from the network when it can and from
// this cache when it can't. The board itself stays in localStorage; the API is never cached.

const CACHE = "kanban-shell-v1";
const PAGE = "/kanban/";

self.addEventListener("install", event => {
  event.waitUntil(caches.open(CACHE).then(cache => cache.add(PAGE)).then(() => self.skipWaiting()));
});

self.addEventListener("activate", event => {
  event.waitUntil(caches.keys()
    .then(keys => Promise.all(keys.filter(key => key !== CACHE).map(key => caches.delete(key))))
    .then(() => self.clients.claim()));
});

function pageFromNetwork(request) {
  const network = fetch(request).then(response => {
    if (response.ok) {
      const copy = response.clone();
      caches.open(CACHE).then(cache => cache.put(PAGE, copy));
    }
    return response;
  });
  // A slow network should not hold the app hostage: after 3 s, fall back to the cached page.
  const slow = new Promise(resolve => setTimeout(resolve, 3000)).then(() => caches.match(PAGE));
  return Promise.race([network, slow.then(cached => cached || network)])
    .catch(() => caches.match(PAGE).then(cached => cached || Response.error()));
}

self.addEventListener("fetch", event => {
  const request = event.request;
  if (request.method !== "GET") return;
  const url = new URL(request.url);
  if (url.origin !== location.origin) return;
  if (request.mode === "navigate" && url.pathname.startsWith("/kanban")) {
    event.respondWith(pageFromNetwork(request));
  } else if (url.pathname === "/kanban/manifest.webmanifest") {
    event.respondWith(caches.match(request).then(hit => hit || fetch(request).then(response => {
      if (response.ok) {
        const copy = response.clone();
        caches.open(CACHE).then(cache => cache.put(request, copy));
      }
      return response;
    })));
  }
});
