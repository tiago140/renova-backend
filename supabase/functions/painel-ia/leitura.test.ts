import { test } from "node:test";
import assert from "node:assert/strict";
import { blocoEssenciais, blocoManterPecas, ehAreaMolhada, essenciaisSemItem, garantirPecas, pecaDescrita, SECAO_PECAS, semSecaoPecas, tirarCabecalhoPecas, trechosDaPeca } from "./leitura.ts";
import { objetoDe, semAcentoInv, type Visto } from "./inventario.ts";

test("área molhada: pelo ambiente ou pela peça do item", () => {
  assert.ok(ehAreaMolhada("Banheiro Social", "Paredes"));
  assert.ok(ehAreaMolhada("Área de serviço", "Piso"));
  assert.ok(ehAreaMolhada("Sala", "Pia"));
  assert.ok(ehAreaMolhada("Varanda", "Torneira"));
  assert.ok(!ehAreaMolhada("Sala Com dormitório", "Paredes"));
  assert.ok(!ehAreaMolhada("Quarto", "Janela"));
});

test("seção de peças sem item: sai na hora de conferir se falta o item", () => {
  const t = `Piso de granilite cinza em bom estado.\n\n${SECAO_PECAS} vaso sanitário comum de louça branca.`;
  assert.equal(semSecaoPecas(t), "Piso de granilite cinza em bom estado.");
  assert.equal(semSecaoPecas("Sem seção."), "Sem seção.");
  assert.equal(semSecaoPecas("Piso cinza.\n\npeças sem item proprio vistas nas fotos: vaso."), "Piso cinza.");
  // o cabeçalho sai e a descrição fica, como frase do texto
  assert.equal(tirarCabecalhoPecas(t), "Piso de granilite cinza em bom estado.\n\nVaso sanitário comum de louça branca.");
  assert.equal(tirarCabecalhoPecas("Piso cinza. Peças sem item próprio vistas nas fotos: box de vidro."), "Piso cinza.\n\nBox de vidro.");
  assert.equal(tirarCabecalhoPecas("Sem cabeçalho."), "Sem cabeçalho.");
});

test("essenciais sem item: vaso e box do banheiro vão para o item que mais os mostra; com item próprio ou citado, não", () => {
  const itens = [{ id: "p", nome: "Paredes" }, { id: "s", nome: "Piso" }, { id: "g", nome: "Pia e gabinete" }];
  const v = (chave: string, itemId: string, fotoIndice: number, confianca = 0.9): Visto => ({ chave, fonte: "inventario", confianca, itemId, fotoIndice, descricao: "" });
  const vistos = [v("vaso_sanitario", "s", 4), v("vaso_sanitario", "s", 5), v("vaso_sanitario", "g", 1), v("box", "p", 2), v("box", "s", 6),
    v("chuveiro", "p", 3, 0.5), v("pia", "g", 0)];
  const r = essenciaisSemItem("Banheiro", itens, vistos, (c) => c === "pia", () => false);
  assert.deepEqual(r.map((x) => [x.chave, x.hospedeiroId, x.fotos]), [["vaso_sanitario", "s", [4, 5]], ["box", "s", [6]]], "empate do box: Piso");
  assert.deepEqual(essenciaisSemItem("Banheiro", itens, vistos, () => false, (c) => c !== "pia").map((x) => x.chave), ["pia"]);
  assert.deepEqual(essenciaisSemItem("Sala", itens, vistos, () => false, () => false), []);
  const b = blocoEssenciais(r);
  assert.match(b, /vaso sanitário \(fotos 5, 6\); box \(foto 7\)/);
  // peça sem subitem: frase normal dentro do texto, nunca o cabeçalho antigo (Tiago, 20/12/2026, 13:28 e 13:31)
  assert.ok(!b.includes(SECAO_PECAS));
  assert.match(b, /DENTRO do texto deste item, como frase normal/);
  assert.equal(blocoEssenciais([]), "");
});

import { blocoPecaComItem, blocoSubitem, complexidade, faixaAcima, PESOS_COMPLEXIDADE } from "./leitura.ts";
test("complexidade mede a informação, não o cômodo (Tiago, 20/12/2026: qualquer cômodo com muita informação)", () => {
  const base = { pecas: 0, essenciais: 0, textoAtual: "Teto em gesso branco em bom estado.", naoCitadas: 0, avisos: 0 };
  assert.equal(complexidade({ ...base, nomeItem: "Teto", fotos: 4 }).faixa, "simples");
  // banheiro com pouca informação: simples (o nome do cômodo não pontua mais)
  assert.equal(complexidade({ ...base, nomeItem: "Teto", fotos: 3 }).faixa, "simples");
  // sala com muitos móveis e peças vistas e não citadas: complexo (sem trava de área molhada)
  const moveis = complexidade({ ...base, nomeItem: "Móveis e eletrodomésticos", fotos: 32, pecas: 6, naoCitadas: 2 });
  assert.equal(moveis.faixa, "complexo"); // 3 fotos + 3 peças + 2 móveis + 2 não citadas = 10
  assert.ok(!moveis.motivos.some((m) => /molhad/.test(m)));
  assert.equal(complexidade({ ...base, nomeItem: "Paredes", fotos: 12, textoAtual: "Pintura manchada, trincada e com furos; " + "x".repeat(700) }).faixa, "medio");
});

