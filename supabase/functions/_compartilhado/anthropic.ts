import { politicaIa } from "./custos.ts";

// Chamada à Messages API da Anthropic (fetch direto, sem SDK) e chave da IA no servidor.
// Usado por descrever-item, ler-laudo e nova-api (API pública). A chave nunca sai do servidor:
// secret CORRECA0_ANTHROPIC_API_KEY (chave de 25/11/2026) ou ANTHROPIC_API_KEY ou, sem eles, o cofre (Vault) do Supabase pela função
// public.chave_ia_vistoria() — só a chave de serviço acessa.
//
// Nada aqui grava o conteúdo dos pedidos: o único log é o uso (tokens e tempo), sem texto nem foto.

/** Modelo padrão quando a rota não diz outro (o modelo de cada rota vem de rv_ajustes.ia_modelos — ver custos.ts). */
export const MODELO = "claude-opus-5-5";
export const URL_API = "https://api.anthropic.com/v1/messages";

/** Modelos com fallback no servidor (refusal → outro modelo sozinho). O Haiku 5.5 não tem: recusa volta como recusa. */
const COM_FALLBACK = new Set(["claude-opus-5-5", "claude-sonnet-5-5"]);

let chaveCache: string | null = null;
/** De onde veio a chave em uso (só o NOME do segredo, nunca o valor): sai no log quando a Anthropic recusa. */
let origemChave = "nenhuma";

// Segredos de Edge Functions aceitos, na ordem. O primeiro é a chave criada pelo Tiago em 25/11/2026 para a correção
// (ele gravou com esse nome; aceitamos com zero e com a letra O). ANTHROPIC_API_KEY é o nome antigo. Sem nenhum, o cofre.
const SEGREDOS_CHAVE = ["CORRECA0_ANTHROPIC_API_KEY", "CORRECAO_ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY"];

/** Só o FORMATO do valor guardado (tamanho e sinais de colagem errada), nunca a chave: para dizer a quem cadastrou o que
 *  está errado quando a Anthropic responde "invalid x-api-key". */
