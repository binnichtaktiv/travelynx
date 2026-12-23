// SPDX-License-Identifier: MIT
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname, '../public/service-worker.js'), 'utf8');
const origin = 'https://travelynx.example';
const hash = 'a83f21c91234567890ab';

function worker(search) {
  const events = {}, stored = new Map(), added = [], deleted = [];
  let skipped = 0, claimed = 0, network = true, failInstall = false;
  const page = new Response('offline page');
  const caches = {
    async open(name) {
      if (!stored.has(name)) stored.set(name, new Map());
      const entries = stored.get(name);
      return {
        async add(request) {
          if (failInstall) throw new Error('offline page fetch failed');
          added.push(request);
          entries.set(request.url, page.clone());
        },
        async match(url) { return entries.get(new URL(url, origin).href)?.clone(); }
      };
    },
    async keys() { return [...stored.keys()]; },
    async delete(name) { deleted.push(name); return stored.delete(name); }
  };
  const self = {
    location: new URL(origin + '/service-worker.js' + search),
    addEventListener(name, callback) { events[name] = callback; },
    async skipWaiting() { skipped++; },
    clients: {async claim() { claimed++; }}
  };
  vm.runInNewContext(source, {self, caches, URL, Request, Response,
    fetch: async () => { if (!network) throw new Error('offline'); return new Response('live page'); }
  });
  function lifetime(name) {
    let promise;
    events[name]({waitUntil(value) { promise = value; }});
    return promise;
  }
  function fetchEvent(method, mode) {
    let promise;
    events.fetch({request: {method, mode}, respondWith(value) { promise = value; }});
    return promise;
  }
  return {stored, added, deleted, caches, lifetime, fetchEvent,
    offline() { network = false; }, failInstall() { failInstall = true; },
    skipped: () => skipped, claimed: () => claimed};
}

(async () => {
  const w = worker('?v=' + hash);
  for (const name of ['static-cache-v123', 'travelynx-offline-old', 'unrelated-cache']) await w.caches.open(name);
  await w.lifetime('install');
  assert.equal(w.added.length, 1, 'precache only offline page');
  assert.equal(w.added[0].url, origin + '/offline.html?v=' + hash);
  assert.equal(w.added[0].credentials, 'omit');
  assert.equal(w.added[0].cache, 'reload');
  assert.equal(w.skipped(), 1, 'activation requested after successful install');
  await w.lifetime('activate');
  assert.deepEqual(w.deleted.sort(), ['static-cache-v123', 'travelynx-offline-old']);
  assert.equal(w.claimed(), 1);
  assert(w.stored.has('unrelated-cache'), 'unrelated cache preserved');
  assert(w.stored.has('travelynx-offline-' + hash), 'current offline cache retained');
  assert.equal(await (await w.fetchEvent('GET', 'navigate')).text(), 'live page');
  assert.equal(w.added.length, 1, 'live navigation not cached');
  assert.equal(w.fetchEvent('POST', 'navigate'), undefined, 'form submissions not intercepted');
  assert.equal(w.fetchEvent('GET', 'cors'), undefined, 'assets/API not intercepted');
  w.offline();
  assert.equal(await (await w.fetchEvent('GET', 'navigate')).text(), 'offline page');
  w.stored.clear();
  assert.equal((await w.fetchEvent('GET', 'navigate')).status, 503, 'storage eviction handled');
  const legacy = worker('');
  await legacy.lifetime('install');
  assert.equal(legacy.added[0].url, origin + '/offline.html?v=legacy');
  const broken = worker('?v=' + hash);
  broken.failInstall();
  await assert.rejects(broken.lifetime('install'));
  assert.equal(broken.skipped(), 0, 'failed install does not displace existing worker');
  console.log('Service worker: 18 checks passed (install, upgrade, offline and isolation)');
})().catch(err => {console.error(err); process.exitCode = 1;});
