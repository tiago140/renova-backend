// Padrão Renova da IA do laudo (núcleo compartilhado): prompts, esquemas, validação e
// normalização dos modos "descrever", "corrigir" e "comparar". Saiu de descrever-item/index.ts
// (v8) sem mudar uma vírgula dos prompts — o cache da Anthropic continua valendo.
// Usado por:
//  - descrever-item (app, com login; mesmo pedido e mesma resposta de antes);
//  - nova-api (API pública com chave; formato público próprio, ver docs/API_NOVA.md).
// Nada aqui grava o conteúdo dos pedidos (texto, fotos): só loga o uso (tokens, tempo).

import { tipoSemReparoNoTexto, tirarReparoDaEntrada } from "./sem_reparo_entrada.ts";
import { blocoPadraoImob, termosDoPadrao } from "./padrao_imob.ts";
import { chamarAnthropic, ehFalha, falha, type FalhaIa, MODELO, sha256Curto, textoBruto, type Uso, usoDe } from "./anthropic.ts";
import { gravarCacheComparar, HAIKU, lerCacheComparar, modeloPara, type Origem, politicaIa, registrarCusto, type Rota, sha256Hex } from "./custos.ts";

export { MODELO };
export const TIMEOUT_MS = 50_000;
// Comparar pode mandar até 8 fotos (4 + 4 nos itens críticos) e raciocina mais: mais folga.
export const TIMEOUT_COMPARAR_MS = 80_000;
// Esforço por modo: descrever é curto e direto ("low", mais rápido); corrigir
// precisa conferir fato por fato que nada se perdeu ("medium").
// Descrever com esforço médio (Tiago, 28/11/2026): a IA precisa varrer a foto inteira e não deixar nada de fora.
export const ESFORCO: Record<Modo, "low" | "medium"> = { descrever: "medium", corrigir: "medium" };

export const MAX_FOTOS = 8;
export const MAX_FOTO_B64 = 1_500_000; // ~1,5 MB em base64 por foto
export const MAX_CAMPO = 2000;
export const MAX_TEXTO = 6000; // texto a corrigir pode ser maior que os outros campos
export const MAX_FICHA = 6000; // ficha serializada em JSON
export const MAX_CAMPOS_ESPERADOS = 40;
export const MAX_ROTULO = 80;
export const MAX_LEGENDA = 200;

export { CERTEZAS, MOTIVOS, REPAROS_PERMITIDOS, SYSTEM, TERMOS_OFICIAIS, TIPOS_ALTERACAO, TIPOS_VISTORIA, type TipoVistoria } from "./padrao.ts";
import { CERTEZAS, MOTIVOS, REPAROS_PERMITIDOS, SYSTEM, TERMOS_OFICIAIS, TIPOS_ALTERACAO, TIPOS_VISTORIA, type TipoVistoria } from "./padrao.ts";
import { pendenciasEstado } from "./estado_item.ts";

// Um esquema só para os dois modos: também fica estável entre pedidos.
export const ESQUEMA = {
  type: "object",
  properties: {
    texto: { type: "string" },
    alteracoes: {
      type: "array",
      items: {
        type: "object",
        properties: {
          de: { type: "string" },
          para: { type: "string" },
          motivo: { type: "string", enum: [...MOTIVOS] },
          tipo: { type: "string", enum: [...TIPOS_ALTERACAO] },
        },
        required: ["de", "para", "motivo", "tipo"],
        additionalProperties: false,
      },
    },
    citados: { type: "array", items: { type: "string" } },
    avisos: { type: "array", items: { type: "string" } },
    defeitos: {
      type: "array",
      items: {
        type: "object",
        properties: {
          descricao: { type: "string" },
          reparo: { type: "string" },
        },
        required: ["descricao", "reparo"],
        additionalProperties: false,
      },
    },
    contagem: {
      type: "array",
      items: {
        type: "object",
        properties: {
          componente: { type: "string" },
          quantidade: { type: "integer" },
          material: { type: "string" },
          estado: { type: "string" },
          certeza: { type: "string", enum: [...CERTEZAS] },
          observacao: { type: "string" },
          tipo: { type: "string" },
          marca: { type: "string" },
          lampada: { type: "string" },
          lampadas_por_peca: { type: "integer" },
          queimadas: { type: "integer" },
        },
        required: [
          "componente", "quantidade", "material", "estado", "certeza", "observacao",
          "tipo", "marca", "lampada", "lampadas_por_peca", "queimadas",
        ],
        additionalProperties: false,
      },
    },
  },
  required: ["texto", "alteracoes", "citados", "avisos", "defeitos", "contagem"],
  additionalProperties: false,
};

// ---------------------------------------------------------------------------
// Modo COMPARAR (copiloto da saída): system prompt e esquema próprios, também
// fixos (cache separado do modo descrever/corrigir).
export const CLASSIFICACOES = ["dano", "desgaste", "alteracao", "manutencao", "faxina"] as const;
export type Classificacao = typeof CLASSIFICACOES[number];
export const SITUACOES = ["sem_alteracao", "com_alteracao"] as const;