function formatoChave(v: string): string {
  // o "tipo" é o prefixo público da chave (sk-ant-api03 = chave comum; sk-ant-admin01 = chave de administração, que não serve para a IA)
  return `formato: ${v.length} caracteres, tipo: ${(v.match(/^sk-ant-[a-z]+[0-9]*/) || ["desconhecido"])[0]}, começa com sk-ant-: ${v.startsWith("sk-ant-") ? "sim" : "não"}` +
    `, tem espaço ou quebra de linha: ${/\s/.test(v) ? "sim" : "não"}, tem aspas: ${/["'`]/.test(v) ? "sim" : "não"}` +
    `, tem reticências ou asterisco (valor cortado): ${/\.\.\.|…|\*/.test(v) ? "sim" : "não"}`;
}

export async function chaveIa(): Promise<string | null> {
  for (const nome of SEGREDOS_CHAVE) {
    const v = (Deno.env.get(nome) || "").trim();
    if (v) { origemChave = nome; return v; }
  }
  if (chaveCache) return chaveCache;
  const url = Deno.env.get("SUPABASE_URL");
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !servico) return null;
  try {
    const r = await fetch(`${url}/rest/v1/rpc/chave_ia_vistoria`, {
      method: "POST",
      headers: { apikey: servico, Authorization: `Bearer ${servico}`, "Content-Type": "application/json" },
      body: "{}",
    });
    if (!r.ok) return null;
    const v = await r.json();
    chaveCache = typeof v === "string" && v ? v : null;
    if (chaveCache) origemChave = "cofre (anthropic_api_key)";
    return chaveCache;
  } catch {
    return null;
  }
}

/** Falha pronta para virar resposta HTTP (status + mensagem em pt-BR). */
export interface FalhaIa {
  falha: true;
  status: number;
  mensagem: string;
}

export const falha = (status: number, mensagem: string): FalhaIa => ({ falha: true, status, mensagem });

export function ehFalha(v: unknown): v is FalhaIa {
  return typeof v === "object" && v !== null && (v as FalhaIa).falha === true;
}

/** Tokens do pedido (entrada inclui a parte lida/gravada no cache do system prompt). */
export interface Uso {
  entrada: number;
  saida: number;
}

// deno-lint-ignore no-explicit-any
export function usoDe(dados: any): Uso {
  const u = dados?.usage ?? {};
  const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
  return {
    entrada: n(u.input_tokens) + n(u.cache_read_input_tokens) + n(u.cache_creation_input_tokens),
    saida: n(u.output_tokens),
  };
}

export interface OpcoesChamada {
  /** Modelo (padrão: MODELO). */
  modelo?: string;
  /** "desligado" só no Haiku (checagem curta de foto); nos outros fica o adaptativo. */
  pensamento?: "adaptativo" | "desligado";
  system: string;
  esquema: unknown;
  /** "high" só na segunda passada da conversa da NOVA (pergunta difícil ou consulta vazia). */
  esforco: "low" | "medium" | "high";
  conteudo: unknown[];
  timeoutMs: number;
  maxTokens: number;
  /** Mensagem quando estoura o tempo. */
  msgTempo: string;
  /** Status da Anthropic tratados como "pedido recusado" (ex.: [400] ou [400, 413]) e a mensagem. */
  recusados: number[];
  msgRecusado: string;
}

/** Cabeçalhos da API (a versão é fixa; o beta do fallback só vai na chamada síncrona). */
function cabecalhos(chave: string, comFallback: boolean): Record<string, string> {
  const h: Record<string, string> = {
    "content-type": "application/json",
    "x-api-key": chave,
    "anthropic-version": "2026-10-21",
  };
  // Se a IA recusar por engano, o servidor tenta outro modelo sozinho (Opus/Sonnet; o Haiku não tem fallback).
  if (comFallback) h["anthropic-beta"] = "server-side-fallback-2026-07-01";
  return h;
}

// ---------------------------------------------------------------------------
// Workspace (25/11/2026). Chave criada SEM workspace: a Anthropic exige o cabeçalho anthropic-workspace-id em cada
// pedido (400 "This API key is not scoped to a workspace…"). Em vez de depender de como a chave foi criada, o servidor
// descobre o workspace sozinho com a própria chave (lista de workspaces da organização; fica com o padrão) e repete o
// pedido. Quem quiser fixar outro: segredo ANTHROPIC_WORKSPACE_ID. Chave já presa a um workspace nem passa por aqui.
let workspaceCache: string | null = null;
let workspaceProcurado = false;

function workspaceFixo(): string {
  return (Deno.env.get("ANTHROPIC_WORKSPACE_ID") || Deno.env.get("CORRECA0_ANTHROPIC_WORKSPACE_ID") || "").trim();
}

async function descobrirWorkspace(chave: string): Promise<string | null> {
  const fixo = workspaceFixo();
  if (fixo) return fixo;
  if (workspaceProcurado) return workspaceCache;
  workspaceProcurado = true;
  try {
    const lista = async (comPadrao: boolean): Promise<{ id: string; nome: string }[] | null> => {
      const r = await fetch(`https://api.anthropic.com/v1/organizations/workspaces?include_default=${comPadrao}&limit=100`, {
        headers: { Authorization: `Bearer ${chave}`, "anthropic-version": "2026-10-21" }, signal: AbortSignal.timeout(15_000),
      });
      if (!r.ok) { console.error("Anthropic workspaces", r.status, (await r.text().catch(() => "")).slice(0, 300)); return null; }
      const j = await r.json().catch(() => null);
      // deno-lint-ignore no-explicit-any
      return Array.isArray(j?.data) ? j.data.filter((w: any) => !w?.archived_at).map((w: any) => ({ id: String(w.id), nome: String(w.name || "") })) : null;
    };
    const todos = await lista(true);
    if (!todos?.length) return null;
    const outros = (await lista(false)) ?? [];
    const escolhido = todos.find((w) => !outros.some((o) => o.id === w.id)) ?? todos[0]; // o padrão é o que só aparece com include_default
    workspaceCache = escolhido.id;
    console.log("Anthropic: workspace em uso", escolhido.id, escolhido.nome || "(padrão)", todos.length > 1 ? `(de ${todos.length})` : "");
    return workspaceCache;
  } catch (e) {
    console.error("Anthropic workspaces", String(e));
    return null;
  }
}

