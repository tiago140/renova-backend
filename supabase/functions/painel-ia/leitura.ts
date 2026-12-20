// Leitura de peças sanitárias e hidráulicas pelas fotos (Tiago, 20/12/2026: "Ensina a AI a ler isso, o vaso é claro, a
// tampa, o ralo… No painel, ela precisa usar a capacidade máxima nesses casos").
// - ehAreaMolhada: item de banheiro, cozinha, área de serviço ou com peça sanitária/hidráulica no nome → o pedido leva
//   a leitura de peças sanitárias (vocabulário). Não muda a faixa do modelo: ela vem da informação (complexidade).
// - BLOCO_LEITURA_SANITARIA: vocabulário Renova e exemplos escritos de leitura (sem imagem no git), para o pedido.
// - essenciaisSemItem: peça essencial que aparece nas fotos e não tem item (vaso, box, chuveiro e pia no banheiro;
//   pia na cozinha; tanque na área de serviço). Tiago, 20/12/2026: "Você consegue criar um sub item e direcionar as
//   fotos se for preciso para o subitem?" — a correção completa cria o item da peça no ambiente (banco:
//   rv_ia_criar_subitem, supabase/sql/ia_criar_subitem.sql) com o texto pelas fotos e liga a ele as fotos onde a peça
//   aparece, que continuam também onde estão. Regra final (Tiago, 20/12/2026, 13:28 e 13:31): (1) peça COM foto em que
//   aparece → subitem; (2) sem foto específica (só ao fundo, sem posição de foto), no "Descrever com IA" ou (3) se o
//   subitem falhar → descrita no texto do item onde aparece, como frase normal do próprio texto. NUNCA o cabeçalho
//   antigo "Peças sem item próprio vistas nas fotos:" nem lista separada.
//   O texto do subitem vai sempre ao modelo forte (Tiago: "Sim, sempre no forte").
//   SECAO_PECAS/semSecaoPecas/tirarCabecalhoPecas ficam só para ler e limpar os textos antigos que têm o cabeçalho.
// Puro (sem rede, sem banco): testado em leitura.test.ts.

import { semAcentoInv, type Visto } from "./inventario.ts";
export { SECAO_PECAS, semSecaoPecas, tirarCabecalhoPecas } from "./inventario.ts";

const AMB_MOLHADO = /^(banheiro|lavabo|wc|suite|cozinha|copa|area de servico|area servico|lavanderia|varanda gourmet|espaco gourmet|churrasqueira)\b/;
const ITEM_HIDRAULICO = /\b(vaso|bacia|sanitari|box|chuveiro|ducha|pia|cuba|lavatorio|tanque|torneira|registro|ralo|sifao|banheira|hidromassagem|aquecedor|bancada|gabinete|metais|acessorio|misturador|valvula|descarga|filtro)/;

/** O item é de área molhada (pelo ambiente) ou tem peça sanitária/hidráulica no nome? */
export function ehAreaMolhada(nomeAmbiente: string, nomeItem: string): boolean {
  return AMB_MOLHADO.test(semAcentoInv(nomeAmbiente).trim()) || ITEM_HIDRAULICO.test(semAcentoInv(nomeItem));
}

