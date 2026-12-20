import { test } from "node:test";
import assert from "node:assert/strict";
import { blocoEssenciais, ehAreaMolhada, essenciaisSemItem, SECAO_PECAS, semSecaoPecas, tirarCabecalhoPecas } from "./leitura.ts";
import type { Visto } from "./inventario.ts";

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
