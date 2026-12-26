// Inventário do ambiente (Tiago, 19/12/2026: "tem vaso e não foi descrita mais um monte de coisa").
// A revisão geral olha TODAS as fotos de cada ambiente (em miniatura) e lista o que aparece: vaso, box, chuveiro,
// tomadas, luminárias, eletrodomésticos, móveis… Este arquivo compara o que foi visto com os itens e os textos da
// vistoria, por regra, e gera os apontamentos:
//   - item_faltando: o objeto aparece nas fotos e não há item para ele (ex.: vaso no banheiro sem item "Vaso sanitário");
//   - faltou_descrever: o objeto aparece nas fotos, existe o item onde ele é descrito (Paredes para tomadas, Teto para
//     luminárias, "Móveis e eletrodomésticos" para geladeira…), mas o texto desse item não o cita.
// Além do inventário da IA, aproveita o que a revisão já guardou: a observação de cada foto (rv_ia_foto_veredito) e os
// avisos da IA nos itens ("vaso, box e chuveiro vão em subitens separados").
// Puro (sem rede, sem banco): testado em inventario.test.ts.

export function semAcentoInv(s: string): string {
  return s.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();
}

/** Começo do parágrafo que a correção por foto ESCREVIA no item das fotos com as peças essenciais sem item próprio
 *  (até 20/12/2026). O cabeçalho não é mais escrito (Tiago, 20/12/2026, 13:28: "nunca coloque isso"). Fica para ler os
 *  textos antigos: as regras de "falta o item" ignoram o trecho e a correção tira o cabeçalho (tirarCabecalhoPecas). */
export const SECAO_PECAS = "Peças sem item próprio vistas nas fotos:";
const RE_SECAO_PECAS = /pe[çc]as sem item pr[óo]prio[^\n:]*:/i;

/** O texto sem o parágrafo de SECAO_PECAS (e o que vem depois dele, sempre no fim do texto), em qualquer caixa. */
export function semSecaoPecas(texto: string): string {
  const m = RE_SECAO_PECAS.exec(texto);
  return m ? texto.slice(0, m.index).trimEnd() : texto;
}

/** O texto sem o CABEÇALHO "Peças sem item próprio vistas nas fotos:" (em qualquer caixa), mantendo a descrição que vinha
 *  depois dele como frase normal do texto (primeira letra maiúscula). Nunca perde a descrição da peça. */
export function tirarCabecalhoPecas(texto: string): string {
  let t = texto;
  for (let m = RE_SECAO_PECAS.exec(t); m; m = RE_SECAO_PECAS.exec(t)) {
    const antes = t.slice(0, m.index).trimEnd();
    const depois = t.slice(m.index + m[0].length).trimStart();
    const frase = depois ? depois.charAt(0).toLocaleUpperCase("pt-BR") + depois.slice(1) : "";
    t = antes && frase ? `${antes}\n\n${frase}` : antes || frase;
  }
  return t;
}

export interface ObjetoCatalogo {
  chave: string;
  /** Nome no apontamento (português, minúsculas). */
  nome: string;
  /** Como aparece num texto (sem acento, minúsculas). */
  termos: RegExp;
  /** Nome de item que É o objeto (sem acento). */
  itemProprio: RegExp;
  /** Itens em cujo texto o objeto é descrito, quando não tem item próprio (sem acento). */
  hospedeiros: RegExp | null;
  /** Peça fixa do imóvel: falta do item é gravidade alta. */
  fixo: boolean;
  /** Ambientes em que a falta do item é gravidade alta mesmo que não seja fixo (sem acento). */
  essencialEm?: RegExp;
  /** O termo é seguro para ler em observações e avisos antigos (porta e janela, por exemplo, não são). */
  minerar: boolean;
}

const PAREDES = /^paredes?\b/;
const MOVEIS = /\b(moveis|movel|mobilia|mobiliario|eletro)/;
const BANHEIRO = /^(banheiro|lavabo|wc|suite)\b/;

