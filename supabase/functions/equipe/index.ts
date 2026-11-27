// =====================================================================
// Renova · função "equipe" (Supabase Edge Function)
// Só o MASTER usa. Cadastra, altera a senha e remove pessoas da equipe interna.
//   listar                      -> lista a equipe
//   salvar  {email,nome,papel,senha?}  -> cria (com senha) ou atualiza; senha opcional na edição
//   remover {email}             -> tira o acesso (apaga a conta de login)
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ message: "use POST" }, 405);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(token);
  const quem = (u?.user?.email || "").toLowerCase();
  if (!quem) return json({ message: "Faça login." }, 401);
  const { data: eu } = await admin.from("gestores").select("papel").eq("email", quem).maybeSingle();
  if (!eu || eu.papel !== "master") return json({ message: "Só o master pode gerenciar a equipe." }, 403);
  if (!(await mfaOk(admin, token, quem))) return json({ message: MSG_MFA }, 403);

  let b: any = {}; try { b = await req.json(); } catch { /* vazio */ }
  const acharConta = async (email: string) => {
    for (let page = 1; page <= 20; page++) {
      const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 200 });
      if (error) throw error;
      const x = data.users.find((y) => (y.email || "").toLowerCase() === email);
      if (x) return x;
      if (data.users.length < 200) return null;
    }
    return null;
  };

  try {
    if (b.acao === "listar") {
      const { data, error } = await admin.from("gestores").select("email,nome,papel,criado_em").order("criado_em");
      if (error) throw error;
      return json({ equipe: data, eu: quem });
    }
    const email = String(b.email || "").trim().toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return json({ message: "E-mail inválido." }, 400);

    if (b.acao === "salvar") {
      const papel = b.papel === "master" ? "master" : "equipe";
      const nome = String(b.nome || "").trim().slice(0, 120);
      const senha = String(b.senha || "");
      if (email === quem && papel !== "master") return json({ message: "Você não pode tirar o seu próprio acesso de master." }, 400);
      let conta = await acharConta(email);
      if (!conta) {
        if (senha.length < 8) return json({ message: "Defina uma senha inicial com pelo menos 8 caracteres." }, 400);
        const { data, error } = await admin.auth.admin.createUser({ email, password: senha, email_confirm: true, user_metadata: { nome } });
        if (error) throw error; conta = data.user;
      } else if (senha) {
        if (senha.length < 8) return json({ message: "A nova senha precisa ter pelo menos 8 caracteres." }, 400);
        const { error } = await admin.auth.admin.updateUserById(conta.id, { password: senha, email_confirm: true });
        if (error) throw error;
      }
      const { error } = await admin.from("gestores").upsert({ email, nome, papel }, { onConflict: "email" });
      if (error) throw error;
      return json({ ok: true });
    }
    if (b.acao === "remover") {
      if (email === quem) return json({ message: "Você não pode remover a si mesmo." }, 400);
      const { error } = await admin.from("gestores").delete().eq("email", email);
      if (error) throw error;
      const conta = await acharConta(email);
      if (conta && conta.user_metadata?.tipo !== "link") await admin.auth.admin.deleteUser(conta.id);
      return json({ ok: true });
    }
    return json({ message: "Ação desconhecida." }, 400);
  } catch (e) {
    return json({ message: String((e as any)?.message || e) }, 500);
  }
});