test("limiar 8 mantido: 7 pontos é médio, 8 é complexo", () => {
  const base = { essenciais: 0, textoAtual: "Granilite cinza em bom estado.", naoCitadas: 0, avisos: 0, nomeItem: "Paredes" };
  assert.equal(PESOS_COMPLEXIDADE.complexo, 8);
  assert.equal(complexidade({ ...base, fotos: 31, pecas: 8 }).pontos, 7); // 3 + 4
  assert.equal(complexidade({ ...base, fotos: 31, pecas: 8 }).faixa, "medio");
  assert.equal(complexidade({ ...base, fotos: 31, pecas: 8, naoCitadas: 1 }).faixa, "complexo");
});

test("peça essencial sem item: sempre no forte, mesmo com pouca informação", () => {
  const r = complexidade({ pecas: 1, essenciais: 1, nomeItem: "Piso", textoAtual: "", fotos: 3, naoCitadas: 0, avisos: 0 });
  assert.equal(r.faixa, "complexo");
  assert.ok(r.motivos.some((m) => m.includes("sempre no forte")));
});

test("nova passada: faixa seguinte", () => {
  assert.equal(faixaAcima("simples"), "medio");
  assert.equal(faixaAcima("medio"), "complexo");
  assert.equal(faixaAcima("complexo"), null);
});

test("subitem: fotos de todos os itens que mostram a peça; instruções do subitem e do item de origem", () => {
  const itens = [{ id: "p", nome: "Paredes" }, { id: "s", nome: "Piso" }];
  const v = (chave: string, itemId: string, fotoIndice: number): Visto => ({ chave, fonte: "inventario", confianca: 0.9, itemId, fotoIndice, descricao: "" });
  const [vaso] = essenciaisSemItem("Banheiro", itens, [v("vaso_sanitario", "s", 4), v("vaso_sanitario", "p", 1), v("vaso_sanitario", "s", 2)], () => false, () => false);
  assert.equal(vaso.hospedeiroId, "s");
  assert.deepEqual(vaso.fotosTodas, [{ itemId: "p", pos: 1 }, { itemId: "s", pos: 2 }, { itemId: "s", pos: 4 }]);
  assert.match(blocoSubitem(vaso, "Banheiro"), /"Vaso sanitário".*Banheiro.*SÓ esta peça \(vaso sanitário\)/s);
  assert.match(blocoPecaComItem([vaso]), /Não descreva/);
  assert.equal(blocoPecaComItem([]), "");
  // pia e tanque entram (Tiago: "Sim")
  assert.deepEqual(essenciaisSemItem("Cozinha", itens, [v("pia", "p", 0)], () => false, () => false).map((e) => e.nomeItem), ["Pia"]);
  assert.deepEqual(essenciaisSemItem("Área de serviço", itens, [v("tanque", "p", 0)], () => false, () => false).map((e) => e.nomeItem), ["Tanque"]);
});

// REVIST-2026-00489 (Tiago, 20/12/2026, 14:12): "o vaso não saiu na correção de novo [...] o chuveiro foi e pq o VASO NÃO??
// Se ele estava descrito??????". Textos reais do banheiro (descrição do imóvel, sem dado de pessoa).
const PISO_ANTIGO = "Granilite cinza em bom estado, com manchas de sujeira em alguns pontos, principalmente próximo à porta e na área do box, " +
  "e rodapé no mesmo padrão do piso; dois ralos redondos com grelha em bom estado, um na área seca, à frente do vaso, e um na área do box, ao fundo à esquerda." +
  `\n\n${SECAO_PECAS} vaso sanitário comum de louça na cor branca em bom estado, com assento e tampa de plástico brancos, sem caixa acoplada; ` +
  "box de correr em vidro incolor em bom estado, com perfis de alumínio branco, trilho inferior branco e puxador branco; " +
  "chuveiro elétrico comum na cor branca em bom estado, com braço de metal e mangueira branca.";
const PISO_DA_IA = "Granilite cinza em bom estado, com manchas de sujeira em alguns pontos, principalmente próximo à porta e na área do box, " +
  "e rodapé no mesmo padrão do piso; dois ralos redondos com grelha em bom estado, um na área seca, à frente do vaso, e um na área do box, ao fundo à esquerda.";