export const CATALOGO: ObjetoCatalogo[] = [
  { chave: "vaso_sanitario", nome: "vaso sanitário", fixo: true, essencialEm: BANHEIRO, minerar: true,
    termos: /\b(vaso( sanitario)?|bacia sanitaria|privada)\b(?! (decorativ|de planta|com planta|de flor|ornamental))/,
    itemProprio: /\b(vaso|bacia|sanitario|privada)\b/, hospedeiros: null },
  { chave: "box", nome: "box", fixo: true, minerar: true,
    termos: /\bbox\b/, itemProprio: /\bbox\b/, hospedeiros: /\b(chuveiro|ducha)\b/ },
  { chave: "chuveiro", nome: "chuveiro", fixo: true, minerar: true,
    termos: /\b(chuveiro|ducha\b(?! higienica))/, itemProprio: /\b(chuveiro|ducha(?! higienica))\b/, hospedeiros: /\bbox\b/ },
  { chave: "ducha_higienica", nome: "ducha higiênica", fixo: true, minerar: true,
    termos: /\bducha higienica\b/, itemProprio: /\bducha higienica\b/, hospedeiros: /\b(vaso|bacia|sanitario)\b|^paredes?\b/ },
  { chave: "pia", nome: "pia ou lavatório", fixo: true, essencialEm: /^(cozinha|banheiro|lavabo)\b/, minerar: true,
    termos: /\b(pia|cuba|lavatorio)\b/, itemProprio: /\b(pia|cuba|lavatorio|bancada)\b/, hospedeiros: null },
  { chave: "bancada", nome: "bancada", fixo: true, minerar: true,
    termos: /\bbancadas?\b/, itemProprio: /\b(bancada|pia)\b/, hospedeiros: /\b(gabinete|armario)\b/ },
  { chave: "gabinete", nome: "gabinete", fixo: true, minerar: true,
    termos: /\bgabinetes?\b/, itemProprio: /\bgabinete\b/, hospedeiros: /\b(pia|bancada|armario)\b/ },
  { chave: "tanque", nome: "tanque", fixo: true, minerar: true,
    termos: /\btanques?\b/, itemProprio: /\btanque\b/, hospedeiros: null },
  { chave: "torneira", nome: "torneira", fixo: true, minerar: true,
    termos: /\btorneiras?\b/, itemProprio: /\btorneira\b/, hospedeiros: /\b(pia|cuba|lavatorio|bancada|tanque|gabinete)\b/ },
  { chave: "registro", nome: "registro", fixo: true, minerar: true,
    termos: /\bregistros? (de (pressao|gaveta|agua|gas)|do chuveiro|cromad)/, itemProprio: /\bregistro\b/,
    hospedeiros: /^paredes?\b|\b(chuveiro|box|pia|tanque)\b/ },
  { chave: "ralo", nome: "ralo", fixo: true, minerar: true,
    // o ralo da cuba é da pia (fica no item da foto quando ele é hospedeiro); o do chão, do piso ou do box
    termos: /\bralos?\b/, itemProprio: /\bralo\b/, hospedeiros: /^piso\b|\b(box|chuveiro|pia|cuba|lavatorio|tanque)\b/ },
  { chave: "espelho", nome: "espelho", fixo: false, minerar: true,
    termos: /\bespelho\b(?!s? d[aoe]s? (tomada|interruptor|placa))/, itemProprio: /\bespelho\b/,
    hospedeiros: /^paredes?\b|\b(pia|gabinete|armario)\b/ },
  { chave: "armario", nome: "armário", fixo: false, minerar: true,
    termos: /\barmarios?\b/, itemProprio: /\b(armario|guarda-?roupa)\b/, hospedeiros: MOVEIS },
  { chave: "tomada", nome: "tomadas", fixo: true, minerar: true,
    termos: /\btomadas?\b/, itemProprio: /\btomadas?\b/, hospedeiros: PAREDES },
  { chave: "interruptor", nome: "interruptores", fixo: true, minerar: true,
    termos: /\binterruptor/, itemProprio: /\binterruptor/, hospedeiros: PAREDES },
  { chave: "luminaria", nome: "luminária", fixo: true, minerar: true,
    termos: /\b(luminarias?|lustres?|plafons?|spots?|arandelas?|calhas? de led)\b/,
    itemProprio: /\b(luminaria|lustre|plafon|spot|arandela|iluminacao)\b/, hospedeiros: /^teto\b|^paredes?\b/ },
  { chave: "ar_condicionado", nome: "ar-condicionado", fixo: true, minerar: true,
    termos: /\b(ar[- ]condicionado|split)\b/, itemProprio: /\b(ar[- ]?condicionado|split)\b/, hospedeiros: MOVEIS },
  { chave: "aquecedor", nome: "aquecedor", fixo: true, minerar: true,
    termos: /\baquecedor/, itemProprio: /\baquecedor/, hospedeiros: null },
  { chave: "cortina", nome: "cortina ou persiana", fixo: false, minerar: true,
    termos: /\b(cortinas?|persianas?|blackout)\b/, itemProprio: /\b(cortina|persiana)\b/, hospedeiros: /\bjanela/ },
  { chave: "fogao", nome: "fogão ou cooktop", fixo: false, minerar: true,
    termos: /\b(fogao|cooktop)\b/, itemProprio: /\b(fogao|cooktop)\b/, hospedeiros: MOVEIS },
  { chave: "forno", nome: "forno ou micro-ondas", fixo: false, minerar: true,
    termos: /\b(forno|micro-?ondas)\b/, itemProprio: /\b(forno|micro-?ondas)\b/, hospedeiros: MOVEIS },
  { chave: "coifa", nome: "coifa ou depurador", fixo: true, minerar: true,
    termos: /\b(coifa|depurador)\b/, itemProprio: /\b(coifa|depurador)\b/, hospedeiros: MOVEIS },
  { chave: "geladeira", nome: "geladeira", fixo: false, minerar: true,
    termos: /\b(geladeira|refrigerador|freezer)\b/, itemProprio: /\b(geladeira|refrigerador|freezer)\b/, hospedeiros: MOVEIS },
  { chave: "maquina_lavar", nome: "máquina de lavar", fixo: false, minerar: true,
    termos: /\b(maquina de lavar|lavadora|lava e seca|lava-louca)\b/, itemProprio: /\b(maquina|lavadora|lava)\b/, hospedeiros: MOVEIS },
  { chave: "mesa", nome: "mesa", fixo: false, minerar: true,
    termos: /\bmesas?\b(?! de (granito|marmore|pedra))/, itemProprio: /\bmesa\b/, hospedeiros: MOVEIS },
  { chave: "cadeira", nome: "cadeiras", fixo: false, minerar: true,
    termos: /\b(cadeiras?|banquetas?|bancos?)\b/, itemProprio: /\b(cadeira|banqueta|banco)\b/, hospedeiros: MOVEIS },
  { chave: "sofa", nome: "sofá", fixo: false, minerar: true,
    termos: /\bsofas?\b/, itemProprio: /\bsofa\b/, hospedeiros: MOVEIS },
  { chave: "cama", nome: "cama", fixo: false, minerar: true,
    termos: /\b(camas?|beliche|colchao)\b/, itemProprio: /\b(cama|beliche)\b/, hospedeiros: MOVEIS },
  { chave: "rack_tv", nome: "rack, estante ou painel de TV", fixo: false, minerar: true,
    termos: /\b(painel (de|para) tv|rack|estante|televis(ao|or)|\btv\b)/, itemProprio: /\b(rack|estante|painel|tv)\b/, hospedeiros: MOVEIS },
  { chave: "prateleira", nome: "prateleira ou nicho", fixo: false, minerar: true,
    termos: /\b(prateleiras?|nichos?)\b/, itemProprio: /\b(prateleira|nicho)\b/, hospedeiros: new RegExp(`${MOVEIS.source}|^paredes?\\b|\\b(armario|gabinete)\\b`) },
  { chave: "varal", nome: "varal", fixo: false, minerar: true,
    termos: /\bvaral\b/, itemProprio: /\bvaral\b/, hospedeiros: /^teto\b|^paredes?\b/ },
  { chave: "quadro_disjuntores", nome: "quadro de disjuntores", fixo: true, minerar: true,
    termos: /\bquadro (de )?(disjuntores|distribuicao|luz|energia)\b/, itemProprio: /\b(quadro|disjuntor)/, hospedeiros: PAREDES },
  { chave: "interfone", nome: "interfone ou campainha", fixo: true, minerar: true,
    termos: /\b(interfone|campainha|porteiro eletronico)\b/, itemProprio: /\b(interfone|campainha)\b/, hospedeiros: PAREDES },
  { chave: "acessorio_banheiro", nome: "acessórios (toalheiro, papeleira, saboneteira)", fixo: true, minerar: true,
    termos: /\b(toalheiros?|porta-? ?toalhas?|papeleiras?|porta-? ?papel|saboneteiras?|suportes? (metalico|cromado|de toalha|para toalha|de papel))\b/,
    itemProprio: /\b(acessorio|metais|toalheiro|papeleira|saboneteira)\b/, hospedeiros: /^paredes?\b|\b(pia|gabinete|box|vaso)\b/ },
  { chave: "porta", nome: "porta", fixo: true, minerar: false,
    termos: /\bportas? de (madeira|aluminio|vidro|correr|giro|ferro)\b/, itemProprio: /^portas?\b|\bportao\b/, hospedeiros: null },
  { chave: "janela", nome: "janela", fixo: true, minerar: false,
    termos: /\bjanelas?\b/, itemProprio: /\b(janela|basculante|vitro)\b/, hospedeiros: null },
];

