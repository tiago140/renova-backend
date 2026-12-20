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

// ---------------------------------------------------------------------------------------------------------------------
// Escolha por ângulo (Tiago, 20/12/2026: "use mais fotos, e ângulos não fica melhor?"). As fotos que vão em tamanho
// médio são escolhidas para cobrir ângulos e partes DIFERENTES do item, sem repetir quase a mesma foto:
//   1) quase-duplicatas saem: mesmo sha256, ou hash perceptual (dHash de 64 bits das miniaturas) com até
//      LIMIAR_DUPLICATA bits diferentes. Sem hash, só o sha conta: a hora sozinha não serve (numa vistoria real de 12/2026,
//      metade das fotos seguidas tinha 1 a 2 s de diferença e eram partes diferentes do item).
//      Do grupo de repetidas fica uma: a marcada pelo vistoriador, senão a mais nítida, senão a primeira.
//   2) ordem de escolha: fotos com marcação do vistoriador (até metade), as fotos em X (Canto 1 a 4, a visão geral do
//      ambiente), a primeira foto do item (em geral a visão geral do item) e, depois, sempre a foto MAIS DIFERENTE das
//      já escolhidas (amostragem pelo ponto mais distante): diferença de imagem (hash), de momento (hora da foto) e de
//      posição na lista. Assim os detalhes e cantos do item entram antes de outra foto da mesma parte.
// Puro (sem rede, sem banco): testado em amostra.test.ts.

export interface FotoAngulo {
  /** sha256 do arquivo (duplicata exata); "" quando não há. */
  sha?: string;
  /** dHash de 64 bits em hex (16 caracteres) da miniatura; null quando não deu para calcular. */
  hash?: string | null;
  /** Hora da foto em ms (Date.getTime); null quando não há. */
  hora?: number | null;
  marcada?: boolean;
  /** Rótulo da foto em X ("canto 1" a "canto 4"), quando for. */
  canto?: string;
  nitidez?: number | null;
  brilho?: number | null;
}

/** Bits diferentes (de 64) até os quais duas fotos contam como a mesma foto (dHash). */
export const LIMIAR_DUPLICATA = 10;

/** Distância de Hamming entre dois dHash em hex (0 a 64); null se faltar um deles ou o formato for outro. */
export function distanciaHash(a: string | null | undefined, b: string | null | undefined): number | null {
  if (!a || !b || a.length !== 16 || b.length !== 16) return null;
  let d = 0;
  for (let i = 0; i < 16; i += 4) {
    let x = parseInt(a.slice(i, i + 4), 16) ^ parseInt(b.slice(i, i + 4), 16);
    if (Number.isNaN(x)) return null;
    while (x) { d += x & 1; x >>= 1; }
  }
  return d;
}

/**
 * dHash de 64 bits de uma imagem RGBA (largura × altura × 4 bytes): a imagem vira 9 × 8 tons de cinza (média de cada
 * célula, não o pixel mais próximo) e cada bit diz se a célula é mais clara que a vizinha da direita. Fotos quase
 * iguais (mesmo enquadramento, luz um pouco diferente, recompressão) ficam a poucos bits; ângulos diferentes, longe.
 */
export function dhashRgba(rgba: ArrayLike<number>, largura: number, altura: number): string | null {
  if (largura < 9 || altura < 8 || rgba.length < largura * altura * 4) return null;
  const soma = new Float64Array(72), cont = new Float64Array(72);
  // amostra em passos (no máximo ~120 × 120 pontos): basta para a média das células e custa pouco processamento
  const passoX = Math.max(1, Math.floor(largura / 120)), passoY = Math.max(1, Math.floor(altura / 120));
  for (let y = 0; y < altura; y += passoY) {
    const cy = Math.min(7, Math.floor((y * 8) / altura));
    for (let x = 0; x < largura; x += passoX) {
      const cx = Math.min(8, Math.floor((x * 9) / largura));
      const p = (y * largura + x) * 4;
      soma[cy * 9 + cx] += 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
      cont[cy * 9 + cx]++;
    }
  }
  let hex = "";
  for (let y = 0; y < 8; y++) {
    let nib = 0;
    for (let x = 0; x < 8; x++) {
      const a = soma[y * 9 + x] / (cont[y * 9 + x] || 1), b = soma[y * 9 + x + 1] / (cont[y * 9 + x + 1] || 1);
      nib = (nib << 1) | (a > b ? 1 : 0);
      if (x === 3 || x === 7) { hex += nib.toString(16); nib = 0; }
    }
  }
  return hex;
}

const ehCanto = (f: FotoAngulo) => !!f.canto && /^canto\s*[1-4]$/i.test(f.canto.trim());

/** As duas fotos são quase a mesma foto? */
function repetidas(a: FotoAngulo, b: FotoAngulo): boolean {
  if (a.sha && b.sha && a.sha === b.sha) return true;
  if (ehCanto(a) && ehCanto(b) && a.canto!.trim().toLowerCase() !== b.canto!.trim().toLowerCase()) return false; // cantos diferentes nunca
  const h = distanciaHash(a.hash, b.hash);
  return h != null && h <= LIMIAR_DUPLICATA;
}

