enum PhoneStudyWorker {
    static let script = #"""
const shell = 'ntranslate-shell-v1';
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));
self.addEventListener('message', event => {
  if (event.data?.type !== 'CACHE_SHELL') return;
  const url = new URL(event.data.url);
  if (url.origin !== self.location.origin || url.pathname !== '/') return;
  event.waitUntil((async () => {
    const response = await fetch(url.href, {cache: 'no-store'});
    if (!response.ok) throw new Error('Shell unavailable');
    const cache = await caches.open(shell);
    await cache.put(url.href, response);
    event.ports[0]?.postMessage('ready');
  })());
});
self.addEventListener('fetch', event => {
  if (event.request.mode !== 'navigate') return;
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin || url.pathname !== '/') return;
  // Cache first: a cold launch paints the last shell at once instead of waiting on the Mac.
  // The network copy refreshes the cache in the background; the page offers a reload when it is newer.
  event.respondWith((async () => {
    const cache = await caches.open(shell);
    const cached = await cache.match(event.request);
    const network = fetch(event.request.url, {cache: 'no-store', credentials: 'same-origin'}).then(async response => {
      if (!response.ok) throw new Error('Mac unavailable');
      await cache.put(event.request, response.clone());
      return response;
    });
    if (cached) { event.waitUntil(network.catch(() => {})); return cached; }
    try { return await network; }
    catch (error) { return new Response('Open this link once while your Mac is online to prepare companion access.', {status: 503}); }
  })());
});
"""#
}
