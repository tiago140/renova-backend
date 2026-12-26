// Pedido composto de ponta a ponta, com o banco SIMULADO (nenhuma chamada sai daqui): as partes rodam em sequência num
// clique só, o registro nasce antes da gravação e, se uma parte falhar, as seguintes não rodam e a resposta diz o que
// ficou de fora. Dados fictícios. Rodar: node --experimental-strip-types --test "…/testes/*.test.ts"
import { test } from "node:test";
import assert from "node:assert/strict";

(globalThis as Record<string, unknown>).Deno ??= { env: { get: (k: string) => (k === "SUPABASE_URL" ? "https://banco.exemplo.invalido" : "chave-de-teste") } };
const acoes = await import("../acoes.ts");

type Chamada = { url: string; metodo: string; corpo: unknown };
/** Põe no lugar do fetch um banco de mentira: `respostas` diz o que cada rota devolve. */
function banco(respostas: Record<string, { ok: boolean; corpo: unknown }>): { chamadas: Chamada[]; parar: () => void } {
  const chamadas: Chamada[] = [];
  const antes = globalThis.fetch;
  globalThis.fetch = ((entrada: string | URL | Request, init?: RequestInit) => {
    const url = String(entrada);
    const corpo = init?.body ? JSON.parse(String(init.body)) : null;
    chamadas.push({ url, metodo: String(init?.method ?? "GET"), corpo });
    const chave = Object.keys(respostas).find((k) => url.includes(k));
    const r = chave ? respostas[chave] : { ok: true, corpo: [{ id: "00000000-0000-4000-8000-000000000001" }] };
    return Promise.resolve(new Response(JSON.stringify(r.corpo), { status: r.ok ? 200 : 400, headers: { "Content-Type": "application/json" } }));
  }) as typeof fetch;
  return { chamadas, parar: () => { globalThis.fetch = antes; } };
}

const QUEM = { email: "fulano@exemplo.invalido", equipe: true, nome: "Fulano", tela: "Revisão da vistoria" };
const VIST = "11111111-1111-4111-8111-111111111111";
const COMPOSTO = {
  acao: "varias",
  passos: [
    { acao: "renomear_item", args: { p_vistoria: VIST, p_item: "it1", p_nome: "Pia/Gabinete" }, resumo: "Renomear o item", antes: { nome: "Pia" },
      desfazer: { acao: "renomear_item", args: { p_vistoria: VIST, p_item: "it1", p_nome: "Pia" }, rotulo: "Desfazer" } },
    { acao: "corrigir_texto", args: { p_vistoria: VIST, p_trocas: [{ item_id: "it1", texto_novo: "Lateral do gabinete: realizar reparo." }] }, resumo: "Corrigir o texto de 1 item" },
    { acao: "definir_situacao_item", args: { p_vistoria: VIST, p_item: "it1", p_situacao: "alterado" }, resumo: "Marcar como alterado", antes: { situacao: null } },
  ],
  resumo: "3 coisas de uma vez",
};

test("pedido composto: as três partes rodam em sequência, num clique só", async () => {
  const b = banco({
    "rpc/rv_renomear_item": { ok: true, corpo: { nome: "Pia/Gabinete", antes: "Pia" } },
    "rpc/rv_substituir_textos": { ok: true, corpo: { ids: ["aaaaaaaa-0000-4000-8000-000000000001"], substituidas: [], itens: 1 } },
    "rpc/rv_definir_situacao_item": { ok: true, corpo: true },
  });
  try {
    const r = await acoes.executarConfirmado("token-de-teste", QUEM, COMPOSTO);
    assert.equal(r.status, 200);
    assert.equal(r.corpo.feito, true);
    assert.equal(r.corpo.passos_feitos, 3, "nenhuma parte ficou para trás");
    assert.equal(r.corpo.passos_falhos, 0);
    assert.match(String(r.corpo.resposta), /^Pronto:/);
    // as três funções do banco foram chamadas, na ordem do cartão
    const rpcs = b.chamadas.filter((c) => c.url.includes("/rpc/")).map((c) => c.url.split("/rpc/")[1]);
    assert.deepEqual(rpcs, ["rv_renomear_item", "rv_substituir_textos", "rv_definir_situacao_item"]);
  } finally { b.parar(); }
});

test("pedido composto: toda parte tem registro, aberto ANTES da chamada do banco (E7)", async () => {
  const b = banco({
    "rpc/rv_renomear_item": { ok: true, corpo: { nome: "Pia/Gabinete" } },
    "rpc/rv_substituir_textos": { ok: true, corpo: { ids: [], substituidas: [], itens: 1 } },
    "rpc/rv_definir_situacao_item": { ok: true, corpo: true },
    "rv_nova_acoes": { ok: true, corpo: [{ id: "22222222-2222-4222-8222-222222222222" }] },
  });
  try {
    await acoes.executarConfirmado("token-de-teste", QUEM, COMPOSTO);
    const registros = b.chamadas.filter((c) => c.url.includes("rv_nova_acoes"));
    const abertos = registros.filter((c) => c.metodo === "POST");
    assert.equal(abertos.length, 3, "um registro aberto por parte");
    for (const a of abertos) assert.equal((a.corpo as Record<string, unknown>).resultado, "iniciada");
    // o registro de cada parte vem ANTES da chamada que grava no sistema
    const iRegistro = b.chamadas.findIndex((c) => c.url.includes("rv_nova_acoes") && c.metodo === "POST");
    const iRpc = b.chamadas.findIndex((c) => c.url.includes("/rpc/rv_renomear_item"));
    assert.ok(iRegistro >= 0 && iRegistro < iRpc, "o registro nasce antes da gravação");
    // e é fechado depois, com o resultado
    const fechados = registros.filter((c) => c.metodo === "PATCH");
    assert.equal(fechados.length, 3);
    for (const f of fechados) assert.equal((f.corpo as Record<string, unknown>).resultado, "ok");
    // o estado anterior fica guardado em `antes`
    assert.deepEqual((abertos[0].corpo as Record<string, unknown>).antes, { nome: "Pia" });
    assert.equal((abertos[0].corpo as Record<string, unknown>).modo, "confirmado");
  } finally { b.parar(); }
});

