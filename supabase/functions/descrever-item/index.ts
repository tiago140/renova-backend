// IA do laudo de vistoria (padrão Renova). Três modos:
//  - "descrever": lê as fotos (até 8, JPEG em base64) e os campos do item e escreve
//    o texto da coluna DESCRIÇÃO;
//  - "corrigir": revisa o texto que o vistoriador escreveu/ditou (ortografia,
//    termos oficiais, concordância, pontuação, ordem do padrão Renova) sem
//    inventar nem tirar informação. É o padrão quando vem `textoAtual` sem `modo`;
//  - "comparar" (v6, copiloto da saída): compara o item na saída × entrada (textos
//    e até 4 fotos de cada lado), classifica cada divergência (dano, desgaste,
//    alteracao, manutencao, faxina) com o artigo da Lei 8.245/91 e a regra Renova,
//    e sugere o texto da saída. Resposta própria: {texto, pendencias, avisos}.
// Nos modos descrever e corrigir devolve também: os defeitos com o reparo sugerido (seção
// "Sugestão de reparos" do laudo), a contagem dos componentes e os avisos do que
// faltou. Tipos de vistoria: entrada, saida, constatacao, revistoria.
// Chama a Messages API da Anthropic direto com fetch (sem SDK, para não depender de npm).
// Custo (painel/CUSTO_IA.md): o modelo de cada modo vem de rv_ajustes.ia_modelos pelo modo da IA (econômico, padrão:
// Haiku no corrigir — a correção automática ao sair de cada item —, Sonnet no descrever e no comparar); no corrigir vão
// no máximo 3 fotos; texto com menos de 12 letras sem fotos volta sem chamar a IA; orçamento estourado = modo mínimo
// (Haiku, sem fotos, com aviso). Cada chamada grava o custo em rv_ia_custos (origem "app"). Pedido e resposta iguais.
//
// Compatibilidade: tudo o que entrou depois da v3 é opcional no pedido
// (fichaId, camposEsperados, legendas) e só acrescenta campos na resposta
// (contagem, alteracoes[].tipo) — o APK v10 continua funcionando.
//
// O núcleo (prompts, esquemas, validação, chamada à IA) fica em ../_compartilhado/vistoria.ts,
// o mesmo usado pela API pública nova-api. Este arquivo cuida só do HTTP do app: CORS, login
// e o formato de erro {"erro": "mensagem"} — pedido e resposta iguais aos da v8.
// Publicar junto com a pasta _compartilhado (verificação de JWT LIGADA):
//   supabase functions deploy descrever-item --project-ref xzpgufkdhtsyfiljvosi

import { chaveIa, ehFalha } from "../_compartilhado/anthropic.ts";
import { blocoCoresLocador } from "../_compartilhado/cores.ts";
import { coresLocadorDaAgenda, padraoEscritaImob } from "../_compartilhado/padrao_imob.ts";
import { executarComparar, executarItem, validar, validarComparar } from "../_compartilhado/vistoria.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function responder(status: number, corpo: unknown): Response {
  return new Response(JSON.stringify(corpo), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" },
  });
}

function erro(status: number, mensagem: string): Response {
  return responder(status, { erro: mensagem });
}

// IA só para quem entrou no app (vistoriador ou gestor). O gateway do Supabase
// já confere a assinatura do token (verify_jwt); aqui olhamos o papel e o e-mail (limite por pessoa).
// Para desligar temporariamente: secret IA_EXIGIR_LOGIN=0.
const EXIGIR_LOGIN = (Deno.env.get("IA_EXIGIR_LOGIN") ?? "1") !== "0";

// deno-lint-ignore no-explicit-any
function dadosDoToken(req: Request): any {
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  const partes = token.split(".");
  if (partes.length !== 3) return null;
  try {
    const b64 = partes[1].replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)));
  } catch {
    return null;
  }
}

function usuarioLogado(req: Request): boolean {
  return dadosDoToken(req)?.role === "authenticated";
}