/** Chaves novas (pessoais, "sk-ant-usr…") são recusadas no cabeçalho antigo x-api-key e aceitas como Authorization: Bearer,
 *  que é a forma indicada hoje pela Anthropic. Depois da primeira vez que só o Bearer passa, fica nele. */
let usarBearer = false;

/** fetch para a API da Anthropic que se ajusta sozinho à chave cadastrada:
 *  1) 401 com x-api-key → repete como Authorization: Bearer (chave nova);
 *  2) 400 pedindo o anthropic-workspace-id (chave sem workspace) → descobre o workspace e repete com o cabeçalho. */
export async function fetchIa(url: string, init: RequestInit = {}): Promise<Response> {
  // Teto duro do mês (Tiago, 28/11/2026: "manter o budget em 300 por mês"): atingido, nenhum pedido NOVO sai —
  // nem do app, nem do painel, nem da API. Ler o resultado de um lote já pago continua (GET).
  if (String(init.method ?? "GET").toUpperCase() === "POST" && url.startsWith("https://api.anthropic.com/v1/messages")) {
    const pol = await politicaIa();
    if (pol.bloqueado) {
      return new Response(JSON.stringify({ type: "error", error: { type: "orcamento_mensal", message: pol.motivo ?? "Teto do mês da IA atingido: a IA volta no dia 1º." } }),
        { status: 402, headers: { "content-type": "application/json", "x-rv-orcamento": "1" } });
    }
  }
  const base = { ...((init.headers ?? {}) as Record<string, string>) };
  const chave = base["x-api-key"] || (base["Authorization"] || base["authorization"] || "").replace(/^Bearer\s+/i, "");
  const montar = (ws: string | null, bearer: boolean): RequestInit => {
    const h = { ...base };
    if (bearer && h["x-api-key"]) { delete h["x-api-key"]; h["Authorization"] = `Bearer ${chave}`; }
    if (ws) h["anthropic-workspace-id"] = ws;
    return { ...init, headers: h };
  };
  let ws: string | null = workspaceFixo() || workspaceCache || null;
  let r = await fetch(url, montar(ws, usarBearer));
  if (r.status === 401 && !usarBearer && base["x-api-key"]) {
    const r2 = await fetch(url, montar(ws, true));
    if (r2.status === 401) { await r2.body?.cancel().catch(() => {}); return r; }
    usarBearer = true;
    console.log("Anthropic: chave aceita como Authorization: Bearer (recusada em x-api-key)");
    await r.body?.cancel().catch(() => {});
    r = r2;
  }
  if (r.status === 400 && !ws && chave) {
    const texto = await r.clone().text().catch(() => "");
    if (texto.includes("anthropic-workspace-id")) {
      ws = await descobrirWorkspace(chave);
      if (ws) { await r.body?.cancel().catch(() => {}); return await fetch(url, montar(ws, usarBearer)); }
    }
  }
  return r;
}

/** Parâmetros de um pedido à Messages API (o mesmo corpo da chamada síncrona e de cada pedido de um lote).
 * `lote` = true tira o fallback no servidor: a Batches API não aceita o parâmetro (recusa volta como recusa). */
