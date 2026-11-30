import { type CoresPintura, coresDoAgendamento, notaDeTintas } from "./cores.ts";
// Padrão de escrita da imobiliária (padrao_escrita_imob.sql): texto que vai junto do pedido à IA quando a vistoria é
// de uma imobiliária com jeito próprio de escrever (ex.: Miguel Imóveis, na entrada). Sem texto = padrão Renova.
// Vai na MENSAGEM (não no system), para o system continuar no cache da Anthropic.

const guardado = new Map<string, { em: number; texto: string }>();
const VALIDADE_MS = 5 * 60 * 1000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Texto do padrão da imobiliária para a vistoria/agendamento e o tipo; "" quando não há (ou se a leitura falhar). */
export async function padraoEscritaImob(ref: { vistoriaId?: string | null; agendaId?: string | null }, tipo: string): Promise<string> {
  const url = Deno.env.get("SUPABASE_URL");
  const chave = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const vistoria = ref.vistoriaId && UUID.test(ref.vistoriaId) ? ref.vistoriaId : null;
  const agenda = (ref.agendaId ?? "").trim().slice(0, 80) || null;
  if (!url || !chave || (!vistoria && !agenda)) return "";
  const k = `${vistoria ?? ""}|${agenda ?? ""}|${tipo}`;
  const g = guardado.get(k);
  if (g && Date.now() - g.em < VALIDADE_MS) return g.texto;
  let texto = "";
  try {
    const r = await fetch(`${url}/rest/v1/rpc/rv_padrao_escrita_de`, {
      method: "POST",
      signal: AbortSignal.timeout(3000),
      headers: { apikey: chave, Authorization: `Bearer ${chave}`, "Content-Type": "application/json" },
      body: JSON.stringify({ p_vistoria: vistoria, p_agenda: agenda, p_tipo: tipo }),
    });
    if (r.ok) {
      const j = await r.json();
      if (typeof j === "string") texto = j.trim();
    }
  } catch {
    // banco fora ou função ainda não criada: segue no padrão Renova
  }
  if (guardado.size > 500) guardado.clear();
  guardado.set(k, { em: Date.now(), texto });
  return texto;
}

/** Cores do locador de um agendamento (caixa "Cores da pintura" + observação, com a nota de tintas em formato livre).
 *  Para a correção feita no app, que só conhece o agendamento. Guarda por 5 min; sem acesso devolve null. */
const coresGuardadas = new Map<string, { em: number; cores: CoresPintura | null }>();
export async function coresLocadorDaAgenda(agendaId: string | null | undefined): Promise<CoresPintura | null> {
  const url = Deno.env.get("SUPABASE_URL");
  const chave = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const agenda = (agendaId ?? "").trim().slice(0, 80);
  if (!url || !chave || !agenda) return null;
  const g = coresGuardadas.get(agenda);
  if (g && Date.now() - g.em < 5 * 60_000) return g.cores;
  let cores: CoresPintura | null = null;
  try {
    const r = await fetch(`${url}/rest/v1/portal_agenda?id=eq.${encodeURIComponent(agenda)}&select=cores_pintura,obs&limit=1`, {
      headers: { apikey: chave, Authorization: `Bearer ${chave}` },
    });
    if (r.ok) {
      const linha = (await r.json())?.[0];
      if (linha) {
        const c = coresDoAgendamento(linha.cores_pintura, linha.obs);
        const nota = notaDeTintas(linha.obs);
        cores = nota ? { ...c, nota } : c;
        if (!Object.keys(cores).length) cores = null;
      }
    }
  } catch { cores = null; }
  coresGuardadas.set(agenda, { em: Date.now(), cores });
  return cores;
}

/** Troca garantida de termo (Tiago, 30/11/2026): quando o padrão da imobiliária ou da região diz "pintura usada"
 *  (Piracicaba, Miguel), "pintura velha" no texto final vira "pintura usada", mesmo que a IA tenha deixado passar.
 *  Mantém o plural e a caixa ("PINTURA VELHA" → "PINTURA USADA"; "pintura acrílica velha" → "pintura acrílica usada"). */
export function termosDoPadrao(padrao: string, texto: string): string {
  if (!texto || !/pintura usada/i.test(padrao ?? "")) return texto;
  return texto.replace(/\b(pinturas?(?:\s+(?!velh)[a-zà-ú]+){0,2}\s+)(velha)(s?)\b/gi, (_m: string, antes: string, v: string, s: string) => {
    const usada = v === v.toUpperCase() ? "USADA" : v[0] === "V" ? "Usada" : "usada";
    return `${antes}${usada}${s}`;
  });
}

/** Bloco que entra na mensagem do pedido. "" sem padrão. */
export function blocoPadraoImob(texto: string): string {
  const t = (texto ?? "").trim();
  if (!t) return "";
  return [
    "PADRÃO DE ESCRITA DA IMOBILIÁRIA (este laudo é de uma imobiliária com padrão próprio):",
    "<padrao_imobiliaria>",
    t,
    "</padrao_imobiliaria>",
    "Como aplicar: escreva o texto final NESTE padrão. Ele vale MAIS que a forma do padrão Renova (ordem da frase, vocabulário, termos de estado, cores, pontuação, uso de parênteses) e mais que as trocas obrigatórias de termos da seção 3: os termos deste padrão estão certos e NÃO devem ser trocados pelos termos Renova nem apontados como fora do padrão.",
    "O que NÃO muda: os limites de fato. Não invente o que o vistoriador não disse nem o que não está nos campos, na ficha ou nas fotos; não remova defeito, dano, quantidade nem reparo. Se faltar um dado que o padrão pede (por exemplo a cor), monte a frase sem ele e avise a falta.",
  ].join("\n");
}
