import { test } from "node:test";
import assert from "node:assert/strict";
import { avaliarAmbiente, juntarComRegras, objetosNoTexto, type Visto } from "./inventario.ts";

// Textos fictícios, no formato dos avisos e observações que a revisão grava.

test("aviso 'subitens separados' revela vaso, box e chuveiro; negação não conta", () => {
  const o = objetosNoTexto("Pia e gabinete, vaso, box e chuveiro vão em subitens separados, não em Paredes.", "aviso").map((x) => x.chave);
  assert.ok(o.includes("vaso_sanitario") && o.includes("box") && o.includes("chuveiro") && o.includes("gabinete"));
  assert.deepEqual(objetosNoTexto("Não aparece gabinete nas fotos; a pia é de coluna.", "aviso"), []);
  assert.deepEqual(objetosNoTexto("Faltou o estado da torneira.", "aviso"), [], "aviso sem sinal de peça sem item não conta");
});

test("observação da foto: 'junto ao vaso' conta; espelho de tomada e vaso decorativo não", () => {
  const o = objetosNoTexto("Piso com manchas escuras na área do box e junto ao vaso; sem trincas visíveis.", "veredito").map((x) => x.chave);
  assert.deepEqual(o.sort(), ["box", "vaso_sanitario"]);
  assert.ok(!objetosNoTexto("O espelho da tomada à esquerda tem marcas.", "veredito").some((x) => x.chave === "espelho"));
  assert.ok(!objetosNoTexto("Um vaso decorativo na cor branca com planta.", "veredito").some((x) => x.chave === "vaso_sanitario"));
});

test("banheiro sem item de vaso: item_faltando (gravidade média: só aponta, não trava), com a foto de evidência", () => {
  const itens = [
    { id: "p", nome: "Paredes", texto: "Revestimento cerâmico na cor branca em bom estado; um interruptor em bom estado." },
    { id: "s", nome: "Piso", texto: "Granilite cinza em bom estado." },
    { id: "g", nome: "Pia e gabinete", texto: "Louça branca de coluna em bom estado." },
  ];
  const vistos: Visto[] = [
    { chave: "vaso_sanitario", fonte: "inventario", confianca: 0.95, itemId: "s", fotoIndice: 4, descricao: "louça branca com caixa acoplada" },
    { chave: "tomada", fonte: "inventario", confianca: 0.9, itemId: "p", fotoIndice: 2, descricao: "" },
    { chave: "interruptor", fonte: "inventario", confianca: 0.9, itemId: "p", fotoIndice: 2, descricao: "" },
    { chave: "espelho", fonte: "inventario", confianca: 0.5, itemId: "p", fotoIndice: 1, descricao: "" },
  ];
  const r = avaliarAmbiente("amb", "Banheiro", itens, vistos);
  const vaso = r.achados.find((a) => a.tipo === "item_faltando");
  assert.ok(vaso);
  assert.equal(vaso!.gravidade, "media", "Tiago, 20/12/2026: falta de peça só aponta (origem ia + média não trava a liberação)");
  assert.equal(vaso!.item_id, "s");
  assert.equal(vaso!.foto_indice, 4);
  const nd = r.achados.find((a) => a.tipo === "faltou_descrever");
  assert.ok(nd && /tomadas/.test(nd.descricao) && nd.item_id === "p", "tomada vista e não citada em Paredes");
  assert.ok(!r.achados.some((a) => /interruptor/.test(a.descricao)), "interruptor já citado");
  assert.equal(r.avisos.length, 1, "espelho com confiança baixa vira aviso");
});

test("eletrodomésticos vistos vão para o item Móveis e eletrodomésticos quando ele existe", () => {
  const itens = [
    { id: "m", nome: "Móveis e eletro domésticos", texto: "Mesa retangular em bom estado." },
    { id: "pa", nome: "Paredes", texto: "Alvenaria com pintura na cor branca." },
  ];
  const vistos: Visto[] = [
    { chave: "geladeira", fonte: "aviso", confianca: 0.7, itemId: "pa", fotoIndice: null, descricao: "" },
    { chave: "fogao", fonte: "aviso", confianca: 0.7, itemId: "pa", fotoIndice: null, descricao: "" },
    { chave: "mesa", fonte: "inventario", confianca: 0.9, itemId: "m", fotoIndice: 0, descricao: "" },
  ];
  const r = avaliarAmbiente("amb", "Cozinha", itens, vistos);
  assert.equal(r.achados.length, 1);
  assert.equal(r.achados[0].tipo, "faltou_descrever");
  assert.equal(r.achados[0].item_id, "m");
  assert.match(r.achados[0].descricao, /geladeira e fogão ou cooktop/);
});

test("o vaso da regra do banheiro (sem foto) dá lugar ao do inventário (com foto)", () => {
  const regras = [{ tipo: "item_faltando", ambiente_id: "amb", descricao: "Banheiro: falta o vaso sanitário (nenhum item nem descrição cita o vaso)." }];
  const r = avaliarAmbiente("amb", "Banheiro", [{ id: "p", nome: "Paredes", texto: "Azulejo branco." }],
    [{ chave: "vaso_sanitario", fonte: "veredito", confianca: 0.75, itemId: "p", fotoIndice: 0, descricao: "" }]);
  assert.equal(juntarComRegras(regras, r.achados).length, 0);
  // a regra do vaso agora grava "faltou_descrever" (não trava a liberação): também dá lugar ao do inventário
  const novas = [{ tipo: "faltou_descrever", ambiente_id: "amb", descricao: "Banheiro: falta o vaso sanitário (nenhum item nem descrição cita o vaso)." },
    { tipo: "faltou_descrever", ambiente_id: "amb", descricao: "Banheiro › Torneira: falta a marca do aparelho (texto e campo marca)." }];
  assert.equal(juntarComRegras(novas, r.achados).length, 1, "só o do vaso sai; o da marca fica");
});
