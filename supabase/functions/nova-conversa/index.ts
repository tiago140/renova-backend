// Edge Function "nova-conversa": a conversa livre com a NOVA no portal (Tiago, 19/12/2026).
//
// Recebe a conversa (até 12 falas), a tela em que a pessoa está e devolve a resposta em texto natural.
// - Só para quem está logado (o gateway confere o token; aqui lemos e-mail e papel).
// - A base de conhecimento fica em conhecimento.ts. A parte de lei só entra para a equipe Renova (portal_membros, papel gestor).
// - Não lê dados de clientes nem executa ações: só conversa. Não grava o texto da conversa; registra apenas o custo (tokens).
// - Usa o mesmo teto diário por pessoa das outras rotas de IA (rv_ia_contar_uso).
import { chamarAnthropic, chaveIa, ehFalha, textoBruto } from "../_compartilhado/anthropic.ts";
import { modeloPara, politicaIa, registrarCusto } from "../_compartilhado/custos.ts";
import { GERAL, LEI, PERSONA, SEM_LEI } from "./conhecimento.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const responder = (status: number, corpo: unknown) =>
  new Response(JSON.stringify(corpo), { status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });
const erro = (status: number, mensagem: string) => responder(status, { erro: mensagem });

// deno-lint-ignore no-explicit-any
function dadosDoToken(req: Request): any {
  const partes = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim().split(".");
  if (partes.length !== 3) return null;
  try {
    const b64 = partes[1].replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)));
  } catch {
    return null;
  }
}

const URL_BANCO = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICO = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const cab = () => ({ apikey: SERVICO, Authorization: `Bearer ${SERVICO}`, "Content-Type": "application/json" });

async function dentroDoLimite(email: string): Promise<boolean> {
  if (!email || !URL_BANCO || !SERVICO) return true;
  try {
    const r = await fetch(`${URL_BANCO}/rest/v1/rpc/rv_ia_contar_uso`, { method: "POST", signal: AbortSignal.timeout(3000), headers: cab(), body: JSON.stringify({ p_email: email }) });
    if (!r.ok) return true;
    return (await r.json())?.ok !== false;
  } catch {
    return true;
  }
}

/** Nome e se é da equipe Renova (gestor ativo em portal_membros). Sem cadastro ou com falha: não é equipe. */
async function quemE(email: string): Promise<{ nome: string; equipe: boolean }> {
  if (!email || !URL_BANCO || !SERVICO) return { nome: "", equipe: false };
  try {
    const r = await fetch(`${URL_BANCO}/rest/v1/portal_membros?select=nome,papel,ativo&email=eq.${encodeURIComponent(email)}&limit=1`, { signal: AbortSignal.timeout(3000), headers: cab() });
    if (!r.ok) return { nome: "", equipe: false };
    const m = (await r.json())?.[0];
    return { nome: String(m?.nome ?? "").trim().split(/\s+/)[0] ?? "", equipe: m?.papel === "gestor" && m?.ativo !== false };
  } catch {
    return { nome: "", equipe: false };
  }
}

const ESQUEMA = {
  type: "object",
  properties: { resposta: { type: "string" } },
  required: ["resposta"],
  additionalProperties: false,
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return erro(405, "Use POST.");
  const tk = dadosDoToken(req);
  if (tk?.role !== "authenticated") return erro(401, "Entre no portal para conversar com a NOVA.");
  const email = String(tk?.email ?? "").trim().toLowerCase();

  let corpo: Record<string, unknown>;
  try {
    corpo = await req.json();
  } catch {
    return erro(400, "Pedido inválido.");
  }
  const falas = (Array.isArray(corpo.falas) ? corpo.falas : [])
    .filter((f) => f && typeof f === "object" && (f.de === "pessoa" || f.de === "nova") && typeof f.texto === "string" && f.texto.trim())
    .slice(-12)
    .map((f) => ({ de: f.de as string, texto: String(f.texto).trim().slice(0, 1500) }));
  if (!falas.length || falas[falas.length - 1].de !== "pessoa") return erro(400, "Escreva a sua pergunta.");
  const tela = String(corpo.tela ?? "").replace(/[^\p{L}\p{N} ()·,.-]/gu, " ").trim().slice(0, 60);

  if (!(await dentroDoLimite(email))) return erro(429, "O limite diário de uso da IA foi atingido para este usuário. A conversa volta amanhã.");
  const chave = await chaveIa();
  if (!chave) return erro(500, "Servidor sem a chave da IA.");

  const [quem, politica] = await Promise.all([quemE(email), politicaIa()]);
  const system = [PERSONA, GERAL, quem.equipe ? LEI : SEM_LEI].join("\n\n");
  const contexto = `Quem fala: ${quem.nome || "pessoa sem nome informado"} (${quem.equipe ? "equipe Renova" : "imobiliária ou vistoriador"}).` +
    (tela ? ` Tela aberta agora: ${tela}. Se a pergunta for sobre "aqui" ou "esta tela", é desta tela que se trata.` : "");
  const conversa = falas.map((f) => `${f.de === "pessoa" ? "Pessoa" : "NOVA"}: ${f.texto}`).join("\n\n");
  const modelo = modeloPara(politica, "nova_conversa");
  const t0 = Date.now();
  const dados = await chamarAnthropic(chave, {
    modelo,
    system,
    esquema: ESQUEMA,
    esforco: "low",
    conteudo: [{ type: "text", text: `${contexto}\n\nConversa até aqui:\n\n${conversa}\n\nEscreva a próxima fala da NOVA.` }],
    timeoutMs: 40000,
    maxTokens: 900,
    msgTempo: "Demorei mais do que devia para responder. Pode perguntar de novo?",
    recusados: [400],
    msgRecusado: "Não consegui responder a esta mensagem. Pode escrever de outro jeito?",
  });
  if (ehFalha(dados)) return erro(dados.status, dados.mensagem);
  await registrarCusto({ origem: "painel", rota: "nova_conversa", modelo, modo: politica.modo_efetivo, dados, ms: Date.now() - t0 });
  let resposta = "";
  try {
    resposta = String(JSON.parse(textoBruto(dados))?.resposta ?? "").trim();
  } catch {
    resposta = "";
  }
  if (!resposta) return erro(502, "Não consegui formular a resposta agora. Pode perguntar de novo?");
  return responder(200, { resposta });
});
