// Portal Gestão Renova · função "ao-vivo": traz da FixIn os totais das obras para a tela "Renova ao vivo".
// Só a equipe Renova chama. O token da integração fica em portal_segredos (só a chave de serviço lê). Só quantidades.
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA, tokenDe } from "../_compartilhado/mfa.ts";

const FIXIN = "https://nizpjlxgxrrmakoxdlkb.supabase.co/functions/v1/renova-totais";
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
let guardado: { em: number; totais: unknown } | null = null; // evita consultar a FixIn a cada tela aberta

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: u } = await db.auth.getUser(tokenDe(req));
  const quem = (u?.user?.email || "").toLowerCase();
  const { data: eu } = quem ? await db.from("gestores").select("email").eq("email", quem).maybeSingle() : { data: null };
  if (!eu) return json({ message: "Só a equipe Renova." }, 403);
  if (!(await mfaOk(db, tokenDe(req), quem))) return json({ message: MSG_MFA }, 403);
  if (guardado && Date.now() - guardado.em < 25_000) return json({ ok: true, totais: guardado.totais });
  try {
    const { data: seg } = await db.from("portal_segredos").select("valor").eq("chave", "fixin_token").maybeSingle();
    const r = await fetch(FIXIN, { method: "POST", headers: { "Content-Type": "application/json", "x-renova-token": seg?.valor || "" }, body: "{}", signal: AbortSignal.timeout(10_000) });
    const j = await r.json().catch(() => null);
    if (!j?.ok) throw new Error(j?.motivo || String(r.status));
    guardado = { em: Date.now(), totais: j.totais };
    return json({ ok: true, totais: j.totais });
  } catch (e) {
    console.error("ao-vivo", String((e as Error)?.message || e).slice(0, 160));
    return json({ message: "Não foi possível ler a FixIn agora." }, 502);
  }
});