test("00489: menção de posição no Piso ('à frente do vaso', 'área do box') não conta como peça descrita; vaso e box ganham subitem", () => {
  const itens = [{ id: "s", nome: "Piso" }, { id: "p", nome: "Paredes" }, { id: "g", nome: "Pia e gabinete" }, { id: "c", nome: "Chuveiro" }];
  const textos = [
    { nome: "Piso", texto: PISO_ANTIGO },
    { nome: "Paredes", texto: "Revestimento cerâmico em bom estado, na cor branca; registro de bronze com haste metálica na parede." },
    { nome: "Pia e gabinete", texto: "Louça branca de coluna em bom estado, com torneira comum de metal cromado em bom estado; ralo de metal cromado em bom estado." },
    { nome: "Chuveiro", texto: "Elétrico comum de plástico na cor branca em bom estado; mangueira flexível de plástico na cor branca." },
  ];
  const v = (chave: string, itemId: string, fotoIndice: number): Visto => ({ chave, fonte: "inventario", confianca: 0.95, itemId, fotoIndice, descricao: "" });
  const vistos = [v("vaso_sanitario", "s", 4), v("vaso_sanitario", "s", 8), v("box", "s", 4), v("box", "s", 5), v("box", "s", 6), v("chuveiro", "s", 13)];
  const temItem = (ch: string) => ch === "pia" || ch === "chuveiro";
  // antes (v94): qualquer menção contava → vaso e box ficavam sem subitem
  const mencao = (ch: string) => textos.some((t) => objetoDe(ch)!.termos.test(semAcentoInv(semSecaoPecas(t.texto))));
  assert.deepEqual(essenciaisSemItem("Banheiro", itens, vistos, temItem, mencao).map((e) => e.chave), []);
  // agora: só conta a descrição no texto de um item que hospeda a peça
  const r = essenciaisSemItem("Banheiro", itens, vistos, temItem, (ch) => pecaDescrita(ch, textos));
  assert.deepEqual(r.map((e) => [e.chave, e.hospedeiroId, e.fotos]), [["vaso_sanitario", "s", [4, 8]], ["box", "s", [4, 5, 6]]]);
  assert.ok(pecaDescrita("ralo", textos), "ralo descrito no Piso (hospedeiro)");
  assert.ok(pecaDescrita("torneira", textos), "torneira descrita em Pia e gabinete");
  assert.ok(!pecaDescrita("vaso_sanitario", textos));
});

test("00489: frases que descrevem a peça (não as que só a usam de referência)", () => {
  assert.deepEqual(trechosDaPeca(PISO_ANTIGO, "vaso_sanitario"),
    ["Vaso sanitário comum de louça na cor branca em bom estado, com assento e tampa de plástico brancos, sem caixa acoplada"]);
  assert.deepEqual(trechosDaPeca(PISO_ANTIGO, "box"),
    ["box de correr em vidro incolor em bom estado, com perfis de alumínio branco, trilho inferior branco e puxador branco"]);
  assert.equal(trechosDaPeca(PISO_ANTIGO, "ralo").length, 1);
  assert.deepEqual(trechosDaPeca("Louça branca de coluna em bom estado, com torneira comum de metal cromado.", "torneira").length, 1);
});

test("00489: a IA tirou vaso e box do Piso; a garantia devolve as frases e só o cabeçalho sai", () => {
  const g = garantirPecas(PISO_ANTIGO, PISO_DA_IA, new Set(["chuveiro"]));
  assert.deepEqual(g.devolvidas, ["vaso_sanitario", "box"]);
  assert.equal(g.texto, `${PISO_DA_IA}\n\nVaso sanitário comum de louça na cor branca em bom estado, com assento e tampa de plástico brancos, ` +
    "sem caixa acoplada; box de correr em vidro incolor em bom estado, com perfis de alumínio branco, trilho inferior branco e puxador branco.");
  assert.ok(!g.texto.includes(SECAO_PECAS) && !/pe[çc]as sem item/i.test(g.texto));
  assert.ok(!/chuveiro el/i.test(g.texto), "chuveiro ganhou subitem: pode sair do Piso");
  // vaso e box com subitem nesta correção: saem (foram para o item próprio)
  assert.equal(garantirPecas(PISO_ANTIGO, PISO_DA_IA, new Set(["vaso_sanitario", "box", "chuveiro"])).texto, PISO_DA_IA);
  // a IA manteve a peça com outras palavras: não duplica
  const reescrito = `${PISO_DA_IA}\n\nCom vaso sanitário de louça branca com assento e tampa brancos, em bom estado; box de vidro incolor de correr, em bom estado.`;
  assert.equal(garantirPecas(PISO_ANTIGO, reescrito, new Set(["chuveiro"])).texto, reescrito);
  // o ralo nunca some
  const semRalo = "Granilite cinza em bom estado, com manchas de sujeira em alguns pontos.";
  assert.deepEqual(garantirPecas(PISO_ANTIGO, semRalo, new Set(["vaso_sanitario", "box", "chuveiro"])).devolvidas, ["ralo"]);
  assert.match(blocoManterPecas(trechosDaPeca(PISO_ANTIGO, "vaso_sanitario")), /Mantenha essa descrição/);
  assert.equal(blocoManterPecas([]), "");
});
