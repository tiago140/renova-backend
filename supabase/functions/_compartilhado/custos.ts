// Custo da IA: política vigente (modo, modelos por rota, orçamento) e registro do custo de cada chamada.
// Usado por descrever-item, ler-laudo, nova-api (pelo núcleo empacotado) e painel-ia.
//
// - politicaIa(): lê public.rv_ia_politica() com a chave de serviço (cache de 30 s por instância). Diz o modo
//   EFETIVO: "economico" (padrão), "completo" ou "minimo" (orçamento do mês/dia estourado e nenhum gestor liberou).
//   Falhou a leitura? Usa o econômico (nunca o caro).
// - modeloPara(politica, rota): o modelo da rota no modo efetivo (rv_ajustes.ia_modelos); no mínimo, sempre Haiku.
// - registrarCusto(): grava em public.rv_ia_custos (rv_ia_registrar_custo calcula o custo pelo preço em
//   rv_ajustes.ia_precos). Só metadados: rota, modelo, tokens, tempo — nunca o texto nem a foto.
// Preços e câmbio ficam no banco (Ajustes → Custo da IA); nada de preço fixo aqui.

export type Origem = "app" | "painel" | "api";
export type Rota =
  | "corrigir" | "descrever" | "comparar" | "comparar_texto" | "ler_laudo"
  | "painel_texto" | "painel_foto" | "painel_critico" | "painel_geral"
  // Inteligência de dados (intel-dados): classificar os problemas dos itens de uma vistoria liberada (só texto)
  | "intel"
  // Conversa livre com a NOVA no portal (nova-conversa): só texto
  | "nova_conversa"
  // Segunda passada da conversa da NOVA (pergunta difícil, dúvida dela, consulta vazia ou com falha): mais raciocínio
  | "nova_conversa_dificil"
  // Inventário do ambiente (painel-ia): todas as fotos do ambiente em miniatura, lista o que aparece (vaso, box, tomadas,
  // eletrodomésticos…) para comparar com os itens e os textos. Na revisão (geral/automática) vai no modelo mais barato;
  // na correção por foto (completar_lote) o painel-ia usa o modelo da rota descrever_medio (Tiago, 20/12/2026: "esse custo
  // só é para existir na função correção por foto, a de texto continua na mais barata possível").
  | "painel_inventario"
  // Correção por foto no painel (completar_lote, "Descrever com IA") e texto proposto pela revisão para item sem texto:
  // capacidade máxima (Tiago, 20/12/2026: "No painel, ela precisa usar a capacidade máxima nesses casos").
  | "descrever_painel"
  // A mesma correção na faixa "médio" de complexidade (painel-ia › leitura.ts › complexidade), se voltar ao intermediário.
  | "descrever_medio"
  // Rescisão (leitura de documentos e texto), financeiro (nota fiscal) e fechamento do vistoriador (planilha em PDF e
  // conferência): chamavam a IA sem registrar o custo até 24/12/2026.
  | "rescisao_docs" | "rescisao_texto" | "financeiro" | "planilha_conciliar" | "planilha_pdf";
export type ModoIa = "economico" | "completo" | "minimo";

export const HAIKU = "claude-haiku-5-5";
export const SONNET = "claude-sonnet-5-5";
export const OPUS = "claude-opus-5-5";
export const MODELOS_PERMITIDOS = [HAIKU, SONNET, OPUS];

/** Padrão do modo econômico (o mesmo de rv_ajustes.ia_modelos.economico).
 * descrever: Haiku com até 4 fotos (~768 px, o app reduz); comparar_texto: o copiloto da saída SEM fotos (primeira
 * passada, só textos); comparar: com fotos (2+2 a ~768 px; 4+4 a 1024 px nos itens críticos). */
export const MODELOS_ECONOMICO: Record<Rota, string> = {
  corrigir: HAIKU,
  descrever: HAIKU,
  comparar: SONNET,
  comparar_texto: HAIKU,
  ler_laudo: SONNET,
  painel_texto: HAIKU,
  painel_foto: HAIKU,
  painel_critico: SONNET,
  painel_geral: HAIKU,
  intel: HAIKU,
  nova_conversa: SONNET,
  nova_conversa_dificil: OPUS,
  // faixa "complexo" (muita informação nas fotos, em qualquer cômodo, ou peça essencial sem item): o modelo mais forte
  // (Tiago, 20/12/2026). Muda só aqui: rv_ia_salvar_config (Ajustes → Custo da IA) não aceita esta rota em ia_modelos.
  descrever_painel: OPUS,
  // faixa "médio" se voltar ao intermediário (hoje o médio usa a rota "descrever") e o inventário da correção por foto
  // (painel-ia › inventarioAntesDaCorrecao); muda só aqui, como a de cima
  descrever_medio: SONNET,
  // revisão: o mais barato (Tiago, 20/12/2026, 13:24). A correção por foto troca pelo modelo de descrever_medio (painel-ia ›
  // inventarioAntesDaCorrecao). Muda aqui ou em rv_ajustes.ia_modelos.
  painel_inventario: HAIKU,
  // o modelo que essas funções já usavam (fixo no código delas)
  rescisao_docs: SONNET,
  rescisao_texto: SONNET,
  financeiro: SONNET,
  planilha_conciliar: SONNET,
  planilha_pdf: SONNET,
};

