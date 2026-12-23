// SPDX-License-Identifier: MIT
// The page registers the worker with its automatically calculated asset hash.
// A legacy registration without a hash can still update and show the offline page.
const rawVersion = new URL(self.location.href).searchParams.get('v') || '';
const version = /^[a-f0-9]{20}$/.test(rawVersion) ? rawVersion : 'legacy';
const CACHE_NAME = 'travelynx-offline-' + version;
const OFFLINE_URL = self.location.origin + '/offline.html?v=' + version;

self.addEventListener('install', (evt) => {
  evt.waitUntil((async () => {
    // Only the standalone, public offline page is needed. Normal assets are
    // served by the browser's HTTP cache, not this service worker.
    const cache = await caches.open(CACHE_NAME);
    await cache.add(new Request(OFFLINE_URL, {
      cache: 'reload', credentials: 'omit'
    }));
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (evt) => {
  evt.waitUntil((async () => {
    const names = await caches.keys();
    await Promise.all(names.filter(name => name !== CACHE_NAME && (
      name.startsWith('travelynx-offline-') || /^static-cache-v\d+$/.test(name)
    )).map(name => caches.delete(name)));
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', (evt) => {
  // Never cache normal pages, exports, API responses or form submissions.
  if (evt.request.mode !== 'navigate' || evt.request.method !== 'GET') return;
  evt.respondWith(fetch(evt.request).catch(async () => {
    try {
      const cache = await caches.open(CACHE_NAME);
      const offline = await cache.match(OFFLINE_URL);
      if (offline) return offline;
    } catch (e) { /* Cache Storage may have been cleared or become unavailable. */ }
    return new Response('Server nicht erreichbar. Travelynx benötigt eine Internetverbindung.',
      {status: 503, headers: {'Content-Type': 'text/plain; charset=utf-8'}});
  }));
});