export const CHAVES_CATALOGO = CATALOGO.map((o) => o.chave);
const PORCHAVE = new Map(CATALOGO.map((o) => [o.chave, o]));
export const objetoDe = (chave: string) => PORCHAVE.get(chave) ?? null;

/** Lista do catálogo para o prompt do inventário. */
export function catalogoParaPrompt(): string {
  return CATALOGO.map((o) => `- ${o.chave}: ${o.nome}`).join("\n");
}

// ---------------------------------------------------------------------------
// O que foi visto

export interface Visto {
  chave: string;
  /** "inventario" (IA, todas as fotos do ambiente) | "veredito" (observação de uma foto) | "aviso" (aviso da IA no item) */
  fonte: "inventario" | "veredito" | "aviso";
  confianca: number;
  /** Item da foto que mostra o objeto e a posição da foto na lista do item (a mesma do painel). */
  itemId: string | null;
  fotoIndice: number | null;
  descricao: string;
}

const NEGACAO = /\b(nao (aparece|aparecem|ha|tem|existe|foi encontrad|se ve|mostra)|sem|nenhum|nenhuma|ausen|falta(m)? (o|a|os|as)?)\b/;
const DUVIDA = /\b(parece|parecem|possivel|possivelmente|talvez|pode ser|confirm\w* se|verificar se)\b/;
// Aviso da IA que diz que o objeto está nas fotos e ficou sem lugar: "é subitem separado", "não foi descrito",
// "não entra em Paredes", "precisa de item próprio".
const SINAL_AVISO = /(subite\w* separad|nao foi descrit|nao foram descrit|nao descrit|nao entra|item proprio|precisa de item|sem item)/;