export interface Limiares {
  nitidez_min: number;
  brilho_min: number;
  brilho_max: number;
}

export interface Politica {
  modo: "economico" | "completo";
  modo_efetivo: ModoIa;
  /** Teto do mês atingido (28/11/2026): nenhuma chamada nova à IA (fetchIa recusa). */
  bloqueado: boolean;
  /** Cota do dia ou reserva dos últimos 10% atingida: revisões automáticas (lote, na hora) param; o manual segue. */
  automatico_pausado: boolean;
  motivo: string | null;
  modelos: Partial<Record<Rota, string>>;
  limiares: Limiares;
  orcamento: Record<string, unknown>;
}

const PADRAO: Politica = {
  modo: "economico",
  modo_efetivo: "economico",
  bloqueado: false,
  automatico_pausado: false,
  motivo: null,
  modelos: MODELOS_ECONOMICO,
  limiares: { nitidez_min: 12, brilho_min: 35, brilho_max: 240 },
  orcamento: {},
};

const VALIDADE_MS = 30_000;
let cache: { em: number; p: Politica } | null = null;

function servico(): { url: string; chave: string } | null {
  const url = Deno.env.get("SUPABASE_URL");
  const chave = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  return url && chave ? { url, chave } : null;
}

async function rpc(nome: string, corpo: unknown, timeoutMs = 4000): Promise<unknown> {
  const s = servico();
  if (!s) throw new Error("sem SUPABASE_URL/SERVICE_ROLE_KEY");
  const controle = new AbortController();
  const relogio = setTimeout(() => controle.abort(), timeoutMs);
  try {
    const r = await fetch(`${s.url}/rest/v1/rpc/${nome}`, {
      method: "POST",
      signal: controle.signal,
      headers: { apikey: s.chave, Authorization: `Bearer ${s.chave}`, "Content-Type": "application/json" },
      body: JSON.stringify(corpo ?? {}),
    });
    if (!r.ok) throw new Error(`${nome}: HTTP ${r.status} ${(await r.text().catch(() => "")).slice(0, 200)}`);
    return await r.json();
  } finally {
    clearTimeout(relogio);
  }
}

/** Política vigente (cache de 30 s). Nunca lança: na falha, o econômico. */
export async function politicaIa(atualizar = false): Promise<Politica> {
  if (!atualizar && cache && Date.now() - cache.em < VALIDADE_MS) return cache.p;
  try {
    // deno-lint-ignore no-explicit-any
    const v = (await rpc("rv_ia_politica", {})) as any;
    const efetivo = ["economico", "completo", "minimo"].includes(v?.modo_efetivo) ? v.modo_efetivo : "economico";
    const p: Politica = {
      modo: v?.modo === "completo" ? "completo" : "economico",
      modo_efetivo: efetivo,
      bloqueado: v?.bloqueado === true,
      automatico_pausado: v?.automatico_pausado === true,
      motivo: typeof v?.motivo === "string" ? v.motivo : null,
      modelos: { ...MODELOS_ECONOMICO, ...(v?.modelos && typeof v.modelos === "object" ? v.modelos : {}) },
      limiares: { ...PADRAO.limiares, ...(v?.limiares && typeof v.limiares === "object" ? v.limiares : {}) },
      orcamento: v?.orcamento && typeof v.orcamento === "object" ? v.orcamento : {},
    };
    cache = { em: Date.now(), p };
    return p;
  } catch (e) {
    console.error("custos: politica", e instanceof Error ? e.message : e);
    return cache?.p ?? PADRAO;
  }
}

/** Modelo da rota no modo efetivo. Mínimo = Haiku em tudo (sem IA nas fotos, decidido por quem chama). */
export function modeloPara(p: Politica, rota: Rota): string {
  if (p.modo_efetivo === "minimo") return HAIKU;
  const m = p.modelos[rota];
  return m && MODELOS_PERMITIDOS.includes(m) ? m : MODELOS_ECONOMICO[rota];
}

