// Renova · função "boas-vindas-imob" (Tiago, 03/12/2026): manda ao login ADM de uma imobiliária o e-mail de boas-vindas
// com a aprovação, um link novo de "Criar minha senha" (se a pessoa ainda não criou a dela), o link do portal e os
// treinamentos em anexo (_compartilhado/boas_vindas.ts). O portal chama logo depois de aprovar o cadastro do cliente
// (cadastro › aprovar_cliente) e também pelo botão "Reenviar boas-vindas". Só o Master, como a aprovação.
// Entrada: {email}. Saída: {ok, email, link, anexos, faltaram}. O link novo substitui o anterior (uso único).
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";
import { enviarBoasVindas, PORTAL } from "../_compartilhado/boas_vindas.ts";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ message: "use POST" }, 405);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  // Teste (Tiago, 03/12/2026): só servidor→servidor (x-ia-segredo, o mesmo do email-envio) e só para caixas da Renova.
  // Manda o e-mail como o cliente recebe, com "TESTE" no assunto e sem gerar link de senha (o botão leva ao portal).
  const segredo = req.headers.get("x-ia-segredo");
  if (segredo) {
    const h = [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(segredo)))].map((x) => x.toString(16).padStart(2, "0")).join("");
    const { data: ok } = await admin.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: h });
    if (ok !== true) return json({ message: "Segredo inválido." }, 403);
    let t: any = {}; try { t = await req.json(); } catch { /* vazio */ }
    const para = String(t.para || "").trim().toLowerCase();
    if (!t.teste || !/^[^\s@]+@renovavistoria\.com\.br$/.test(para)) return json({ message: "Teste só para e-mails @renovavistoria.com.br." }, 400);
    try {
      const r = await enviarBoasVindas({ para, nome: String(t.nome || "Tiago"), imob: "IMOBILIÁRIA TESTE", link: PORTAL, teste: true });
      return json({ ok: true, teste: true, para, anexos: r.anexos, faltaram: r.faltaram });
    } catch (e) { return json({ message: String((e as any)?.message || e) }, 500); }
  }
  const tok = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(tok);
  const quem = (u?.user?.email || "").toLowerCase();
  if (!quem) return json({ message: "Faça login." }, 401);
  const { data: eu } = await admin.from("gestores").select("papel,papeis").eq("email", quem).maybeSingle();
  if (!eu || ![eu.papel, ...((eu as any).papeis || [])].includes("master")) return json({ message: "Só o Master envia as boas-vindas." }, 403);
  if (!(await mfaOk(admin, tok, quem))) return json({ message: MSG_MFA }, 403);
  let b: any = {}; try { b = await req.json(); } catch { /* vazio */ }
  try {
    const email = String(b.email || "").trim().toLowerCase();
    if (!EMAIL.test(email)) return json({ message: "E-mail inválido." }, 400);
    let conta: any = null;
    for (let page = 1; page <= 25 && !conta; page++) {
      const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 200 });
      if (error) throw error;
      conta = data.users.find((y) => (y.email || "").toLowerCase() === email) || null;
      if (data.users.length < 200) break;
    }
    if (!conta) return json({ message: "Este e-mail ainda não tem login." }, 404);
    const { data: ac } = await admin.from("portal_imob_acessos").select("imob_id").eq("user_id", conta.id).maybeSingle();
    if (!ac) return json({ message: "Este login não é de imobiliária." }, 409);
    const { data: im } = await admin.from("portal_imobiliarias").select("nome").eq("id", ac.imob_id).maybeSingle();
    let link: string | null = null;
    if (conta.user_metadata?.trocar_senha) { // ainda não criou a senha: link novo, que cai em "Crie sua senha"
      const { data, error } = await admin.auth.admin.generateLink({ type: "recovery", email, options: { redirectTo: PORTAL } });
      if (error) throw error;
      link = data.properties.action_link;
    }
    const r = await enviarBoasVindas({ para: email, nome: String(conta.user_metadata?.nome || ""), imob: im?.nome || ac.imob_id, link });
    return json({ ok: true, email, link, anexos: r.anexos, faltaram: r.faltaram });
  } catch (e) {
    return json({ message: String((e as any)?.message || e) }, 500);
  }
});
