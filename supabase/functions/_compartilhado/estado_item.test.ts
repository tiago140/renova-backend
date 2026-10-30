import { test } from "node:test";
import assert from "node:assert/strict";
import { mensagensPendencias, pendenciasEstado } from "./estado_item.ts";

// Casos do laudo de exemplo do Tiago (30/10/2026), textos fictícios equivalentes.
test("cobertura: plafon sem lâmpada precisa de estado, mas não de funcionamento", () => {
  const p = pendenciasEstado("Telha exposta de concreto ondulado na cor branca, com vigas de metal em bom estado; um plafon de plástico sem lâmpada.");
  assert.deepEqual(p.semEstado, ["plafon de plástico"]);
  assert.deepEqual(p.semFuncionamento, []);
});

test("paredes: arandela sem lâmpada e numeração sem estado", () => {
  const p = pendenciasEstado("Alvenaria com pintura nova na cor branca; uma arandela de plástico sem lâmpada; numeração 209 completa.");
  assert.deepEqual(p.semEstado, ["arandela de plástico", "numeração 209"]);
  assert.deepEqual(p.semFuncionamento, []);
});

test("piso externo: rodapé no mesmo padrão passa; vaso decorativo sem estado", () => {
  const p = pendenciasEstado("Azulejos na cor marrom em bom estado; rodapé no mesmo padrão; um vaso decorativo na cor branca com planta.");
  assert.deepEqual(p.semEstado, ["vaso decorativo"]);
  assert.deepEqual(p.semFuncionamento, []);
});

test("paredes da lavanderia: tudo com estado e funcionamento", () => {
  const p = pendenciasEstado("Alvenaria com pintura em bom estado na cor branca; área de tanque com revestimento cerâmico em bom estado; tanque na cor verde com trincas na parte interna da cuba; uma torneira comum funcionando; armário aéreo de madeira em bom estado, com duas portas e puxadores de plástico; um interruptor e três tomadas com espelho completo de plástico em bom estado, funcionando.");
  assert.deepEqual(p, { semEstado: [], semFuncionamento: [], semVazamento: [] });
});

test("portas: fechadura e chave sem estado e sem funcionamento; batente sem estado", () => {
  const p = pendenciasEstado("Madeira na cor branca em bom estado; maçaneta e fechadura completa com chave; batente.");
  assert.deepEqual(p.semEstado, ["maçaneta e fechadura", "batente"]);
  assert.deepEqual(p.semFuncionamento, ["fechadura", "chave"]);
});

test("piso sem estado", () => {
  const p = pendenciasEstado("Azulejos em várias cores, posicionados em formas aleatórias.");
  assert.deepEqual(p.semEstado, ["Azulejos"]);
});

test("teto com lâmpada funcionando passa", () => {
  assert.deepEqual(pendenciasEstado("Alvenaria com pintura nova na cor branca; um plafon de plástico na cor preta, com uma lâmpada de LED funcionando."),
    { semEstado: [], semFuncionamento: [], semVazamento: [] });
});

test("tomada em bom estado sem teste aponta só o funcionamento", () => {
  const p = pendenciasEstado("Alvenaria com pintura em bom estado na cor branca; duas tomadas em bom estado.");
  assert.deepEqual(p.semEstado, []);
  assert.deepEqual(p.semFuncionamento, ["tomada"]);
});

test("voltagem e 'sem teste' contam como funcionamento", () => {
  assert.deepEqual(pendenciasEstado("Cinco tomadas em bom estado, em 220 V.").semFuncionamento, []);
  assert.deepEqual(pendenciasEstado("Chuveiro elétrico na cor branca em bom estado, sem teste devido à falta de energia.").semFuncionamento, []);
});

test("portão eletrônico com controle sem funcionamento", () => {
  const p = pendenciasEstado("Portão de ferro na cor preta em bom estado, com motor e dois controles.");
  assert.deepEqual(p.semFuncionamento, ["portão", "motor", "controle"]);
});

test("texto vazio não aponta nada", () => {
  assert.deepEqual(pendenciasEstado(""), { semEstado: [], semFuncionamento: [], semVazamento: [] });
});

test("mensagens", () => {
  const m = mensagensPendencias({ semEstado: ["batente"], semFuncionamento: ["fechadura", "chave"], semVazamento: ["sifão", "flexível"] });
  assert.equal(m.estado, 'Falta o estado de: "batente" (em bom estado, novo, com desgastes, danificado…).');
  assert.equal(m.funcionamento, "Falta dizer se funciona: fechadura e chave (funcionando, não funciona ou sem teste, com o motivo).");
  assert.equal(m.vazamento, "Falta dizer se vaza: sifão e flexível (sem vazamento, com vazamento ou sem teste, com o motivo).");
});

test("registro espanado, cupim e trilho correndo contam", () => {
  assert.deepEqual(pendenciasEstado("Azulejos na cor marrom em bom estado; rodapé de madeira com cupim.").semEstado, []);
  assert.deepEqual(pendenciasEstado("Madeira em bom estado, com dez portas; trilhos correndo sem dificuldade.").semEstado, []);
  assert.deepEqual(pendenciasEstado("Uma torneira comum com registro espanado.").semEstado, []);
});

