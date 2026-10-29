import { test } from "node:test";
import assert from "node:assert/strict";
import { acharMarca, faltaMarca } from "./marcas.ts";

test("marca conhecida no texto é reconhecida e preserva a grafia", () => {
  const r = acharMarca("Chuveiro Lorenzetti Acqua Duo, sem vazamento", "Chuveiros e aquecedores");
  assert.equal(r?.nome, "Lorenzetti");
  assert.equal(r?.marca_original, "Lorenzetti");
});

test("alias com acento e símbolo casa com a forma oficial", () => {
  const r = acharMarca("Torneira Black & Decker", "Eletrodomésticos e linha branca");
  assert.equal(r?.nome, "Black+Decker");
});

test("nome comum sem evidência não é marca", () => {
  assert.equal(acharMarca("chuveiro fame com desgaste", "Chuveiros e aquecedores"), null);
});

test("nome comum com evidência é reconhecido", () => {
  const r = acharMarca("chuveiro, marca Fame, em bom estado", "Chuveiros e aquecedores");
  assert.equal(r?.nome, "Fame");
  assert.equal(r?.situacao, "ambigua_so_com_evidencia");
});

test("marca de outra categoria não vale para o item", () => {
  assert.equal(acharMarca("Pintura Suvinil nova", "Chuveiros e aquecedores"), null);
});

test("marca obrigatória: falta quando não aparece no texto", () => {
  assert.equal(faltaMarca("Chuveiros e aquecedores", "chuveiro com pressão boa"), true);
  assert.equal(faltaMarca("Chuveiros e aquecedores", "chuveiro Hydra, funcionando"), false);
});

test("item sem exigência de marca nunca falta marca", () => {
  assert.equal(faltaMarca("Torneiras e metais sanitários", "torneira cromada"), false);
});

test("loja não conta como marca", () => {
  assert.equal(acharMarca("comprado na Mobly", "Móveis e planejados"), null);
});

import { fichaDoNome } from "./marcas.ts";

test("tipo do item pelo nome, como no app", () => {
  assert.equal(fichaDoNome("Chuveiro"), "chuveiro");
  assert.equal(fichaDoNome("Ducha higiênica 2"), "chuveiro");
  assert.equal(fichaDoNome("Ar condicionado"), "ar_condicionado");
  assert.equal(fichaDoNome("Split"), "ar_condicionado");
  assert.equal(fichaDoNome("Geladeira"), "eletrodomestico");
  assert.equal(fichaDoNome("Micro-ondas"), "eletrodomestico");
  assert.equal(fichaDoNome("Aquecedor a gás"), "aquecedor");
  assert.equal(fichaDoNome("Teto"), "teto");
  assert.equal(fichaDoNome(""), "generica");
});

test("marca dentro das respostas da ficha conta", () => {
  assert.equal(faltaMarca("Chuveiros e aquecedores", `chuveiro em bom estado {"marca":"Lorenzetti","estado":"em bom estado"}`), false);
});
