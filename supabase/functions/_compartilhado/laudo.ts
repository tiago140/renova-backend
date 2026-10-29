// Leitor de laudos (núcleo compartilhado): prompt, esquema, validação da entrada e
// normalização da leitura. Saiu de ler-laudo/index.ts (v2) sem mudar o prompt.
// Usado por ler-laudo (app, grava a leitura do usuário logado) e nova-api (API pública: NÃO grava nada).

import { chamarAnthropic, ehFalha, falha, type FalhaIa, MODELO, sha256Curto, textoBruto, type Uso, usoDe } from "./anthropic.ts";
import { modeloPara, type Origem, politicaIa, registrarCusto } from "./custos.ts";

export { MODELO };
// O app espera 120 s; a IA tem até 115 s para o servidor ainda responder com erro amigável.
export const TIMEOUT_MS = 115_000;
export const MAX_PDF_B64 = 20_000_000; // ~15 MB de PDF (o limite da API é 32 MB por pedido)
export const MAX_TEXTO = 400_000;
export const MAX_NOME = 300;

export const TIPOS = ["entrada", "saida", "constatacao", "revistoria", "contestacao", "outro"] as const;
export const CERTEZAS = ["alta", "media", "baixa"] as const;
export const MEDIDORES = ["energia", "agua", "gas"] as const;

// System prompt FIXO (cache da Anthropic): nada que mude por pedido aqui.
export const SYSTEM = `Você lê laudos de vistoria de imóveis (PDF ou texto) de QUALQUER empresa (Renova, Guess, imobiliárias, outras) e transcreve o conteúdo para JSON, em português do Brasil. O resultado é usado para a vistoria de SAÍDA comparar item por item com a ENTRADA, e pode virar prova numa rescisão: a transcrição precisa ser completa e fiel.

REGRAS DE OURO
1. NUNCA descarte um item. Todo item numerado ou descrito de todo ambiente entra, na ordem do laudo, inclusive os sem texto (texto ""), os repetidos e os que parecem irrelevantes. Se o laudo declara o número de ambientes (ex.: "Ambientes: 16") e você encontrou outra quantidade, avise.
2. "texto" de cada item é FIEL ao laudo: copie a descrição como está, com a mesma grafia, inclusive erros de digitação, abreviações e maiúsculas. Não corrija, não resuma, não reescreva, não traduza termos. Só junte as quebras de linha e hifenizações do PDF numa linha corrida e tire o rótulo do item do começo ("1.1 - Paredes: de alvenaria..." → nome "Paredes", texto "de alvenaria..."). Rodapés, cabeçalhos de página, CRECI, telefone e "Impresso em" não fazem parte de nenhum item.
3. NUNCA invente. Campo que o laudo não traz fica "" (ou -1 / false conforme o campo). Não deduza endereço, data, nome nem leitura.
4. Fotos, links, QR codes e assinaturas não se transcrevem (só o texto).

CABEÇALHO
- "tipo": entrada | saida | constatacao | revistoria | contestacao | outro (pelo título: "VISTORIA DE ENTRADA", "Laudo de saída", "Re-vistoria"...).
- "data": data do laudo como aparece, de preferência "DD/MM/AAAA" (com a hora "HH:MM" se houver). Não use a data de impressão nem a data da assinatura se houver a data do laudo.
- "empresa": quem fez o laudo (imobiliária/vistoriadora no cabeçalho ou na assinatura).
- "codigoImovel": código/identificador do imóvel no laudo (ex.: o número antes do tipo do imóvel, "Id ...", "Cód. ..."); "" se não houver.
- "endereco": endereço completo do imóvel como está (rua, número, complemento, bairro/loteamento, cidade/UF).
- "tipoImovel": ex.: "Casa", "Apartamento", "Casa em condomínio", "Sala comercial" (como o laudo diz).
- "locatario": nome(s) do(s) locatário(s), se houver. "vistoriador": nome do vistoriador, se houver.

AMBIENTES E ITENS
- Um ambiente por título numerado ou destacado ("1. Fachada e Garagem", "Sala", "COZINHA"). "numero": o número como está ("1", "2"...; "" se não houver). "nome": o nome como está.
- Um item por descrição ("1.1 - Paredes: ...", "Teto:", "Piso -"). "numero": como está ("1.1", "3.2"; "" se não houver). "nome": o nome do item ("Paredes", "Teto", "Armário Embutido"). "texto": fiel (regra 2).
- Subitens: se o laudo hierarquiza (ex.: "3.2.1 - Gabinete" dentro de "3.2 - Pia", ou um item marcado como subitem/detalhe de outro), "subitem": true e "pai": o número do item pai (ou o nome, se não houver número). Caso contrário "subitem": false e "pai": "". Não invente hierarquia: itens no mesmo nível ficam todos com subitem false.
- Ambiente sem itens (ex.: "1. Imóvel" só com "1.1 - Ambientes" sem texto): entra assim mesmo, com o que houver.

MEDIDORES (energia | agua | gas) — um por medidor citado
- "ligado": "sim" (LIGADO/ligada/ativo), "nao" (DESLIGADO/cortado) ou "" se não diz.
- "numero": número de série / identificação do medidor (hidrômetro, relógio), se houver.
- "leitura": SÓ o número da leitura (dígitos, com os zeros à esquerda como está; vírgula decimal se houver). Se o valor no lugar da leitura tem letras misturadas com números (ex.: "Y17S023422", "A12B3456"), isso é o NÚMERO DE SÉRIE do medidor, não a leitura: coloque em "numero", deixe "leitura" "" e avise ("Água: o valor na leitura (…) parece o número de série do hidrômetro; a leitura não foi informada."). Se diz "ILEGÍVEL", "não informado" ou similar, "leitura" "" e avise.
- "naoPossui": true se o laudo diz que o imóvel não tem aquele medidor (ex.: "Gás: não possui"); senão false.

CHAVES
- "quantidade": total de chaves entregues se o laudo informa (número inteiro); -1 se não informa. "descricao": o que o laudo diz das chaves (ex.: "3 chaves da porta principal, 1 controle do portão"), fiel; "" se nada.

CONSIDERAÇÕES
- "consideracoes": as observações e ressalvas específicas deste imóvel/laudo (considerações iniciais e finais), fiéis. Textos padrão longos e genéricos (glossário de termos, cláusulas jurídicas repetidas em todo laudo da empresa) podem ser resumidos numa frase entre colchetes, ex.: "[glossário de estados de pintura e objetos]".

AVISOS E CONFIANÇA
- "avisos": curtos, em português: leitura de medidor que era número de série, leitura ilegível, quantidade de ambientes diferente da declarada, trecho ilegível/cortado no PDF, item cujo texto pode estar incompleto, página que parece faltar. Nada de aviso genérico.
- "confianca": "alta" (texto do PDF limpo, tudo encontrado), "media" (algum trecho duvidoso, layout confuso), "baixa" (PDF escaneado/ilegível em partes, ou muita coisa pode ter ficado de fora).

Responda somente com o objeto JSON do esquema.`;