/** Tokens da resposta separados (entrada sem cache, saída, leitura e gravação do cache). */
// deno-lint-ignore no-explicit-any
export function tokensDe(dados: any) {
  const u = dados?.usage ?? {};
  const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
  return {
    entrada: n(u.input_tokens),
    saida: n(u.output_tokens),
    cache_leitura: n(u.cache_read_input_tokens),
    cache_escrita: n(u.cache_creation_input_tokens),
  };
}

export interface RegistroCusto {
  origem: Origem;
  rota: Rota;
  modelo: string;
  modo: ModoIa;
  // deno-lint-ignore no-explicit-any
  dados: any; // resposta da Messages API (usa usage e model)
  nivel?: number | null;
  vistoriaId?: string | null;
  itemId?: string | null;
  ms?: number;
  /** Veio pela Message Batches API (50% de desconto; rv_ajustes.ia_precos.lote_desconto). */
  lote?: boolean;
}

/** Grava o custo da chamada (não lança; só registra no log se falhar). Devolve o custo em R$ (ou null). */
export async function registrarCusto(r: RegistroCusto): Promise<number | null> {
  try {
    const t = tokensDe(r.dados);
    const modelo = typeof r.dados?.model === "string" && r.dados.model ? r.dados.model : r.modelo;
    const v = (await rpc("rv_ia_registrar_custo", {
      p: {
        origem: r.origem, rota: r.rota, modelo, modo: r.modo, nivel: r.nivel ?? null,
        entrada: t.entrada, saida: t.saida, cache_leitura: t.cache_leitura, cache_escrita: t.cache_escrita,
        vistoria_id: r.vistoriaId ?? null, item_id: r.itemId ?? null, ms: r.ms != null ? Math.round(r.ms) : null,
        lote: r.lote === true,
      },
    })) as { custo_brl?: unknown } | null;
    const brl = Number(v?.custo_brl);
    return Number.isFinite(brl) ? brl : null;
  } catch (e) {
    console.error("custos: registrar", e instanceof Error ? e.message : e);
    return null;
  }
}

/** Registra a chamada feita com modelo fixo (rescisão, financeiro, planilha). Antes de interpretar o texto: resposta fora do
 *  formato também foi paga. Nunca lança. */
export async function registrarChamada(rota: Rota, dados: RegistroCusto["dados"], inicio: number): Promise<void> {
  try {
    await registrarCusto({ origem: "painel", rota, modelo: MODELOS_ECONOMICO[rota], modo: (await politicaIa()).modo_efetivo, dados, ms: Date.now() - inicio });
  } catch (e) {
    console.error("custos: chamada", rota, e instanceof Error ? e.message : e);
  }
}

/** SHA-256 em hex (chaves de cache). */
export async function sha256Hex(texto: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(texto));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// ---------------------------------------------------------------------------
// Cache da comparação (Revisão da Nova ao concluir a SAÍDA): o app manda a chave (SHA-256 dos textos, ids das fotos e
// decisão do item); o mesmo item, sem nada mudado, não é pago de novo nem que o celular perca o cache local.
// Tabela rv_ia_comparar_cache (ia_custos_2.sql). Só o app (origem "app") usa; a API pública não manda chave.

/** Resposta já paga para esta chave (ou null). Nunca lança. */
export async function lerCacheComparar(chave: string): Promise<{ modelo: string; resposta: Record<string, unknown> } | null> {
  try {
    const v = (await rpc("rv_ia_comparar_cache_ler", { p_chave: chave })) as { modelo?: unknown; resposta?: unknown } | null;
    if (!v || typeof v !== "object" || !v.resposta || typeof v.resposta !== "object") return null;
    return { modelo: typeof v.modelo === "string" ? v.modelo : "", resposta: v.resposta as Record<string, unknown> };
  } catch (e) {
    console.error("custos: cache comparar ler", e instanceof Error ? e.message : e);
    return null;
  }
}

/** Guarda a resposta para a chave (não lança). */
export async function gravarCacheComparar(chave: string, modelo: string, resposta: Record<string, unknown>): Promise<void> {
  try {
    await rpc("rv_ia_comparar_cache_gravar", { p_chave: chave, p_modelo: modelo, p_resposta: resposta });
  } catch (e) {
    console.error("custos: cache comparar gravar", e instanceof Error ? e.message : e);
  }
}