test("item de chaves: precisa do estado e de dizer se funcionam", () => {
  assert.deepEqual(pendenciasEstado("Duas tetras e sete simples.", "Chaves › Quantidade"), { semEstado: ["chaves"], semFuncionamento: ["chaves"], semVazamento: [] });
  assert.deepEqual(pendenciasEstado("Duas chaves tetra em bom estado, funcionando.", "Chaves › Quantidade"), { semEstado: [], semFuncionamento: [], semVazamento: [] });
});

import { manterMesmoPadrao } from "./estado_item.ts";

test("batente no mesmo padrão: a IA tirou → volta com o item principal", () => {
  assert.equal(manterMesmoPadrao("Madeira em bom estado; maçaneta e fechadura completa, com chave; batente no mesmo padrão.",
    "De madeira em bom estado; maçaneta e fechadura completas, com chave; batente.", "Portas"),
    "De madeira em bom estado; maçaneta e fechadura completas, com chave; batente no mesmo padrão da porta.");
});

test("rodapé trocado por detalhe inventado → volta a frase", () => {
  assert.equal(manterMesmoPadrao("Porcelanato em bom estado na cor cinza, rodapé no mesmo padrão.",
    "Porcelanato em bom estado na cor cinza; rodapé de porcelanato em bom estado, na cor cinza.", "Piso"),
    "Porcelanato em bom estado na cor cinza; rodapé no mesmo padrão do piso.");
  assert.equal(manterMesmoPadrao("Porcelanato na cor cinza em bom estado, rodapé no mesmo padrão.",
    "Porcelanato em bom estado na cor cinza, com rodapé de porcelanato.", "Piso"),
    "Porcelanato em bom estado na cor cinza, rodapé no mesmo padrão do piso.");
});

test("frase mantida ganha só o item principal; já completa fica igual", () => {
  assert.equal(manterMesmoPadrao("Madeira; batente no mesmo padrão.", "Madeira em bom estado; batente no mesmo padrão.", "Porta"),
    "Madeira em bom estado; batente no mesmo padrão da porta.");
  assert.equal(manterMesmoPadrao("Madeira; batente no mesmo padrão da porta.", "Madeira em bom estado; batente no mesmo padrão da porta.", "Porta"),
    "Madeira em bom estado; batente no mesmo padrão da porta.");
});

test("sumiu de vez → acrescenta no fim; sem 'mesmo padrão' no original não mexe", () => {
  assert.equal(manterMesmoPadrao("Madeira em bom estado; batente no mesmo padrão.", "De madeira em bom estado.", "Portas"),
    "De madeira em bom estado; batente no mesmo padrão da porta.");
  assert.equal(manterMesmoPadrao("Madeira em bom estado.", "De madeira em bom estado.", "Portas"), "De madeira em bom estado.");
});

test("'no mesmo padrão' conta como estado na validação", () => {
  assert.deepEqual(pendenciasEstado("Porcelanato em bom estado na cor cinza; rodapé no mesmo padrão do piso.").semEstado, []);
});

test("pontuação solta do trecho apagado sai", () => {
  assert.equal(manterMesmoPadrao("Madeira em bom estado, maçaneta e fechadura completa com chave, batente no mesmo padrão.",
    "Madeira em bom estado, maçaneta e fechadura completa com chave, .", "Portas"),
    "Madeira em bom estado, maçaneta e fechadura completa com chave; batente no mesmo padrão da porta.");
});

// Sifão e encanamento (Tiago, 30/10/2026): o texto diz se vaza.
test("sifão sem dizer se vaza → aponta; o sifão não entra mais em 'funciona'", () => {
  const p = pendenciasEstado("Bancada de granito em bom estado; cuba de inox em bom estado; sifão de PVC em bom estado.");
  assert.deepEqual(p.semVazamento, ["sifão"]);
  assert.deepEqual(p.semFuncionamento, []);
});

test("sem vazamento / com vazamento / sem teste passam", () => {
  assert.deepEqual(pendenciasEstado("Sifão de PVC em bom estado, sem vazamento.").semVazamento, []);
  assert.deepEqual(pendenciasEstado("Flexível e sifão com vazamento na conexão.").semVazamento, []);
  assert.deepEqual(pendenciasEstado("Sifão sanfonado em bom estado, sem teste devido à falta de água.").semVazamento, []);
  assert.deepEqual(pendenciasEstado("Torneira funcionando; sifão e flexível em bom estado; sem vazamentos.").semVazamento, []);
  assert.deepEqual(pendenciasEstado("Sifão em bom estado, pingando na conexão.").semVazamento, []);
});

test("flexível, engate e encanamento aparente também", () => {
  assert.deepEqual(pendenciasEstado("Torneira funcionando, com flexível de inox em bom estado.").semVazamento, ["flexível"]);
  assert.deepEqual(pendenciasEstado("Encanamento aparente de PVC em bom estado.").semVazamento, ["encanamento"]);
  assert.deepEqual(pendenciasEstado("Vaso sanitário em bom estado, engate flexível em bom estado.").semVazamento, ["flexível", "engate"]);
});

test("sem hidráulica não cobra vazamento", () => {
  assert.deepEqual(pendenciasEstado("Alvenaria com pintura nova na cor branca; duas tomadas em bom estado, funcionando.").semVazamento, []);
  assert.deepEqual(pendenciasEstado("Madeira em bom estado; tubo de luz no teto.").semVazamento, []);
});
