// "Ler pela foto" (03/12/2026): a Nova lê na foto o que o vistoriador teria de digitar.
//  - medidor: nº do medidor e leitura do visor;
//  - chaves: quantas chaves, controles e tags aparecem;
//  - estado: estado de conservação/pintura do item, só entre as opções que o app mandou.
// Sempre Haiku (barato), resposta curta. Nada é aplicado sem o vistoriador ver; certeza baixa não é usada no app.

import { chamarAnthropic, ehFalha, falha, type FalhaIa } from "../_compartilhado/anthropic.ts";
import { HAIKU, registrarCusto } from "../_compartilhado/custos.ts";

export const MAX_FOTOS_LER = 3;
const MAX_FOTO_B64 = 1_500_000;
export const MODOS_LER = ["medidor", "chaves", "estado"] as const;
export type ModoLer = typeof MODOS_LER[number];
const CONF = ["alta", "media", "baixa"];

export interface CampoEstado {
  id: string;
  rotulo: string;
  opcoes: string[];
}

export interface PedidoLer {
  modo: ModoLer;
  fotos: string[];
  item: string;
  ambiente: string;
  tipoMedidor: string;
  campos: CampoEstado[];
}

export function validarLer(b: unknown): PedidoLer | string {
  if (typeof b !== "object" || b === null || Array.isArray(b)) return "O pedido deve ser um objeto JSON.";
  const o = b as Record<string, unknown>;
  const modo = String(o.modo ?? "");
  if (!(MODOS_LER as readonly string[]).includes(modo)) return "Modo inválido (medidor, chaves ou estado).";
  if (!Array.isArray(o.fotos) || !o.fotos.length) return "Mande ao menos uma foto.";
  const fotos: string[] = [];
  for (const f of o.fotos.slice(0, MAX_FOTOS_LER)) {
    if (typeof f !== "string" || !f) return "Foto inválida.";
    const limpa = f.replace(/^data:image\/[a-z]+;base64,/, "");
    if (limpa.length > MAX_FOTO_B64) return "Foto grande demais.";
    fotos.push(limpa);
  }
  const t = (v: unknown, max = 120) => (typeof v === "string" ? v.trim().slice(0, max) : "");
  const campos: CampoEstado[] = [];
  if (Array.isArray(o.campos)) {
    for (const c of o.campos.slice(0, 6)) {
      if (typeof c !== "object" || c === null) continue;
      const r = c as Record<string, unknown>;
      const opcoes = Array.isArray(r.opcoes) ? r.opcoes.map((x) => t(x, 40)).filter(Boolean).slice(0, 8) : [];
      if (t(r.id, 40) && opcoes.length) campos.push({ id: t(r.id, 40), rotulo: t(r.rotulo, 60), opcoes });
    }
  }
  if (modo === "estado" && !campos.length) return "Mande os campos de estado com as opções.";
  return { modo: modo as ModoLer, fotos, item: t(o.item), ambiente: t(o.ambiente), tipoMedidor: t(o.tipoMedidor, 20), campos };
}

const BASE = `Você é a Nova, assistente de vistoria de imóveis da Renova (Brasil). Leia SÓ o que está visível nas fotos. Nunca invente nem presuma. Se não dá para ler com segurança, devolva vazio e confiança "baixa".`;

function sistema(p: PedidoLer): { system: string; esquema: unknown } {
  if (p.modo === "medidor") {
    return {
      system: `${BASE}
Tarefa: medidor de ${p.tipoMedidor || "consumo"} (energia, água ou gás).
- "numero": o número de série/identificação do medidor impresso na placa ou etiqueta (letras e dígitos, sem espaços extras). Não confunda com a leitura nem com o ano de fabricação.
- "leitura": só os dígitos inteiros do mostrador/visor de consumo (roletes ou display), da esquerda para a direita, sem a parte decimal (rolete vermelho ou após a vírgula). Sem pontos.
- "confianca": "alta" só se todos os dígitos estão nítidos.`,
      esquema: {
        type: "object", additionalProperties: false, required: ["numero", "leitura", "confianca"],
        properties: { numero: { type: "string" }, leitura: { type: "string" }, confianca: { type: "string", enum: CONF } },
      },
    };
  }
  if (p.modo === "chaves") {
    return {
      system: `${BASE}
Tarefa: contar as chaves entregues do imóvel nas fotos.
- "quantidade": total de chaves + controles de portão + tags/cartões de acesso visíveis. Se a mesma chave aparece em duas fotos, conte uma vez.
- "descricao": curta, no padrão do laudo, ex.: "três chaves simples, uma tetra e um controle do portão". Números por extenso.
- "confianca": "alta" só se todas estão separadas e visíveis (sem sobreposição que esconda alguma).`,
      esquema: {
        type: "object", additionalProperties: false, required: ["quantidade", "descricao", "confianca"],
        properties: { quantidade: { type: "integer" }, descricao: { type: "string" }, confianca: { type: "string", enum: CONF } },
      },
    };
  }
  const lista = p.campos.map((c) => `- ${c.id} (${c.rotulo}): ${c.opcoes.join(" | ")}`).join("\n");
  return {
    system: `${BASE}
Tarefa: estado do item "${p.item}"${p.ambiente ? ` (${p.ambiente})` : ""} pelas fotos. Para cada campo, escolha UMA das opções exatamente como escrita, ou vazio se a foto não mostra.
Campos:
${lista}
Critérios: "novo"/"nova" só sem nenhum sinal de uso; "em bom estado" com uso leve normal; "com desgastes"/"velha" com marcas, manchas, riscos ou descascado visíveis; "danificado" com quebra, trinca, furo ou peça faltando. Na dúvida entre dois, confiança "media". Funcionamento não se vê em foto: nunca responda isso.`,
    esquema: {
      type: "object", additionalProperties: false, required: ["respostas"],
      properties: {
        respostas: {
          type: "array",
          items: {
            type: "object", additionalProperties: false, required: ["campo", "valor", "confianca", "motivo"],
            properties: { campo: { type: "string" }, valor: { type: "string" }, confianca: { type: "string", enum: CONF }, motivo: { type: "string" } },
          },
        },
      },
    },
  };
}