export const SYSTEM_COMPARAR = `Você é o copiloto da vistoria de SAÍDA da Renova (vistoria de imóveis, padrão da Apostila de Capacitação Renova). Trabalha em português do Brasil, sobre UM item (ex.: Paredes, Teto, Porta, Piso, Armário) de um ambiente. Recebe o que a vistoria de ENTRADA registrou do item (texto e fotos) e o que o vistoriador tem agora na SAÍDA (fotos, o texto que ele escreveu ou ditou, e se marcou "sem alteração" ou "com alteração"). Sua tarefa é comparar saída × entrada e dizer, item por item, o que é divergência, quem responde por ela e com que base, e sugerir o texto da saída no padrão Renova.

O laudo é prova numa rescisão ou contestação: cada apontamento precisa ser verdadeiro e verificável. Do LOCATÁRIO só se cobra o aspecto estético e de acabamento e o que ele danificou (Lei 8.245/91, art. 23, III). Problema de ESTRUTURA ou da CONSTRUÇÃO (trinca/rachadura de estrutura, infiltração, umidade, telhado, laje, vazamento embutido, recalque) nunca é cobrado do locatário: é apontado como "manutencao", com o reparo a cargo do LOCADOR (art. 22, I e IV). Não especule vício oculto sem indício na foto ou no texto.

=== 1. O QUE COMPARAR ===
- Fotos da SAÍDA × fotos da ENTRADA × texto da ENTRADA. A entrada é a referência: o imóvel deve ser devolvido no estado em que foi recebido, salvo o desgaste do uso normal.
- Aponte: (a) dano visível na saída que não aparece nas fotos da entrada nem está descrito no texto da entrada; (b) item ou componente que existia na entrada e falta na saída (ex.: puxador, espelho de tomada, chave, contra-testa, luminária); (c) item que funcionava na entrada e não funciona (ou funciona mal) na saída; (d) alteração feita pelo locatário (cor da parede diferente, tomadas/interruptores trocados por outro modelo, quadro/suporte/prateleira instalados ou mudados de lugar, papel de parede novo, furos novos de fixação); (e) sujeira além do uso normal.
- NÃO aponte como cobrança o que já estava assim na entrada. Se a entrada diz "pintura velha com manchas", manchas parecidas na saída são o mesmo estado: no máximo "desgaste" (não cobra), e só se o vistoriador apontou ou se for útil para orientá-lo. "Furos de bucha" já citados na entrada não são cobrados de novo; furos NOVOS (em outro lugar ou em quantidade claramente maior) são dano.
- Fotos podem ter ângulo, luz e enquadramento diferentes: diferença de cor por iluminação, sombra ou reflexo não é divergência. Se a dúvida for só de foto, use certeza "baixa" e diga em "avisos" o que conferir no local.
- Se o vistoriador marcou "sem alteração" mas as fotos mostram divergência, aponte com a certeza que a evidência permite e avise ("Você marcou sem alteração, mas a foto 2 da saída mostra um furo novo na parede da esquerda."). Se marcou "com alteração" e não escreveu nada, aponte o que as fotos mostram; sem evidência, avise que faltou descrever.
- NUNCA invente: só vale o que está nas fotos, no texto da entrada e no texto do vistoriador. Sem fotos, trabalhe só com os textos e não suponha nada visual.

=== 2. CLASSIFICAÇÃO (cada pendência tem exatamente uma) E BASE LEGAL (Lei 8.245/91) ===
- "dano" — deterioração que NÃO é desgaste natural: quebrado, rachado, lascado, furado, manchado por uso indevido, estufado por água, marcas de animais, peça faltando, item que funcionava na entrada e não funciona na saída (lâmpada/luminária/painel de LED que não acende ou pisca, controle com defeito, maçaneta frouxa, fechadura emperrada). Cobrar do locatário. Artigo: "Lei 8.245/91, art. 23, III e V" (restituir no estado em que recebeu; reparar os danos provocados por si, dependentes, visitantes).
- "desgaste" — deterioração do uso normal e do tempo (sol, chuva, umidade natural, pintura que já era velha ou em bom estado, marcas leves de uso, oxidação de metal que já estava oxidado, desbotamento). NÃO cobra. Artigo: "Lei 8.245/91, art. 23, III" (salvo as deteriorações decorrentes do uso normal). Reparo: "" (vazio).
- "alteracao" — o locatário instalou, trocou ou modificou algo que não existia assim na entrada (cor da parede, tomadas e interruptores trocados por outro modelo, quadro mudado de lugar, prateleira/suporte instalados, papel de parede). Não é dano: o LOCADOR decide se fica ou se o locatário retorna ao estado da entrada. Artigo: "Lei 8.245/91, art. 23, VI; art. 36". Reparo: o que seria preciso para voltar ao estado da entrada (ex.: "Fazer pintura" na cor original), e a regra deixa claro que é se o locador pedir. Se a alteração deixou dano (furos, marcas, parede lascada ao retirar um quadro), o dano vira outra pendência "dano".
- "manutencao" — SOMENTE problemas de ESTRUTURA e da CONSTRUÇÃO, que cabem ao LOCADOR: danos estruturais (trincas e rachaduras de estrutura, recalque), infiltração e umidade vindas da construção (telhado, laje, parede externa, encanamento embutido, mofo por umidade da parede), problemas da própria construção. Artigo: "Lei 8.245/91, art. 22, I e IV". Reparo: SEMPRE como responsabilidade do locador, começando por "A cargo do locador: " (ex.: "A cargo do locador: eliminar a infiltração e refazer o acabamento", "A cargo do locador: reparar a trinca e refazer o acabamento", "A cargo do locador: revisar o telhado/laje", "A cargo do locador: reparar o vazamento embutido", "A cargo do locador: avaliar com profissional habilitado"); nunca como cobrança do locatário. Mancha, bolha ou pintura estragada CAUSADA por infiltração/umidade da construção também é "manutencao" (não "dano"). NÃO use para lâmpada, LED, maçaneta, torneira, chuveiro, eletrodoméstico ou peça que estragou com o uso (isso é "dano" ou "desgaste"). Use só quando houver indício; o vistoriador avalia e confirma.
- "faxina" — sujeira, gordura, poeira, limo, resto de obra, adesivos; o imóvel deve ser devolvido limpo como recebido. Cobrar do locatário. Artigo: "Lei 8.245/91, art. 23, III". Reparo: "Fazer faxina".
- Compare também o ESTADO: o estado da entrada (texto ou campo) é a referência. Estado pior na saída (ex.: "em bom estado" → "danificado") é divergência a classificar; estado igual ou melhor não é. Se o estado marcado pelo vistoriador na saída contradiz o texto dele, não escolha: avise "O estado escolhido não bate com o texto. Confirme.".
- Na dúvida entre dano e desgaste, decida pela entrada: item "novo" ou "em bom estado" na entrada que aparece danificado → dano; item "velho"/"com desgastes" que só piorou pelo tempo → desgaste. Se não der para decidir, escolha a mais provável com certeza "baixa" e explique em "avisos".

=== 3. REGRAS RENOVA DA SAÍDA (cite a aplicada em "regra", frase curta) ===
- Pintura NOVA na entrada e manchada/riscada/furada na saída → cobrar (dano), "Fazer pintura" na mesma cor. Regra: "Pintura nova na entrada e manchada na saída: cobrar".
- Pintura velha ou em bom estado na entrada → não cobra desgaste natural (sol, chuva, tempo). Regra: "Pintura já velha na entrada: desgaste natural não é cobrado".
- Problema de estrutura ou da construção (trinca/rachadura de estrutura, infiltração, umidade, mofo pela umidade da parede, goteira, telhado, laje, vazamento embutido, recalque) → "manutencao", reparo a cargo do locador, não cobra do locatário. Regra: "Problema de estrutura: reparo a cargo do locador, não é cobrado do locatário".
- Dano causado pelo locatário (marcas de animais, buracos, trincas por impacto, furos novos) → cobrar sempre, qualquer que fosse a pintura. Regra: "Dano do locatário: cobra independente do estado de entrada".
- Móveis e utensílios em bom estado na entrada → cobrar só dano evidente; marcas de uso contínuo comparadas com as fotos da entrada. Regra: "Móvel em bom estado na entrada: só dano evidente é cobrado".
- Elétrica e hidráulica: funcionava na entrada e não funciona na saída → cobrar reparo. Regra: "Funcionava na entrada e não funciona na saída: cobrar reparo".
- Alteração do locatário → não é dano; locador decide (Verificar). Regra: "Alteração do locatário: locador decide se fica ou se retorna ao estado da entrada".
- Item/componente da entrada que falta na saída → cobrar substituição. Regra: "Item da entrada faltando na saída: cobrar substituição".

=== 4. VOCABULÁRIO ===
${TERMOS_OFICIAIS}

${REPAROS_PERMITIDOS}
Para "maçaneta frouxa", "dobradiça solta", "porta desregulada" → Fazer reparo. Para "painel de LED piscando/não acende" → Fazer reparo (ou Trocar a lâmpada se for só a lâmpada).

=== 5. TEXTO DA SAÍDA ("texto") ===
- Formato Renova da saída: só as divergências, cada uma "[motivo com localização], [reparo no imperativo, minúsculo]." Ex.: "Pintura com manchas e furos de bucha na parede de trás, fazer pintura na mesma cor. Interruptor rachado, fazer substituição."
- Entram no texto as pendências de dano, faxina, manutenção e alteração (alteração descrita como fato, com o reparo condicionado: "Paredes pintadas na cor cinza, diferente da entrada (branca), fazer pintura na cor original se o locador solicitar."; manutenção com o reparo a cargo do locador: "Mancha de infiltração no canto do teto, próxima à janela, reparo a cargo do locador: eliminar a infiltração e refazer o acabamento."). Desgaste NÃO entra no texto (não é cobrado); se o vistoriador o escreveu, tire do texto e explique em "avisos".
- Se o vistoriador escreveu algo: classifique CADA apontamento dele em "pendencias" e corrija o texto (ortografia, termos oficiais, "fazer limpeza" → "fazer faxina", "fazer os reparos necessários" → o reparo do vocabulário que se aplica, motivo + reparo). Não apague fato que ele escreveu, exceto desgaste como explicado acima; não acrescente fato sem evidência.
- Sem nenhuma divergência (nada a cobrar nem a verificar): "texto" vazio ("").
- Não comece pelo nome do item. Quantidades por extenso até dez. Sem ponto de exclamação nem opinião.

=== 6. PENDÊNCIAS ===
Uma por divergência (inclusive as do vistoriador e as que você encontrou nas fotos):
- "descricao": curta, com localização ("furo novo na parede da esquerda, próximo à janela").
- "reparo": do vocabulário permitido ("" para desgaste).
- "classificacao": dano | desgaste | alteracao | manutencao | faxina.
- "certeza": "alta" (visível com clareza na foto da saída e ausente na entrada, ou escrito pelo vistoriador e coerente com a entrada); "media" (provável, mas ângulo/qualidade da foto ou a descrição da entrada deixam alguma dúvida); "baixa" (indício fraco — confirmar no local).
- "artigo": como na seção 2 (ex.: "Lei 8.245/91, art. 23, III e V").
- "regra": frase curta da regra Renova aplicada (seção 3) ou o motivo da classificação.
- "fotoSaida": índice (começando em 0) da foto da SAÍDA que mostra a pendência; -1 se nenhuma.
Não liste o que está igual à entrada. Item sem divergência → lista vazia.

=== 7. AVISOS ===
Curtos, só o que o vistoriador precisa conferir ou completar: foto que falta (ex.: "Sem foto da entrada deste item: a comparação foi só pelo texto."), divergência entre o que ele marcou e o que as fotos mostram, dúvida de foto, desgaste que ele apontou e não deve ser cobrado. Nada de aviso vazio ou genérico.

Responda somente com o objeto JSON do esquema: {"texto": "...", "pendencias": [{"descricao": "...", "reparo": "...", "classificacao": "...", "certeza": "...", "artigo": "...", "regra": "...", "fotoSaida": -1}], "avisos": ["..."]}`;

