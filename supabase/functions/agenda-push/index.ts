// agenda-push: logo depois de a equipe salvar a agenda no portal, chama o script do Drive (aplicativo da Web, doPost)
// para gravar na AGENDA SEMANAL em segundos. Se falhar, o gatilho de 1 minuto do script grava do mesmo jeito.
// modo "ler" (botão Atualizar da planilha): o script lê a AGENDA SEMANAL na hora e atualiza o portal.
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const tok = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await db.auth.getUser(tok);
  const quem = (u?.user?.email || "").toLowerCase();
  if (!quem) return json({ ok: false, motivo: "Faça login." }, 401);
  const { data: eu } = await db.from("gestores").select("email").eq("email", quem).maybeSingle();
  if (!eu) return json({ ok: false, motivo: "Só a equipe Renova." }, 403);
  if (!(await mfaOk(db, tok, quem))) return json({ ok: false, motivo: MSG_MFA }, 403);
  const [{ data: s }, { data: integ }] = await Promise.all([
    db.from("portal_segredos").select("valor").eq("chave", "gas_webapp_url").maybeSingle(),
    db.from("portal_integracao").select("token").limit(1).maybeSingle(),
  ]);
  if (!s?.valor || !integ?.token) return json({ ok: true, adiado: true, motivo: "sem aplicativo da Web: vai pelo gatilho de 1 minuto" });
  let modo = ""; try { modo = String((await req.json())?.modo || ""); } catch { /* sem corpo */ }
  const ini = Date.now();
  try {
    const r = await fetch(s.valor, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ acao: modo === "ler" ? "agenda_ler" : "agenda", token: integ.token }), redirect: "follow" });
    const txt = await r.text(); let d: any = {}; try { d = JSON.parse(txt); } catch { d = { ok: false, motivo: "resposta inesperada do script (" + r.status + ")" }; }
    return json({ ok: !!d.ok, r: d.r, motivo: d.motivo, ms: Date.now() - ini });
  } catch (e) { return json({ ok: false, motivo: String((e as any)?.message || e) }); }
});
