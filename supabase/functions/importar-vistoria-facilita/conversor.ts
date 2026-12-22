// Conversor da vistoria exportada da Facilita Vistoria (JSON da API) para o snapshot da Renova
// (renova-app/lib/dados/snapshot_vistoria.dart · Painel-Renova_2027/painel-src/src/dados/snapshot.ts).
//
// Só regras puras: não lê rede, banco nem relógio. Quem grava é o index.ts.
//
// Como liga as coisas (as mesmas regras de ferramentas/converter_facilita.py, que montou a primeira importação):
//  - Ids: UUID v5 com espaço de nomes fixo, a partir dos ids da origem. Converter de novo gera os mesmos ids
//    (não duplica ambiente, item nem foto).
//  - Foto → ambiente: `idvistoriaambiente` de cada entrada de `vistoriafotos`.
//  - Foto → item: o nome do arquivo em `arquivoZip` segue `AA-II-NOME_NN.JPEG`; `II` é a posição do item no
//    ambiente. O `codigo` da foto (id do item na origem) serve de conferência: se disser outro item, a foto
//    fica de fora e é listada, em vez de ir para o item errado.
//  - Medidores: fotos com `tipoCodigo` ENERGIA, AGUA ou GAS.
//  - Descrição: o `observacao` do vistoriador, idêntico. Nada reescreve o texto.
//  - Nomes: o JSON da origem não traz o nome do ambiente nem do item, só códigos sem de-para. O nome vem da
//    pasta e do arquivo de `arquivoZip` (em maiúsculas e sem acento na origem). Item sem foto recebe o nome de
//    outro item com o mesmo código na mesma vistoria; sem isso, "Item N" e um aviso.
//  - Códigos idmaterial, idpintura, idcor e idestado: sem de-para, os campos ficam vazios. Nada é inventado.
//  - "Chaves" vem como ambiente na origem: entra como ambiente e o resumo avisa.

export const ESPACO_DE_NOMES = "6f1b9c2a-4a4e-5d7b-9c3e-2f8a1d0b7e55";
/** Único endereço de onde as fotos podem ser baixadas. */
export const HOST_FOTOS = "inspection-photos.facilitavistoria.com.br";

export const LIMITES = {
  /** Fotos por importação. */
  fotos: 2000,
  /** Tamanho de cada foto, em bytes. */
  bytesPorFoto: 15 * 1024 * 1024,
  /** Tamanho do JSON da origem, em bytes. */
  bytesDoJson: 8 * 1024 * 1024,
  ambientes: 200,
  itens: 4000,
} as const;

const MEDIDOR_POR_CODIGO: Record<string, string> = { ENERGIA: "energia", AGUA: "agua", GAS: "gas" };
const ROTULO_MEDIDOR: Record<string, string> = {
  energia: "Medidor de energia",
  agua: "Medidor de água",
  gas: "Medidor de gás",
};
const CODIGOS_SEM_DE_PARA = ["idmaterial", "idpintura", "idcor", "idestado"] as const;

// deno-lint-ignore no-explicit-any
type Json = any;

export interface AmbienteSnap {
  id: string; vistoria_id: string; nome: string; complemento: string; observacao: string; ordem: number;
  faxina: null; faxina_texto: string; extra: number;
}
export interface ItemSnap {
  id: string; ambiente_id: string; nome: string; descricao: string; quantidade: number;
  material: string; pintura: string; cor: string; estado: string; ordem: number; subitem: number; cantos: number;
  pai_id: null; ficha: string; entrada_item_id: null; entrada_texto: string; situacao: string;
  classificacao: string; reparo: string; copiloto: null;
}
export interface MedidorSnap {
  vistoria_id: string; tipo: string; ligado: number | null; numero: string; leitura: string; nao_possui: number;
}
export interface FotoNaFila {
  id: string; id_origem: string; url: string; destino: string; item_id: string; ambiente: string; item: string;
  capturada_em: string | null;
}
export interface Resumo {
  ambientes: number; itens: number; itens_sem_descricao: number; medidores: number;
  fotos: number; fotos_na_origem: number;
  /** "Ambiente / Item" de cada item que ficou sem foto. */
  itens_sem_foto: string[];
  codigos_sem_depara: Record<string, (string | number)[]>;
  /** Fotos da origem que não entram, cada uma com o motivo. */
  fora: string[];
  avisos: string[];
  /** Para a tela mostrar o que achou antes de confirmar. */
  lista: { ambiente: string; itens: { nome: string; fotos: number; sem_descricao: boolean }[] }[];
}
export interface Conversao {
  id_origem: string;
  inicio: string | null;
  fim: string | null;
  ambientes: AmbienteSnap[];
  itens: ItemSnap[];
  medidores: MedidorSnap[];
  fotos: FotoNaFila[];
  resumo: Resumo;
}

