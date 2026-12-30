/* BashaHisab PWA service worker.
 * Cache only the app shell and app icons.
 * Supabase/API/auth requests are deliberately never cached.
 */
const CACHE_NAME = "bashahisab-shell-v3";
const BASE_URL = self.registration.scope;
const APP_ROOT = new URL("./", BASE_URL).href;
const INDEX_URL = new URL("index.html", BASE_URL).href;
const APP_SHELL = [
  APP_ROOT,
  INDEX_URL,
  new URL("manifest.webmanifest", BASE_URL).href,
  new URL("icons/icon.svg", BASE_URL).href,
  new URL("icons/icon-192.png", BASE_URL).href,
  new URL("icons/icon-512.png", BASE_URL).href,
  new URL("icons/icon-512-maskable.png", BASE_URL).href
];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME)
      .then((cache) => cache.addAll(APP_SHELL))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(
        keys
          .filter((key) => key.startsWith("bashahisab-shell-") && key !== CACHE_NAME)
          .map((key) => caches.delete(key))
      ))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (event) => {
  const request = event.request;
  if (request.method !== "GET") return;

  const url = new URL(request.url);
  // Never intercept cross-origin requests (including Supabase).
  if (url.origin !== self.location.origin) return;

  if (request.mode === "navigate") {
    // Stale-while-revalidate: serve the cached app immediately and refresh
    // the shell in the background for the next launch.
    const cacheUpdate = (async () => {
      const response = await fetch(request, { cache: "no-cache" });
      if (response && response.ok) {
        const cache = await caches.open(CACHE_NAME);
        await cache.put(APP_ROOT, response.clone());
        await cache.put(INDEX_URL, response.clone());
      }
      return response;
    })();

    event.waitUntil(cacheUpdate.then(() => undefined).catch(() => undefined));
    event.respondWith((async () => {
      const cache = await caches.open(CACHE_NAME);
      const cached = await cache.match(APP_ROOT) || await cache.match(INDEX_URL);
      if (cached) return cached;
      try {
        const response = await cacheUpdate;
        if (response) return response;
      } catch (error) {
        // No cached shell and the network is unavailable.
      }
      return new Response("BashaHisab is offline. Please reconnect and try again.", {
        status: 503,
        headers: { "Content-Type": "text/plain; charset=utf-8" }
      });
    })());
    return;
  }

  const isAppIcon = url.pathname.includes("/icons/");
  const isManifest = url.pathname.endsWith("/manifest.webmanifest");
  if (!isAppIcon && !isManifest) return;

  event.respondWith((async () => {
    const cache = await caches.open(CACHE_NAME);
    const cached = await cache.match(request);
    if (cached) return cached;
    const response = await fetch(request);
    if (response && response.ok) await cache.put(request, response.clone());
    return response;
  })());
});