// Memória da conversa da NOVA (20/12/2026). O servidor não guarda a conversa: devolve em `memoria` o que já foi
// encontrado (vistoria, código, endereço, agendamento, rescisão, imobiliária, vistoriador, último dia consultado), o portal
// guarda na aba e manda de volta no pedido seguinte. Assim "e ela?", "e a de ontem?", "corrige essa" e "manda pra
// imobiliária" sabem do que se trata. Funções puras (testadas em node). O que vem do navegador é conferido campo a campo.

export interface Memoria {
  vistoria_id?: string;
  codigo?: string;
  endereco?: string;
  agenda_id?: string;
  rescisao_id?: string;
  imobiliaria?: string;
  vistoriador?: string;
  dia?: string;
  ate?: string;
  /** Quantas vistorias/agendamentos a última busca achou (mais de 1 = perguntar qual, se a pessoa não disse). */
  achados?: number;
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const REGRAS: Record<keyof Memoria, (v: unknown) => unknown> = {
  vistoria_id: (v) => (typeof v === "string" && UUID.test(v) ? v : undefined),
  rescisao_id: (v) => (typeof v === "string" && UUID.test(v) ? v : undefined),
  agenda_id: (v) => (typeof v === "string" && /^[\w-]{6,60}$/.test(v) ? v : undefined),
  codigo: (v) => (typeof v === "string" && /^[A-Z]{2,8}-\d{4}-\d{3,6}$/.test(v) ? v : undefined),
  dia: (v) => (typeof v === "string" && /^\d{4}-\d{2}-\d{2}$/.test(v) ? v : undefined),
  ate: (v) => (typeof v === "string" && /^\d{4}-\d{2}-\d{2}$/.test(v) ? v : undefined),
  endereco: (v) => texto(v, 140),
  imobiliaria: (v) => texto(v, 80),
  vistoriador: (v) => texto(v, 80),
  achados: (v) => (typeof v === "number" && Number.isInteger(v) && v >= 0 && v < 10000 ? v : undefined),
};
function texto(v: unknown, n: number): string | undefined {
  if (typeof v !== "string") return undefined;
  // nada de e-mail nem sequência longa de dígitos (CPF, telefone) na memória
  const t = v.replace(/[\w.+-]+@[\w-]+\.[\w.]+/g, "").replace(/\b\d{3}\.?\d{3}\.?\d{3}-?\d{2}\b|\b\d{2}\.?\d{3}\.?\d{3}\/?\d{4}-?\d{2}\b|\(?\b\d{2}\)?\s?\d{4,5}-?\d{4}\b/g, "").replace(/[<>{}]/g, "").replace(/\s+/g, " ").trim().slice(0, n);
  return t || undefined;
}

/** Confere a memória que veio do navegador: só os campos conhecidos, no formato certo. */
export function limparMemoria(v: unknown): Memoria {
  const m: Memoria = {};
  if (!v || typeof v !== "object" || Array.isArray(v)) return m;
  for (const k of Object.keys(REGRAS) as (keyof Memoria)[]) {
    const x = REGRAS[k]((v as Record<string, unknown>)[k]);
    if (x !== undefined) (m as Record<string, unknown>)[k] = x;
  }
  return m;
}

/** Atualiza a memória com o que uma consulta ou proposta encontrou (lê o próprio texto que o sistema devolveu). */
export function capturar(mem: Memoria, nome: string, acao: { texto?: unknown; dia?: unknown; dados?: unknown }, resultado: string): Memoria {
  const m: Memoria = { ...mem };
  const r = String(resultado ?? "");
  const pega = (re: RegExp) => [...r.matchAll(re)].map((x) => x[1]);
  if (/^(Nenhum|Nenhuma|Busca muito curta|Falta|Não achei)/.test(r.trim())) return m;
  const vids = [...new Set(pega(/vistoria_id ([0-9a-f-]{36})/gi))];
  const ags = [...new Set(pega(/agenda_id (rv-[\w-]+|[\w-]{6,60})/g))];
  const rids = [...new Set(pega(/rescisao_id ([0-9a-f-]{36})/gi))];
  const cods = [...new Set(pega(/\b([A-Z]{2,8}-\d{4}-\d{3,6})\b/g))];
  if (["buscar_vistoria", "buscar_agendamento", "comparar_vistorias", "documentos_vistoria", "listar_vistorias"].includes(nome)) {
    if (vids.length) { m.vistoria_id = vids[0]; }
    if (ags.length) m.agenda_id = ags[0];
    if (cods.length) m.codigo = cods[0];
    const end = r.match(/^- (?:vistoria_id [0-9a-f-]{36} \| |agenda_id \S+ \| [^|]*\| [^|]*\| )?([^|\n]{6,140}?) \|/m)?.[1];
    if (end && !/^\d{2}\/\d{2}/.test(end)) m.endereco = texto(end, 140);
    const n = Math.max(vids.length, ags.length);
    if (n) m.achados = n;
  }
  if (nome === "buscar_rescisao" || nome === "listar_rescisoes") { if (rids.length) m.rescisao_id = rids[0]; }
  if (["vistorias_do_dia", "agenda_do_dia"].includes(nome)) {
    const de = r.match(/(\d{4}-\d{2}-\d{2})/)?.[1];
    if (de) { m.dia = de; const ate = r.match(/De \d{4}-\d{2}-\d{2} a (\d{4}-\d{2}-\d{2})/)?.[1]; if (ate) m.ate = ate; else delete m.ate; }
  }
  const vist = r.match(/Filtro: vistoriador ([^:|\n]{2,80})/)?.[1];
  if (vist) m.vistoriador = texto(vist, 80);
  const imobF = r.match(/Filtro: imobiliária ([^:|\n]{2,80})/)?.[1];
  if (imobF) m.imobiliaria = texto(imobF, 80);
  const nomeImob = r.match(/^Imobiliária ([^:\n]{2,80}):/m)?.[1];
  if (nomeImob) m.imobiliaria = texto(nomeImob, 80);
  return limparMemoria(m);
}

/** Texto curto que entra no contexto da IA. */
export function memoriaTexto(m: Memoria): string {
  const p: string[] = [];
  if (m.vistoria_id) p.push(`vistoria_id ${m.vistoria_id}`);
  if (m.codigo) p.push(`código ${m.codigo}`);
  if (m.endereco) p.push(`endereço ${m.endereco}`);
  if (m.agenda_id) p.push(`agenda_id ${m.agenda_id}`);
  if (m.rescisao_id) p.push(`rescisao_id ${m.rescisao_id}`);
  if (m.imobiliaria) p.push(`imobiliária ${m.imobiliaria}`);
  if (m.vistoriador) p.push(`vistoriador ${m.vistoriador}`);
  if (m.dia) p.push(m.ate ? `período consultado ${m.dia} a ${m.ate}` : `último dia consultado ${m.dia}`);
  if (m.achados && m.achados > 1) p.push(`a última busca achou ${m.achados} resultados (o primeiro é o mais recente)`);
  return p.join(" | ");
}
