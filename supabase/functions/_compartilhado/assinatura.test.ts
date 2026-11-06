// deno test _compartilhado/assinatura.test.ts
import { deepStrictEqual as assertEquals } from "node:assert/strict";
import { assinar, assinaturaValida } from "./assinatura.ts";

const corpo = '{"evento":"vistoria.concluida","id_evento":"e1","vistoria_id":"V-1"}';
const data = "2026-11-06T11:20:00Z", agora = Date.parse(data) + 60_000;

Deno.test("assinatura: valor conhecido (o parceiro confere o dele com este)", async () => {
  // HMAC-SHA256("segredo-teste", "2026-11-06T11:20:00Z.<corpo>")
  const a = await assinar("segredo-teste", data, corpo);
  assertEquals(a.startsWith("sha256="), true);
  assertEquals(a.length, 7 + 64);
  console.log("assinatura de referência:", a);
});
Deno.test("assinatura: aceita a certa, com ou sem o prefixo", async () => {
  const a = await assinar("s", data, corpo);
  assertEquals(await assinaturaValida(corpo, data, a, "s", agora), true);
  assertEquals(await assinaturaValida(corpo, data, a.slice(7), "s", agora), true);
});
Deno.test("assinatura: recusa corpo mexido, segredo errado e data velha", async () => {
  const a = await assinar("s", data, corpo);
  assertEquals(await assinaturaValida(corpo + " ", data, a, "s", agora), false);
  assertEquals(await assinaturaValida(corpo, data, a, "x", agora), false);
  assertEquals(await assinaturaValida(corpo, data, a, "s", agora + 10 * 60_000), false);
  assertEquals(await assinaturaValida(corpo, data, a, "", agora), false);
});