test("parte que falha no meio: as seguintes NÃO rodam e a resposta diz o que ficou de fora", async () => {
  const b = banco({
    "rpc/rv_renomear_item": { ok: true, corpo: { nome: "Pia/Gabinete" } },
    "rpc/rv_substituir_textos": { ok: false, corpo: { message: "A vistoria já foi liberada." } },
    "rpc/rv_definir_situacao_item": { ok: true, corpo: true },
  });
  try {
    const r = await acoes.executarConfirmado("token-de-teste", QUEM, COMPOSTO);
    assert.equal(r.corpo.feito, false);
    assert.equal(r.corpo.passos_feitos, 1);
    assert.equal(r.corpo.passos_falhos, 2, "a que falhou e a que não chegou a rodar");
    const t = String(r.corpo.resposta);
    assert.match(t, /Texto corrigido: A vistoria já foi liberada/);
    assert.match(t, /Situação do item definida: não cheguei a fazer/);
    const rpcs = b.chamadas.filter((c) => c.url.includes("/rpc/")).map((c) => c.url.split("/rpc/")[1]);
    assert.ok(!rpcs.includes("rv_definir_situacao_item"), "a parte seguinte não foi executada");
  } finally { b.parar(); }
});

test("função que ainda não existe no banco: uma frase, não um erro mudo", async () => {
  const b = banco({ "rpc/rv_definir_situacao_item": { ok: false, corpo: { code: "PGRST202", message: "Could not find the function" } } });
  try {
    const r = await acoes.executarConfirmado("token-de-teste", QUEM, { acao: "definir_situacao_item", args: { p_vistoria: VIST, p_item: "it1", p_situacao: "alterado" }, resumo: "Marcar como alterado" });
    assert.equal(r.corpo.feito, false);
    assert.equal(r.corpo.sem_funcao, "rv_definir_situacao_item");
    assert.match(String(r.corpo.resposta), /ainda não existe no banco/);
  } finally { b.parar(); }
});

test("ação direta devolve o caminho de volta (Desfazer) com o nome anterior", async () => {
  const b = banco({ "rpc/rv_renomear_item": { ok: true, corpo: { nome: "Pia/Gabinete", antes: "Pia" } }, "rv_nova_acoes": { ok: true, corpo: [{ id: "33333333-3333-4333-8333-333333333333" }] } });
  try {
    const r = await acoes.executarConfirmado("token-de-teste", QUEM, {
      acao: "renomear_item", modo: "direto", args: { p_vistoria: VIST, p_item: "it1", p_nome: "Pia/Gabinete" }, resumo: "Renomear o item", antes: { nome: "Pia" },
      desfazer: { acao: "renomear_item", args: { p_vistoria: VIST, p_item: "it1", p_nome: "Pia" }, rotulo: "Desfazer" },
    });
    assert.equal(r.corpo.feito, true);
    const v = r.corpo.desfazer as Record<string, unknown>;
    assert.equal(v.acao, "renomear_item");
    assert.equal((v.args as Record<string, unknown>).p_nome, "Pia", "o desfazer devolve o nome anterior");
    assert.equal(v.registro, "33333333-3333-4333-8333-333333333333", "o desfazer sabe qual registro marcar");
    const aberto = b.chamadas.find((c) => c.url.includes("rv_nova_acoes") && c.metodo === "POST");
    assert.equal((aberto!.corpo as Record<string, unknown>).modo, "direto");
  } finally { b.parar(); }
});

test("desfazer marca a ação original como desfeita", async () => {
  const b = banco({ "rpc/rv_renomear_item": { ok: true, corpo: { nome: "Pia" } }, "rv_nova_acoes": { ok: true, corpo: [{ id: "44444444-4444-4444-8444-444444444444" }] } });
  try {
    const r = await acoes.executarConfirmado("token-de-teste", QUEM, {
      acao: "renomear_item", desfazendo: true, registro: "55555555-5555-4555-8555-555555555555",
      args: { p_vistoria: VIST, p_item: "it1", p_nome: "Pia" }, resumo: "Desfazer o nome",
    });
    assert.equal(r.corpo.feito, true);
    const aberto = b.chamadas.find((c) => c.url.includes("rv_nova_acoes") && c.metodo === "POST");
    assert.equal((aberto!.corpo as Record<string, unknown>).modo, "desfazer");
    const marcou = b.chamadas.find((c) => c.metodo === "PATCH" && c.url.includes("55555555-5555-4555-8555-555555555555"));
    assert.ok(marcou, "a ação original foi marcada como desfeita");
    assert.ok((marcou!.corpo as Record<string, unknown>).desfeito_em, "com a hora do desfazer");
  } finally { b.parar(); }
});

test("ação de equipe pedida por quem não é da equipe é recusada, sem tocar o banco", async () => {
  const b = banco({});
  try {
    const r = await acoes.executarConfirmado("token-de-teste", { ...QUEM, equipe: false }, { acao: "renomear_item", args: { p_vistoria: VIST, p_item: "it1", p_nome: "X" } });
    assert.equal(r.status, 403);
    assert.equal(b.chamadas.filter((c) => c.url.includes("/rpc/")).length, 0);
  } finally { b.parar(); }
});