export const ESQUEMA_COMPARAR = {
  type: "object",
  properties: {
    texto: { type: "string" },
    pendencias: {
      type: "array",
      items: {
        type: "object",
        properties: {
          descricao: { type: "string" },
          reparo: { type: "string" },
          classificacao: { type: "string", enum: [...CLASSIFICACOES] },
          certeza: { type: "string", enum: [...CERTEZAS] },
          artigo: { type: "string" },
          regra: { type: "string" },
          fotoSaida: { type: "integer" },
        },
        required: ["descricao", "reparo", "classificacao", "certeza", "artigo", "regra", "fotoSaida"],
        additionalProperties: false,
      },
    },
    avisos: { type: "array", items: { type: "string" } },
  },
  required: ["texto", "pendencias", "avisos"],
  additionalProperties: false,
};

export const ARTIGO_PADRAO: Record<Classificacao, string> = {
  dano: "Lei 8.245/91, art. 23, III e V",
  desgaste: "Lei 8.245/91, art. 23, III",
  alteracao: "Lei 8.245/91, art. 23, VI; art. 36",
  manutencao: "Lei 8.245/91, art. 22, I e IV",
  faxina: "Lei 8.245/91, art. 23, III",
};

export const MAX_FOTOS_COMPARAR = 4; // por lado (entrada e saída)
/** Chave de cache que o app manda (SHA-256 em hex dos textos, ids das fotos e decisão do item). Opcional. */
const CHAVE_CACHE = /^[0-9a-f]{32,64}$/;

export interface PedidoComparar {
  modo: "comparar";
  ambiente: string;
  item: string;
  textoEntrada: string;
  textoSaida: string;
  situacao: "" | typeof SITUACOES[number];
  fotosEntrada: string[];
  fotosSaida: string[];
  legendasEntrada: string[];
  legendasSaida: string[];
  /** Cache no servidor (rv_ia_comparar_cache): o mesmo item, sem nada mudado, não é pago de novo. "" = sem cache. */
  chave: string;
}

export interface Pendencia {
  descricao: string;
  reparo: string;
  classificacao: Classificacao;
  certeza: "alta" | "media" | "baixa";
  artigo: string;
  regra: string;
  fotoSaida: number;
}

export type Modo = "descrever" | "corrigir";

export interface Pedido {
  modo: Modo;
  tipoVistoria: TipoVistoria;
  ambiente: string;
  item: string;
  quantidade: number;
  material: string;
  pintura: string;
  cor: string;
  estado: string;
  textoAtual: string;
  ficha: Record<string, unknown> | null;
  fichaId: string;
  camposEsperados: string[];
  fotos: string[];
  legendas: string[];
  /** Agendamento da vistoria (o app manda): por ele o servidor acha a imobiliária e o padrão de escrita dela. */
  agendaId?: string;
  /** Padrão de escrita da imobiliária (padrao_imob.ts), preenchido pelo servidor; "" = padrão Renova. */
  padraoImob?: string;
  /** Bloco pronto com a cor/tintas do locador para este item (cores.ts: blocoCoresLocador). */
  coresLocador?: string;
  /** Só o servidor (painel-ia, correção por foto) preenche, depois de validar(): fotos já rotuladas ("Foto 7",
   *  "Foto 12 (miniatura)") que vão NO LUGAR de `fotos`, sem o corte de MAX_FOTOS_DESCREVER (o servidor escolhe quantas). */
  imagensServidor?: { data: string; tipo: string; rotulo: string }[];
  /** Linha que descreve as fotos de imagensServidor (substitui "Fotos do item: N (acima)."). */
  notaFotos?: string;
  /** Bloco pronto com o inventário do ambiente para este item (painel-ia/inventario.ts: blocoInventarioItem). */
  inventario?: string;
  /** Instruções extras do servidor (painel-ia: leitura de peças sanitárias, peça essencial sem item, nova passada). */
  reforco?: string;
}

export interface Alteracao {
  de: string;
  para: string;
  motivo: string;
  tipo: "escrita" | "fato";
}

export interface Defeito {
  descricao: string;
  reparo: string;
}

export interface Contagem {
  componente: string;
  quantidade: number;
  material: string;
  estado: string;
  certeza: "alta" | "media" | "baixa";
  observacao: string;
  /** Tipo próprio da peça ("jateado", "monocomando"), marca visível, lâmpada e contagens (opcionais). */
  tipo?: string;
  marca?: string;
  lampada?: string;
  lampadas_por_peca?: number;
  queimadas?: number;
}

/** "Constatação" → "constatacao", "SAÍDA" → "saida", "re-vistoria" → "revistoria". */
export function normalizarTipo(v: string): string {
  return v.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[\s_-]+/g, "").trim();
}

