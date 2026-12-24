// Leitor FIXO do laudo no layout padrão da Renova (o do sistema antigo), sem IA e sem custo.
//
// Quem decide é o LAYOUT, nunca o nome da empresa: a capa leva o nome da imobiliária, mas a estrutura é sempre a mesma.
// Layout (de cima para baixo):
//   <EMPRESA> · VISTORIA DE <TIPO> · "Data do Laudo:" · "Imóvel: <código> | <tipo> | <endereço>" · campos opcionais
//   (Metragem, Faxinado, Mobiliado, Locadores, Locatários) · "Ambientes: <N> - TOTAL DE <F> FOTOS/VÍDEOS"
//   Seções, em título centralizado e em qualquer ordem: CONSIDERAÇÕES INICIAIS · MEDIDORES · AMBIENTES ·
//   CONSIDERAÇÕES FINAIS · CUIDADOS AO IMÓVEL · CONTESTAÇÃO DE VISTORIA
//   Ambiente: "1. Nome" · Item: "1.1 - Nome: texto" · Subitem: "1.1.1 - Nome: texto" (pai = 1.1)
//   Depois dos itens de cada ambiente vêm as fotos: legenda "1.1 - NOME" (maiúscula, sem dois-pontos) e data/hora.
//   Cabeçalho (empresa) e rodapé (dados da empresa) se repetem em toda página.
//
// Na dúvida NÃO lê: total de ambientes diferente do declarado, numeração com buraco ou ambiente sem item → {ok: false}.
// Função pura: recebe as linhas de cada página (linhasDaPagina) e devolve o mesmo Laudo da leitura por IA.
import type { Ambiente, Item, Laudo } from "./laudo.ts";

/** Pedaço de texto do PDF (getTextContent do pdf.js): x/y da origem, largura. */
export interface Pedaco { str: string; x: number; y: number; w: number }

/** citaRenova: o nome da Renova aparece no laudo (capa, rodapé ou textos). Só ajuda o selo; não decide o layout. */
export type LeituraPadrao = { ok: true; laudo: Laudo; citaRenova: boolean } | { ok: false; reconhecido: boolean; motivo: string };

/** Junta os pedaços da página em linhas (de cima para baixo). Vão largo entre pedaços (colunas) vira dois espaços. */
export function linhasDaPagina(ps: Pedaco[]): string[] {
  const linhas: { y: number; ps: Pedaco[] }[] = [];
  for (const p of ps.filter((q) => q.str.trim()).sort((a, b) => b.y - a.y)) {
    const l = linhas.at(-1);
    if (l && Math.abs(l.y - p.y) <= 2.5) l.ps.push(p);
    else linhas.push({ y: p.y, ps: [p] });
  }
  return linhas.map((l) => {
    let t = "", fim = 0;
    for (const p of l.ps.sort((a, b) => a.x - b.x)) {
      const vao = p.x - fim;
      if (t) t += vao > 8 ? "  " : vao > 0.8 && !/\s$/.test(t) && !/^\s/.test(p.str) ? " " : "";
      t += p.str;
      fim = p.x + p.w;
    }
    return t.trim();
  });
}

const chapa = (s: string) => s.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toUpperCase().replace(/\s+/g, " ").trim();
const SECOES = ["CONSIDERACOES INICIAIS", "MEDIDORES", "AMBIENTES", "CONSIDERACOES FINAIS", "CUIDADOS AO IMOVEL", "CONTESTACAO DE VISTORIA"];
const DATA_HORA = /\d{2}\/\d{2}\/\d{4} \d{2}:\d{2}:\d{2}/;
const ITEM = /^(\d+(?:\.\d+){1,2}) - ([^:]{1,80}):\s*(.*)$/;
const LEGENDA = /^\d+(?:\.\d+){1,2} - [^:]*$/;
const TIPOS: [RegExp, string][] = [
  [/RE-? ?VISTORIA/, "revistoria"], [/CONSTATACAO/, "constatacao"], [/CONTESTACAO/, "contestacao"], [/ENTRADA/, "entrada"], [/SAIDA/, "saida"],
];

