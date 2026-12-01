// Renova · função "cadastro-imob-link" (PÚBLICA, sem JWT): o link de cadastro dos usuários das imobiliárias — o link
// ÚNICO (a pessoa informa a imobiliária e o domínio do e-mail decide) ou o link de UMA imobiliária
// (portal.renovavistoria.com.br/bem-vindo?c=<token>). Tiago, 30/11/2026. Banco: backend/supabase/sql/cadastro_imob_link.sql.
//   {acao:"ver", token}                        → o link vale? de qual imobiliária? quantas vagas?
//   {acao:"criar", token, nome, email, senha, imobiliaria?}  → cria o login (ADM sem financeiro) ou responde "Cadastro já realizado"
// Tudo é registrado em rv_convites_log (abertura, tentativa, cadastro), com IP e navegador, para medir vazamento do link.
// Limites por IP (rv_publico_bater): ver 60/h, criar 10/h. A senha vai direto para o banco, que guarda só o hash.
// Publicar SEM verificação de JWT (lista SEM_JWT do workflow nova-servidor).
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" } });
const tx = (v: unknown, max = 300) => String(v ?? "").trim().slice(0, max);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ message: "use POST" }, 405);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const ip = (req.headers.get("x-forwarded-for") || "sem-ip").split(",")[0].trim().slice(0, 60);
  const ua = tx(req.headers.get("user-agent"), 300);
  const bater = async (chave: string, max: number) => {
    const { data, error } = await admin.rpc("rv_publico_bater", { p_chave: chave, p_max: max, p_hora: true });
    return error ? true : data === true; // banco fora: não trava a pessoa
  };
  const registrar = (evento: string, detalhe: string) =>
    admin.rpc("rv_cadastro_link_log", { p_evento: evento, p_ip: ip, p_ua: ua, p_detalhe: detalhe }).then(() => {}, () => {});
  let b: Record<string, unknown> = {};
  try { b = await req.json(); } catch { /* vazio */ }
  const token = tx(b.token, 120);
  try {
    if (b.acao === "ver") {
      if (!(await bater(`cadimob:ver:${ip}`, 60))) { await registrar("bloqueio_ip", "muitas aberturas"); return json({ ok: false, message: "Muitas tentativas seguidas. Espere alguns minutos." }, 429); }
      const { data, error } = await admin.rpc("rv_cadastro_link_abrir", { p_token: token, p_ip: ip, p_ua: ua });
      if (error) throw error;
      return json(data, data?.ok ? 200 : 404);
    }
    if (b.acao === "criar") {
      if (!(await bater(`cadimob:criar:${ip}`, 10))) { await registrar("bloqueio_ip", "muitos cadastros"); return json({ ok: false, message: "Muitas tentativas seguidas. Espere alguns minutos e tente de novo." }, 429); }
      const { data, error } = await admin.rpc("rv_cadastro_link_registrar", {
        p_token: token, p_nome: tx(b.nome, 120), p_email: tx(b.email, 200), p_senha: String(b.senha ?? "").slice(0, 100), p_ip: ip, p_ua: ua, p_imob_nome: tx(b.imobiliaria, 120),
      });
      if (error) throw error;
      return json(data, data?.ok ? 200 : 400);
    }
    return json({ ok: false, message: "ação inválida" }, 400);
  } catch (e) {
    console.error("cadastro-imob-link", e);
    await registrar("erro", tx((e as Error)?.message ?? e, 200));
    return json({ ok: false, message: "Não foi possível concluir agora. Tente de novo em instantes." }, 500);
  }
});