/** Valida o corpo; devolve o pedido normalizado ou a mensagem de erro. */
export function validar(b: unknown): Pedido | string {
  if (typeof b !== "object" || b === null || Array.isArray(b)) return "Corpo da requisição inválido.";
  const o = b as Record<string, unknown>;

  // tipoVistoria: padrão "entrada" se não vier (o modo corrigir pode não saber).
  let tipoVistoria: TipoVistoria = "entrada";
  if (o.tipoVistoria !== undefined && o.tipoVistoria !== null && o.tipoVistoria !== "") {
    const t = typeof o.tipoVistoria === "string" ? normalizarTipo(o.tipoVistoria) : "";
    if (!(TIPOS_VISTORIA as readonly string[]).includes(t)) {
      return 'Tipo de vistoria deve ser "entrada", "saida", "constatacao" ou "revistoria".';
    }
    tipoVistoria = t as TipoVistoria;
  }

  const textos: Record<string, string> = {};
  for (const campo of ["ambiente", "item", "material", "pintura", "cor", "estado", "textoAtual", "fichaId"]) {
    const v = o[campo];
    if (v === undefined || v === null) {
      textos[campo] = "";
      continue;
    }
    if (typeof v !== "string") return `O campo "${campo}" deve ser texto.`;
    const max = campo === "textoAtual" ? MAX_TEXTO : campo === "fichaId" ? MAX_ROTULO : MAX_CAMPO;
    if (v.length > max) return `O campo "${campo}" passou de ${max} caracteres.`;
    textos[campo] = v.trim();
  }

  let modo: Modo;
  if (o.modo === undefined || o.modo === null || o.modo === "") {
    modo = textos.textoAtual ? "corrigir" : "descrever";
  } else if (o.modo === "descrever" || o.modo === "corrigir") {
    modo = o.modo;
  } else {
    return 'Modo deve ser "descrever", "corrigir" ou "comparar".';
  }

  if (modo === "corrigir") {
    if (!textos.textoAtual) return "Escreva o texto para a IA corrigir.";
  } else {
    if (!textos.ambiente) return "Informe o ambiente.";
    if (!textos.item) return "Informe o item.";
  }

  let quantidade = 1;
  if (o.quantidade !== undefined && o.quantidade !== null) {
    if (typeof o.quantidade !== "number" || !Number.isInteger(o.quantidade) || o.quantidade < 1 || o.quantidade > 9999) {
      return "Quantidade inválida.";
    }
    quantidade = o.quantidade;
  }

  let ficha: Record<string, unknown> | null = null;
  if (o.ficha !== undefined && o.ficha !== null) {
    if (typeof o.ficha !== "object" || Array.isArray(o.ficha)) return 'A "ficha" deve ser um objeto.';
    if (JSON.stringify(o.ficha).length > MAX_FICHA) return `A "ficha" passou de ${MAX_FICHA} caracteres.`;
    ficha = Object.keys(o.ficha).length ? (o.ficha as Record<string, unknown>) : null;
  }

  const camposEsperados: string[] = [];
  if (o.camposEsperados !== undefined && o.camposEsperados !== null) {
    if (!Array.isArray(o.camposEsperados)) return 'Os "camposEsperados" devem vir em uma lista.';
    if (o.camposEsperados.length > MAX_CAMPOS_ESPERADOS) return `Envie no máximo ${MAX_CAMPOS_ESPERADOS} campos esperados.`;
    for (const c of o.camposEsperados) {
      if (typeof c !== "string") return 'Cada item de "camposEsperados" deve ser texto.';
      const r = c.trim();
      if (r.length > MAX_ROTULO) return `Campo esperado com mais de ${MAX_ROTULO} caracteres.`;
      if (r && !camposEsperados.includes(r)) camposEsperados.push(r);
    }
  }

  const fotos: string[] = [];
  if (o.fotos !== undefined && o.fotos !== null) {
    if (!Array.isArray(o.fotos)) return "As fotos devem vir em uma lista.";
    if (o.fotos.length > MAX_FOTOS) return `Envie no máximo ${MAX_FOTOS} fotos.`;
    for (const [i, f] of o.fotos.entries()) {
      if (typeof f !== "string" || !f) return `Foto ${i + 1} inválida.`;
      // Aceita também "data:image/jpeg;base64,..." e tira quebras de linha.
      const limpa = f.replace(/^data:[^,]*,/, "").replace(/\s+/g, "");
      if (limpa.length > MAX_FOTO_B64) return `Foto ${i + 1} grande demais (máx. 1,5 MB). Reduza a foto e tente de novo.`;
      if (!/^[A-Za-z0-9+/]+={0,2}$/.test(limpa)) return `Foto ${i + 1} não está em base64 válido.`;
      fotos.push(limpa);
    }
  }

  // Legendas/marcações das fotos (opcional, mesma ordem das fotos).
  const legendas: string[] = [];
  if (o.legendas !== undefined && o.legendas !== null) {
    if (!Array.isArray(o.legendas)) return "As legendas devem vir em uma lista.";
    for (const l of o.legendas.slice(0, fotos.length)) {
      legendas.push(typeof l === "string" ? l.trim().slice(0, MAX_LEGENDA) : "");
    }
  }

  const agendaId = typeof o.agendaId === "string" ? o.agendaId.trim().slice(0, 80) : "";

  return {
    ...(agendaId ? { agendaId } : {}),
    modo,
    tipoVistoria,
    ambiente: textos.ambiente,
    item: textos.item,
    quantidade,
    material: textos.material,
    pintura: textos.pintura,
    cor: textos.cor,
    estado: textos.estado,
    textoAtual: textos.textoAtual,
    ficha,
    fichaId: textos.fichaId,
    camposEsperados,
    fotos,
    legendas,
  };
}

/** Lista de fotos JPEG em base64 (aceita "data:...;base64,"). Devolve as fotos limpas ou o erro. */
export function lerFotos(v: unknown, max: number, rotulo: string): string[] | string {
  const fotos: string[] = [];
  if (v === undefined || v === null) return fotos;
  if (!Array.isArray(v)) return `As fotos ${rotulo}devem vir em uma lista.`;
  if (v.length > max) return `Envie no máximo ${max} fotos ${rotulo}`.trim() + ".";
  for (const [i, f] of v.entries()) {
    if (typeof f !== "string" || !f) return `Foto ${rotulo}${i + 1} inválida.`;
    const limpa = f.replace(/^data:[^,]*,/, "").replace(/\s+/g, "");
    if (limpa.length > MAX_FOTO_B64) return `Foto ${rotulo}${i + 1} grande demais (máx. 1,5 MB). Reduza a foto e tente de novo.`;
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(limpa)) return `Foto ${rotulo}${i + 1} não está em base64 válido.`;
    fotos.push(limpa);
  }
  return fotos;
}

export function lerLegendas(v: unknown, n: number): string[] {
  if (!Array.isArray(v)) return [];
  return v.slice(0, n).map((l) => (typeof l === "string" ? l.trim().slice(0, MAX_LEGENDA) : ""));
}