export const BLOCO_LEITURA_SANITARIA = `LEITURA DE PEÇAS SANITÁRIAS E HIDRÁULICAS (olhe cada foto inteira, inclusive fundo, cantos e o que aparece por trás do item; descreva TODA peça que aparece nas fotos deste item e pertence a ele):
- Vaso sanitário: tipo (comum, com caixa acoplada, monobloco, suspenso), material e cor da louça; assento e tampa (material: plástico, almofadado, madeira laqueada; cor; se estão presentes, levantados ou faltando); acionamento (válvula de descarga na parede — Hydra, acionamento duplo ou simples —, caixa acoplada, caixa de descarga alta ou baixa); ducha higiênica ao lado, se houver.
- Box: blindex (vidro temperado, sem perfil aparente) ou acrílico; vidro (incolor, fosco, jateado, canelado); abertura (de correr, de abrir, fixo); perfis e trilho (cor e material); puxador.
- Chuveiro ou ducha: tipo (elétrico comum, eletrônico, pressurizado, gourmet), material e cor; braço; registro(s) do chuveiro na parede.
- Ralo: formato (redondo, quadrado, linear, oculto) e grelha (inox, plástico, metal cromado); onde fica (no box, no piso).
- Pia, cuba e lavatório: tipo (de coluna, de embutir, de sobrepor, de apoio, suspensa), material e cor; coluna; bancada (granito, mármore, porcelanato, louça); gabinete embaixo.
- Metais e acessórios: torneira (de mesa, de parede, monocomando, com misturador), registros (de pressão, de gaveta), sifão (sanfonado, rígido, de copo, aparente ou não), porta-toalha (de barra, de argola, de gancho), porta-papel, saboneteira, cabide; material (inox, metal cromado, plástico) e cor.
- Revestimento e piso: material (cerâmica, azulejo, porcelanato, pastilha, granilite, cimento queimado), cor e até onde vai (até o teto, meia parede, faixa).
Exemplo de leitura escrita (as PEÇAS e os MATERIAIS de uma foto de banheiro; o estado de cada peça segue as regras do padrão, pelo que a foto mostra): "vaso sanitário comum de louça branca com assento e tampa de plástico brancos, sem caixa acoplada; box de vidro incolor de correr com perfis brancos e trilho inferior; piso de granilite cinza com ralo redondo de grelha; revestimento cerâmico branco nas paredes; porta-papel de inox na parede direita".
Limites: só o que as fotos mostram com certeza; marca só se estiver legível; funcionamento, vazamento e descarga não se veem em foto (não escreva "funcionando", "sem vazamento"); nunca melhore estado nem tire defeito, dano, reparo ou quantidade que o texto já tem.`;

export interface Essencial { chave: string; nome: string; nomeItem: string }
// peça essencial por tipo de ambiente (sem acento): sem item próprio, a correção cria o item dela (subitem) ou, sem foto
// específica, a descreve no texto do item onde aparece
const ESSENCIAIS: { amb: RegExp; pecas: Essencial[] }[] = [
  { amb: /^(banheiro|lavabo|wc|suite)\b/, pecas: [
    { chave: "vaso_sanitario", nome: "vaso sanitário", nomeItem: "Vaso sanitário" },
    { chave: "box", nome: "box", nomeItem: "Box" },
    { chave: "chuveiro", nome: "chuveiro", nomeItem: "Chuveiro" },
    { chave: "pia", nome: "pia ou lavatório", nomeItem: "Pia" },
  ] },
  { amb: /^(cozinha|copa)\b/, pecas: [{ chave: "pia", nome: "pia", nomeItem: "Pia" }] },
  { amb: /^(area de servico|area servico|lavanderia)\b/, pecas: [{ chave: "tanque", nome: "tanque", nomeItem: "Tanque" }] },
];

export interface EssencialSemItem extends Essencial {
  /** Item que recebe a descrição (o que mais mostra a peça nas fotos; empate: Piso, depois Paredes). */
  hospedeiroId: string;
  /** Posições (começando em 0) das fotos do hospedeiro que mostram a peça. */
  fotos: number[];
  /** Todas as fotos do ambiente que mostram a peça (item e posição na lista do item), na ordem dos itens: vão para o
   *  subitem criado (ligadas, sem sair do lugar). */
  fotosTodas: { itemId: string; pos: number }[];
}

/**
 * Peças essenciais do ambiente que aparecem nas fotos (confiança ≥ `confMin`) e não têm item próprio nem são citadas
 * no texto de nenhum item (fora do parágrafo SECAO_PECAS dos textos antigos). `temItem(chave)` e `citada(chave)` vêm de inventario.ts.
 */
export function essenciaisSemItem(nomeAmbiente: string, itens: { id: string; nome: string }[], vistos: Visto[],
                                  temItem: (chave: string) => boolean, citada: (chave: string) => boolean, confMin = 0.7): EssencialSemItem[] {
  const amb = semAcentoInv(nomeAmbiente).trim();
  const regra = ESSENCIAIS.find((e) => e.amb.test(amb));
  if (!regra) return [];
  const out: EssencialSemItem[] = [];
  for (const p of regra.pecas) {
    const vs = vistos.filter((v) => v.chave === p.chave && v.confianca >= confMin && v.itemId);
    if (!vs.length || temItem(p.chave) || citada(p.chave)) continue;
    const porItem = new Map<string, Set<number>>();
    for (const v of vs) {
      const s = porItem.get(v.itemId!) ?? new Set<number>();
      if (v.fotoIndice != null) s.add(v.fotoIndice);
      porItem.set(v.itemId!, s);
    }
    const peso = (id: string) => {
      const n = semAcentoInv(itens.find((i) => i.id === id)?.nome ?? "");
      return (porItem.get(id)?.size ?? 0) * 10 + (/^piso\b/.test(n) ? 2 : /^paredes?\b/.test(n) ? 1 : 0);
    };
    const host = [...porItem.keys()].filter((id) => itens.some((i) => i.id === id)).sort((a, b) => peso(b) - peso(a))[0];
    if (!host) continue;
    const ordem = (id: string) => itens.findIndex((i) => i.id === id);
    const fotosTodas = [...porItem.entries()].filter(([id]) => ordem(id) >= 0).sort((a, b) => ordem(a[0]) - ordem(b[0]))
      .flatMap(([itemId, ps]) => [...ps].sort((a, b) => a - b).map((pos) => ({ itemId, pos })));
    out.push({ ...p, hospedeiroId: host, fotos: [...(porItem.get(host) ?? [])].sort((a, b) => a - b), fotosTodas });
  }
  return out;
}

