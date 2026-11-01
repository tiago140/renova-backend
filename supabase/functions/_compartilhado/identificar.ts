// "Lens" da Renova: a Nova olha 1 a 3 fotos de um item que o vistoriador não sabe nomear (ou não está no
// catálogo) e sugere nome, família da ficha, marca e modelo. O vistoriador sempre confirma.
// Marca só com texto legível na foto (etiqueta, placa, logotipo); nunca se presume pelo tipo do aparelho.

import { chamarAnthropic, ehFalha, falha, type FalhaIa } from "./anthropic.ts";
import { registrarCusto, SONNET } from "./custos.ts";

export const MAX_FOTOS_IDENTIFICAR = 3;
const MAX_FOTO_B64 = 1_500_000; // ~1,5 MB em base64 por foto

/** Ids das fichas do app (assets/fichas_itens.json). "generica" = nenhuma serviu. */
export const FAMILIAS = [
  "teto", "parede", "porta", "janela", "piso", "portao", "planejado", "pia_gabinete", "box", "vaso", "chuveiro",
  "acessorios_banheiro", "banheira", "piscina", "eletrodomestico", "moveis", "utensilios", "ar_condicionado",
  "luminaria", "cortina_persiana", "guarda_corpo", "churrasqueira", "tanque", "aquecedor", "jardim", "medidores",
  "chaves", "generica",
] as const;
export type Familia = typeof FAMILIAS[number];

export const CONFIANCAS = ["alta", "media", "baixa"] as const;

export const SYSTEM_IDENTIFICAR = `Você é a Nova, assistente de vistoria de imóveis da Renova (Brasil). O vistoriador fotografou um item da casa que não sabe nomear ou que não está na lista do app. Diga o que é, em português do Brasil, no vocabulário de vistoria.

Regras:
- "nome": nome comum, no singular, curto (1 a 4 palavras), como um vistoriador escreveria no laudo. Ex.: "Ventilador de teto", "Cooktop por indução", "Interfone", "Lustre". Sem marca no nome.
- "familia": a ficha do app que melhor serve, escolhida SÓ da lista permitida. Se nenhuma serve, "generica".
- "marca" e "modelo": só se estiverem LEGÍVEIS na foto (etiqueta, placa, logotipo, texto impresso). Nunca presuma a marca pelo formato, pela cor ou pelo tipo de aparelho. Sem evidência, devolva texto vazio.
- "onde": onde o item costuma ficar presa na casa: "teto", "parede", "piso", "janela", "porta", "bancada" ou "outro".
- "confianca": "alta" só se o item é inequívoco; "baixa" se a foto não permite ter certeza (então o app pede para o vistoriador escolher).
- "observacao": uma frase curta com algo útil que a foto mostra (ex.: "etiqueta de voltagem ilegível"), ou vazio. Não descreva estado de conservação nem defeitos.
- Não invente nada que a foto não mostre.`;

export const ESQUEMA_IDENTIFICAR = {
  type: "object",
  additionalProperties: false,
  required: ["nome", "familia", "marca", "modelo", "onde", "confianca", "observacao"],
  properties: {
    nome: { type: "string" },
    familia: { type: "string", enum: [...FAMILIAS] },
    marca: { type: "string" },
    modelo: { type: "string" },
    onde: { type: "string", enum: ["teto", "parede", "piso", "janela", "porta", "bancada", "outro"] },
    confianca: { type: "string", enum: [...CONFIANCAS] },
    observacao: { type: "string" },
  },
};

export interface PedidoIdentificar {
  fotos: string[];
  ambiente: string;
  itemPai: string;
}

