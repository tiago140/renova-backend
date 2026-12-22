// Vistoria de AMOSTRA (Tiago, 22/12/2026): a vistoria real para mostrar a um cliente novo, sem nada que identifique o
// imóvel ou as pessoas. Tudo é retirado AQUI, no servidor: o que não sai desta função não chega a quem abre o link.
// Regra: só passa o que está na lista; campo novo no banco fica de fora até alguém decidir o contrário.
// Puro (sem banco e sem rede): testado em amostra.test.ts.

// deno-lint-ignore no-explicit-any
type Json = any;

export interface Amostra { id: string; token: string; codigo: string; descricao: string; fotos_fora: string[] }

const VISTORIA = ["tipo", "tipo_imovel", "metragem", "faxinado", "com_chaves", "qtd_chaves"];
const AMBIENTE = ["id", "nome", "ordem", "tipo", "complemento", "faxina", "faxina_texto"];
const ITEM = ["id", "nome", "ordem", "ambiente_id", "pai_id", "subitem", "situacao", "descricao", "reparo", "classificacao",
  "classificacao_conferida", "entrada_texto", "entrada_item_id", "quantidade", "estado", "pintura", "cor", "material", "cantos", "ficha"];
const FOTO = ["id", "item_id", "ambiente", "item", "midia", "oculta", "origem", "storage_path", "capturada_em", "marcacao"];
const CORRECAO = ["id", "item_id", "ambiente", "item", "tipo", "texto_original", "texto_corrigido", "situacao", "em", "origem"];
// fotos que costumam mostrar o número da casa, a rua, placa de carro, correspondência ou o número do medidor
const LUGAR_QUE_IDENTIFICA = /(fachada|calçada|calcada|passeio|rua\b|frente do im[oó]vel|numera[cç][aã]o|numeral|n[uú]mero da casa|caixa de (cartas?|correio)|correspond[eê]ncia|medidor|hidr[oô]metro|rel[oó]gio de (luz|energia|[aá]gua)|quadro de avisos|interfone)/i;

const so = (o: Json, campos: string[]): Json => Object.fromEntries(campos.filter((c) => o?.[c] !== undefined).map((c) => [c, o[c]]));
const lista = (x: unknown): Json[] => (Array.isArray(x) ? x : []);

/** Telefone, CPF/CNPJ, e-mail e código da vistoria escritos dentro de um texto livre. */
export function semDadoNoTexto(t: unknown): unknown {
  if (typeof t !== "string") return t;
  return t.replace(/[^\s@]+@[^\s@]+\.[^\s@,;]+/g, "***")
    .replace(/\b\d{3}\.?\d{3}\.?\d{3}-\d{2}\b/g, "***")
    .replace(/\b\d{2}\.?\d{3}\.?\d{3}\/\d{4}-\d{2}\b/g, "***")
    .replace(/\(\d{2}\)\s?9?\d{4}[- ]?\d{4}\b/g, "***")
    .replace(/REVIST-\d{4}-\d+/g, "***");
}
const textos = (o: Json, campos: string[]): Json => {
  for (const c of campos) if (o[c] !== undefined) o[c] = semDadoNoTexto(o[c]);
  return o;
};

/** Ids das fotos que não podem aparecer: escolhidas à mão, vídeos (têm som) e lugares que identificam o imóvel. */
function fotosFora(snap: Json, fora: Set<string>): Set<string> {
  const amb = new Map(lista(snap?.ambientes).map((a) => [String(a.id), String(a.nome ?? "")]));
  const marcados = new Set(lista(snap?.itens)
    .filter((i) => LUGAR_QUE_IDENTIFICA.test(`${i.nome ?? ""}`) || LUGAR_QUE_IDENTIFICA.test(amb.get(String(i.ambiente_id)) ?? ""))
    .map((i) => String(i.id)));
  const out = new Set(fora);
  for (const f of lista(snap?.fotos)) {
    const item = String(f.item_id ?? "");
    if (f.midia === "video" || /^(medidor|chaves):/.test(item) || marcados.has(item)
      || LUGAR_QUE_IDENTIFICA.test(`${f.ambiente ?? ""} ${f.item ?? ""}`)) out.add(String(f.id));
  }
  return out;
}