/** Instrução para o item onde aparecem peças essenciais sem item próprio e sem subitem nesta correção (sem foto
 *  específica, "Descrever com IA" ou subitem que falhou): descrevê-las DENTRO do texto, como frase normal, sem cabeçalho. */
export function blocoEssenciais(lista: EssencialSemItem[]): string {
  if (!lista.length) return "";
  const pecas = lista.map((e) => `${e.nome}${e.fotos.length ? ` (${e.fotos.length === 1 ? "foto" : "fotos"} ${e.fotos.map((k) => k + 1).join(", ")})` : ""}`);
  return `PEÇA SEM ITEM PRÓPRIO: ${pecas.join("; ")} aparece(m) nas fotos deste item e a vistoria não tem item para ela(s). Descreva cada uma ` +
    `DENTRO do texto deste item, como frase normal do próprio texto, no padrão Renova (tipo, material, cor, componentes e o estado pelo que a foto ` +
    `mostra), por exemplo "…, com vaso sanitário de louça branca com assento e tampa, em bom estado.". Sem cabeçalho, sem título, sem lista ` +
    `separada e nunca a expressão "peças sem item próprio".`;
}

/** Instrução do pedido que escreve o texto do SUBITEM criado para a peça (as fotos do pedido são as que mostram a peça,
 *  vindas de vários itens do ambiente). */
export function blocoSubitem(e: Essencial, nomeAmbiente: string): string {
  return `ITEM CRIADO PARA A PEÇA: este item ("${e.nomeItem}") foi criado agora no ambiente ${nomeAmbiente} porque a peça aparece nas ` +
    `fotos de outros itens e a vistoria não tinha item para ela. As fotos deste pedido vêm desses itens: descreva SÓ esta peça (${e.nome}) ` +
    `(tipo, material, cor, componentes, acessórios ligados a ela e o estado pelo que a foto mostra), no padrão Renova; ignore o resto do ` +
    `ambiente (piso, paredes, outras peças), que já tem item próprio. Se a peça não aparecer com clareza, diga isso em "avisos".`;
}

/** Instrução para o item que tinha as fotos da peça, quando o subitem dela é criado: não repetir a peça aqui. */
export function blocoPecaComItem(lista: Essencial[]): string {
  if (!lista.length) return "";
  return `PEÇA COM ITEM PRÓPRIO NESTA CORREÇÃO: ${lista.map((e) => e.nome).join("; ")} aparece(m) nas fotos deste item e ganha(m) item próprio ` +
    `("${lista.map((e) => e.nomeItem).join('", "')}"), criado pela correção com estas mesmas fotos. Não descreva essa(s) peça(s) neste item.`;
}

// ---------------------------------------------------------------------------------------------------------------------
// Complexidade do item (Tiago, 20/12/2026: "se for simples usa o mais básico e barato e se tiver muita informação o mais
// caro"; e "Pode ser qualquer comodo, desde de que nas fotos tenham muita informação que será perdida se não usar").
// Mede a INFORMAÇÃO do item (fotos, peças e objetos vistos, peças vistas e não citadas, defeitos, avisos, texto), não o
// nome do cômodo. Pontos somados, cada um com o motivo; três faixas: simples (econômico), médio e complexo (o mais
// forte, em qualquer cômodo, a partir de 8 pontos). Peça essencial sem item: sempre complexo ("Sim, sempre no forte").

export type Faixa = "simples" | "medio" | "complexo";

