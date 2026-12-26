// Fila da revisão em lote: quais linhas entram em cada chamada. Regras puras (sem banco), testadas em lote.test.ts.
//
// Por que existe (24/12/2026): a função tem 2 s de processamento por chamada. A rodada antiga preparava até 60 itens de
// uma vez, passava do limite, era cortada antes de gravar e recomeçava do zero 10 minutos depois: a fila não andava.
// Agora cada chamada pega poucas linhas, grava e chama a próxima. A linha pega fica marcada (pedido.pego_em) para duas
// chamadas nunca prepararem a mesma, e a que derruba a função repetidas vezes sai da fila como erro.

/** Itens preparados por chamada. */
export const LOTE_LINHAS_POR_VEZ = 8;
/** Marca de "sendo preparada" vencida: a chamada que pegou foi cortada. */
export const LOTE_PEGA_VALE_MS = 3 * 60_000;
/** Tentativas de uma linha antes de sair da fila como erro. */
export const LOTE_MAX_PEGAS = 3;

export interface LinhaFila {
  id: string;
  vistoria_id: string;
  item_id: string | null;
  // deno-lint-ignore no-explicit-any
  pedido: any;
}

export function pegadaAgora(l: LinhaFila, agora: number): boolean {
  const t = Date.parse(String(l.pedido?.pego_em ?? ""));
  return Number.isFinite(t) && agora - t < LOTE_PEGA_VALE_MS;
}

export const vezesPegada = (l: LinhaFila): number => Math.max(0, Number(l.pedido?.pegas) || 0);

/**
 * As linhas desta chamada, na ordem da fila:
 * - `ocupado`: outra chamada está preparando linhas agora; esta não começa.
 * - `desistir`: derrubaram a função LOTE_MAX_PEGAS vezes; saem como erro.
 * - `pegar`: até LOTE_LINHAS_POR_VEZ. A que já derrubou uma chamada vai sozinha. A revisão geral (item nulo) olha a
 *   vistoria inteira: também vai sozinha, e só quando a vistoria não tem item pendente no lote (`comItens`).
 */
export function escolherLinhas<T extends LinhaFila>(fila: T[], comItens: Set<string>, agora: number): { ocupado: boolean; desistir: T[]; pegar: T[] } {
  if (fila.some((l) => pegadaAgora(l, agora))) return { ocupado: true, desistir: [], pegar: [] };
  const desistir = fila.filter((l) => vezesPegada(l) >= LOTE_MAX_PEGAS);
  const resto = fila.filter((l) => vezesPegada(l) < LOTE_MAX_PEGAS && (l.item_id !== null || !comItens.has(l.vistoria_id)));
  const pegar: T[] = [];
  for (const l of resto) {
    const sozinha = l.item_id === null || vezesPegada(l) > 0;
    if (sozinha) {
      if (pegar.length) continue;
      return { ocupado: false, desistir, pegar: [l] };
    }
    pegar.push(l);
    if (pegar.length >= LOTE_LINHAS_POR_VEZ) break;
  }
  return { ocupado: false, desistir, pegar };
}
