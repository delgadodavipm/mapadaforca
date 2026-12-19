/* Mapa da Força: service worker.
   - Página: sempre busca a versão nova na rede; sem rede, abre a última versão guardada.
   - Bibliotecas (mapa, PDF, fontes): guardadas após o primeiro uso, para abrir mais rápido.
   - Dados do serviço (Supabase) e mapas de rua nunca são guardados aqui.
   - Avisos do cartão-programa como notificação no celular. */
const PAGINA = "mf-pagina", LIBS = "mf-libs";
const LIB = /^https:\/\/(cdnjs\.cloudflare\.com|cdn\.jsdelivr\.net|unpkg\.com|fonts\.googleapis\.com|fonts\.gstatic\.com)\//;

self.addEventListener("install", e => { self.skipWaiting(); });
self.addEventListener("activate", e => e.waitUntil((async () => {
  for (const k of await caches.keys()) if (![PAGINA, LIBS].includes(k)) await caches.delete(k);
  await self.clients.claim();
})()));

self.addEventListener("fetch", e => {
  const r = e.request; if (r.method !== "GET") return;
  const u = new URL(r.url);
  if (r.mode === "navigate" || (u.origin === location.origin && /\/(index\.html)?$/.test(u.pathname))) {
    e.respondWith((async () => {
      try { const n = await fetch(r, { cache: "no-store" }); if (n.ok) (await caches.open(PAGINA)).put("./", n.clone()); return n; }
      catch (_) { return (await caches.match("./", { cacheName: PAGINA })) || Response.error(); }
    })());
    return;
  }
  if (LIB.test(r.url) || (u.origin === location.origin && /\.(png|webmanifest)$/.test(u.pathname))) {
    e.respondWith((async () => {
      const c = await caches.open(LIBS), h = await c.match(r); if (h) return h;
      const n = await fetch(r); if (n.ok || n.type === "opaque") c.put(r, n.clone()); return n;
    })());
  }
});

self.addEventListener("notificationclick", e => {
  e.notification.close();
  e.waitUntil(self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(l => l.length ? l[0].focus() : self.clients.openWindow("./")));
});