/** Limpa a resposta: medidor só dígitos na leitura; estado só com opção que o app mandou. */
// deno-lint-ignore no-explicit-any
export function normalizarLeitura(p: PedidoLer, j: any): Record<string, unknown> | null {
  if (typeof j !== "object" || j === null) return null;
  const conf = CONF.includes(String(j.confianca)) ? String(j.confianca) : "baixa";
  if (p.modo === "medidor") {
    const leitura = String(j.leitura ?? "").replace(/\D/g, "").slice(0, 12);
    const numero = String(j.numero ?? "").replace(/\s+/g, "").toUpperCase().slice(0, 24);
    return { numero, leitura, confianca: leitura || numero ? conf : "baixa" };
  }
  if (p.modo === "chaves") {
    const q = Number.isInteger(j.quantidade) && j.quantidade >= 0 && j.quantidade < 60 ? j.quantidade : 0;
    return { quantidade: q, descricao: String(j.descricao ?? "").trim().slice(0, 160), confianca: q ? conf : "baixa" };
  }
  const porId = new Map(p.campos.map((c) => [c.id, c]));
  const respostas = [];
  for (const r of Array.isArray(j.respostas) ? j.respostas : []) {
    const c = porId.get(String(r?.campo ?? ""));
    if (!c) continue;
    const valor = c.opcoes.find((o) => o.toLowerCase() === String(r.valor ?? "").trim().toLowerCase());
    if (!valor) continue;
    respostas.push({ campo: c.id, valor, confianca: CONF.includes(String(r.confianca)) ? r.confianca : "baixa", motivo: String(r.motivo ?? "").slice(0, 140) });
  }
  return { respostas };
}

export async function executarLer(chaveIa: string, p: PedidoLer): Promise<{ corpo: Record<string, unknown> } | FalhaIa> {
  const { system, esquema } = sistema(p);
  const conteudo: unknown[] = [];
  p.fotos.forEach((data, i) => {
    conteudo.push({ type: "text", text: `Foto ${i + 1}` });
    conteudo.push({ type: "image", source: { type: "base64", media_type: "image/jpeg", data } });
  });
  conteudo.push({ type: "text", text: "Responda no formato pedido." });
  const inicio = Date.now();
  const dados = await chamarAnthropic(chaveIa, {
    modelo: HAIKU,
    pensamento: "desligado",
    system,
    esquema,
    esforco: "low",
    conteudo,
    timeoutMs: 30_000,
    maxTokens: 600,
    msgTempo: "A Nova demorou demais para ler a foto.",
    recusados: [400],
    msgRecusado: "A Nova não aceitou a foto.",
  });
  if (ehFalha(dados)) return dados;
  await registrarCusto({ origem: "app", rota: "descrever", modelo: HAIKU, modo: "economico", dados, ms: Date.now() - inicio });
  if (dados.stop_reason === "refusal" || dados.stop_reason === "max_tokens") return falha(502, "A Nova não conseguiu ler a foto.");
  // deno-lint-ignore no-explicit-any
  const texto = (dados.content ?? []).filter((b: any) => b?.type === "text").map((b: any) => b.text).join("");
  let json: unknown = null;
  try {
    json = JSON.parse(texto);
  } catch { /* null */ }
  const r = normalizarLeitura(p, json);
  return r ? { corpo: r } : falha(502, "A Nova respondeu fora do formato esperado.");
}
