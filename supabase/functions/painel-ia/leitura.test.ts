import { test } from "node:test";
import assert from "node:assert/strict";
import { blocoEssenciais, ehAreaMolhada, essenciaisSemItem, SECAO_PECAS, semSecaoPecas } from "./leitura.ts";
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
  assert.ok(b.includes(`"${SECAO_PECAS}"`));
  assert.match(b, /"Vaso sanitário", "Box"/);
  assert.equal(blocoEssenciais([]), "");
});

import { complexidade } from "./leitura.ts";
test("complexidade: simples, médio e complexo; forte só em área molhada", () => {
  const base = { pecas: 0, essenciais: 0, textoAtual: "Teto em gesso branco em bom estado.", naoCitadas: 0, avisos: 0 };
  assert.equal(complexidade({ ...base, nomeAmbiente: "Quarto", nomeItem: "Teto", fotos: 4 }).faixa, "simples");
  const banheiro = complexidade({ ...base, nomeAmbiente: "Banheiro", nomeItem: "Piso", fotos: 14, pecas: 4, essenciais: 1 });
  assert.equal(banheiro.faixa, "complexo");
  assert.ok(banheiro.motivos.some((m) => m.startsWith("área molhada")) && banheiro.motivos.some((m) => m.startsWith("peça essencial")));
  const moveis = complexidade({ ...base, nomeAmbiente: "Sala", nomeItem: "Móveis e eletrodomésticos", fotos: 32, pecas: 6, naoCitadas: 2 });
  assert.equal(moveis.faixa, "medio", "fora da área molhada para no médio");
  assert.ok(moveis.motivos.includes("forte só em área molhada"));
  assert.equal(complexidade({ ...base, nomeAmbiente: "Sala", nomeItem: "Móveis e eletrodomésticos", fotos: 32, pecas: 6, naoCitadas: 2 }, false).faixa, "complexo");
  assert.equal(complexidade({ ...base, nomeAmbiente: "Banheiro", nomeItem: "Teto", fotos: 3 }).faixa, "medio", "área molhada sozinha já é médio");
  assert.equal(complexidade({ ...base, nomeAmbiente: "Quarto", nomeItem: "Paredes", fotos: 12, textoAtual: "Pintura manchada, trincada e com furos; " + "x".repeat(700) }).faixa, "medio");
});

test("complexidade (corte E): área molhada com 7 pontos fica no médio; complexo só a partir de 8", () => {
  const base = { essenciais: 0, textoAtual: "Granilite cinza em bom estado.", naoCitadas: 0, avisos: 0 };
  assert.equal(complexidade({ ...base, nomeAmbiente: "Cozinha", nomeItem: "Paredes", fotos: 30, pecas: 4 }).faixa, "medio"); // 3+2+2 = 7
  assert.equal(complexidade({ ...base, nomeAmbiente: "Cozinha", nomeItem: "Paredes", fotos: 30, pecas: 4, naoCitadas: 1 }).faixa, "complexo"); // 8
});