export const ESQUEMA = {
  type: "object",
  properties: {
    tipo: { type: "string", enum: [...TIPOS] },
    data: { type: "string" },
    empresa: { type: "string" },
    codigoImovel: { type: "string" },
    endereco: { type: "string" },
    tipoImovel: { type: "string" },
    locatario: { type: "string" },
    vistoriador: { type: "string" },
    ambientes: {
      type: "array",
      items: {
        type: "object",
        properties: {
          numero: { type: "string" },
          nome: { type: "string" },
          itens: {
            type: "array",
            items: {
              type: "object",
              properties: {
                numero: { type: "string" },
                nome: { type: "string" },
                texto: { type: "string" },
                subitem: { type: "boolean" },
                pai: { type: "string" },
              },
              required: ["numero", "nome", "texto", "subitem", "pai"],
              additionalProperties: false,
            },
          },
        },
        required: ["numero", "nome", "itens"],
        additionalProperties: false,
      },
    },
    medidores: {
      type: "array",
      items: {
        type: "object",
        properties: {
          tipo: { type: "string", enum: [...MEDIDORES] },
          ligado: { type: "string", enum: ["sim", "nao", ""] },
          numero: { type: "string" },
          leitura: { type: "string" },
          naoPossui: { type: "boolean" },
        },
        required: ["tipo", "ligado", "numero", "leitura", "naoPossui"],
        additionalProperties: false,
      },
    },
    chaves: {
      type: "object",
      properties: { quantidade: { type: "integer" }, descricao: { type: "string" } },
      required: ["quantidade", "descricao"],
      additionalProperties: false,
    },
    consideracoes: { type: "string" },
    avisos: { type: "array", items: { type: "string" } },
    confianca: { type: "string", enum: [...CERTEZAS] },
  },
  required: [
    "tipo", "data", "empresa", "codigoImovel", "endereco", "tipoImovel", "locatario", "vistoriador",
    "ambientes", "medidores", "chaves", "consideracoes", "avisos", "confianca",
  ],
  additionalProperties: false,
};

