// Leitura de peças sanitárias e hidráulicas pelas fotos (Tiago, 20/12/2026: "Ensina a AI a ler isso, o vaso é claro, a
// tampa, o ralo… No painel, ela precisa usar a capacidade máxima nesses casos").
// - ehAreaMolhada: item de banheiro, cozinha, área de serviço ou com peça sanitária/hidráulica no nome → mais fotos
//   médias em 1024 px (painel-ia › CORRECAO_FORTE).
// - BLOCO_LEITURA_SANITARIA: vocabulário Renova e exemplos escritos de leitura (sem imagem no git), para o pedido.
// - essenciaisSemItem / SECAO_PECAS: peça essencial que aparece nas fotos e não tem item (vaso, box e chuveiro no
//   banheiro; pia na cozinha; tanque na área de serviço). Sem caminho seguro para o servidor criar item (as funções do
//   banco que incluem item e foto exigem um usuário do painel), a correção descreve a peça no item onde as fotos
//   aparecem, num parágrafo próprio que começa com SECAO_PECAS, e avisa para criar o item.
// Puro (sem rede, sem banco): testado em leitura.test.ts.

import { SECAO_PECAS, semAcentoInv, type Visto } from "./inventario.ts";
export { SECAO_PECAS, semSecaoPecas } from "./inventario.ts";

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
// peça essencial por tipo de ambiente (sem acento): sem item próprio, a correção descreve no item das fotos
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
}

/**
 * Peças essenciais do ambiente que aparecem nas fotos (confiança ≥ `confMin`) e não têm item próprio nem são citadas
 * no texto de nenhum item (fora do parágrafo SECAO_PECAS). `temItem(chave)` e `citada(chave)` vêm de inventario.ts.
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
    out.push({ ...p, hospedeiroId: host, fotos: [...(porItem.get(host) ?? [])].sort((a, b) => a - b) });
  }
  return out;
}

/** Instrução para o item hospedeiro descrever as peças essenciais sem item, num parágrafo próprio. */
export function blocoEssenciais(lista: EssencialSemItem[]): string {
  if (!lista.length) return "";
  const pecas = lista.map((e) => `${e.nome}${e.fotos.length ? ` (${e.fotos.length === 1 ? "foto" : "fotos"} ${e.fotos.map((k) => k + 1).join(", ")})` : ""}`);
  return `PEÇA ESSENCIAL SEM ITEM NA VISTORIA: ${pecas.join("; ")} aparece(m) nas fotos deste item e a vistoria não tem item para ela(s). ` +
    `Exceção à regra dos subitens, só para estas peças: mantenha o texto do item como está e acrescente, no FIM do texto, um parágrafo separado ` +
    `que começa exatamente com "${SECAO_PECAS}" e descreve cada uma delas no padrão Renova (tipo, material, cor, componentes como assento, tampa, ` +
    `acionamento, vidro, perfis, ralo, e o estado pelo que a foto mostra). Em "avisos", diga para criar o item próprio ("${lista.map((e) => e.nomeItem).join('", "')}") e mover este parágrafo para ele.`;
}

// ---------------------------------------------------------------------------------------------------------------------
// Complexidade do item (Tiago, 20/12/2026: "se for simples usa o mais básico e barato e se tiver muita informação o mais
// caro"; e "Forte só em banheiro, cozinha e área de serviço"). Pontos somados, cada um com o motivo; três faixas:
// simples (modelo econômico), médio (intermediário) e complexo (o mais forte, só em área molhada).

export type Faixa = "simples" | "medio" | "complexo";