/** Trechos (separados por ponto, ponto e vírgula ou dois-pontos) de um texto, sem acento. */
function trechos(t: string): string[] {
  return semAcentoInv(t).split(/[.;:\n]+/).map((x) => x.trim()).filter(Boolean);
}

/** "foto 6", "fotos 1 e 4" → [5, 0] (posição, começando em 0). */
function fotosCitadas(trecho: string): number[] {
  const m = trecho.match(/\bfotos? ((?:\d+)(?:\s*(?:,|e|a)\s*\d+)*)/);
  if (!m) return [];
  return [...m[1].matchAll(/\d+/g)].map((x) => Number(x[0]) - 1).filter((n) => n >= 0);
}

/** Objetos citados num texto livre (observação de foto ou aviso). Trecho com negação não conta. */
export function objetosNoTexto(t: string, fonte: "veredito" | "aviso"): { chave: string; confianca: number; fotos: number[]; trecho: string }[] {
  const out: { chave: string; confianca: number; fotos: number[]; trecho: string }[] = [];
  for (const tr of trechos(t)) {
    if (fonte === "aviso" && !SINAL_AVISO.test(tr)) continue;
    // a negação vale para o trecho inteiro só quando vem antes do objeto ("não aparece gabinete"); "box sem vidro" conta
    const duvida = DUVIDA.test(tr);
    for (const o of CATALOGO) {
      if (!o.minerar) continue;
      const m = o.termos.exec(tr);
      if (!m) continue;
      const antes = tr.slice(0, m.index);
      if (NEGACAO.test(antes.split(/,| e /).pop() ?? "")) continue;
      if (/\bnao (aparece|aparecem|ha|tem|existe|se ve|mostra)\b/.test(antes)) continue;
      out.push({ chave: o.chave, confianca: duvida ? 0.5 : fonte === "veredito" ? 0.75 : 0.7, fotos: fotosCitadas(tr), trecho: tr });
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Comparação com os itens e os textos

export interface ItemInv {
  id: string;
  nome: string;
  texto: string;
}

export interface AchadoInv {
  origem: "ia" | "regra";
  tipo: "item_faltando" | "faltou_descrever";
  gravidade: "alta" | "media" | "baixa";
  descricao: string;
  item_id: string | null;
  ambiente_id: string;
  foto_indice: number | null;
  evidencia: Record<string, unknown>;
}

/** Gravidade dos apontamentos do inventário (decisão do Tiago pendente: "alta" trava a liberação automática até alguém
 *  resolver). itemFaltandoFixo vale para peça fixa do imóvel ou essencial no ambiente (vaso no banheiro, pia na cozinha). */
export const GRAVIDADE_INVENTARIO: { itemFaltandoFixo: "alta" | "media" | "baixa"; itemFaltandoOutros: "alta" | "media" | "baixa"; naoDescrito: "alta" | "media" | "baixa" } =
  { itemFaltandoFixo: "media", itemFaltandoOutros: "media", naoDescrito: "media" };

/** Confiança mínima para virar apontamento; abaixo dela (e a partir de CONF_AVISO) vira aviso da revisão. */
export const CONF_APONTAR = 0.7;
export const CONF_AVISO = 0.45;

function listaPt(xs: string[]): string {
  return xs.length <= 1 ? xs.join("") : `${xs.slice(0, -1).join(", ")} e ${xs[xs.length - 1]}`;
}

/** O melhor visto de um objeto: maior confiança; empate, o do inventário (tem a foto certa). */
function melhor(vs: Visto[]): Visto {
  const peso = (v: Visto) => v.confianca + (v.fonte === "inventario" ? 0.01 : 0) + (v.fotoIndice != null ? 0.005 : 0);
  return vs.slice().sort((a, b) => peso(b) - peso(a))[0];
}

/**
 * Compara o que foi visto num ambiente com os itens e textos dele. Devolve os apontamentos e os avisos.
 * `nomeAmb`: nome do ambiente (com complemento). `itens`: itens do ambiente com o texto vigente.
 */
export function avaliarAmbiente(ambienteId: string, nomeAmb: string, itens: ItemInv[], vistos: Visto[]): { achados: AchadoInv[]; avisos: string[] } {
  const achados: AchadoInv[] = [];
  const avisos: string[] = [];
  const amb = semAcentoInv(nomeAmb).trim();
  const nomes = itens.map((i) => semAcentoInv(i.nome));
  const textos = itens.map((i) => semAcentoInv(semSecaoPecas(i.texto)));
  const porChave = new Map<string, Visto[]>();
  for (const v of vistos) if (objetoDe(v.chave)) porChave.set(v.chave, [...(porChave.get(v.chave) ?? []), v]);
  const faltaNoTexto = new Map<string, { obj: ObjetoCatalogo; v: Visto }[]>(); // por item hospedeiro
  const nomeItem = (id: string | null) => itens.find((i) => i.id === id)?.nome ?? "";
  for (const [chave, vs] of porChave) {
    const obj = objetoDe(chave)!;
    const v = melhor(vs);
    const fontes = [...new Set(vs.map((x) => x.fonte))];
    if (v.confianca < CONF_APONTAR) {
      if (v.confianca >= CONF_AVISO && !nomes.some((n) => obj.itemProprio.test(n)) && !textos.some((t) => obj.termos.test(t))) {
        avisos.push(`${nomeAmb}: ${obj.nome} pode aparecer nas fotos${v.fotoIndice != null && v.itemId ? ` (foto ${v.fotoIndice + 1} de ${nomeItem(v.itemId)})` : ""}; conferir.`);
      }
      continue;
    }
    if (nomes.some((n) => obj.itemProprio.test(n))) continue; // tem item próprio
    if (textos.some((t) => obj.termos.test(t))) continue; // citado no texto de algum item do ambiente
    const hosp = obj.hospedeiros ? itens.filter((_i, k) => obj.hospedeiros!.test(nomes[k])) : [];
    if (hosp.length) {
      // prefere o hospedeiro em que a foto foi tirada; item sem texto já tem o apontamento "sem descrição"
      const h = hosp.find((i) => i.id === v.itemId) ?? hosp[0];
      if (!h.texto.trim()) continue;
      faltaNoTexto.set(h.id, [...(faltaNoTexto.get(h.id) ?? []), { obj, v }]);
      continue;
    }
    const alta = obj.fixo || (obj.essencialEm?.test(amb) ?? false);
    achados.push({
      origem: "ia", tipo: "item_faltando", gravidade: alta ? GRAVIDADE_INVENTARIO.itemFaltandoFixo : GRAVIDADE_INVENTARIO.itemFaltandoOutros,
      descricao: `${nomeAmb}: ${obj.nome} aparece nas fotos, mas não há item para ele. Crie o item e descreva.`,
      item_id: v.itemId, ambiente_id: ambienteId, foto_indice: v.itemId ? v.fotoIndice : null,
      evidencia: {
        texto: `${obj.nome} visto${v.fotoIndice != null && v.itemId ? ` na foto ${v.fotoIndice + 1} de ${nomeItem(v.itemId)}` : " nas fotos"}${v.descricao ? `: ${v.descricao}` : ""}`,
        inventario: true, objeto: chave, fontes, confianca: Math.round(v.confianca * 100) / 100,
        ...(v.fotoIndice != null && v.itemId ? { fotos: [v.fotoIndice], foto_item_id: v.itemId } : {}),
      },
    });
  }
  for (const [hid, lst] of faltaNoTexto) {
    const h = itens.find((i) => i.id === hid)!;
    const comFoto = lst.find((x) => x.v.itemId === hid && x.v.fotoIndice != null);
    achados.push({
      origem: "ia", tipo: "faltou_descrever", gravidade: GRAVIDADE_INVENTARIO.naoDescrito,
      descricao: `${nomeAmb} › ${h.nome}: o texto não cita ${listaPt(lst.map((x) => x.obj.nome))}, que ${lst.length === 1 ? "aparece" : "aparecem"} nas fotos do ambiente.`,
      item_id: hid, ambiente_id: ambienteId, foto_indice: comFoto ? comFoto.v.fotoIndice : null,
      evidencia: {
        texto: lst.map((x) => `${x.obj.nome}${x.v.fotoIndice != null && x.v.itemId ? ` (foto ${x.v.fotoIndice + 1} de ${nomeItem(x.v.itemId)})` : ""}${x.v.descricao ? `: ${x.v.descricao}` : ""}`).join("; "),
        inventario: true, objetos: lst.map((x) => x.obj.chave),
        ...(comFoto ? { fotos: [comFoto.v.fotoIndice] } : {}),
      },
    });
  }
  return { achados, avisos };
}

/**
 * Junta os apontamentos do inventário com os das regras: o "falta o vaso sanitário" da regra do banheiro (sem foto) dá
 * lugar ao do inventário (com a foto), para não sair duas vezes.
 */
export function juntarComRegras<T extends { tipo: string; ambiente_id?: string | null; descricao: string }>(
  regras: T[], inv: { tipo: string; ambiente_id?: string | null; evidencia?: unknown }[],
): T[] {
  const vasoComFoto = new Set(inv.filter((a) => a.tipo === "item_faltando" && (a.evidencia as { objeto?: string } | undefined)?.objeto === "vaso_sanitario").map((a) => a.ambiente_id));
  // a regra do vaso grava "faltou_descrever" desde 20/12/2026 (não trava a liberação); "item_faltando" = revisões antigas
  return regras.filter((r) => !((r.tipo === "item_faltando" || r.tipo === "faltou_descrever") && r.ambiente_id && vasoComFoto.has(r.ambiente_id) && /vaso sanit/i.test(r.descricao)));
}

// ---------------------------------------------------------------------------
// Inventário no texto do item (Tiago, 20/12/2026): a correção por foto e o texto da revisão recebem a lista do que
// aparece no ambiente, para o texto não esquecer peça (vaso, box, ar-condicionado…). A lista NÃO autoriza escrever o
// que as fotos do item não mostram: cada objeto vem marcado com onde foi visto.

export interface LinhaInvItem {
  chave: string;
  nome: string;
  /** "este_item": o item é o próprio objeto; "outro_item": tem item próprio em outro item do ambiente;
   *  "descrever_aqui": este item é onde o objeto é descrito (Paredes para tomadas…); "sem_item": não tem item. */
  papel: "este_item" | "outro_item" | "descrever_aqui" | "sem_item";
  /** Posições (começando em 0) das fotos DESTE item que mostram o objeto. */
  fotosDoItem: number[];
  /** Visto neste item (com ou sem o número da foto: os avisos do item às vezes não dizem a foto). */
  noItem: boolean;
  /** Nomes dos outros itens em cujas fotos o objeto aparece. */
  emOutros: string[];
  /** Nome do item próprio, quando papel = outro_item. */
  itemProprio?: string;
  duvida: boolean;
}

/** O que o inventário do ambiente diz sobre ESTE item. Só objetos com confiança de aviso para cima. */
export function inventarioDoItem(itemId: string, nomeItem: string, itensAmb: { id: string; nome: string }[], vistos: Visto[]): LinhaInvItem[] {
  const nome = semAcentoInv(nomeItem);
  const nomeDe = (id: string | null) => itensAmb.find((i) => i.id === id)?.nome ?? "";
  const porChave = new Map<string, Visto[]>();
  for (const v of vistos) if (objetoDe(v.chave) && v.confianca >= CONF_AVISO) porChave.set(v.chave, [...(porChave.get(v.chave) ?? []), v]);
  const out: LinhaInvItem[] = [];
  for (const obj of CATALOGO) {
    const vs = porChave.get(obj.chave);
    if (!vs) continue;
    const fotosDoItem = [...new Set(vs.filter((v) => v.itemId === itemId && v.fotoIndice != null).map((v) => v.fotoIndice!))].sort((a, b) => a - b);
    const noItem = vs.some((v) => v.itemId === itemId);
    const emOutros = [...new Set(vs.filter((v) => v.itemId && v.itemId !== itemId).map((v) => nomeDe(v.itemId)).filter(Boolean))];
    const duvida = Math.max(...vs.map((v) => v.confianca)) < CONF_APONTAR;
    let papel: LinhaInvItem["papel"];
    let itemProprio: string | undefined;
    if (obj.itemProprio.test(nome)) papel = "este_item";
    else {
      const proprio = itensAmb.find((i) => i.id !== itemId && obj.itemProprio.test(semAcentoInv(i.nome)));
      if (proprio) { papel = "outro_item"; itemProprio = proprio.nome; }
      else if (obj.hospedeiros?.test(nome)) papel = "descrever_aqui";
      else papel = "sem_item";
    }
    // o que não aparece nas fotos deste item e não é deste item não ajuda o texto: fica de fora
    if (!noItem && papel !== "este_item" && papel !== "descrever_aqui") continue;
    out.push({ chave: obj.chave, nome: obj.nome, papel, fotosDoItem, noItem, emOutros, ...(itemProprio ? { itemProprio } : {}), duvida });
  }
  return out;
}

/** Bloco do prompt com o inventário do ambiente para ESTE item ("" quando não há nada que ajude). */
export function blocoInventarioItem(linhas: LinhaInvItem[]): string {
  if (!linhas.length) return "";
  const fotos = (l: LinhaInvItem) => l.fotosDoItem.length ? `${l.fotosDoItem.length === 1 ? "foto" : "fotos"} ${l.fotosDoItem.map((k) => k + 1).join(", ")} deste item`
    : l.noItem ? "fotos deste item (sem o número da foto)" : "";
  const onde = (l: LinhaInvItem) => [fotos(l), l.emOutros.length ? `fotos de ${l.emOutros.join(", ")}` : ""].filter(Boolean).join("; ") || "fotos do ambiente";
  const txt = (l: LinhaInvItem) => {
    const d = l.duvida ? " (talvez; confira nas fotos)" : "";
    switch (l.papel) {
      case "este_item": return `- ${l.nome}: é este item (visto em ${onde(l)})${d}. Use para contar e descrever as peças que as fotos deste item mostram.`;
      case "descrever_aqui": return l.noItem || l.emOutros.length === 0
        ? `- ${l.nome}: visto em ${onde(l)}${d}. É descrito neste item: se as fotos deste item mostram, descreva (quantidade e estado pelo que se vê).`
        : `- ${l.nome}: visto só em ${onde(l)}${d}. É descrito neste item, mas só escreva se as fotos deste item mostrarem; senão, avise em "avisos".`;
      case "outro_item": return `- ${l.nome}: aparece em ${onde(l)}${d}, mas tem item próprio ("${l.itemProprio}"): NÃO descreva neste texto.`;
      default: return `- ${l.nome}: aparece em ${onde(l)}${d} e a vistoria não tem item para ele: NÃO descreva neste texto; ponha em "avisos" que precisa de item próprio, com o número da foto.`;
    }
  };
  return [
    "INVENTÁRIO DO AMBIENTE (o que a revisão viu nas fotos do ambiente inteiro; serve para você não esquecer peça):",
    ...linhas.map(txt),
    "Regras do inventário: só escreva o que as fotos DESTE item mostram; o inventário nunca melhora estado, nunca tira defeito, dano, reparo ou quantidade do texto, e não informa funcionamento.",
  ].join("\n");
}

/** Peças vistas nas fotos DESTE item (que pertencem a ele) e que o texto não cita: sinal de que a passada ficou fraca. */
export function pecasNaoCitadas(linhas: LinhaInvItem[], texto: string): string[] {
  const t = semAcentoInv(semSecaoPecas(texto));
  return linhas.filter((l) => !l.duvida && l.fotosDoItem.length > 0 && (l.papel === "descrever_aqui" || l.papel === "este_item")
    && !objetoDe(l.chave)!.termos.test(t)).map((l) => l.nome);
}