export const PESOS_COMPLEXIDADE = {
  /** fotos do item: +1 acima de fotos1, +2 acima de fotos2, +3 acima de fotos3 */
  fotos1: 8, fotos2: 16, fotos3: 30,
  /** peças e objetos vistos nas fotos do item (inventário e observações): +1 a cada pecasPorPonto, até pecasMax */
  pecasPorPonto: 2, pecasMax: 4,
  /** peça essencial sem item que este item vai descrever (vaso, box…): soma e leva ao complexo */
  essencial: 2,
  /** defeitos já escritos no texto: +1 com 1 ou mais, +2 com defeitos2 ou mais, +3 com defeitos3 ou mais */
  defeitos2: 3, defeitos3: 6,
  /** avisos já apontados no item: +1 com 1 ou mais */
  avisos: 1,
  /** móveis e eletrodomésticos (muitos objetos): +1; +2 com mais de fotos2 fotos */
  moveis: 1,
  /** texto atual longo (caracteres) */
  textoLongo: 600,
  /** peças vistas e não citadas no texto atual (informação que seria perdida): +1 cada, até divergenciaMax */
  divergenciaMax: 3,
  /** faixas: médio a partir de, complexo a partir de (8: escolhido pelo Tiago em 20/12/2026 para caber no orçamento) */
  medio: 3, complexo: 8,
};

const DEFEITO = /(manchad|trinc|quebrad|danific|solt[oa]s?\b|oxidad|enferruj|infiltr|mofo|bolor|descascad|riscad|amassad|lascad|faltand|desgast|vazament|estufad|furos?\b|rachad|empenad)/g;
const MOVEIS = /\b(moveis|movel|mobilia|eletro|armario|planejad|guarda-?roupa)/;

export interface EntradaComplexidade {
  fotos: number;
  /** peças e objetos vistos nas fotos deste item que pertencem a ele ou não têm item (inventarioDoItem) */
  pecas: number;
  essenciais: number;
  nomeItem: string;
  textoAtual: string;
  /** peças vistas nas fotos do item e não citadas no texto atual (pecasNaoCitadas) */
  naoCitadas: number;
  avisos: number;
}

/** Pontua o item pela informação das fotos e do texto e diz a faixa, com os motivos (vão para o registro da correção). */
export function complexidade(e: EntradaComplexidade, p = PESOS_COMPLEXIDADE): { faixa: Faixa; pontos: number; motivos: string[] } {
  const motivos: string[] = [];
  let pontos = 0;
  const soma = (n: number, motivo: string) => { if (n > 0) { pontos += n; motivos.push(`${motivo} (+${n})`); } };
  soma(e.fotos > p.fotos3 ? 3 : e.fotos > p.fotos2 ? 2 : e.fotos > p.fotos1 ? 1 : 0, `${e.fotos} fotos`);
  soma(Math.min(p.pecasMax, Math.floor(e.pecas / p.pecasPorPonto)), `${e.pecas} peças vistas`);
  soma(e.essenciais ? p.essencial : 0, "peça essencial sem item");
  const defeitos = (semAcentoInv(e.textoAtual).match(DEFEITO) ?? []).length;
  soma(defeitos >= p.defeitos3 ? 3 : defeitos >= p.defeitos2 ? 2 : defeitos ? 1 : 0, `${defeitos} defeito(s) no texto`);
  soma(e.avisos ? p.avisos : 0, `${e.avisos} aviso(s) no item`);
  if (MOVEIS.test(semAcentoInv(e.nomeItem))) soma(e.fotos > p.fotos2 ? 2 * p.moveis : p.moveis, "móveis e eletrodomésticos");
  soma(e.textoAtual.length > p.textoLongo ? 1 : 0, "texto longo");
  soma(Math.min(p.divergenciaMax, e.naoCitadas), `${e.naoCitadas} peça(s) vista(s) e não citada(s)`);
  let faixa: Faixa = pontos >= p.complexo ? "complexo" : pontos >= p.medio ? "medio" : "simples";
  if (e.essenciais && faixa !== "complexo") { faixa = "complexo"; motivos.push("peça essencial sem item: sempre no forte"); }
  return { faixa, pontos, motivos };
}

/** Faixa da nova passada (texto que esqueceu peça vista): a faixa seguinte; o complexo não tem nova passada. */
export function faixaAcima(f: Faixa): Faixa | null {
  return f === "simples" ? "medio" : f === "medio" ? "complexo" : null;
}
