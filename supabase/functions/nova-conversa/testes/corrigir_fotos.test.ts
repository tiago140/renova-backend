// Testes da parte pura do "corrigir vistoria por foto" (corrigir_fotos.ts). Dados fictícios.
import { test } from "node:test";
import assert from "node:assert/strict";

// o núcleo lê variáveis do Deno ao carregar: no Node, um stub vazio basta para a parte pura
(globalThis as Record<string, unknown>).Deno ??= { env: { get: () => "" } };
const m = await import("../corrigir_fotos.ts");

test("itens que entram na fila: os mesmos critérios do banco (foto no servidor, sem vídeo, não oculta)", () => {
  const itens = [{ id: "a" }, { id: "b" }, { id: "c" }, { id: "d" }];
  const fotos = [
    { item_id: "a", storage_path: "v/1.jpg" }, { item_id: "a", storage_path: "v/2.jpg" },
    { item_id: "b", storage_path: "" },
    { item_id: "c", storage_path: "v/3.mp4", midia: "video" },
    { item_id: "d", storage_path: "v/4.jpg", oculta: 1 },
  ];
  assert.deepEqual(m.itensComFoto(itens, fotos), { itens: 1, fotos: 2 });
});

test("tempo esperado: mínimo de 1 minuto e cresce com os itens", () => {
  assert.equal(m.tempoEsperado(5), "cerca de 1 minuto");
  assert.equal(m.tempoEsperado(60), "cerca de 3 minutos");
});

test("andamento e resultado no mesmo resumo da tela", () => {
  const base = { total: 19, fila: 4, fazendo: 6, ok: 8, igual: 1, falhou: 0, sem_foto: 0 };
  assert.match(m.textoSituacao("REVIST-2026-00001", base), /rodando no servidor: 9 de 19 itens prontos/);
  const fim = { ...base, fila: 0, fazendo: 0, ok: 16, igual: 2, falhou: 1 };
  const t = m.textoSituacao("REVIST-2026-00001", fim);
  assert.match(t, /terminou: 16 itens reescritos, 2 sem mudança, 1 com falha/);
  assert.match(t, /a conferir/);
  assert.match(m.textoSituacao("X", { ...base, total: 0 }), /ainda não foi pedida/);
});