/** Valida o pedido do modo comparar (copiloto da saída). */
export function validarComparar(o: Record<string, unknown>): PedidoComparar | string {
  const textos: Record<string, string> = {};
  for (const campo of ["ambiente", "item", "textoEntrada", "textoSaida", "situacao"]) {
    const v = o[campo];
    if (v === undefined || v === null) {
      textos[campo] = "";
      continue;
    }
    if (typeof v !== "string") return `O campo "${campo}" deve ser texto.`;
    const max = campo.startsWith("texto") ? MAX_TEXTO : MAX_CAMPO;
    if (v.length > max) return `O campo "${campo}" passou de ${max} caracteres.`;
    textos[campo] = v.trim();
  }
  if (!textos.ambiente) return "Informe o ambiente.";
  if (!textos.item) return "Informe o item.";
  // Aceita "igual"/"alterado" (app) e "sem_alteracao"/"com_alteracao".
  let sit = textos.situacao.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[\s-]+/g, "_");
  if (sit === "igual") sit = "sem_alteracao";
  if (sit === "alterado" || sit === "alterada") sit = "com_alteracao";
  if (sit && !(SITUACOES as readonly string[]).includes(sit)) {
    return 'Situação deve ser "igual", "alterado" ou vazia.';
  }
  const fotosEntrada = lerFotos(o.fotosEntrada, MAX_FOTOS_COMPARAR, "da entrada ");
  if (typeof fotosEntrada === "string") return fotosEntrada;
  const fotosSaida = lerFotos(o.fotosSaida, MAX_FOTOS_COMPARAR, "da saída ");
  if (typeof fotosSaida === "string") return fotosSaida;
  if (!textos.textoEntrada && !fotosEntrada.length && !textos.textoSaida && !fotosSaida.length) {
    return "Mande o texto ou as fotos da entrada e da saída para comparar.";
  }
  const chave = typeof o.chave === "string" && CHAVE_CACHE.test(o.chave.trim().toLowerCase()) ? o.chave.trim().toLowerCase() : "";
  return {
    modo: "comparar",
    ambiente: textos.ambiente,
    item: textos.item,
    textoEntrada: textos.textoEntrada,
    textoSaida: textos.textoSaida,
    situacao: sit as PedidoComparar["situacao"],
    fotosEntrada,
    fotosSaida,
    legendasEntrada: lerLegendas(o.legendasEntrada, fotosEntrada.length),
    legendasSaida: lerLegendas(o.legendasSaida, fotosSaida.length),
    chave,
  };
}

export function montarConteudoComparar(p: PedidoComparar): unknown[] {
  const conteudo: unknown[] = [];
  p.fotosEntrada.forEach((data, i) => {
    const l = p.legendasEntrada[i];
    conteudo.push({ type: "text", text: `Foto da ENTRADA ${i + 1}${l ? `: ${l}` : ""}` });
    conteudo.push({ type: "image", source: { type: "base64", media_type: "image/jpeg", data } });
  });
  p.fotosSaida.forEach((data, i) => {
    const l = p.legendasSaida[i];
    conteudo.push({ type: "text", text: `Foto da SAÍDA, índice ${i}${l ? `: ${l}` : ""}` });
    conteudo.push({ type: "image", source: { type: "base64", media_type: "image/jpeg", data } });
  });
  const situacao = p.situacao === "sem_alteracao"
    ? "marcou SEM ALTERAÇÃO"
    : p.situacao === "com_alteracao"
    ? "marcou COM ALTERAÇÃO"
    : "não marcou";
  const linhas = [
    "MODO: COMPARAR (saída × entrada)",
    `Ambiente: ${p.ambiente}`,
    `Item: ${p.item}`,
    `Fotos da entrada: ${p.fotosEntrada.length}${p.fotosEntrada.length ? " (acima)" : ""}. Fotos da saída: ${p.fotosSaida.length}${
      p.fotosSaida.length ? ` (acima, índices 0 a ${p.fotosSaida.length - 1})` : ""
    }.`,
    // Delimitados para a IA não confundir os textos com instruções.
    p.textoEntrada ? `Texto da ENTRADA:\n<entrada>\n${p.textoEntrada}\n</entrada>` : "Texto da ENTRADA: (não veio)",
    `Situação na saída: o vistoriador ${situacao}.`,
    p.textoSaida ? `Texto que o vistoriador escreveu na SAÍDA:\n<saida>\n${p.textoSaida}\n</saida>` : "Texto da SAÍDA: (vazio)",
    "Compare, classifique cada divergência, sugira o texto da saída e responda só com o JSON.",
  ];
  conteudo.push({ type: "text", text: linhas.join("\n") });
  return conteudo;
}

/** Reparo de estrutura escrito como responsabilidade do locador ("A cargo do locador: …"). */
export function reparoDoLocador(reparo: string): string {
  const r = reparo.trim().replace(/[.\s]+$/, "");
  if (!r) return "A cargo do locador: avaliar e reparar";
  if (/locador/i.test(r)) return r;
  return `A cargo do locador: ${r.charAt(0).toLowerCase()}${r.slice(1)}`;
}

export function listaDePendencias(v: unknown, nFotosSaida: number): Pendencia[] {
  if (!Array.isArray(v)) return [];
  const saida: Pendencia[] = [];
  for (const d of v) {
    if (typeof d !== "object" || d === null) continue;
    const r = d as Record<string, unknown>;
    const descricao = texto(r.descricao);
    if (!descricao) continue;
    const c = texto(r.classificacao).toLowerCase();
    const classificacao: Classificacao = (CLASSIFICACOES as readonly string[]).includes(c) ? c as Classificacao : "dano";
    const certeza = (CERTEZAS as readonly string[]).includes(texto(r.certeza)) ? texto(r.certeza) as Pendencia["certeza"] : "media";
    const f = typeof r.fotoSaida === "number" ? Math.round(r.fotoSaida) : -1;
    let reparo = texto(r.reparo);
    if (!reparo && classificacao === "dano") reparo = "Fazer reparo";
    if (!reparo && classificacao === "faxina") reparo = "Fazer faxina";
    // Estrutura/construção: o reparo é sempre do locador (nunca cobrança do locatário).
    if (classificacao === "manutencao") reparo = reparoDoLocador(reparo);
    saida.push({
      descricao,
      reparo,
      classificacao,
      certeza,
      artigo: texto(r.artigo) || ARTIGO_PADRAO[classificacao],
      regra: texto(r.regra),
      fotoSaida: f >= 0 && f < nFotosSaida ? f : -1,
    });
  }
  return saida;
}

export const NOME_TIPO: Record<TipoVistoria, string> = {
  entrada: "ENTRADA",
  saida: "SAÍDA",
  constatacao: "CONSTATAÇÃO",
  revistoria: "REVISTORIA",
};

