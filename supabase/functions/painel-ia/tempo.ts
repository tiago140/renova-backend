// Tempo da revisão "agora" e faixa da conferência das fotos do item crítico (Tiago, 20/12/2026, itens 13 e 5).
//
// Item 13 ("otimize agora"): na revisão "agora", o item SEM TEXTO esperava o texto proposto pelas fotos, que passa pelo
// seletor de complexidade e pode ir ao modelo forte (rv_ia_custos, 3 dias até 20/12/2026: média 52 s, p90 77 s, máx.
// 95 s por pedido). Agora:
//   - adiaTextoVazio: a primeira passada do item sem texto não chama a IA; grava na hora o apontamento ACHADO_TEXTO_ADIADO
//     (sem_texto, alta: segura a liberação enquanto o texto não vem) e o texto é escrito numa segunda execução, depois
//     dos outros itens da rodada (ou na rodada seguinte). A fila é o próprio apontamento aberto com
//     evidencia.texto_adiado = true (rv_ia_achados): sem tabela nova.
//   - podeComecarTextoAdiado: o texto adiado só começa se der tempo de terminar antes do limite da função.
//   - novaTentativa: timeouts por chamada mais curtos (medidos) e uma nova tentativa curta quando a IA não responde a
//     tempo ou está sobrecarregada (504/503), se ainda couber no prazo da função.
//
// Item 5 ("se tiver fácil mais barato, se tiver difícil tudo que tem para descrever"): a conferência das fotos do item
// crítico (nível 3, rota painel_critico) usa a faixa de complexidade do item (leitura.ts › complexidade):
//   simples → o modelo mais barato (o do nível 2), sem pensamento; médio → o intermediário, como antes; complexo → o mais
//   forte, descrevendo no "motivo" tudo o que a foto mostra. Acima de 60% do teto da vistoria (politicaDaVistoria aperta),
//   o complexo não sobe: fica no modelo que a política deixou para a rota (limites de orçamento mantidos).
// Puro (sem rede, sem banco): testado em tempo.test.ts.

import type { Faixa } from "./leitura.ts";

// ---------------------------------------------------------------------------------------------------------------------
// Timeouts por chamada (rv_ia_custos, 14 dias até 20/12/2026, chamadas fora do lote): nível 2 máx. 9,1 s (p90 1,9 s);
// nível 3 máx. 7,9 s (p90 2,4 s); texto máx. 37 s (p90 21 s). Antes: 30 s, 60 s e 60 s, sem nova tentativa.

export const TEMPOS = {
  foto: { ms: 15_000, novaMs: 8_000 },
  critico: { ms: 25_000, novaMs: 12_000 },
  /** complexo: o modelo forte pensa mais e escreve mais; sem nova tentativa (não paga duas vezes o forte) */
  criticoForte: { ms: 45_000, novaMs: 0 },
  texto: { ms: 45_000, novaMs: 20_000 },
  /** texto proposto pelas fotos no modelo forte: sem nova tentativa no forte; se estourar, nova passada no econômico */
  propostoForte: { ms: 90_000, novaMs: 0 },
  propostoEconomico: { novaMs: 45_000 },
};

/** Status (já traduzidos por chamarAnthropic) que valem uma nova tentativa: 504 = não respondeu a tempo / sem conexão;
 *  503 = muitos pedidos (429). Recusa, formato e chave não repetem. */
export const STATUS_NOVA_TENTATIVA = [503, 504];

/** Repete a chamada? Só com nova tentativa configurada, status repetível e se a nova tentativa cabe no prazo. */
export function novaTentativa(status: number, novaMs: number, agora: number, prazo: number): boolean {
  return novaMs > 0 && STATUS_NOVA_TENTATIVA.includes(status) && agora + novaMs <= prazo;
}

// ---------------------------------------------------------------------------------------------------------------------
// Texto do item vazio adiado

/** Marca do apontamento que segura o lugar do texto adiado (evidencia.texto_adiado). */
export const MARCA_TEXTO_ADIADO = "texto_adiado";

export interface EntradaAdiar {
  /** o texto proposto pelas fotos está ligado (TEXTO_PROPOSTO.ligado) */
  ligado: boolean;
  textoAtual: string;
  /** saída ou revistoria: não propõe texto */
  comparar: boolean;
  /** modo efetivo da IA (no mínimo não há texto proposto) */
  modo: string;
  fotos: number;
  /** modo lote: o lote já não espera ninguém (não adia) */
  lote: boolean;
}