/** Tira cabeçalho e rodapé: a primeira e a última linha que se repetem na maioria das páginas. */
function semMoldura(paginas: string[][]): string[] {
  const conta = new Map<string, number>();
  const pontas = (p: string[]) => [...new Set([p[0], p.at(-1)].filter((l): l is string => !!l).map(chapa))];
  for (const p of paginas) for (const l of pontas(p)) conta.set(l, (conta.get(l) ?? 0) + 1);
  const repetida = (l: string | undefined) => !!l && paginas.length > 1 && (conta.get(chapa(l)) ?? 0) > paginas.length / 2;
  return paginas.flatMap((p) => p.slice(repetida(p[0]) ? 1 : 0, repetida(p.at(-1)) ? -1 : undefined));
}

/** Junta as linhas de um texto corrido. Palavra partida no fim da linha ("porta-" + "papel") fica com o hífen. */
const emenda = (a: string, b: string) => (!a ? b : /[a-zà-ú]-$/i.test(a) ? a + b : `${a} ${b}`);

export function lerLaudoPadrao(paginas: string[][]): LeituraPadrao {
  const nao = (reconhecido: boolean, motivo: string): LeituraPadrao => ({ ok: false, reconhecido, motivo });
  const empresa = paginas[0]?.[0]?.trim() ?? "";
  const linhas = semMoldura(paginas);

  const secoes = new Map<string, string[]>();
  let atual = "CAPA";
  for (const l of linhas) {
    const c = chapa(l);
    // Dentro de AMBIENTES, "MEDIDORES" também é legenda de foto; repetir a seção só continua nela.
    if (SECOES.includes(c)) { atual = c; if (!secoes.has(c)) secoes.set(c, []); continue; }
    (secoes.get(atual) ?? secoes.set(atual, []).get(atual)!).push(l);
  }

  // ---- Capa
  const capa = secoes.get("CAPA") ?? [];
  const ROTULO = /^(Data do Laudo|Impresso em|Im[óo]vel|Metragem|Faxinado|Mobiliado|Ambientes|Locador[^\s:]*|Locat[áa]ri[^\s:]*|Vistoriador[^\s:]*)\s*:?\s+(.*)$/i;
  const campos = new Map<string, string>();
  let rotulo = "";
  for (const l of capa) {
    if (/^VISUALIZACAO EXTERNA/.test(chapa(l))) break;
    const m = l.match(ROTULO);
    if (m) { rotulo = chapa(m[1]).replace(/\(.*$/, ""); campos.set(rotulo, m[2].trim()); }
    else if (rotulo) campos.set(rotulo, `${campos.get(rotulo)}\n${l.trim()}`);
  }
  const campo = (ini: string) => [...campos].find(([k]) => k.startsWith(ini))?.[1] ?? "";
  const titulo = capa.map(chapa).find((l) => /^(RE-? ?)?VISTORIA( DE [A-Z]+)?$|^LAUDO DE [A-Z]+$/.test(l)) ?? "";
  const data = campo("DATA DO LAUDO").match(/\d{2}\/\d{2}\/\d{4}(?: \d{2}:\d{2})?/)?.[0] ?? "";
  const imovel = campo("IMOVEL").replace(/\n/g, " ").split("|").map((s) => s.trim());
  const declarado = Number(campo("AMBIENTES").match(/^(\d+) - TOTAL DE/i)?.[1] ?? NaN);
  if (!titulo || !data || imovel.length < 3 || !Number.isFinite(declarado) || !secoes.has("AMBIENTES")) {
    return nao(false, "O PDF não está no layout padrão da Renova.");
  }

  // ---- Ambientes e itens
  const ambientes: Ambiente[] = [];
  let amb: Ambiente | null = null;
  let item: Item | null = null;
  const corpo = secoes.get("AMBIENTES")!;
  for (const [n, l] of corpo.entries()) {
    const a = l.match(/^(\d+)\. (.+)$/);
    // Título de ambiente: o próximo número E logo abaixo o seu item 1 (senão é texto de item que começa com número).
    if (a && Number(a[1]) === ambientes.length + 1 && corpo.slice(n + 1, n + 3).some((x) => x.startsWith(`${a[1]}.1 - `))) {
      amb = { numero: a[1], nome: a[2].trim(), itens: [] };
      ambientes.push(amb);
      item = null;
      continue;
    }
    const i = l.match(ITEM);
    if (i && amb && i[1].split(".")[0] === amb.numero) {
      const sub = i[1].split(".").length === 3;
      item = { numero: i[1], nome: i[2].trim(), texto: i[3].trim(), subitem: sub, pai: sub ? i[1].replace(/\.\d+$/, "") : "" };
      amb.itens.push(item);
      continue;
    }
    // Fotos: a legenda ou a data/hora encerram o texto do item.
    if (LEGENDA.test(l) || DATA_HORA.test(l)) { item = null; continue; }
    if (item) item.texto = emenda(item.texto, l);
    else if (amb && !amb.itens.length) amb.nome += ` ${l}`; // nome de ambiente em duas linhas
  }
  if (ambientes.length !== declarado) return nao(true, `O laudo declara ${declarado} ambientes e foram encontrados ${ambientes.length}.`);
  for (const a of ambientes) {
    if (!a.itens.length) return nao(true, `Ambiente ${a.numero} (${a.nome}) sem nenhum item.`);
    let n = 0, s = 0;
    for (const i of a.itens) {
      const p = i.numero.split(".").map(Number);
      const certo = p.length === 2 ? p[1] === n + 1 : p[1] === n && p[2] === s + 1;
      if (!certo) return nao(true, `Numeração fora de ordem no item ${i.numero}.`);
      if (p.length === 2) { n = p[1]; s = 0; } else s = p[2];
    }
  }

  // ---- Medidores
  const avisos: string[] = [];
  const medidores: Laudo["medidores"] = [];
  for (const l of secoes.get("MEDIDORES") ?? []) {
    const m = l.match(/^(Energia|[ÁA]gua|G[áa]s):\s*(.*?)\s*[ÚU]ltima leitura:\s*(.*)$/i);
    if (!m) continue;
    const tipo = chapa(m[1]) === "ENERGIA" ? "energia" : chapa(m[1]) === "AGUA" ? "agua" : "gas";
    const v = chapa(m[2]);
    const naoPossui = /NAO (POSSUI|TEM|HA)/.test(v);
    const estado = /^LIGAD[OA]$/.test(v) ? true : /^(DESLIGAD|CORTAD)[OA]$/.test(v) ? false : null;
    const bruta = m[3].trim();
    const leitura = /^[\d.,]+$/.test(bruta) ? bruta : "";
    if (!leitura && !naoPossui && estado !== false) avisos.push(`${m[1]}: leitura não informada no laudo (${bruta || "em branco"}).`);
    medidores.push({ tipo, ligado: estado, numero: estado === null && !naoPossui && /\d/.test(v) ? m[2].trim() : "", leitura, naoPossui });
  }

  // ---- Chaves: ambiente próprio no fim do laudo ("25. Chaves"); o ambiente continua na lista.
  const chaves = ambientes.filter((a) => /^CHAVES?\b/.test(chapa(a.nome))).flatMap((a) => a.itens.map((i) => i.texto)).filter(Boolean).join("; ");

  return {
    ok: true,
    citaRenova: paginas.some((p) => p.some((l) => /\bRENOVA VISTORIAS?\b/.test(chapa(l)))),
    laudo: {
      tipo: TIPOS.find(([r]) => r.test(titulo))?.[1] ?? "outro",
      data, empresa, codigoImovel: imovel[0], tipoImovel: imovel[1], endereco: imovel.slice(2).join(" | "),
      locatario: campo("LOCATARI").replace(/\n/g, ", "), vistoriador: campo("VISTORIADOR").replace(/\n/g, ", "),
      ambientes, medidores, chaves: { quantidade: null, descricao: chaves },
      // As considerações deste layout são o texto padrão da empresa (glossário e cuidados): não entram.
      consideracoes: "", avisos, confianca: "alta",
    },
  };
}