/** Diferença entre duas fotos (0 a 1): imagem, momento e posição na lista. */
function diferenca(a: FotoAngulo, ia: number, b: FotoAngulo, ib: number, total: number): number {
  const dOrdem = total > 1 ? Math.abs(ia - ib) / (total - 1) : 0;
  const dHora = a.hora != null && b.hora != null ? Math.min(1, Math.abs(a.hora - b.hora) / 90_000) : dOrdem;
  const h = distanciaHash(a.hash, b.hash);
  if (h == null) return 0.6 * dHora + 0.4 * dOrdem;
  return 0.6 * Math.min(1, h / 32) + 0.25 * dHora + 0.15 * dOrdem;
}

export interface EscolhaAngulos {
  /** Índices (crescentes) das fotos escolhidas para ir em tamanho médio. */
  escolhidas: number[];
  /** Índice da foto → índice da foto que ficou no lugar dela (quase-duplicata). */
  repetidas: Map<number, number>;
}

/**
 * Até `n` fotos de `fotos` (na ordem do item), cobrindo ângulos e partes diferentes. Ver o critério no topo da seção.
 * Sem hash, sem hora e sem marcações, sai um espalhamento pela lista (a primeira, a última, o meio, os quartos…).
 */
export function escolherPorAngulo(fotos: readonly FotoAngulo[], n: number): EscolhaAngulos {
  const total = fotos.length;
  const rep = new Map<number, number>();
  if (n <= 0 || !total) return { escolhidas: [], repetidas: rep };
  // 1) grupos de repetidas (união das duplas), com a melhor foto de cada grupo no lugar das outras
  const pai = fotos.map((_f, i) => i);
  const raiz = (i: number): number => (pai[i] === i ? i : (pai[i] = raiz(pai[i])));
  for (let i = 0; i < total; i++) for (let j = i + 1; j < total; j++) if (repetidas(fotos[i], fotos[j])) pai[raiz(j)] = raiz(i);
  const grupos = new Map<number, number[]>();
  for (let i = 0; i < total; i++) grupos.set(raiz(i), [...(grupos.get(raiz(i)) ?? []), i]);
  const melhor = (g: number[]) => g.slice().sort((x, y) =>
    Number(!!fotos[y].marcada) - Number(!!fotos[x].marcada) || (fotos[y].nitidez ?? -1) - (fotos[x].nitidez ?? -1) || x - y)[0];
  const distintas: number[] = [];
  for (const g of grupos.values()) {
    const m = melhor(g);
    distintas.push(m);
    for (const i of g) if (i !== m) rep.set(i, m);
  }
  distintas.sort((a, b) => a - b);
  if (distintas.length <= n) return { escolhidas: distintas, repetidas: rep };
  // 2) marcadas, cantos e a primeira; depois a mais diferente das já escolhidas
  const escolhidas: number[] = [];
  const pega = (i: number) => { if (!escolhidas.includes(i) && escolhidas.length < n) escolhidas.push(i); };
  const limiteMarcadas = Math.max(1, Math.floor(n / 2));
  for (const i of distintas) if (fotos[i].marcada && escolhidas.length < limiteMarcadas) pega(i);
  const cantosVistos = new Set<string>();
  for (const i of distintas) {
    if (!ehCanto(fotos[i])) continue;
    const c = fotos[i].canto!.trim().toLowerCase();
    if (cantosVistos.has(c)) continue;
    cantosVistos.add(c);
    if (escolhidas.length < Math.max(limiteMarcadas, Math.ceil(n * 0.75))) pega(i);
  }
  pega(distintas[0]);
  if (escolhidas.length < n && escolhidas.length === 1 && !fotos[escolhidas[0]].marcada && !ehCanto(fotos[escolhidas[0]])) {
    pega(distintas[distintas.length - 1]); // sem nenhuma pista: a primeira e a última, como o espalhamento
  }
  const menorDist = new Map<number, number>();
  for (const i of distintas) menorDist.set(i, Math.min(...escolhidas.map((e) => diferenca(fotos[i], i, fotos[e], e, total))));
  while (escolhidas.length < n) {
    let alvo = -1, maior = -1;
    for (const i of distintas) {
      if (escolhidas.includes(i)) continue;
      const d = menorDist.get(i)!;
      // empate (diferença igual): a mais nítida; depois a mais perto do meio do maior vão (posição)
      if (d > maior + 1e-9 || (Math.abs(d - maior) <= 1e-9 && (fotos[i].nitidez ?? -1) > (fotos[alvo]?.nitidez ?? -1))) { maior = d; alvo = i; }
    }
    if (alvo < 0) break;
    escolhidas.push(alvo);
    for (const i of distintas) menorDist.set(i, Math.min(menorDist.get(i)!, diferenca(fotos[i], i, fotos[alvo], alvo, total)));
  }
  return { escolhidas: escolhidas.sort((a, b) => a - b), repetidas: rep };
}