export interface Item {
  numero: string;
  nome: string;
  texto: string;
  subitem: boolean;
  pai: string;
}
export interface Ambiente {
  numero: string;
  nome: string;
  itens: Item[];
}
export interface Medidor {
  tipo: typeof MEDIDORES[number];
  ligado: boolean | null;
  numero: string;
  leitura: string;
  naoPossui: boolean;
}
export interface Laudo {
  tipo: string;
  data: string;
  empresa: string;
  codigoImovel: string;
  endereco: string;
  tipoImovel: string;
  locatario: string;
  vistoriador: string;
  ambientes: Ambiente[];
  medidores: Medidor[];
  chaves: { quantidade: number | null; descricao: string };
  consideracoes: string;
  avisos: string[];
  confianca: string;
}

export const txt = (v: unknown): string => (typeof v === "string" ? v.trim() : "");
// deno-lint-ignore no-explicit-any
export const lista = (v: unknown): any[] => (Array.isArray(v) ? v : []);

export const NOME_MEDIDOR: Record<Medidor["tipo"], string> = { energia: "Energia", agua: "Água", gas: "Gás" };

/** Normaliza a resposta da IA e aplica as redes de segurança (leitura × série). */
export function normalizarLaudo(j: Record<string, unknown>): Laudo {
  const avisos: string[] = [];
  for (const a of lista(j.avisos)) {
    const t = txt(a);
    if (t && !avisos.includes(t)) avisos.push(t);
  }
  const ambientes: Ambiente[] = lista(j.ambientes)
    .filter((a) => a && typeof a === "object")
    .map((a) => ({
      numero: txt(a.numero),
      nome: txt(a.nome),
      itens: lista(a.itens)
        .filter((i) => i && typeof i === "object")
        .map((i) => ({
          numero: txt(i.numero),
          nome: txt(i.nome),
          texto: txt(i.texto),
          subitem: i.subitem === true,
          pai: i.subitem === true ? txt(i.pai) : "",
        })),
    }));

  const medidores: Medidor[] = [];
  for (const m of lista(j.medidores)) {
    if (!m || typeof m !== "object") continue;
    const tipo = (MEDIDORES as readonly string[]).includes(txt(m.tipo)) ? txt(m.tipo) as Medidor["tipo"] : null;
    if (!tipo) continue;
    let numero = txt(m.numero);
    let leitura = txt(m.leitura);
    // Leitura com letras = número de série no lugar da leitura.
    if (leitura && /[A-Za-z]/.test(leitura)) {
      const pareceSerie = /\d/.test(leitura) && !/ileg|n[aã]o|inform/i.test(leitura);
      if (pareceSerie && !numero) numero = leitura;
      const msg = pareceSerie
        ? `${NOME_MEDIDOR[tipo]}: o valor na leitura (${leitura}) parece o número de série do medidor; a leitura não foi informada.`
        : `${NOME_MEDIDOR[tipo]}: leitura não informada no laudo (${leitura}).`;
      if (!avisos.some((a) => a.includes(leitura))) avisos.push(msg);
      leitura = "";
    }
    leitura = leitura.replace(/[^\d.,]/g, "");
    const l = txt(m.ligado);
    medidores.push({
      tipo,
      ligado: l === "sim" ? true : l === "nao" ? false : null,
      numero,
      leitura,
      naoPossui: m.naoPossui === true,
    });
  }

  const ch = (j.chaves && typeof j.chaves === "object" ? j.chaves : {}) as Record<string, unknown>;
  const q = typeof ch.quantidade === "number" && Number.isFinite(ch.quantidade) && ch.quantidade >= 0
    ? Math.round(ch.quantidade)
    : null;

  return {
    tipo: (TIPOS as readonly string[]).includes(txt(j.tipo)) ? txt(j.tipo) : "outro",
    data: txt(j.data),
    empresa: txt(j.empresa),
    codigoImovel: txt(j.codigoImovel),
    endereco: txt(j.endereco),
    tipoImovel: txt(j.tipoImovel),
    locatario: txt(j.locatario),
    vistoriador: txt(j.vistoriador),
    ambientes,
    medidores,
    chaves: { quantidade: q, descricao: txt(ch.descricao) },
    consideracoes: txt(j.consideracoes),
    avisos,
    confianca: (CERTEZAS as readonly string[]).includes(txt(j.confianca)) ? txt(j.confianca) : "media",
  };
}