export function corpoAnthropic(o: Omit<OpcoesChamada, "timeoutMs" | "msgTempo" | "recusados" | "msgRecusado">, lote = false): Record<string, unknown> {
  const modelo = o.modelo || MODELO;
  const fallback = !lote && COM_FALLBACK.has(modelo);
  const corpo: Record<string, unknown> = {
    model: modelo,
    max_tokens: o.maxTokens,
    // Cache do system prompt (fixo; mínimo de 512 tokens no Opus/Sonnet/Haiku 5.5): vale por 5 min e se renova a cada uso.
    system: [{ type: "text", text: o.system, cache_control: { type: "ephemeral" } }],
    output_config: { effort: o.esforco, format: { type: "json_schema", schema: o.esquema } },
    messages: [{ role: "user", content: o.conteudo }],
  };
  if (fallback) corpo.fallbacks = "default";
  // Haiku 5.5 aceita pensamento desligado (esforço até high): resposta curta e barata na checagem de foto.
  if (o.pensamento === "desligado" && modelo.startsWith("claude-haiku")) corpo.thinking = { type: "disabled" };
  return corpo;
}

/** Chama a Messages API. Devolve os dados da resposta ou uma FalhaIa. */
// deno-lint-ignore no-explicit-any
export async function chamarAnthropic(chave: string, o: OpcoesChamada): Promise<any | FalhaIa> {
  const controle = new AbortController();
  const relogio = setTimeout(() => controle.abort(), o.timeoutMs);
  const modelo = o.modelo || MODELO;
  const headers = cabecalhos(chave, COM_FALLBACK.has(modelo));
  const corpo = corpoAnthropic(o);
  let resp: Response;
  try {
    resp = await fetchIa(URL_API, {
      method: "POST",
      signal: controle.signal,
      headers,
      body: JSON.stringify(corpo),
    });
  } catch (e) {
    const tempo = e instanceof DOMException && e.name === "AbortError";
    return falha(504, tempo ? o.msgTempo : "Não foi possível falar com o serviço de IA.");
  } finally {
    clearTimeout(relogio);
  }

  if (!resp.ok) {
    const detalhe = await resp.text().catch(() => "");
    console.error("Anthropic", resp.status, detalhe.slice(0, 500), "| chave de:", origemChave, resp.status === 401 ? "| " + formatoChave(chave) : "");
    if (resp.status === 401 || resp.status === 403) {
      chaveCache = null; // chave trocada no cofre: lê de novo no próximo pedido
      return falha(500, "Chave da IA inválida ou expirada no servidor.");
    }
    if (resp.status === 402 && resp.headers.get("x-rv-orcamento") === "1") {
      // deno-lint-ignore no-explicit-any
      let j: any = null;
      try { j = JSON.parse(detalhe); } catch { j = null; }
      return falha(402, j?.error?.message ?? "Teto do mês da IA atingido: a IA volta no dia 1º.");
    }
    if (resp.status === 429) return falha(503, "Muitos pedidos à IA agora. Aguarde alguns segundos e tente de novo.");
    if (o.recusados.includes(resp.status)) return falha(502, o.msgRecusado);
    return falha(502, "Serviço de IA indisponível no momento. Tente de novo.");
  }
  const dados = await resp.json().catch(() => null);
  if (!dados) return falha(502, "Resposta da IA ilegível.");
  return dados;
}

// ---------------------------------------------------------------------------
// Message Batches API (50% de desconto; resultado em até 24 h, quase sempre em menos de 1 h). Usada pela revisão em
// lote do painel (painel-ia lote_enviar/lote_colher). Cada pedido leva o MESMO corpo da chamada síncrona.

export const URL_LOTES = "https://api.anthropic.com/v1/messages/batches";

export interface PedidoLote {
  /** Até 64 caracteres [A-Za-z0-9_-], único no lote. */
  custom_id: string;
  params: Record<string, unknown>;
}

export interface EstadoLote {
  id: string;
  processing_status: "in_progress" | "canceling" | "ended" | string;
  request_counts?: Record<string, number>;
  results_url?: string | null;
  created_at?: string;
  expires_at?: string;
}