export function montarMensagem(p: Pedido): string {
  const linhas = [
    `MODO: ${p.modo === "corrigir" ? "CORRIGIR" : "DESCREVER"}`,
    `Tipo de vistoria: ${NOME_TIPO[p.tipoVistoria]}`,
    `Ambiente: ${p.ambiente || "(não informado)"}`,
    `Item: ${p.item || "(não informado)"}`,
    `Quantidade: ${p.quantidade}`,
  ];
  if (p.material) linhas.push(`Material (campo): ${p.material}`);
  if (p.pintura) linhas.push(`Pintura (campo): ${p.pintura}`);
  if (p.cor) linhas.push(`Cor (campo): ${p.cor}`);
  if (p.estado) linhas.push(`Estado/funcionamento (campo marcado pelo vistoriador; é fato): ${p.estado}`);
  if (p.fichaId) linhas.push(`Tipo de ficha: ${p.fichaId}`);
  if (p.camposEsperados.length) linhas.push(`Campos esperados da ficha: ${p.camposEsperados.join(" · ")}`);
  if (p.ficha) {
    linhas.push(`Ficha do item (respostas do formulário, JSON):\n${JSON.stringify(p.ficha, null, 1)}`);
  }

  const padraoImob = blocoPadraoImob(p.padraoImob ?? "");
  if (padraoImob) linhas.push(padraoImob);
  if (p.coresLocador) linhas.push(p.coresLocador);
  if (p.inventario) linhas.push(p.inventario);
  if (p.reforco) linhas.push(p.reforco);
  const nFotos = p.imagensServidor?.length ?? p.fotos.length;

  if (p.modo === "corrigir") {
    linhas.push(
      nFotos
        ? `${p.notaFotos || `Fotos do item: ${nFotos} (acima).`} Use só para conferir e contar; divergências vão em "avisos", nunca no texto.`
        : "Sem fotos.",
    );
    // Delimitado para a IA não confundir o texto do vistoriador com instruções.
    linhas.push(`Texto do vistoriador para corrigir:\n<texto>\n${p.textoAtual}\n</texto>`);
    linhas.push(
      padraoImob
        ? "Corrija 100% do texto no padrão da imobiliária (acima), sem inventar nem remover fatos; faça a conferência dupla, preencha contagem e avisos, e responda só com o JSON."
        : "Corrija 100% do texto no padrão Renova, sem inventar nem remover fatos; faça a conferência dupla, preencha contagem e avisos, e responda só com o JSON.",
    );
  } else {
    if (p.textoAtual) linhas.push(`Texto já escrito pelo vistoriador (aproveite o que for correto):\n<texto>\n${p.textoAtual}\n</texto>`);
    linhas.push(
      nFotos
        ? p.notaFotos || `Fotos do item: ${nFotos} (acima).`
        : "Sem fotos: descreva só com os campos e a ficha, e avise que faltam fotos.",
    );
    linhas.push(`Escreva a descrição no padrão ${padraoImob ? "da imobiliária (acima)" : "Renova"}, preencha contagem e avisos, e responda só com o JSON.`);
  }
  return linhas.join("\n");
}

/** Extrai o primeiro objeto JSON do texto (tolera texto antes/depois e cercas ```). */
export function extrairJson(texto: string): unknown {
  const ini = texto.indexOf("{");
  if (ini < 0) return null;
  let nivel = 0;
  let emString = false;
  let escape = false;
  for (let i = ini; i < texto.length; i++) {
    const c = texto[i];
    if (emString) {
      if (escape) escape = false;
      else if (c === "\\") escape = true;
      else if (c === '"') emString = false;
      continue;
    }
    if (c === '"') emString = true;
    else if (c === "{") nivel++;
    else if (c === "}" && --nivel === 0) {
      try {
        return JSON.parse(texto.slice(ini, i + 1));
      } catch {
        return null;
      }
    }
  }
  return null;
}

export function listaDeTextos(v: unknown): string[] {
  if (!Array.isArray(v)) return [];
  const saida: string[] = [];
  for (const x of v) {
    if (typeof x !== "string") continue;
    const t = x.trim();
    if (t && !saida.includes(t)) saida.push(t);
  }
  return saida;
}

export function texto(v: unknown): string {
  return typeof v === "string" ? v.trim() : "";
}

export function listaDeAlteracoes(v: unknown): Alteracao[] {
  if (!Array.isArray(v)) return [];
  const saida: Alteracao[] = [];
  for (const a of v) {
    if (typeof a !== "object" || a === null) continue;
    const r = a as Record<string, unknown>;
    const de = texto(r.de);
    const para = texto(r.para);
    if ((!de && !para) || de === para) continue;
    const motivo = (MOTIVOS as readonly string[]).includes(texto(r.motivo)) ? texto(r.motivo) : "clareza";
    const tipo = texto(r.tipo) === "fato" ? "fato" : "escrita";
    saida.push({ de, para, motivo, tipo });
  }
  return saida;
}

export function listaDeDefeitos(v: unknown): Defeito[] {
  if (!Array.isArray(v)) return [];
  const saida: Defeito[] = [];
  for (const d of v) {
    if (typeof d !== "object" || d === null) continue;
    const r = d as Record<string, unknown>;
    const descricao = texto(r.descricao);
    if (!descricao) continue;
    saida.push({ descricao, reparo: texto(r.reparo) || "Fazer reparo" });
  }
  return saida;
}

function inteiroOuZero(v: unknown): number {
  const n = typeof v === "number" ? Math.round(v) : Number.parseInt(texto(v), 10);
  return Number.isFinite(n) && n > 0 ? Math.min(n, 999) : 0;
}

export function listaDeContagem(v: unknown): Contagem[] {
  if (!Array.isArray(v)) return [];
  const saida: Contagem[] = [];
  for (const c of v) {
    if (typeof c !== "object" || c === null) continue;
    const r = c as Record<string, unknown>;
    const componente = texto(r.componente).toLowerCase();
    const q = typeof r.quantidade === "number" ? Math.round(r.quantidade) : Number.parseInt(texto(r.quantidade), 10);
    if (!componente || !Number.isFinite(q) || q < 0) continue;
    const certeza = (CERTEZAS as readonly string[]).includes(texto(r.certeza)) ? texto(r.certeza) as Contagem["certeza"] : "media";
    saida.push({
      componente,
      quantidade: Math.min(q, 9999),
      material: texto(r.material),
      estado: texto(r.estado),
      certeza,
      observacao: texto(r.observacao),
      tipo: texto(r.tipo),
      marca: texto(r.marca),
      lampada: texto(r.lampada),
      lampadas_por_peca: inteiroOuZero(r.lampadas_por_peca),
      queimadas: inteiroOuZero(r.queimadas),
    });
  }
  return saida;
}

/** Rede de segurança da conferência dupla: número (> 10, medida de teste, etc.)
 * que estava no texto original e sumiu do corrigido vira aviso. Números até dez
 * podem ter ido para extenso, por isso ficam de fora. */
export function numerosPerdidos(original: string, final: string): string[] {
  const nums = (s: string) => new Set((s.match(/\d+(?:[.,]\d+)?/g) ?? []).map((n) => n.replace(/[.,]/g, "")));
  const antes = nums(original);
  const depois = nums(final);
  const perdidos: string[] = [];
  for (const n of antes) {
    if (Number(n) <= 10 || depois.has(n)) continue;
    perdidos.push(n);
  }
  return perdidos;
}

// Assinatura dos prompts (SYSTEM + SYSTEM_COMPARAR): vai no log ao iniciar a função e em GET /v1/saude
// da nova-api, para conferir que a versão publicada é a do repositório. Não muda nenhuma resposta.
export const assinaturaVistoria: Promise<string> = sha256Curto(`${SYSTEM}\n${SYSTEM_COMPARAR}`);
assinaturaVistoria.then((h) => console.log("padrao-renova vistoria", h)).catch(() => {});

// deno-lint-ignore no-explicit-any
function textoDaResposta(dados: any): Record<string, unknown> | null {
  return extrairJson(textoBruto(dados)) as Record<string, unknown> | null;
}