/** A primeira passada deste item deve sair na hora, sem esperar o texto proposto? */
export function adiaTextoVazio(e: EntradaAdiar): boolean {
  return e.ligado && !e.lote && !e.comparar && e.modo !== "minimo" && e.fotos > 0 && !e.textoAtual.trim();
}

/** Apontamento gravado na primeira passada (substituído quando o texto chega: rv_ia_gravar troca os abertos do item). */
export function achadoTextoAdiado(rotulo: string, fotos: number): {
  origem: "ia"; tipo: "sem_texto"; gravidade: "alta"; descricao: string; evidencia: Record<string, unknown>;
} {
  return {
    origem: "ia", tipo: "sem_texto", gravidade: "alta",
    descricao: `${rotulo}: item sem texto. A IA está escrevendo o texto ${fotos === 1 ? "pela foto" : `pelas ${fotos} fotos`} e ele entra em seguida; ` +
      "se não aparecer, descreva à mão.",
    evidencia: { [MARCA_TEXTO_ADIADO]: true, fotos },
  };
}

/** Itens com texto adiado à espera (apontamentos abertos com a marca), sem repetir. */
export function itensComTextoAdiado(achados: { item_id?: unknown; evidencia?: unknown }[]): string[] {
  const out: string[] = [];
  for (const a of achados) {
    const ev = a?.evidencia as Record<string, unknown> | null | undefined;
    const id = typeof a?.item_id === "string" ? a.item_id : "";
    if (id && ev && ev[MARCA_TEXTO_ADIADO] === true && !out.includes(id)) out.push(id);
  }
  return out;
}

/** Dá para começar um texto adiado agora e terminar antes do limite da função (com folga)? */
export function podeComecarTextoAdiado(inicio: number, agora: number, limiteMs: number, pedidoMs: number, folgaMs = 10_000): boolean {
  return agora - inicio + pedidoMs + folgaMs <= limiteMs;
}

// ---------------------------------------------------------------------------------------------------------------------
// Conferência das fotos do item crítico pela faixa

/** Rota cujo modelo a conferência usa (o custo continua registrado na rota painel_critico). */
export type RotaModeloCritico = "painel_foto" | "painel_critico" | "descrever_painel";

export interface ConfigCritico {
  faixa: Faixa;
  rotaModelo: RotaModeloCritico;
  esforco: "low" | "medium" | "high";
  pensamento?: "desligado";
  maxTokens: number;
  timeoutMs: number;
  novaMs: number;
  /** entra na chave do cache do veredito (outro modelo = outra resposta); vazio no médio, para reaproveitar o cache de antes */
  sufixoChave: string;
  /** instrução extra do pedido (complexo: descrever tudo) */
  instrucao: string;
}

export const INSTRUCAO_CRITICO_COMPLEXO = "ITEM COM MUITA INFORMAÇÃO: olhe a foto inteira (primeiro plano, fundo, cantos) e, no \"motivo\", " +
  "descreva TUDO o que ela mostra de dano, trinca, fissura, umidade, mofo, desgaste, sujeira impregnada, peça faltando, solta ou quebrada e de " +
  "alteração em relação à entrada, cada um com o local (até 400 caracteres). Com a foto sem nada disso, \"ok\" e motivo curto.";

/**
 * Configuração do nível 3 pela faixa do item. `completo`: modo completo da política (o médio pensa mais, como antes).
 * `apertado`: a vistoria passou de 60% do teto (politicaDaVistoria) — o complexo não sobe para o modelo forte.
 */
export function configCritico(faixa: Faixa | null, completo: boolean, apertado: boolean): ConfigCritico {
  const f: Faixa = faixa ?? "medio";
  if (f === "simples") {
    return { faixa: f, rotaModelo: "painel_foto", esforco: "low", pensamento: "desligado", maxTokens: 600,
             timeoutMs: TEMPOS.critico.ms, novaMs: TEMPOS.critico.novaMs, sufixoChave: "|faixa:simples", instrucao: "" };
  }
  if (f === "complexo" && !apertado) {
    return { faixa: f, rotaModelo: "descrever_painel", esforco: "medium", maxTokens: 3000,
             timeoutMs: TEMPOS.criticoForte.ms, novaMs: TEMPOS.criticoForte.novaMs, sufixoChave: "|faixa:complexo",
             instrucao: INSTRUCAO_CRITICO_COMPLEXO };
  }
  // médio (e complexo com a vistoria apertada): o intermediário da rota, como antes
  return { faixa: f, rotaModelo: "painel_critico", esforco: completo ? "medium" : "low", maxTokens: 1500,
           timeoutMs: TEMPOS.critico.ms, novaMs: TEMPOS.critico.novaMs, sufixoChave: "", instrucao: "" };
}
