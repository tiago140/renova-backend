import { test } from "node:test";
import assert from "node:assert/strict";
import { normalizarIdentificacao, validarIdentificar } from "./identificar.ts";

test("resposta boa mantém nome e família; marca vem como a IA leu (o app confere no dicionário)", () => {
  const r = normalizarIdentificacao({ nome: "Ventilador de teto", familia: "eletrodomestico", marca: "arno", modelo: "VF40", onde: "teto", confianca: "alta", observacao: "" });
  assert.equal(r?.nome, "Ventilador de teto");
  assert.equal(r?.familia, "eletrodomestico");
  assert.equal(r?.marca, "arno");
});

test("família fora da lista vira generica; confiança inválida vira baixa", () => {
  const r = normalizarIdentificacao({ nome: "Coisa", familia: "naoexiste", marca: "", modelo: "", onde: "", confianca: "talvez", observacao: "" });
  assert.equal(r?.familia, "generica");
  assert.equal(r?.confianca, "baixa");
  assert.equal(r?.onde, "outro");
});

test("sem nome não há resposta", () => {
  assert.equal(normalizarIdentificacao({ nome: "  ", familia: "teto" }), null);
  assert.equal(normalizarIdentificacao(null), null);
});

test("pedido sem foto é recusado", () => {
  assert.equal(typeof validarIdentificar({ fotos: [] }), "string");
  assert.equal(typeof validarIdentificar("x"), "string");
});