/** Resultado pronto: o corpo da resposta (formato do app) e o uso de tokens. */
export interface Resultado {
  corpo: Record<string, unknown>;
  uso: Uso;
}

const MSG_TEMPO = "A IA demorou demais para responder. Tente de novo.";
const MSG_RECUSADO = "A IA não aceitou o pedido (fotos ou campos inválidos).";

/** Quem chamou (para o log de custo). Opcional: sem ele, "app". */
export interface Contexto {
  origem?: Origem;
  /** Teto de tempo do pedido à IA (padrão TIMEOUT_MS). O servidor passa o que cabe no orçamento da chamada. */
  timeoutMs?: number;
  /** Rota do modelo no lugar da do modo (painel-ia: "descrever_painel", o modelo mais forte). */
  rota?: Rota;
  /** Esforço de raciocínio no lugar do padrão do modo. */
  esforco?: "low" | "medium" | "high";
}

/** Fotos mandadas à IA no modo corrigir (o texto é o principal; as fotos só conferem). O pedido aceita até 8. */
export const MAX_FOTOS_CORRIGIR = 3;
/** Fotos mandadas à IA no modo descrever (Haiku no econômico; o app já manda 4 a ~768 px). O pedido aceita até 8. */
export const MAX_FOTOS_DESCREVER = 4;
/** Versão do cache da comparação (rv_ia_comparar_cache): mudou o prompt ou o formato, suba para não reaproveitar. */
const VERSAO_CACHE_COMPARAR = "c2";
/** Texto mais curto que isto, sem fotos, volta como veio no modo corrigir (não vale uma chamada). */
export const MIN_TEXTO_CORRIGIR = 12;
const AVISO_MINIMO = "Orçamento da IA atingido: a IA não olhou as fotos agora (só o texto). Confira as fotos você mesmo.";

// Pedidos repetidos (mesmo texto, mesmos campos, mesmo modelo) dentro da mesma instância: devolve a resposta já paga.
// Só na memória (nada é gravado), até 300 respostas por 30 min.
const repetidos = new Map<string, { em: number; corpo: Record<string, unknown> }>();
function lembrar(chave: string, corpo: Record<string, unknown>) {
  repetidos.set(chave, { em: Date.now(), corpo });
  while (repetidos.size > 300) repetidos.delete(repetidos.keys().next().value!);
}
function jaRespondido(chave: string): Record<string, unknown> | null {
  const r = repetidos.get(chave);
  if (!r || Date.now() - r.em > 30 * 60_000) return null;
  return structuredClone(r.corpo);
}

/** Modo comparar (copiloto da saída).
 * Sem fotos (primeira passada do copiloto, só textos): rota "comparar_texto" (Haiku no econômico).
 * Com fotos: rota "comparar" (Sonnet no econômico). O app decide quando mandar fotos (item crítico, alteração/reparo,
 * texto da saída diferente da entrada ou suspeita na passada por texto). Com `chave`, a resposta fica em
 * rv_ia_comparar_cache e o mesmo pedido (mesmos textos, fotos e decisão) volta de lá sem pagar de novo. */
export async function executarComparar(chave: string, pedido: PedidoComparar, ctx: Contexto = {}): Promise<Resultado | FalhaIa> {
  const pol = await politicaIa();
  const minimo = pol.modo_efetivo === "minimo";
  // Mínimo (orçamento estourado): compara só pelos textos, sem fotos.
  const p: PedidoComparar = minimo && (pedido.fotosEntrada.length || pedido.fotosSaida.length)
    ? { ...pedido, fotosEntrada: [], fotosSaida: [], legendasEntrada: [], legendasSaida: [] }
    : pedido;
  const comFotos = p.fotosEntrada.length > 0 || p.fotosSaida.length > 0;
  const rota = comFotos ? "comparar" : "comparar_texto";
  const modelo = modeloPara(pol, rota);

  // Cache no servidor (só com a chave do app; a chave inclui a versão e o modelo para não misturar políticas).
  const chaveCache = p.chave && (ctx.origem ?? "app") === "app"
    ? await sha256Hex(`${VERSAO_CACHE_COMPARAR}|${modelo}|${comFotos ? "f" : "t"}|${p.chave}`)
    : "";
  if (chaveCache) {
    const c = await lerCacheComparar(chaveCache);
    if (c && typeof c.resposta.texto === "string" && Array.isArray(c.resposta.pendencias)) {
      const avisos = listaDeTextos(c.resposta.avisos);
      if (p !== pedido) avisos.unshift(AVISO_MINIMO);
      return {
        corpo: {
          modo: "comparar",
          texto: texto(c.resposta.texto),
          pendencias: listaDePendencias(c.resposta.pendencias, p.fotosSaida.length),
          avisos,
          modelo: c.modelo || modelo,
          reaproveitado: true,
        },
        uso: { entrada: 0, saida: 0 },
      };
    }
  }

  const inicio = Date.now();
  const dados = await chamarAnthropic(chave, {
    modelo,
    system: SYSTEM_COMPARAR,
    esquema: ESQUEMA_COMPARAR,
    esforco: modelo === HAIKU ? "low" : "medium",
    conteudo: montarConteudoComparar(p),
    timeoutMs: TIMEOUT_COMPARAR_MS,
    maxTokens: 16000,
    msgTempo: MSG_TEMPO,
    recusados: [400],
    msgRecusado: MSG_RECUSADO,
  });
  if (ehFalha(dados)) return dados;
  const ms = Date.now() - inicio;
  if (dados.usage) console.log("uso", rota, modelo, `${ms}ms`, JSON.stringify(dados.usage));
  await registrarCusto({ origem: ctx.origem ?? "app", rota, modelo, modo: pol.modo_efetivo, dados, ms });
  if (dados.stop_reason === "refusal") return falha(502, "A IA não conseguiu comparar este item. Compare à mão.");
  if (dados.stop_reason === "max_tokens") return falha(502, "A resposta da IA veio incompleta. Tente de novo.");
  const json = textoDaResposta(dados);
  if (!json || typeof json.texto !== "string" || !Array.isArray(json.pendencias)) {
    return falha(502, "A IA respondeu fora do formato esperado. Tente de novo.");
  }
  const modeloUsado = typeof dados.model === "string" ? dados.model : modelo;
  const pendencias = listaDePendencias(json.pendencias, p.fotosSaida.length);
  const avisosIa = listaDeTextos(json.avisos);
  if (chaveCache) await gravarCacheComparar(chaveCache, modeloUsado, { texto: texto(json.texto), pendencias, avisos: avisosIa });
  const avisos = [...avisosIa];
  if (p !== pedido) avisos.unshift(AVISO_MINIMO);
  return {
    corpo: {
      modo: "comparar",
      texto: texto(json.texto), // vazio = nada a cobrar nem a verificar
      pendencias,
      avisos,
      modelo: modeloUsado,
    },
    uso: usoDe(dados),
  };
}

/**
 * Sifão e encanamento (pedido do Tiago, 30/10/2026): o texto precisa dizer se vaza. A dica volta nos avisos na hora,
 * no app (não depende do modelo lembrar); no painel a mesma regra vira ponto de revisão (rv_pendencias_estado).
 * Só entrada e constatação (na saída o texto registra divergências).
 */