function snapshotLimpo(snap: Json, descricao: string, fora: Set<string>): Json {
  return {
    versao: snap?.versao,
    vistoria: { ...so(snap?.vistoria, VISTORIA), endereco: descricao },
    ambientes: lista(snap?.ambientes).map((a) => textos(so(a, AMBIENTE), ["nome", "complemento", "faxina_texto"])),
    itens: lista(snap?.itens).map((i) => textos(so(i, ITEM), ["nome", "descricao", "reparo", "entrada_texto"])),
    // o medidor aparece com a situação (ligado, não possui), sem número nem leitura
    medidores: lista(snap?.medidores).map((m) => ({ tipo: m.tipo, ligado: m.ligado, nao_possui: m.nao_possui, numero: m.numero ? "***" : "", leitura: "" })),
    fotos: lista(snap?.fotos).filter((f) => !fora.has(String(f.id))).map((f) => so(f, FOTO)),
  };
}

const correcoesLimpas = (cs: unknown): Json[] => lista(cs).map((c) => textos(so(c, CORRECAO), ["texto_original", "texto_corrigido"]));

/** A resposta de `dados` com tudo que identifica retirado. Monta um objeto novo: nada passa por descuido. */
export function semIdentificacao(d: Json, am: Amostra, painelUrl: string | null): Json {
  const manuais = new Set(lista(am.fotos_fora).map(String));
  const fora = fotosFora(d.linha?.snapshot, manuais);
  const foraEnt = fotosFora(d.entrada?.snapshot, manuais);
  const fotos = lista(d.fotos).filter((f) => !fora.has(String(f.id)) && !/\.mp4$/i.test(String(f.storage_path)) && !/^(medidor|chaves):/.test(String(f.item_id ?? "")))
    .map((f) => so(f, ["id", "storage_path", "item_id"]));
  const fotosEnt = lista(d.entrada?.fotos_servidor).filter((f) => !foraEnt.has(String(f.id)) && !/\.mp4$/i.test(String(f.storage_path)) && !/^(medidor|chaves):/.test(String(f.item_id ?? "")))
    .map((f) => so(f, ["id", "storage_path", "item_id"]));
  // só as fotos que ficaram têm endereço para abrir
  const bases = new Set([...fotos, ...fotosEnt].map((f) => String(f.storage_path).replace(/\.[^./]+$/, "")));
  const urls = Object.fromEntries(Object.entries(d.urls_fotos ?? {})
    .filter(([c]) => bases.has(c.replace(/\.mini\.jpg$/i, "").replace(/\.[^./]+$/, "")) || bases.has(c.replace(/\.mini\.jpg$/i, ""))));
  return {
    amostra: true,
    vistoria_id: null, usuario: { email: "link", papel: "link" }, master: false,
    linha: { id: null, tipo: d.linha?.tipo, snapshot: snapshotLimpo(d.linha?.snapshot, am.descricao, fora), snapshot_hash: null },
    revisao: { situacao: "liberada", codigo_rv: am.codigo, medidores_posicao: d.revisao?.medidores_posicao ?? null },
    correcoes: correcoesLimpas(d.correcoes), fotos, codigo_rv: am.codigo, imobiliaria: { nome: "" }, nomes: {},
    entrada: d.entrada ? {
      snapshot: snapshotLimpo(d.entrada.snapshot, am.descricao, foraEnt), codigo_rv: null, fotos_servidor: fotosEnt,
      correcoes: correcoesLimpas(d.entrada.correcoes), contestacao: [],
    } : null,
    agendamento: {}, partes: [], contestacao: [], vistoriadores: [], assinatura_renova: null, entrada_zip: null,
    painel_url: painelUrl, links_tokens: {}, links: painelUrl ? { externo: `${painelUrl}/amostra/${am.token}` } : {},
    personalizacao: null, personalizacao_versao: 0, ultimo_pdf: null, urls_fotos: urls, logo_url: null,
    validade_urls_s: d.validade_urls_s,
  };
}
