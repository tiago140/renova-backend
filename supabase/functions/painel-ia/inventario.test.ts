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

// ---- inventário no texto do item ----
import { blocoInventarioItem, inventarioDoItem } from "./inventario.ts";

test("inventário do item: Paredes recebe a tomada vista nela; vaso sem item vai para avisos; box com item próprio não entra", () => {
  const itens = [{ id: "p", nome: "Paredes" }, { id: "s", nome: "Piso" }, { id: "b", nome: "Box" }];
  const vistos: Visto[] = [
    { chave: "tomada", fonte: "inventario", confianca: 0.9, itemId: "p", fotoIndice: 2, descricao: "" },
    { chave: "vaso_sanitario", fonte: "inventario", confianca: 0.95, itemId: "p", fotoIndice: 5, descricao: "" },
    { chave: "box", fonte: "inventario", confianca: 0.9, itemId: "p", fotoIndice: 6, descricao: "" },
    { chave: "luminaria", fonte: "inventario", confianca: 0.9, itemId: "s", fotoIndice: 1, descricao: "" }, // só no Piso
    { chave: "espelho", fonte: "veredito", confianca: 0.3, itemId: "p", fotoIndice: 1, descricao: "" }, // fraco demais
  ];
  const l = inventarioDoItem("p", "Paredes", itens, vistos);
  const por = new Map(l.map((x) => [x.chave, x]));
  assert.equal(por.get("tomada")?.papel, "descrever_aqui");
  assert.deepEqual(por.get("tomada")?.fotosDoItem, [2]);
  assert.equal(por.get("vaso_sanitario")?.papel, "sem_item");
  assert.equal(por.get("box")?.papel, "outro_item");
  assert.equal(por.get("luminaria")?.papel, "descrever_aqui", "luminária é descrita em Paredes ou Teto");
  assert.ok(!por.has("espelho"));
  const b = blocoInventarioItem(l);
  assert.match(b, /tomadas: visto em foto 3 deste item/);
  assert.match(b, /vaso sanitário: .*NÃO descreva neste texto; ponha em "avisos"/);
  assert.match(b, /box: .*item próprio \("Box"\)/);
  assert.match(b, /luminária: visto só em fotos de Piso.*só escreva se as fotos deste item mostrarem/);
  assert.match(b, /nunca melhora estado, nunca tira defeito/);
});

test("inventário do item: o item que é o objeto recebe a contagem; objeto de outro item sem foto aqui não entra", () => {
  const itens = [{ id: "v", nome: "Vaso sanitário" }, { id: "s", nome: "Piso" }];
  const vistos: Visto[] = [
    { chave: "vaso_sanitario", fonte: "inventario", confianca: 0.9, itemId: "s", fotoIndice: 0, descricao: "" },
    { chave: "geladeira", fonte: "inventario", confianca: 0.9, itemId: "s", fotoIndice: 3, descricao: "" },
  ];
  const l = inventarioDoItem("v", "Vaso sanitário", itens, vistos);
  assert.deepEqual(l.map((x) => [x.chave, x.papel]), [["vaso_sanitario", "este_item"]]);
  assert.equal(blocoInventarioItem([]), "");
});

// ---- força máxima: seção de peças sem item e peças não citadas ----
import { pecasNaoCitadas, SECAO_PECAS } from "./inventario.ts";

test("a seção 'peças sem item' não esconde a falta do item; peça vista e não citada é detectada", () => {
  const vistos: Visto[] = [{ chave: "vaso_sanitario", fonte: "inventario", confianca: 0.95, itemId: "s", fotoIndice: 4, descricao: "" }];
  const r = avaliarAmbiente("amb", "Banheiro", [{ id: "s", nome: "Piso", texto: `Granilite cinza em bom estado.\n\n${SECAO_PECAS} vaso sanitário comum de louça branca.` }], vistos);
  assert.ok(r.achados.some((a) => a.tipo === "item_faltando"), "continua apontando que falta o item do vaso");
  const itens = [{ id: "s", nome: "Piso" }, { id: "g", nome: "Pia e gabinete" }];
  const vs: Visto[] = [
    { chave: "ralo", fonte: "inventario", confianca: 0.9, itemId: "s", fotoIndice: 2, descricao: "" },
    { chave: "torneira", fonte: "inventario", confianca: 0.9, itemId: "g", fotoIndice: 0, descricao: "" },
    { chave: "gabinete", fonte: "inventario", confianca: 0.9, itemId: "g", fotoIndice: 1, descricao: "" },
  ];
  assert.deepEqual(pecasNaoCitadas(inventarioDoItem("s", "Piso", itens, vs), "Granilite cinza em bom estado."), ["ralo"]);
  assert.deepEqual(pecasNaoCitadas(inventarioDoItem("s", "Piso", itens, vs), "Granilite cinza com ralo redondo."), []);
  assert.deepEqual(pecasNaoCitadas(inventarioDoItem("g", "Pia e gabinete", itens, vs), "Pia de louça branca de coluna."), ["gabinete", "torneira"]);
});