/** Extrai o primeiro objeto JSON do texto (tolera texto antes/depois e cercas ```). */
export function extrairJson(texto: string): Record<string, unknown> | null {
  const ini = texto.indexOf("{");
  const fim = texto.lastIndexOf("}");
  if (ini < 0 || fim <= ini) return null;
  try {
    const v = JSON.parse(texto.slice(ini, fim + 1));
    return v && typeof v === "object" && !Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
}

// Assinatura do prompt do leitor (log ao iniciar e GET /v1/saude da nova-api). Não muda nenhuma resposta.
export const assinaturaLaudo: Promise<string> = sha256Curto(SYSTEM);
assinaturaLaudo.then((h) => console.log("padrao-renova laudo", h)).catch(() => {});

/** Entrada já validada: PDF em base64 (sem o prefixo data:) ou o texto do laudo. */
export interface EntradaLaudo {
  pdf: string;
  texto: string;
  nomeArquivo: string;
}

/** Valida {pdfBase64?, texto?, nomeArquivo?}. Mesmas mensagens e status da ler-laudo v2. */
export function validarEntradaLaudo(corpo: Record<string, unknown>): EntradaLaudo | FalhaIa {
  const nomeArquivo = txt(corpo.nomeArquivo).slice(0, MAX_NOME);
  const pdf = typeof corpo.pdfBase64 === "string"
    ? corpo.pdfBase64.replace(/^data:[^,]*,/, "").replace(/\s+/g, "")
    : "";
  const texto = typeof corpo.texto === "string" ? corpo.texto.trim() : "";
  if (!pdf && !texto) return falha(400, "Mande o PDF do laudo (pdfBase64) ou o texto.");
  if (pdf) {
    if (pdf.length > MAX_PDF_B64) return falha(413, "PDF grande demais (máx. ~15 MB). Mande o texto do laudo.");
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(pdf)) return falha(400, "O PDF não está em base64 válido.");
    if (!pdf.startsWith("JVBER")) return falha(400, "O arquivo não parece ser um PDF.");
  } else if (texto.length > MAX_TEXTO) {
    return falha(413, `Texto grande demais (máx. ${MAX_TEXTO} caracteres).`);
  }
  return { pdf, texto, nomeArquivo };
}

export interface Leitura {
  laudo: Laudo;
  modelo: string;
  uso: Uso;
}

/** Lê o laudo com a IA e devolve a leitura normalizada (não grava nada). */
export async function executarLeitura(chave: string, e: EntradaLaudo, ctx: { origem?: Origem } = {}): Promise<Leitura | FalhaIa> {
  const pol = await politicaIa();
  const modelo = modeloPara(pol, "ler_laudo");
  const conteudo: unknown[] = e.pdf
    ? [{ type: "document", source: { type: "base64", media_type: "application/pdf", data: e.pdf } }]
    : [{ type: "text", text: `Texto extraído do laudo:\n<laudo>\n${e.texto}\n</laudo>` }];
  conteudo.push({
    type: "text",
    text: `${e.nomeArquivo ? `Arquivo: ${e.nomeArquivo}\n` : ""}Transcreva este laudo completo para o JSON do esquema, sem descartar nenhum item.`,
  });

  const inicio = Date.now();
  const dados = await chamarAnthropic(chave, {
    modelo,
    system: SYSTEM,
    esquema: ESQUEMA,
    esforco: "medium",
    conteudo,
    timeoutMs: TIMEOUT_MS,
    maxTokens: 32000,
    msgTempo: "A leitura do laudo demorou demais. Tente de novo ou mande um laudo menor.",
    recusados: [400, 413],
    msgRecusado: "A IA não aceitou este arquivo (PDF protegido, corrompido ou grande demais).",
  });
  if (ehFalha(dados)) return dados;
  const ms = Date.now() - inicio;
  if (dados.usage) console.log("uso", "ler-laudo", modelo, `${ms}ms`, JSON.stringify(dados.usage));
  await registrarCusto({ origem: ctx.origem ?? "app", rota: "ler_laudo", modelo, modo: pol.modo_efetivo, dados, ms });
  if (dados.stop_reason === "refusal") return falha(502, "A IA não conseguiu ler este laudo.");
  if (dados.stop_reason === "max_tokens") {
    return falha(502, "O laudo é longo demais para ler de uma vez. Divida o PDF e tente de novo.");
  }
  const json = extrairJson(textoBruto(dados));
  if (!json || !Array.isArray(json.ambientes)) return falha(502, "A IA respondeu fora do formato esperado. Tente de novo.");

  return {
    laudo: normalizarLaudo(json),
    modelo: typeof dados.model === "string" ? dados.model : modelo,
    uso: usoDe(dados),
  };
}
