// Cobertura das fotos (Tiago, 19/12/2026: a revisão olhava só as primeiras fotos de cada item; itens com 30 ou mais
// fotos ficavam quase sem conferência). Escolhe fotos espalhadas pela lista inteira, em vez das primeiras.
// Puro (sem rede, sem banco): testado em amostra.test.ts.

/**
 * Índices (em ordem crescente) de até `n` elementos de `lista`, espalhados do começo ao fim.
 * - Lista com `n` ou menos: todos os índices.
 * - `prioridade` (opcional): elementos marcados entram primeiro (ex.: foto com marcação do vistoriador), até metade de `n`.
 * - O resto é escolhido em passos iguais, sempre com a primeira e a última foto.
 */
export function amostraEspalhada<T>(lista: readonly T[], n: number, prioridade?: (x: T) => boolean): number[] {
  const total = lista.length;
  if (n <= 0 || !total) return [];
  if (total <= n) return lista.map((_x, i) => i);
  const escolhidos = new Set<number>();
  if (prioridade) {
    const limite = Math.max(1, Math.floor(n / 2));
    for (let i = 0; i < total && escolhidos.size < limite; i++) if (prioridade(lista[i])) escolhidos.add(i);
  }
  const faltam = n - escolhidos.size;
  if (faltam > 0) {
    // passos iguais entre 0 e total-1; se cair num já escolhido, anda para o vizinho livre mais perto
    const passos = faltam === 1 ? [0] : Array.from({ length: faltam }, (_x, k) => Math.round((k * (total - 1)) / (faltam - 1)));
    for (const alvo of passos) {
      if (!escolhidos.has(alvo)) { escolhidos.add(alvo); continue; }
      for (let d = 1; d < total; d++) {
        if (alvo + d < total && !escolhidos.has(alvo + d)) { escolhidos.add(alvo + d); break; }
        if (alvo - d >= 0 && !escolhidos.has(alvo - d)) { escolhidos.add(alvo - d); break; }
      }
    }
  }
  return [...escolhidos].sort((a, b) => a - b).slice(0, n);
}
