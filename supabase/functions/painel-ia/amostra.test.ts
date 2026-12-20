import { test } from "node:test";
import assert from "node:assert/strict";
import { amostraEspalhada } from "./amostra.ts";

test("amostra: lista curta vem inteira; longa vem espalhada com a primeira e a última", () => {
  assert.deepEqual(amostraEspalhada([1, 2, 3], 6), [0, 1, 2]);
  const a = amostraEspalhada(Array.from({ length: 35 }, (_x, i) => i), 6);
  assert.equal(a.length, 6);
  assert.equal(a[0], 0);
  assert.equal(a[5], 34);
  assert.ok(a[2] > 6, "não fica só nas primeiras");
});

test("amostra: foto com marcação entra primeiro, sem passar de n", () => {
  const fotos = Array.from({ length: 30 }, (_x, i) => ({ m: i === 17 || i === 23 ? "seta" : "" }));
  const a = amostraEspalhada(fotos, 6, (f) => !!f.m);
  assert.equal(a.length, 6);
  assert.ok(a.includes(17) && a.includes(23));
  assert.deepEqual([...a].sort((x, y) => x - y), a);
});
