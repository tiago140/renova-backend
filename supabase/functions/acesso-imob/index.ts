// Renova · Comparativo de Vistorias — função "acesso-imob"
// Acesso das imobiliárias por LINK (sem criar conta, sem e-mail de confirmação).
// Cada link (tabela imob_links) corresponde a um usuário interno fixo da imobiliária;
// abrir o link entra nessa conta. Desativar o link bloqueia o acesso.
//   acao "entrar": { token }            -> sessão da imobiliária
//   acao "status": { id, ativo } (gestor) -> ativa ou desativa o link
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

async function senhaDe(segredo: string, id: string) {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(segredo), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const s = new Uint8Array(await crypto.subtle.sign("HMAC", k, new TextEncoder().encode("renova-imob:" + id)));
  return [...s].map((x) => x.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ code: "invalid_request", message: "use POST" }, 405);
  const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, anon = Deno.env.get("SUPABASE_ANON_KEY")!;
  const admin = createClient(url, service, { auth: { persistSession: false } });
  let b: any; try { b = await req.json(); } catch { return json({ code: "invalid_request", message: "corpo inválido" }, 400); }

  if (b.acao === "entrar") {
    const tok = String(b.token || "").trim().toLowerCase();
    if (!/^[0-9a-f]{36}$/.test(tok)) return json({ code: "link_invalido", message: "Link inválido." }, 400);
    const { data: l } = await admin.from("imob_links").select("*").eq("token", tok).maybeSingle();
    if (!l || !l.ativo) return json({ code: "link_invalido", message: "Este link de acesso não está ativo. Peça um novo link à Renova." }, 403);
    const email = `imob-${l.id}@acesso.renovavistoria.com.br`;
    const senha = await senhaDe(service, l.id);
    let uid: string | null = l.usuario;
    if (!uid) {
      const { data: c, error } = await admin.auth.admin.createUser({ email, password: senha, email_confirm: true, user_metadata: { nome: l.nome, tipo: "link" } });
      uid = c?.user?.id ?? null;
      if (!uid) {
        if (error && !/already|registered|exists/i.test(error.message)) return json({ code: "upstream_error", message: error.message }, 500);
        for (let p = 1; p <= 20 && !uid; p++) {
          const { data: lista } = await admin.auth.admin.listUsers({ page: p, perPage: 200 });
          uid = lista?.users?.find((u) => u.email === email)?.id ?? null;
          if (!lista?.users?.length) break;
        }
      }
      if (!uid) return json({ code: "upstream_error", message: "não foi possível preparar o acesso" }, 500);
      await admin.from("imob_links").update({ usuario: uid }).eq("id", l.id);
    }
    const pub = createClient(url, anon, { auth: { persistSession: false } });
    const { data: s, error: e2 } = await pub.auth.signInWithPassword({ email, password: senha });
    if (e2 || !s?.session) return json({ code: "upstream_error", message: e2?.message || "falha ao entrar" }, 500);
    await admin.from("imob_links").update({ ultimo_acesso: new Date().toISOString() }).eq("id", l.id);
    return json({ access_token: s.session.access_token, refresh_token: s.session.refresh_token, nome: l.nome });
  }

  if (b.acao === "status") {
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const { data: u } = await admin.auth.getUser(token);
    const email = (u?.user?.email || "").toLowerCase();
    const { data: g } = await admin.from("gestores").select("email").eq("email", email).maybeSingle();
    if (!g) return json({ code: "not_granted", message: "somente a Renova" }, 403);
    if (!(await mfaOk(admin, token, email))) return json({ code: "mfa", message: MSG_MFA }, 403);
    const { data: l } = await admin.from("imob_links").select("*").eq("id", String(b.id || "")).maybeSingle();
    if (!l) return json({ code: "not_found", message: "link não encontrado" }, 404);
    const ativo = !!b.ativo;
    await admin.from("imob_links").update({ ativo }).eq("id", l.id);
    if (l.usuario) await admin.auth.admin.updateUserById(l.usuario, { ban_duration: ativo ? "none" : "876000h" });
    return json({ ok: true, ativo });
  }
  return json({ code: "invalid_request", message: "ação desconhecida" }, 400);
});