export class ErroConversao extends Error {}

const texto = (v: unknown): string => (typeof v === "string" ? v : v == null ? "" : String(v));

/** Texto normalizado para comparar: sem acento, só letras e números. */
export function chave(s: string): string {
  return s.normalize("NFKD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, "");
}

/** '18/12/2026 11:39:50' (hora local do Brasil, UTC-3, sem horário de verão) → ISO em UTC. */
export function quando(valor: unknown): string | null {
  const m = /^(\d{2})\/(\d{2})\/(\d{4}) (\d{2}):(\d{2}):(\d{2})$/.exec(texto(valor).trim());
  if (!m) return null;
  const [d, mes, a, h, mi, s] = m.slice(1).map(Number);
  if (mes < 1 || mes > 12 || d < 1 || d > 31 || h > 23 || mi > 59 || s > 59) return null;
  const t = Date.UTC(a, mes - 1, d, h + 3, mi, s);
  const conf = new Date(t - 3 * 3600_000);
  if (conf.getUTCDate() !== d || conf.getUTCMonth() !== mes - 1) return null; // 31/02 e parecidos
  return new Date(t).toISOString().replace(/\.\d{3}Z$/, ".000Z");
}

/** UUID v5 (SHA-1) no espaço de nomes fixo da importação. */
export async function uuid5(nome: string, espaco: string = ESPACO_DE_NOMES): Promise<string> {
  const ns = new Uint8Array(16);
  const hex = espaco.replace(/-/g, "");
  for (let i = 0; i < 16; i++) ns[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  const n = new TextEncoder().encode(nome);
  const dados = new Uint8Array(16 + n.length);
  dados.set(ns);
  dados.set(n, 16);
  const h = new Uint8Array(await crypto.subtle.digest("SHA-1", dados)).slice(0, 16);
  h[6] = (h[6] & 0x0f) | 0x50;
  h[8] = (h[8] & 0x3f) | 0x80;
  const x = Array.from(h, (b) => b.toString(16).padStart(2, "0")).join("");
  return `${x.slice(0, 8)}-${x.slice(8, 12)}-${x.slice(12, 16)}-${x.slice(16, 20)}-${x.slice(20)}`;
}

/** Palavras que a origem traz sem acento e como a Renova escreve (nomes de ambientes e itens das vistorias do app,
 *  22/12/2026). Só palavra inteira; a que não está aqui fica como veio e o revisor corrige. */
const ACENTOS: Record<string, string> = Object.fromEntries(
  ("dormitório dormitórios sanitário sanitária armário armários portão portões calçada área áreas aéreo aéreos descrição " +
    "eletrodoméstico eletrodomésticos imóvel cerâmica depósito rodapé rodapés escritório salão observação serviço serviços " +
    "fogão higiênica maçaneta maçanetas balcão sifão porão sofá conexão plástico máquina mobílias vitrô utensílios " +
    "flexível circulação varão numeração imobiliária hidrômetro recepção domésticos distribuição água terraço suíte suítes " +
    "edícula móveis lâmpada lâmpadas luminária luminárias elétrica elétrico hidráulica hidráulico gás pátio sótão vão " +
    "acessório acessórios louça louças iluminação instalação instalações colchão botijão corrimão basculante")
    .split(" ").map((p) => [p.normalize("NFD").replace(/[\u0300-\u036f]/g, ""), p]),
);

/** "FRENTE_DO_IMOVEL" → "Frente do imóvel": repõe o acento das palavras conhecidas (Tiago, 22/12/2026). */
export function nomeLegivel(bruto: string): string {
  const s = bruto.replace(/_+/g, " ").replace(/\s+/g, " ").trim().toLowerCase()
    .replace(/[a-z]+/g, (p) => (Object.hasOwn(ACENTOS, p) ? ACENTOS[p] : p));
  return s ? s[0].toUpperCase() + s.slice(1) : "";
}

/** Motivo da recusa da URL da foto, ou null se pode baixar. Só https no endereço de fotos da Facilita. */
export function recusaDaUrl(valor: unknown): string | null {
  let u: URL;
  try {
    u = new URL(texto(valor));
  } catch {
    return "endereço da foto inválido";
  }
  if (u.protocol !== "https:") return "endereço da foto não é https";
  if (u.hostname.toLowerCase() !== HOST_FOTOS) return "endereço da foto fora da Facilita";
  if (u.port !== "" || u.username !== "" || u.password !== "") return "endereço da foto fora do padrão";
  return null;
}

/** Só JPEG, conferido pelo conteúdo do arquivo. O tipo declarado pela origem não decide: servidor de fotos costuma
 *  responder "application/octet-stream". Página de texto ou HTML é recusada pelos dois lados. */
export function recusaDoArquivo(tipo: string | null, bytes: Uint8Array): string | null {
  const t = (tipo ?? "").split(";")[0].trim().toLowerCase();
  if (t.startsWith("text/") || t === "application/json") return `a origem mandou "${t}", não uma foto JPEG`;
  if (bytes.length < 500) return `arquivo pequeno demais (${bytes.length} bytes)`;
  if (bytes.length > LIMITES.bytesPorFoto) return "foto maior que o limite";
  if (bytes[0] !== 0xff || bytes[1] !== 0xd8 || bytes[2] !== 0xff) return "o arquivo não é um JPEG";
  return null;
}

/** Pasta e arquivo de `arquivoZip`: "06_DORMITORIO_1/06-02-PAREDES_03.JPEG". */
export function lerArquivoZip(valor: unknown): { pasta: string | null; posicao: number | null; nome: string | null } {
  const partes = texto(valor).trim().replace(/\\/g, "/").split("/").filter(Boolean);
  const arquivo = partes[partes.length - 1] ?? "";
  const p = partes.length > 1 ? /^\d+_(.+)$/.exec(partes[partes.length - 2]) : null;
  const a = /^(\d+)-(\d+)-(.+?)_\d+\.[A-Za-z]+$/.exec(arquivo);
  return { pasta: p ? p[1] : null, posicao: a ? Number(a[2]) : null, nome: a ? a[3] : null };
}

/** Separa o complemento do nome da pasta: "GARAGEM_E_HALL_DE_ENTRADA" + "e hall de entrada" → "GARAGEM". */
export function nomeSemComplemento(pasta: string, complemento: string): string | null {
  const c = chave(complemento);
  if (!c) return pasta;
  const pedacos = pasta.split("_").filter(Boolean);
  for (let k = 1; k < pedacos.length; k++) {
    if (chave(pedacos.slice(k).join("")) === c) return pedacos.slice(0, k).join("_");
  }
  return null;
}

export async function converter(bruto: Json, vistoriaId: string): Promise<Conversao> {
  if (!bruto || typeof bruto !== "object" || Array.isArray(bruto)) {
    throw new ErroConversao("O arquivo não é uma vistoria exportada da Facilita.");
  }
  const ambientesOrigem: Json[] = Array.isArray(bruto.vistoriaambientes) ? bruto.vistoriaambientes : [];
  const fotosOrigem: Json[] = Array.isArray(bruto.vistoriafotos) ? bruto.vistoriafotos : [];
  const idOrigem = texto(bruto.idvistoria).trim();
  if (!idOrigem || !Array.isArray(bruto.vistoriaambientes)) {
    throw new ErroConversao("O arquivo não é uma vistoria exportada da Facilita (faltam idvistoria e vistoriaambientes).");
  }
  if (!ambientesOrigem.length) throw new ErroConversao("A vistoria da Facilita veio sem ambientes.");
  if (ambientesOrigem.length > LIMITES.ambientes) throw new ErroConversao(`Ambientes demais (${ambientesOrigem.length}).`);
  if (fotosOrigem.length > LIMITES.fotos) {
    throw new ErroConversao(`Fotos demais: ${fotosOrigem.length} (o limite é ${LIMITES.fotos} por importação).`);
  }

  const avisos: string[] = [];
  const fora: string[] = [];
  const semDePara: Record<string, Set<string | number>> = {};
  for (const c of CODIGOS_SEM_DE_PARA) semDePara[c] = new Set();

  // ---- 1) nomes que a origem só traz no caminho das fotos
  const idsAmbientes = new Set(ambientesOrigem.map((a) => texto(a?.idvistoriaambiente)));
  const pastaDoAmbiente = new Map<string, string>(); // idvistoriaambiente → pasta (sem o número)
  const nomeNaPosicao = new Map<string, string>(); // idvistoriaambiente:posição → NOME do arquivo
  for (const f of fotosOrigem) {
    const amb = texto(f?.idvistoriaambiente).trim();
    if (!amb || !idsAmbientes.has(amb)) continue;
    const z = lerArquivoZip(f?.arquivoZip);
    if (z.pasta && !pastaDoAmbiente.has(amb)) pastaDoAmbiente.set(amb, z.pasta);
    if (z.posicao && z.nome && !nomeNaPosicao.has(`${amb}:${z.posicao}`)) nomeNaPosicao.set(`${amb}:${z.posicao}`, z.nome);
  }
  // nome por código da origem, para o ambiente ou item que ficou sem foto
  const nomePorIdAmbiente = new Map<string, string>();
  const nomePorIdItem = new Map<string, string>();
  for (const a of ambientesOrigem) {
    const ida = texto(a?.idvistoriaambiente);
    const pasta = pastaDoAmbiente.get(ida);
    if (pasta) {
      const semCompl = nomeSemComplemento(pasta, texto(a?.complemento));
      const k = texto(a?.idambiente);
      if (semCompl && k && !nomePorIdAmbiente.has(k)) nomePorIdAmbiente.set(k, semCompl);
    }
    const its: Json[] = Array.isArray(a?.vistoriaambienteitens) ? a.vistoriaambienteitens : [];
    its.forEach((it, i) => {
      const n = nomeNaPosicao.get(`${ida}:${i + 1}`);
      const k = texto(it?.iditem);
      if (n && k && !nomePorIdItem.has(k)) nomePorIdItem.set(k, n);
    });
  }

  // ---- 2) ambientes e itens
  const ambientes: AmbienteSnap[] = [];
  const itens: ItemSnap[] = [];
  const porAmbiente = new Map<string, { mostrado: string; itens: ItemSnap[]; idsOrigem: string[] }>();

  for (let i = 0; i < ambientesOrigem.length; i++) {
    const a = ambientesOrigem[i];
    const ida = texto(a?.idvistoriaambiente).trim();
    if (!ida) throw new ErroConversao(`O ambiente ${i + 1} veio sem idvistoriaambiente.`);
    if (porAmbiente.has(ida)) throw new ErroConversao(`O ambiente ${i + 1} está repetido no arquivo.`);
    const complOrigem = texto(a?.complemento).trim();
    const pasta = pastaDoAmbiente.get(ida);
    let nome: string, complemento = complOrigem;
    if (pasta) {
      const semCompl = nomeSemComplemento(pasta, complOrigem);
      if (semCompl === null) {
        // a pasta não termina com o complemento: fica o nome inteiro da pasta, sem repetir o complemento
        nome = nomeLegivel(pasta);
        complemento = "";
        avisos.push(`Ambiente ${i + 1}: o complemento "${complOrigem}" não bate com a pasta das fotos; ficou "${nome}".`);
      } else nome = nomeLegivel(semCompl);
    } else if (nomePorIdAmbiente.has(texto(a?.idambiente))) {
      nome = nomeLegivel(nomePorIdAmbiente.get(texto(a?.idambiente))!);
    } else {
      nome = `Ambiente ${i + 1}`;
      avisos.push(`Ambiente ${i + 1}: sem foto na origem, não dá para saber o nome; ficou "${nome}".`);
    }
    const ambId = await uuid5(`${vistoriaId}:ambiente:${ida}`);
    ambientes.push({
      id: ambId, vistoria_id: vistoriaId, nome, complemento, observacao: texto(a?.observacao).trim(), ordem: i + 1,
      faxina: null, faxina_texto: "", extra: 0,
    });
    const mostrado = [nome, complemento].filter(Boolean).join(" ");
    const doAmbiente: ItemSnap[] = [];
    const idsOrigem: string[] = [];
    const its: Json[] = Array.isArray(a?.vistoriaambienteitens) ? a.vistoriaambienteitens : [];
    for (let k = 0; k < its.length; k++) {
      const it = its[k];
      const idi = texto(it?.idambienteitem).trim();
      if (!idi) throw new ErroConversao(`O item ${k + 1} do ambiente ${mostrado} veio sem idambienteitem.`);
      let nomeItem: string;
      const doArquivo = nomeNaPosicao.get(`${ida}:${k + 1}`) ?? nomePorIdItem.get(texto(it?.iditem));
      if (doArquivo) nomeItem = nomeLegivel(doArquivo);
      else {
        nomeItem = `Item ${k + 1}`;
        avisos.push(`${mostrado}: o item ${k + 1} não tem foto na origem, não dá para saber o nome; ficou "${nomeItem}".`);
      }
      for (const c of CODIGOS_SEM_DE_PARA) {
        const v = it?.[c];
        if (v !== null && v !== undefined && v !== "" && v !== 0) semDePara[c].add(v);
      }
      const q = Math.trunc(Number(it?.quantidade));
      const item: ItemSnap = {
        id: await uuid5(`${vistoriaId}:item:${idi}`),
        ambiente_id: ambId,
        nome: nomeItem,
        // A descrição é o `observacao` do vistoriador, como está.
        descricao: texto(it?.observacao),
        quantidade: Number.isFinite(q) && q > 0 ? q : 1,
        // Sem o de-para dos códigos da origem, estes campos ficam vazios.
        material: "", pintura: "", cor: "", estado: "",
        ordem: k + 1, subitem: 0, cantos: 0, pai_id: null, ficha: "", entrada_item_id: null, entrada_texto: "",
        situacao: "", classificacao: "", reparo: "", copiloto: null,
      };
      itens.push(item);
      doAmbiente.push(item);
      idsOrigem.push(idi);
    }
    porAmbiente.set(ida, { mostrado, itens: doAmbiente, idsOrigem });
  }
  if (itens.length > LIMITES.itens) throw new ErroConversao(`Itens demais (${itens.length}).`);

  // ---- 3) medidores (a origem traz só o estado, quase sempre sem leitura)
  const medidores: MedidorSnap[] = [];
  for (const [tipo, campoEstado, campoLeitura] of [
    ["energia", "medidorenergia", "leituraenergia"],
    ["agua", "medidoragua", "leituraagua"],
    ["gas", "medidorgas", "leituragas"],
  ]) {
    const estado = texto(bruto[campoEstado]).trim().toLowerCase();
    if (!estado) continue;
    const ligado = estado.startsWith("ligad") ? 1 : estado.startsWith("desligad") ? 0 : null;
    if (ligado === null) avisos.push(`Medidor de ${tipo}: estado "${estado}" não reconhecido; ficou sem "ligado".`);
    medidores.push({ vistoria_id: vistoriaId, tipo, ligado, numero: "", leitura: texto(bruto[campoLeitura]).trim(), nao_possui: 0 });
  }

  // ---- 4) fotos
  const fotos: FotoNaFila[] = [];
  const vistas = new Set<string>();
  const fotosPorItem = new Map<string, number>();
  for (const f of fotosOrigem) {
    const idFoto = texto(f?.idFoto).trim();
    const rel = texto(f?.arquivoZip).trim();
    const rotulo = rel || idFoto || "sem nome";
    if (!idFoto) { fora.push(`foto ${rotulo}: sem idFoto na origem`); continue; }
    if (vistas.has(idFoto)) { fora.push(`foto ${rotulo}: repetida no arquivo`); continue; }
    vistas.add(idFoto);
    const recusa = recusaDaUrl(f?.caminho);
    if (recusa) { fora.push(`foto ${rotulo}: ${recusa}`); continue; }
    const tipoCodigo = texto(f?.tipoCodigo).trim().toUpperCase();
    const amb = texto(f?.idvistoriaambiente).trim();
    let itemId: string, nomeAmbiente: string, nomeItem: string;

    if (tipoCodigo in MEDIDOR_POR_CODIGO) {
      const tipo = MEDIDOR_POR_CODIGO[tipoCodigo];
      if (!medidores.some((m) => m.tipo === tipo)) { fora.push(`foto ${rotulo}: a vistoria não tem medidor de ${tipo}`); continue; }
      itemId = `medidor:${vistoriaId}:${tipo}`;
      nomeAmbiente = "Medidores";
      nomeItem = ROTULO_MEDIDOR[tipo];
    } else if (porAmbiente.has(amb)) {
      const d = porAmbiente.get(amb)!;
      const z = lerArquivoZip(rel);
      const pelaPosicao = z.posicao && z.posicao >= 1 && z.posicao <= d.itens.length ? z.posicao - 1 : -1;
      const peloCodigo = d.idsOrigem.indexOf(texto(f?.codigo).trim());
      let qual = -1;
      if (pelaPosicao >= 0 && peloCodigo >= 0 && pelaPosicao !== peloCodigo) {
        fora.push(`foto ${rotulo}: o nome do arquivo aponta um item e o código da origem aponta outro`);
        continue;
      }
      if (pelaPosicao >= 0) qual = pelaPosicao;
      else if (z.posicao === null && peloCodigo >= 0) qual = peloCodigo;
      if (qual < 0) {
        fora.push(z.posicao === null
          ? `foto ${rotulo}: nome fora do padrão AA-II-NOME_NN`
          : `foto ${rotulo}: o item ${z.posicao} não existe no ambiente ${d.mostrado}`);
        continue;
      }
      if (z.nome && chave(z.nome) !== chave(d.itens[qual].nome) && !/^Item \d+$/.test(d.itens[qual].nome)) {
        fora.push(`foto ${rotulo}: o nome do arquivo (${nomeLegivel(z.nome)}) difere do item (${d.itens[qual].nome})`);
        continue;
      }
      itemId = d.itens[qual].id;
      nomeAmbiente = d.mostrado;
      nomeItem = d.itens[qual].nome;
    } else {
      fora.push(`foto ${rotulo}: sem ambiente ou item correspondente (tipo "${tipoCodigo}")`);
      continue;
    }
    const id = await uuid5(`${vistoriaId}:foto:${idFoto}`);
    const capturada = quando(f?.dataCriacao);
    if (capturada === null) avisos.push(`Foto ${rotulo}: sem data de captura na origem.`);
    fotos.push({
      id, id_origem: idFoto, url: texto(f?.caminho), destino: `${vistoriaId}/${id}.jpg`, item_id: itemId,
      ambiente: nomeAmbiente, item: nomeItem, capturada_em: capturada,
    });
    fotosPorItem.set(itemId, (fotosPorItem.get(itemId) ?? 0) + 1);
  }
  fotos.sort((x, y) => (x.capturada_em ?? "").localeCompare(y.capturada_em ?? "") || x.id.localeCompare(y.id));

  // ---- 5) resumo
  const semDescricao = itens.filter((i) => !i.descricao.trim());
  const nomeDoAmbiente = new Map(ambientes.map((a) => [a.id, [a.nome, a.complemento].filter(Boolean).join(" ")]));
  const chaves = ambientes.filter((a) => chave(a.nome) === "chaves");
  for (const a of chaves) {
    const n = itens.filter((i) => i.ambiente_id === a.id).length;
    avisos.push(`A Facilita exporta as chaves como ambiente: "${a.nome}" entrou como ambiente, com ${n} ${n === 1 ? "item" : "itens"}. O cartão de chaves da vistoria não foi preenchido.`);
  }
  const codigos: Record<string, (string | number)[]> = {};
  for (const c of CODIGOS_SEM_DE_PARA) {
    if (semDePara[c].size) codigos[c] = [...semDePara[c]].sort((x, y) => String(x).localeCompare(String(y), "pt", { numeric: true }));
  }
  if (Object.keys(codigos).length) {
    avisos.push("Material, pintura, cor e estado vêm da Facilita como códigos sem tradução: esses campos ficaram vazios.");
  }
  avisos.push("Os nomes de ambientes e itens vêm do nome dos arquivos da Facilita; os acentos são repostos pela lista da Renova: confira na revisão.");
  if (fora.length) avisos.push(`${fora.length} ${fora.length === 1 ? "foto da origem fica" : "fotos da origem ficam"} de fora (veja a lista).`);
  if (semDescricao.length) avisos.push(`${semDescricao.length} ${semDescricao.length === 1 ? "item veio" : "itens vieram"} sem descrição da origem.`);

  return {
    id_origem: idOrigem,
    inicio: quando(bruto.datahorainicio),
    fim: quando(bruto.datahorafim),
    ambientes, itens, medidores, fotos,
    resumo: {
      ambientes: ambientes.length,
      itens: itens.length,
      itens_sem_descricao: semDescricao.length,
      medidores: medidores.length,
      fotos: fotos.length,
      fotos_na_origem: fotosOrigem.length,
      itens_sem_foto: itens.filter((i) => !fotosPorItem.has(i.id)).map((i) => `${nomeDoAmbiente.get(i.ambiente_id)} / ${i.nome}`),
      codigos_sem_depara: codigos,
      fora,
      avisos,
      lista: ambientes.map((a) => ({
        ambiente: nomeDoAmbiente.get(a.id)!,
        itens: itens.filter((i) => i.ambiente_id === a.id).map((i) => ({
          nome: i.nome, fotos: fotosPorItem.get(i.id) ?? 0, sem_descricao: !i.descricao.trim(),
        })),
      })),
    },
  };
}