/** Cria um lote. Devolve o estado (id) ou uma FalhaIa. */
export async function criarLote(chave: string, pedidos: PedidoLote[]): Promise<EstadoLote | FalhaIa> {
  if (!pedidos.length) return falha(400, "Lote vazio.");
  let resp: Response;
  try {
    resp = await fetchIa(URL_LOTES, {
      method: "POST",
      headers: cabecalhos(chave, false),
      body: JSON.stringify({ requests: pedidos }),
      signal: AbortSignal.timeout(60_000),
    });
  } catch {
    return falha(504, "Não foi possível falar com o serviço de IA (lote).");
  }
  if (!resp.ok) {
    const detalhe = await resp.text().catch(() => "");
    console.error("Anthropic lote", resp.status, detalhe.slice(0, 500), "| chave de:", origemChave);
    if (resp.status === 401 || resp.status === 403) chaveCache = null;
    return falha(502, `A IA não aceitou o lote (HTTP ${resp.status}).`);
  }
  const d = await resp.json().catch(() => null);
  if (!d || typeof d.id !== "string") return falha(502, "Resposta do lote ilegível.");
  return d as EstadoLote;
}

/** Estado atual do lote. */
export async function lerLote(chave: string, id: string): Promise<EstadoLote | FalhaIa> {
  let resp: Response;
  try {
    resp = await fetchIa(`${URL_LOTES}/${encodeURIComponent(id)}`, { headers: cabecalhos(chave, false), signal: AbortSignal.timeout(30_000) });
  } catch {
    return falha(504, "Não foi possível consultar o lote.");
  }
  if (!resp.ok) return falha(resp.status === 404 ? 404 : 502, `Lote ${id}: HTTP ${resp.status}.`);
  const d = await resp.json().catch(() => null);
  if (!d || typeof d.id !== "string") return falha(502, "Resposta do lote ilegível.");
  return d as EstadoLote;
}

export interface ResultadoLote {
  custom_id: string;
  // deno-lint-ignore no-explicit-any
  result: { type: "succeeded" | "errored" | "canceled" | "expired" | string; message?: any; error?: any };
}

/** Resultados (JSONL) de um lote encerrado. A ordem NÃO é a dos pedidos: use o custom_id. */
export async function resultadosLote(chave: string, lote: EstadoLote): Promise<ResultadoLote[] | FalhaIa> {
  const url = lote.results_url || `${URL_LOTES}/${encodeURIComponent(lote.id)}/results`;
  let resp: Response;
  try {
    resp = await fetchIa(url, { headers: cabecalhos(chave, false), signal: AbortSignal.timeout(90_000) });
  } catch {
    return falha(504, "Não foi possível baixar os resultados do lote.");
  }
  if (!resp.ok) return falha(502, `Resultados do lote ${lote.id}: HTTP ${resp.status}.`);
  const texto = await resp.text();
  const saida: ResultadoLote[] = [];
  for (const linha of texto.split("\n")) {
    const l = linha.trim();
    if (!l) continue;
    try {
      const r = JSON.parse(l);
      if (r && typeof r.custom_id === "string" && r.result) saida.push(r as ResultadoLote);
    } catch {
      console.error("Anthropic lote: linha ilegível", l.slice(0, 120));
    }
  }
  return saida;
}

/** 12 primeiros hex do SHA-256 do texto (assinatura curta dos prompts, para conferir a versão publicada). */
export async function sha256Curto(texto: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(texto));
  return [...new Uint8Array(d)].slice(0, 6).map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Junta os blocos de texto da resposta. */
// deno-lint-ignore no-explicit-any
export function textoBruto(dados: any): string {
  return (Array.isArray(dados?.content) ? dados.content : [])
    .filter((b: { type?: string }) => b?.type === "text")
    .map((b: { text?: string }) => b.text ?? "")
    .join("");
}
