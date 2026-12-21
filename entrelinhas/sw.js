// Entrelinhas: só cuida das notificações. Não guarda cópia do app.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { titulo: e.data && e.data.text() }; }
  e.waitUntil(self.registration.showNotification(d.titulo || 'Entrelinhas', {
    body: d.corpo || '', icon: '/entrelinhas/icon-192.png', badge: '/entrelinhas/icon-192.png',
    tag: d.tag || undefined, data: { url: '/entrelinhas/' + (d.tag ? '' : '#conversa') }
  }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const url = (e.notification.data && e.notification.data.url) || '/entrelinhas/';
  e.waitUntil((async () => {
    const lista = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of lista) if (c.url.includes('/entrelinhas/') && 'focus' in c) { c.postMessage({ abrir: url }); return c.focus(); }
    return self.clients.openWindow(url);
  })());
});
