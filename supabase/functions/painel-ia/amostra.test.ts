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

// ---- escolha por ângulo ----
import { dhashRgba, distanciaHash, escolherPorAngulo, type FotoAngulo } from "./amostra.ts";

/** Imagem RGBA sintética: padrão por função (x, y) → tom de cinza. */
function imagem(l: number, a: number, tom: (x: number, y: number) => number): Uint8ClampedArray {
  const b = new Uint8ClampedArray(l * a * 4);
  for (let y = 0; y < a; y++) for (let x = 0; x < l; x++) {
    const v = tom(x, y), p = (y * l + x) * 4;
    b[p] = v; b[p + 1] = v; b[p + 2] = v; b[p + 3] = 255;
  }
  return b;
}

test("dHash: mesma cena com luz diferente fica perto; outra cena fica longe", () => {
  const cena = (x: number, y: number) => 128 + 80 * Math.sin(x / 17) * Math.cos(y / 23);
  const h1 = dhashRgba(imagem(240, 320, cena), 240, 320)!;
  const h2 = dhashRgba(imagem(240, 320, (x, y) => Math.min(255, cena(x, y) * 1.15 + 6)), 240, 320)!; // mais clara
  const h3 = dhashRgba(imagem(240, 320, (x, y) => 128 + 90 * Math.cos(x / 9 + y / 31)), 240, 320)!;
  assert.equal(h1.length, 16);
  assert.ok(distanciaHash(h1, h2)! <= 4, `luz: ${distanciaHash(h1, h2)}`);
  assert.ok(distanciaHash(h1, h3)! >= 20, `outra cena: ${distanciaHash(h1, h3)}`);
  assert.equal(distanciaHash(h1, null), null);
  assert.equal(dhashRgba(new Uint8ClampedArray(16), 2, 2), null);
});

const H = { a: "0f0f0f0f0f0f0f0f", a2: "0f0f0f0f0f0f0f1f", b: "f0f0f0f0f0f0f0f0", c: "ffff0000ffff0000", d: "00ff00ff00ff00ff", e: "3c3c3c3c3c3c3c3c" };

test("ângulo: quase-duplicatas (hash e sha) saem e a melhor do grupo fica", () => {
  const fotos: FotoAngulo[] = [
    { hash: H.a, nitidez: 100 }, { hash: H.a2, nitidez: 300 }, // mesma foto, a segunda mais nítida
    { hash: H.b }, { hash: H.c, sha: "x" }, { hash: H.d, sha: "x" }, // a 5ª é cópia exata da 4ª (mesmo sha)
    { hash: H.e },
  ];
  const r = escolherPorAngulo(fotos, 10);
  assert.deepEqual(r.escolhidas, [1, 2, 3, 5]);
  assert.equal(r.repetidas.get(0), 1);
  assert.equal(r.repetidas.get(4), 3);
});

test("ângulo: sem hash, fotos tiradas em sequência rápida NÃO contam como repetidas (só o sha conta)", () => {
  const t0 = Date.parse("2026-12-18T12:00:00Z");
  const fotos: FotoAngulo[] = [{ hora: t0, sha: "a" }, { hora: t0 + 1000, sha: "b" }, { hora: t0 + 2000, sha: "b" }, { hora: t0 + 31_000 }];
  const r = escolherPorAngulo(fotos, 10);
  assert.deepEqual(r.escolhidas, [0, 1, 3]);
  assert.equal(r.repetidas.get(2), 1);
});

test("ângulo: sem hash, a hora espalha a escolha entre momentos diferentes", () => {
  const t0 = Date.parse("2026-12-18T12:00:00Z");
  // 10 fotos em 10 s (uma parte) e 10 fotos 3 min depois (outra parte): 4 escolhidas têm de pegar as duas partes
  const fotos: FotoAngulo[] = Array.from({ length: 20 }, (_x, i) => ({ hora: t0 + (i < 10 ? i * 1000 : 180_000 + i * 1000) }));
  const r = escolherPorAngulo(fotos, 4);
  assert.ok(r.escolhidas.some((i) => i < 10) && r.escolhidas.some((i) => i >= 10));
});

test("ângulo: marcada pelo vistoriador e cantos entram primeiro; o resto, o mais diferente (não 3 da mesma parte)", () => {
  // 20 fotos: 0–9 são a mesma parede (hashes parecidos entre si, mas não duplicatas), 10–19 outras partes
  const parede = ["0f0f0f0f0f0f0f0f", "0f0f0f0f0f0f00ff", "0f0f0f0f0f00ffff", "0f0f0f0f00ffffff", "0f0f0f00ffffffff",
    "0f0f00ffffffffff", "0f00ffffffffffff", "00ffffffffffffff", "0fffffffffffffff", "ffffffffffffff0f"];
  const outras = ["f0f0f0f0f0f0f0f0", "ff00ff00ff00ff00", "00ff00ff00ff00ff", "3c3c3c3c3c3c3c3c", "c3c3c3c3c3c3c3c3",
    "aaaaaaaaaaaaaaaa", "5555555555555555", "0000ffff0000ffff", "ffff0000ffff0000", "cccccccccccccccc"];
  const fotos: FotoAngulo[] = [...parede, ...outras].map((hash) => ({ hash }));
  fotos[15].marcada = true;
  fotos[3].canto = "Canto 1";
  const r = escolherPorAngulo(fotos, 8);
  assert.equal(r.escolhidas.length, 8);
  assert.ok(r.escolhidas.includes(15), "marcada");
  assert.ok(r.escolhidas.includes(3), "canto");
  const daParede = r.escolhidas.filter((i) => i < 10).length;
  assert.ok(daParede <= 4, `fotos da mesma parede: ${daParede}`);
  assert.deepEqual([...r.escolhidas].sort((a, b) => a - b), r.escolhidas);
});

test("ângulo: sem hash nem hora, espalha pela lista (primeira, última e o meio)", () => {
  const r = escolherPorAngulo(Array.from({ length: 30 }, () => ({})), 5);
  assert.equal(r.escolhidas.length, 5);
  assert.equal(r.escolhidas[0], 0);
  assert.equal(r.escolhidas[4], 29);
  assert.ok(r.escolhidas.some((i) => i >= 10 && i <= 19), "tem foto do meio");
  assert.deepEqual(escolherPorAngulo([], 5).escolhidas, []);
  assert.deepEqual(escolherPorAngulo([{}, {}], 0).escolhidas, []);
});

test("ângulo: cantos diferentes nunca contam como repetidos", () => {
  const fotos: FotoAngulo[] = [1, 2, 3, 4].map((k) => ({ hash: "0f0f0f0f0f0f0f0f", canto: `Canto ${k}` }));
  assert.deepEqual(escolherPorAngulo(fotos, 12).escolhidas, [0, 1, 2, 3]);
});
