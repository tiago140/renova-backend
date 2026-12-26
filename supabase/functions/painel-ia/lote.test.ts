import { test } from "node:test";
import assert from "node:assert/strict";
import { escolherLinhas, LOTE_LINHAS_POR_VEZ, LOTE_MAX_PEGAS, LOTE_PEGA_VALE_MS } from "./lote.ts";

const agora = Date.parse("2026-12-24T18:00:00Z");
const l = (id: string, x: Record<string, unknown> = {}) => ({ id, vistoria_id: "v1", item_id: id as string | null, pedido: {}, ...x });
const nada = new Set<string>();

test("pega poucas linhas por chamada, na ordem da fila", () => {
  const fila = Array.from({ length: 30 }, (_, k) => l(`i${k}`));
  const r = escolherLinhas(fila, nada, agora);
  assert.equal(r.pegar.length, LOTE_LINHAS_POR_VEZ);
  assert.equal(r.pegar[0].id, "i0");
  assert.deepEqual(r.desistir, []);
});

test("outra chamada preparando: esta não começa", () => {
  const r = escolherLinhas([l("a"), l("b", { pedido: { pego_em: new Date(agora - 20_000).toISOString(), pegas: 1 } })], nada, agora);
  assert.equal(r.ocupado, true);
  assert.equal(r.pegar.length, 0);
});

test("chamada cortada: a marca vence e a linha volta, sozinha", () => {
  const presa = l("a", { pedido: { pego_em: new Date(agora - LOTE_PEGA_VALE_MS - 1).toISOString(), pegas: 1 } });
  const r = escolherLinhas([presa, l("b"), l("c")], nada, agora);
  assert.equal(r.ocupado, false);
  assert.deepEqual(r.pegar.map((x) => x.id), ["a"]);
  // no meio da fila, não trava as que estão antes
  assert.deepEqual(escolherLinhas([l("b"), presa, l("c")], nada, agora).pegar.map((x) => x.id), ["b", "c"]);
});

test("linha que derruba a função sempre sai da fila e não segura as outras", () => {
  const ruim = l("a", { pedido: { pegas: LOTE_MAX_PEGAS } });
  const r = escolherLinhas([ruim, l("b")], nada, agora);
  assert.deepEqual(r.desistir.map((x) => x.id), ["a"]);
  assert.deepEqual(r.pegar.map((x) => x.id), ["b"]);
});

test("revisão geral: sozinha e só depois dos itens da vistoria", () => {
  const geral = l("g", { item_id: null });
  assert.deepEqual(escolherLinhas([geral, l("b")], new Set(["v1"]), agora).pegar.map((x) => x.id), ["b"]);
  assert.deepEqual(escolherLinhas([geral, l("b", { vistoria_id: "v2" })], nada, agora).pegar.map((x) => x.id), ["g"]);
});