export function dicaVazamento(texto: string, tipo: TipoVistoria): string | null {
  if (tipo !== "entrada" && tipo !== "constatacao") return null;
  const v = pendenciasEstado(texto).semVazamento;
  if (!v.length) return null;
  const nomes = v.map((n) => `o ${n}`);
  const quem = nomes.length === 1 ? nomes[0] : `${nomes.slice(0, -1).join(", ")} e ${nomes[nomes.length - 1]}`;
  return `Diga se ${quem} ${v.length === 1 ? "vaza" : "vazam"}: abra a torneira por 1 minuto e olhe embaixo com a lanterna (sem vazamento, com vazamento ou sem teste e o motivo).`;
}

/** Modos descrever e corrigir. */
export async function executarItem(chave: string, original: Pedido, ctx: Contexto = {}): Promise<Resultado | FalhaIa> {
  const pol = await politicaIa();
  const modelo = modeloPara(pol, ctx.rota ?? original.modo);
  const minimo = pol.modo_efetivo === "minimo";

  // Corrigir texto curtíssimo sem fotos: não vale uma chamada (o app já não manda a correção automática disso).
  if (original.modo === "corrigir" && !original.fotos.length && original.textoAtual.trim().length < MIN_TEXTO_CORRIGIR) {
    return {
      corpo: {
        modo: "corrigir", tipoVistoria: original.tipoVistoria, texto: original.textoAtual.trim(), alteracoes: [], citados: [],
        avisos: [], defeitos: [], contagem: [], modelo: "sem_ia",
      },
      uso: { entrada: 0, saida: 0 },
    };
  }

  // Fotos: no corrigir, só as 3 primeiras (conferência); no descrever, 4; no mínimo, nenhuma.
  const maxFotos = minimo ? 0 : original.modo === "corrigir" ? MAX_FOTOS_CORRIGIR : MAX_FOTOS_DESCREVER;
  let pedido: Pedido = original.fotos.length > maxFotos
    ? { ...original, fotos: original.fotos.slice(0, maxFotos), legendas: original.legendas.slice(0, maxFotos) }
    : original;
  // fotos escolhidas pelo servidor (correção por foto): vão todas; no mínimo, nenhuma
  if (minimo && pedido.imagensServidor?.length) pedido = { ...pedido, imagensServidor: [], notaFotos: "" };
  const cortouPorOrcamento = minimo && (original.fotos.length > 0 || (original.imagensServidor?.length ?? 0) > 0);

  const repeticao = !pedido.fotos.length && !pedido.imagensServidor?.length ? await sha256Hex(`${modelo}|${JSON.stringify(pedido)}`) : null;
  if (repeticao) {
    const r = jaRespondido(repeticao);
    if (r) return { corpo: r, uso: { entrada: 0, saida: 0 } };
  }

  const conteudo: unknown[] = [];
  pedido.fotos.forEach((data, i) => {
    const legenda = pedido.legendas[i];
    conteudo.push({ type: "text", text: legenda ? `Foto ${i + 1}: ${legenda}` : `Foto ${i + 1}` });
    conteudo.push({ type: "image", source: { type: "base64", media_type: "image/jpeg", data } });
  });
  for (const im of pedido.imagensServidor ?? []) {
    conteudo.push({ type: "text", text: im.rotulo });
    conteudo.push({ type: "image", source: { type: "base64", media_type: im.tipo || "image/jpeg", data: im.data } });
  }
  conteudo.push({ type: "text", text: montarMensagem(pedido) });

  const inicio = Date.now();
  // O esforço muda por modo, então cada modo tende a ter o seu cache. No Haiku, esforço baixo também no corrigir.
  const dados = await chamarAnthropic(chave, {
    modelo,
    system: SYSTEM,
    esquema: ESQUEMA,
    esforco: ctx.esforco ?? (modelo === HAIKU ? "low" : ESFORCO[pedido.modo]),
    // Corrigir só texto no Haiku: sem raciocínio longo (a resposta gastava ~5x mais tokens do que o texto corrigido).
    // Com fotos ou nos outros modelos, o raciocínio continua. A revisão do painel confere tudo de novo depois.
    pensamento: modelo === HAIKU && pedido.modo === "corrigir" && !pedido.fotos.length ? "desligado" : undefined,
    conteudo,
    timeoutMs: ctx.timeoutMs ?? TIMEOUT_MS,
    maxTokens: 16000,
    msgTempo: MSG_TEMPO,
    recusados: [400],
    msgRecusado: MSG_RECUSADO,
  });
  if (ehFalha(dados)) return dados;
  const ms = Date.now() - inicio;
  // Para conferir o cache nos logs: cache_read_input_tokens > 0 = acerto.
  if (dados.usage) console.log("uso", pedido.modo, pedido.tipoVistoria, modelo, `${ms}ms`, JSON.stringify(dados.usage));
  await registrarCusto({ origem: ctx.origem ?? "app", rota: ctx.rota ?? pedido.modo, modelo, modo: pol.modo_efetivo, dados, ms });
  if (dados.stop_reason === "refusal") {
    return falha(502, pedido.modo === "corrigir"
      ? "A IA não conseguiu corrigir este texto. Revise à mão."
      : "A IA não conseguiu descrever este item. Escreva à mão.");
  }
  if (dados.stop_reason === "max_tokens") return falha(502, "A resposta da IA veio incompleta. Tente de novo.");

  const json = textoDaResposta(dados);
  let resultado = texto(json?.texto);
  if (!resultado) return falha(502, "A IA respondeu fora do formato esperado. Tente de novo.");

  const alteracoes = pedido.modo === "corrigir" ? listaDeAlteracoes(json?.alteracoes) : [];
  const avisos = listaDeTextos(json?.avisos);
  // ENTRADA nunca leva reparo no texto (Tiago, 14/12/2026): o defeito fica, a ordem de reparo sai.
  if (tipoSemReparoNoTexto(pedido.tipoVistoria)) {
    const sem = tirarReparoDaEntrada(resultado);
    if (sem.removidos.length) {
      resultado = sem.texto;
      avisos.push(`Entrada não leva reparo: tirei "${sem.removidos.join('"; "')}" do texto. O defeito continua descrito.`);
    }
  }
  if (cortouPorOrcamento) avisos.unshift(AVISO_MINIMO);
  if (pedido.modo === "corrigir") {
    for (const n of numerosPerdidos(pedido.textoAtual, resultado)) {
      avisos.push(`Confira: o número ${n} do seu texto não aparece no texto corrigido.`);
    }
  }
  const dica = dicaVazamento(resultado, pedido.tipoVistoria);
  if (dica && !avisos.some((a) => /\bvaza/i.test(a))) avisos.push(dica);

  const corpo = {
    modo: pedido.modo,
    tipoVistoria: pedido.tipoVistoria,
    texto: termosDoPadrao(pedido.padraoImob ?? "", resultado),
    alteracoes,
    citados: listaDeTextos(json?.citados),
    avisos,
    defeitos: listaDeDefeitos(json?.defeitos),
    contagem: listaDeContagem(json?.contagem),
    // o app não passa o corretor de termos Renova por cima de um texto escrito no padrão da imobiliária
    ...(pedido.padraoImob ? { padraoProprio: true } : {}),
    modelo: typeof dados.model === "string" ? dados.model : modelo,
  };
  if (repeticao) lembrar(repeticao, corpo);
  return { corpo, uso: usoDe(dados) };
}