export const PESOS_COMPLEXIDADE = {
  /** banheiro, cozinha, área de serviço ou peça sanitária/hidráulica no nome do item */
  molhada: 3,
  /** fotos do item: +1 acima de fotos1, +2 acima de fotos2 */
  fotos1: 8, fotos2: 16,
  /** peças vistas nas fotos do item (inventário e observações): +1 a cada pecasPorPonto, até pecasMax */
  pecasPorPonto: 2, pecasMax: 3,
  /** peça essencial sem item que este item vai descrever (vaso, box…) */
  essencial: 2,
  /** defeitos já escritos no texto: +1 com 1 ou mais, +2 com defeitos2 ou mais */
  defeitos2: 3,
  /** avisos já apontados no item: +1 com 1 ou mais */
  avisos: 1,
  /** móveis e eletrodomésticos: +1; +2 com mais de fotos2 fotos (muitos objetos) */
  moveis: 1,
  /** texto atual longo (caracteres) */
  textoLongo: 600,
  /** peças vistas e não citadas no texto atual (divergência): +1 cada, até divergenciaMax */
  divergenciaMax: 2,
  /** faixas: médio a partir de, complexo a partir de (8: corte E, escolhido pelo Tiago em 20/12/2026 para caber no orçamento) */
  medio: 3, complexo: 8,
};

const DEFEITO = /(manchad|trinc|quebrad|danific|solt[oa]s?\b|oxidad|enferruj|infiltr|mofo|bolor|descascad|riscad|amassad|lascad|faltand|desgast|vazament|estufad|furos?\b|rachad|empenad)/g;
const MOVEIS = /\b(moveis|movel|mobilia|eletro|armario|planejad|guarda-?roupa)/;

export interface EntradaComplexidade {
  nomeAmbiente: string;
  nomeItem: string;
  fotos: number;
  /** peças vistas nas fotos deste item que pertencem a ele ou não têm item (inventarioDoItem) */
  pecas: number;
  essenciais: number;
  textoAtual: string;
  /** peças vistas nas fotos do item e não citadas no texto atual (pecasNaoCitadas) */
  naoCitadas: number;
  avisos: number;
}

/** Pontua o item e diz a faixa, com os motivos (vão para o registro da correção). `forteSoMolhada`: fora da área molhada
 *  a faixa para no médio (decisão do Tiago, 20/12/2026). */
export function complexidade(e: EntradaComplexidade, forteSoMolhada = true, p = PESOS_COMPLEXIDADE): { faixa: Faixa; pontos: number; motivos: string[] } {
  const motivos: string[] = [];
  let pontos = 0;
  const soma = (n: number, motivo: string) => { if (n > 0) { pontos += n; motivos.push(`${motivo} (+${n})`); } };
  const molhada = ehAreaMolhada(e.nomeAmbiente, e.nomeItem);
  if (molhada) soma(p.molhada, "área molhada");
  soma(e.fotos > p.fotos2 ? 2 : e.fotos > p.fotos1 ? 1 : 0, `${e.fotos} fotos`);
  soma(Math.min(p.pecasMax, Math.floor(e.pecas / p.pecasPorPonto)), `${e.pecas} peças vistas`);
  soma(e.essenciais ? p.essencial : 0, "peça essencial sem item");
  const defeitos = (semAcentoInv(e.textoAtual).match(DEFEITO) ?? []).length;
  soma(defeitos >= p.defeitos2 ? 2 : defeitos ? 1 : 0, `${defeitos} defeito(s) no texto`);
  soma(e.avisos ? p.avisos : 0, `${e.avisos} aviso(s) no item`);
  if (MOVEIS.test(semAcentoInv(e.nomeItem))) soma(e.fotos > p.fotos2 ? 2 * p.moveis : p.moveis, "móveis e eletrodomésticos");
  soma(e.textoAtual.length > p.textoLongo ? 1 : 0, "texto longo");
  soma(Math.min(p.divergenciaMax, e.naoCitadas), `${e.naoCitadas} peça(s) vista(s) e não citada(s)`);
  let faixa: Faixa = pontos >= p.complexo ? "complexo" : pontos >= p.medio ? "medio" : "simples";
  if (faixa === "complexo" && forteSoMolhada && !molhada) { faixa = "medio"; motivos.push("forte só em área molhada"); }
  return { faixa, pontos, motivos };
}
