// Entrelinhas · carteiro das notificações (Supabase Edge Function "entrelinhas-push")
// Manda os avisos que estão na fila (el_avisos) para os celulares de cada uma (el_push).
// Usa as mesmas chaves de envio do Rumo (rumo_push_cfg). Publicar com "Verify JWT" desligado.
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

function chaveServidor(): string {
  const velha = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (velha) return velha;
  try { const s = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}"); return s.default || Object.values(s)[0] as string || ""; } catch { return ""; }
}
const sb = createClient(Deno.env.get("SUPABASE_URL")!, chaveServidor(), { auth: { persistSession: false } });
const json = (o: unknown) => new Response(JSON.stringify(o), { headers: { "Content-Type": "application/json" } });

Deno.serve(async () => {
  const { data: k } = await sb.from("rumo_push_cfg").select("publica,privada").eq("id", 1).maybeSingle();
  if (!k) return json({ erro: "sem_chaves" });
  webpush.setVapidDetails("https://rumoorganizacaoefinancas.netlify.app/entrelinhas/", k.publica, k.privada);

  // aviso que ficou preso por mais de 2 horas não vale mais a pena mandar
  await sb.from("el_avisos").update({ enviado: true }).eq("enviado", false).lt("criado", new Date(Date.now() - 2 * 3600e3).toISOString());
  const { data: fila } = await sb.from("el_avisos").update({ enviado: true }).eq("enviado", false).select("clube,u,titulo,corpo,tag");
  let n = 0;
  for (const a of fila || []) {
    const { data: subs } = await sb.from("el_push").select("endpoint,sub").eq("clube", a.clube).eq("u", a.u);
    for (const s of subs || []) {
      try {
        await webpush.sendNotification(s.sub, JSON.stringify({ titulo: a.titulo, corpo: a.corpo || "", tag: a.tag || "" }), { TTL: 6 * 3600 });
        n++;
      } catch (e) {
        const st = (e as { statusCode?: number }).statusCode;
        if (st === 404 || st === 410) await sb.from("el_push").delete().eq("endpoint", s.endpoint);
      }
    }
  }
  return json({ enviados: n });
});
