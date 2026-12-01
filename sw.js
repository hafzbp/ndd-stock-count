/* MY Warehouse service worker: makes the app installable. It keeps nothing but a small "no internet" page:
   every request goes to the network as before, so new versions arrive the same way as in the browser. */
var OFFLINE = "offline.html", CACHE = "mw-offline-1";
self.addEventListener("install", function (e) { e.waitUntil(caches.open(CACHE).then(function (c) { return c.add(OFFLINE); }).then(function () { return self.skipWaiting(); })); });
self.addEventListener("activate", function (e) {
  e.waitUntil(caches.keys().then(function (ks) { return Promise.all(ks.filter(function (k) { return k !== CACHE; }).map(function (k) { return caches.delete(k); })); }).then(function () { return self.clients.claim(); }));
});
self.addEventListener("fetch", function (e) {
  if (e.request.mode !== "navigate") return;
  e.respondWith(fetch(e.request).catch(function () { return caches.match(OFFLINE); }));
});
