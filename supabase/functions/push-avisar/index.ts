// Notificações do Renova App no iPhone (Web Push).
// Chamada a cada minuto pela rotina do banco (rv_push_disparar, com o segredo de serviço).
// Pergunta ao banco o que há para avisar em cada aparelho (rv_push_pendencias) e envia.
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const PUBLICA = "BEsfKz5EW0PvTemosx0ahiDTdmE3m6Zxf50dCxO_AX4KwjmJwgoJT4hYnKE4IEzHa5eA3Zp-0tyraR1xd7Ejm-M";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const json = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { "Content-Type": "application/json" } });
async function hashHex(t: string) { const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t)); return [...new Uint8Array(h)].map((x) => x.toString(16).padStart(2, "0")).join(""); }

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: false }, 405);
  const seg = req.headers.get("x-ia-segredo") || "";
  const { data: ok } = await db.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: await hashHex(seg) });
  if (!seg || ok !== true) return json({ ok: false, motivo: "Segredo inválido." }, 403);

  const { data: privada } = await db.rpc("rv_push_chave");
  if (!privada) return json({ ok: false, motivo: "Sem chave." }, 500);
  webpush.setVapidDetails("mailto:tiago@renovavistoria.com.br", PUBLICA, String(privada));

  const { data: pend, error } = await db.rpc("rv_push_pendencias");
  if (error) return json({ ok: false, motivo: error.message }, 500);
  let enviados = 0, falhas = 0;
  for (const p of (pend ?? []) as { id: string; endpoint: string; p256dh: string; auth: string; msgs: { titulo: string; corpo: string; tag: string }[] }[]) {
    let status = 201;
    for (const m of p.msgs) {
      try {
        const r = await webpush.sendNotification({ endpoint: p.endpoint, keys: { p256dh: p.p256dh, auth: p.auth } }, JSON.stringify(m), { TTL: 6 * 3600, urgency: "high" });
        status = r.statusCode; enviados++;
      } catch (e) { status = (e as { statusCode?: number }).statusCode ?? 500; falhas++; if (status === 404 || status === 410) break; }
    }
    await db.rpc("rv_push_resultado", { p_id: p.id, p_status: status });
  }
  return json({ ok: true, aparelhos: (pend ?? []).length, enviados, falhas });
});