// Teto de chamadas por pessoa por dia (rv_ia_contar_uso; padrão 1500, em rv_ajustes.ia_limite_dia_usuario).
// Se a contagem falhar (banco fora), deixa passar: o orçamento geral continua valendo.
async function dentroDoLimite(req: Request): Promise<{ ok: boolean; limite?: number }> {
  const email = String(dadosDoToken(req)?.email ?? "").trim().toLowerCase();
  const url = Deno.env.get("SUPABASE_URL");
  const chave = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!email || !url || !chave) return { ok: true };
  try {
    const r = await fetch(`${url}/rest/v1/rpc/rv_ia_contar_uso`, {
      method: "POST",
      signal: AbortSignal.timeout(3000),
      headers: { apikey: chave, Authorization: `Bearer ${chave}`, "Content-Type": "application/json" },
      body: JSON.stringify({ p_email: email }),
    });
    if (!r.ok) return { ok: true };
    const j = await r.json();
    return { ok: j?.ok !== false, limite: typeof j?.limite === "number" ? j.limite : undefined };
  } catch {
    return { ok: true };
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return erro(405, "Use POST.");
  if (EXIGIR_LOGIN && !usuarioLogado(req)) {
    return erro(401, "Entre com seu usuário no app para usar a IA (Perfil → Entrar).");
  }

  const limite = await dentroDoLimite(req);
  if (!limite.ok) {
    return erro(429, `Limite diário de uso da IA atingido para este usuário (${limite.limite ?? ""} chamadas). ` +
      "O texto continua salvo; a correção automática volta amanhã ou quando o escritório aumentar o limite.");
  }

  const chave = await chaveIa();
  if (!chave) {
    return erro(500, "Servidor sem a chave da IA. Cadastre ANTHROPIC_API_KEY nos Secrets ou no Vault do Supabase.");
  }

  let corpo: unknown;
  try {
    corpo = await req.json();
  } catch {
    return erro(400, "Corpo da requisição não é um JSON válido.");
  }

  if (typeof corpo === "object" && corpo !== null && !Array.isArray(corpo) && (corpo as Record<string, unknown>).modo === "comparar") {
    const pc = validarComparar(corpo as Record<string, unknown>);
    if (typeof pc === "string") return erro(400, pc);
    const r = await executarComparar(chave, pc);
    return ehFalha(r) ? erro(r.status, r.mensagem) : responder(200, r.corpo);
  }

  const pedido = validar(corpo);
  if (typeof pedido === "string") return erro(400, pedido);

  // Imobiliária com padrão de escrita próprio (padrao_escrita_imob.sql): o texto vai junto do pedido.
  if (pedido.agendaId) pedido.padraoImob = await padraoEscritaImob({ agendaId: pedido.agendaId }, pedido.tipoVistoria);
  // Cores/tintas definidas pelo locador no agendamento (30/11/2026): a correção feita no app já encaixa a cor certa.
  if (pedido.agendaId) pedido.coresLocador = blocoCoresLocador(await coresLocadorDaAgenda(pedido.agendaId), pedido.item, pedido.tipoVistoria);

  // Garantia que pede tudo novo (Tiago, 05/12/2026): Seguro fiança, Título, Credaluga, Loft, CredPago, Garantidora.
  // Na entrada, nenhum item sai com velho, usado ou danificado; dano de verdade, a Nova não troca: só avisa.
  // A garantia vem do app (escolhida na vistoria) ou, sem ela, do agendamento.
  const garantiaApp = String((corpo as Record<string, unknown>)?.garantia ?? "").trim().toLowerCase().slice(0, 20);
  if ((garantiaApp || pedido.agendaId) && !/^(saida|revistoria)$/i.test(String(pedido.tipoVistoria ?? ""))) {
    const g = garantiaApp ? (GARANTIAS_NOVO[garantiaApp] ?? null) : await garantiaDaAgenda(pedido.agendaId!);
    if (g) pedido.coresLocador = [pedido.coresLocador, blocoGarantia(g)].filter(Boolean).join("\n");
  }

  const r = await executarItem(chave, pedido);
  return ehFalha(r) ? erro(r.status, r.mensagem) : responder(200, r.corpo);
});

const GARANTIAS_NOVO: Record<string, string> = {
  fianca: "Seguro fiança", titulo: "Título de capitalização", credaluga: "Credaluga", loft: "Loft", credpago: "CredPago", garantidora: "Garantidora",
};
const garantiasGuardadas = new Map<string, { em: number; g: string | null }>();

/** Garantia do agendamento (portal_agenda.garantia), só se for uma das que pedem tudo novo. Guarda 5 min. */
async function garantiaDaAgenda(agendaId: string): Promise<string | null> {
  const url = Deno.env.get("SUPABASE_URL"), chave = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const ag = agendaId.trim().slice(0, 80);
  if (!url || !chave || !ag) return null;
  const c = garantiasGuardadas.get(ag);
  if (c && Date.now() - c.em < 5 * 60_000) return c.g;
  let g: string | null = null;
  try {
    const r = await fetch(`${url}/rest/v1/portal_agenda?id=eq.${encodeURIComponent(ag)}&select=garantia&limit=1`, {
      headers: { apikey: chave, Authorization: `Bearer ${chave}` },
    });
    if (r.ok) {
      const cod = String((await r.json())?.[0]?.garantia ?? "").trim().toLowerCase();
      g = GARANTIAS_NOVO[cod] ?? null;
    }
  } catch (e) {
    console.error("descrever-item: garantia", e instanceof Error ? e.message : e);
  }
  garantiasGuardadas.set(ag, { em: Date.now(), g });
  return g;
}

function blocoGarantia(nome: string): string {
  return `GARANTIA DA LOCAÇÃO: ${nome}. Nesta vistoria de entrada NENHUM item pode ser descrito como velho, velha, usado, usada, ` +
    `danificado, danificada ou desgastado (nem pintura usada/velha). Use "em bom estado", "novo" ou "pintura nova" conforme a foto. ` +
    `Se a foto mostrar um dano real (quebrado, trincado, mancha forte), NÃO troque o estado por conta própria: descreva o defeito ` +
    `sem essas palavras e avise em "avisos" ("Garantia ${nome}: a foto mostra dano; confira antes de seguir.").`;
}