export function validarIdentificar(b: unknown): PedidoIdentificar | string {
  if (typeof b !== "object" || b === null || Array.isArray(b)) return "O pedido deve ser um objeto JSON.";
  const o = b as Record<string, unknown>;
  if (!Array.isArray(o.fotos) || !o.fotos.length) return "Mande ao menos uma foto do item.";
  if (o.fotos.length > MAX_FOTOS_IDENTIFICAR) return `Mande no máximo ${MAX_FOTOS_IDENTIFICAR} fotos.`;
  const fotos: string[] = [];
  for (const f of o.fotos) {
    if (typeof f !== "string" || !f) return "Foto inválida.";
    const limpa = f.replace(/^data:image\/[a-z]+;base64,/, "");
    if (limpa.length > MAX_FOTO_B64) return "Foto grande demais.";
    fotos.push(limpa);
  }
  const t = (v: unknown) => (typeof v === "string" ? v.trim().slice(0, 120) : "");
  return { fotos, ambiente: t(o.ambiente), itemPai: t(o.itemPai) };
}

export interface Identificacao {
  nome: string;
  familia: Familia;
  marca: string;
  modelo: string;
  onde: string;
  confianca: "alta" | "media" | "baixa";
  observacao: string;
}

/** Valida a resposta da IA. Nome vazio = resposta inútil (null). Família fora da lista vira "generica". */
export function normalizarIdentificacao(j: unknown): Identificacao | null {
  if (typeof j !== "object" || j === null) return null;
  const o = j as Record<string, unknown>;
  const s = (v: unknown, max = 120) => (typeof v === "string" ? v.trim().slice(0, max) : "");
  const nome = s(o.nome, 60);
  if (!nome) return null;
  const familia = (FAMILIAS as readonly string[]).includes(String(o.familia)) ? (o.familia as Familia) : "generica";
  const confianca = (CONFIANCAS as readonly string[]).includes(String(o.confianca)) ? (o.confianca as Identificacao["confianca"]) : "baixa";
  const marca = s(o.marca, 60);
  return {
    nome,
    familia,
    marca,
    modelo: s(o.modelo, 60),
    onde: s(o.onde, 20) || "outro",
    confianca,
    observacao: s(o.observacao, 200),
  };
}

export async function executarIdentificar(chaveIa: string, p: PedidoIdentificar): Promise<{ corpo: Identificacao } | FalhaIa> {
  const conteudo: unknown[] = [];
  p.fotos.forEach((data, i) => {
    conteudo.push({ type: "text", text: `Foto ${i + 1}` });
    conteudo.push({ type: "image", source: { type: "base64", media_type: "image/jpeg", data } });
  });
  const contexto = [p.ambiente && `Ambiente: ${p.ambiente}.`, p.itemPai && `Item principal onde ele fica: ${p.itemPai}.`].filter(Boolean).join(" ");
  conteudo.push({ type: "text", text: `${contexto} Identifique o item fotografado.`.trim() });

  const inicio = Date.now();
  const dados = await chamarAnthropic(chaveIa, {
    modelo: SONNET,
    system: SYSTEM_IDENTIFICAR,
    esquema: ESQUEMA_IDENTIFICAR,
    esforco: "low",
    conteudo,
    timeoutMs: 40_000,
    maxTokens: 1500,
    msgTempo: "A Nova demorou demais para identificar. Tente de novo.",
    recusados: [400],
    msgRecusado: "A Nova não aceitou as fotos. Tire outra e tente de novo.",
  });
  if (ehFalha(dados)) return dados;
  await registrarCusto({ origem: "app", rota: "descrever", modelo: SONNET, modo: "completo", dados, ms: Date.now() - inicio });
  if (dados.stop_reason === "refusal") return falha(502, "A Nova não conseguiu identificar este item. Digite o nome.");
  if (dados.stop_reason === "max_tokens") return falha(502, "A resposta da Nova veio incompleta. Tente de novo.");
  // deno-lint-ignore no-explicit-any
  const texto = (dados.content ?? []).filter((b: any) => b?.type === "text").map((b: any) => b.text).join("");
  let json: unknown = null;
  try {
    json = JSON.parse(texto);
  } catch { /* cai no null */ }
  const r = normalizarIdentificacao(json);
  if (!r) return falha(502, "A Nova respondeu fora do formato esperado. Tente de novo.");
  return { corpo: r };
}
