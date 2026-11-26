// Envio de e-mail pelo Titan (Tiago, 25/11/2026).
//
// O e-mail da Renova fica no Titan (MX mx1/mx2.titan.email; SPF "include:spf.titan.email"). O robô antigo tentava
// mandar pelo Gmail e nunca entregou nada (portal_emails todo em erro desde 19/10). Aqui o servidor manda direto pelo
// SMTP do Titan (smtp.titan.email:465, SSL), com a caixa do setor:
//   suporte    → suporte@renovavistoria.com.br     (segredo TITAN_SENHA_SUPORTE)
//   financeiro → financeiro@renovavistoria.com.br  (segredo TITAN_SENHA_FINANCEIRO)
//   comercial  → comercial@renovavistoria.com.br   (segredo TITAN_SENHA_COMERCIAL)
// As senhas ficam só nos segredos do Supabase (Edge Functions › Secrets); nunca vão para log nem resposta.
//
// Ações (POST JSON):
//   {acao:"teste", setor?}  → manda um e-mail de teste da caixa do setor para ela mesma.
// Quem pode chamar: servidor→servidor (header x-ia-segredo, mesmo segredo da IA) ou gestor logado.
import { createClient } from "npm:@supabase/supabase-js@2";
import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-ia-segredo",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const SETORES: Record<string, { email: string; nome: string; segredo: string }> = {
  suporte: { email: "suporte@renovavistoria.com.br", nome: "Renova Vistorias", segredo: "TITAN_SENHA_SUPORTE" },
  financeiro: { email: "financeiro@renovavistoria.com.br", nome: "Renova Vistorias · Financeiro", segredo: "TITAN_SENHA_FINANCEIRO" },
  comercial: { email: "comercial@renovavistoria.com.br", nome: "Renova Vistorias · Comercial", segredo: "TITAN_SENHA_COMERCIAL" },
};

class ErroHttp extends Error {
  constructor(public status: number, msg: string) { super(msg); }
}

function json(obj: unknown, status = 200) {
  return new Response(JSON.stringify(obj), { status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });
}

async function sha256hex(t: string) {
  const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t));
  return [...new Uint8Array(h)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Manda um e-mail de texto pela caixa do setor. Devolve só o resultado, nunca a senha. */
export async function enviarTitan(setor: string, para: string, assunto: string, texto: string) {
  const s = SETORES[setor];
  if (!s) throw new ErroHttp(400, `Setor desconhecido: ${setor}`);
  const senha = Deno.env.get(s.segredo) ?? "";
  if (!senha) throw new ErroHttp(503, `Falta a senha da caixa ${s.email} (segredo ${s.segredo} no Supabase).`);
  const cliente = new SMTPClient({
    connection: { hostname: "smtp.titan.email", port: 465, tls: true, auth: { username: s.email, password: senha } },
  });
  try {
    await cliente.send({ from: `${s.nome} <${s.email}>`, to: para, subject: assunto, content: texto });
  } finally {
    try { await cliente.close(); } catch { /* conexão já caiu */ }
  }
  return { de: s.email, para };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    if (req.method !== "POST") throw new ErroHttp(405, "Use POST.");
    const url = Deno.env.get("SUPABASE_URL")!;
    const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const anon = Deno.env.get("SUPABASE_ANON_KEY")!;
    const admin = createClient(url, servico, { auth: { persistSession: false, autoRefreshToken: false } });

    const segredo = req.headers.get("x-ia-segredo");
    if (segredo) {
      const { data: ok } = await admin.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: await sha256hex(segredo) });
      if (ok !== true) throw new ErroHttp(403, "Segredo inválido.");
    } else {
      const auth = req.headers.get("Authorization") ?? "";
      if (!/^Bearer\s+\S+/i.test(auth)) throw new ErroHttp(401, "Entre no painel.");
      const usuario = createClient(url, anon, { auth: { persistSession: false, autoRefreshToken: false }, global: { headers: { Authorization: auth } } });
      const { data: gestor } = await usuario.rpc("app_eh_gestor");
      if (gestor !== true) throw new ErroHttp(403, "Só a equipe Renova.");
    }

    const corpo = await req.json().catch(() => ({}));
    const acao = String(corpo?.acao ?? "");
    if (acao === "teste") {
      const setor = String(corpo?.setor ?? "suporte");
      const s = SETORES[setor];
      if (!s) throw new ErroHttp(400, `Setor desconhecido: ${setor}`);
      const quando = new Date().toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo" });
      const r = await enviarTitan(setor, s.email, "Teste de envio do portal Renova",
        `Teste automático do portal Renova (${quando}).\n\nSe este e-mail chegou, o portal já consegue enviar pela caixa ${s.email}.`);
      return json({ ok: true, ...r });
    }
    throw new ErroHttp(400, "Ação desconhecida.");
  } catch (e) {
    const status = e instanceof ErroHttp ? e.status : 500;
    const msg = e instanceof Error ? e.message : String(e);
    console.error("email-envio:", status, msg);
    return json({ ok: false, erro: msg }, status);
  }
});
