// Testes das regras puras da NOVA autônoma (Tiago, 21/12/2026): o que vai direto, o que pede um toque e como fica o
// cartão de um pedido composto. Dados fictícios; nada toca o banco.
// Rodar: node --experimental-strip-types --test supabase/functions/nova-conversa/testes/
import { test } from "node:test";
import assert from "node:assert/strict";

// o núcleo lê variáveis do Deno ao carregar: no Node, um stub vazio basta para a parte pura
(globalThis as Record<string, unknown>).Deno ??= { env: { get: () => "" } };
const acoes = await import("../acoes.ts");
const { POLITICAS } = await import("../politicas.ts");
const { rpcSemFuncao } = await import("../nucleo.ts");

test("vai direto o que dá para voltar atrás; pede um toque o que não dá", () => {
  // reversíveis: acontecem na hora, sem o botão Confirmar
  for (const a of ["corrigir_texto", "renomear_item", "renomear_ambiente", "definir_situacao_item", "remover_foto", "etapa_rescisao", "agendar", "cancelar", "atribuir", "corrigir_fotos"]) {
    assert.equal(acoes.ehDireto({ acao: a, args: {} }), true, `${a} devia ir direto`);
  }
  // irreversíveis ou que saem da Renova: continuam com um toque
  for (const a of ["liberar", "msg_imobiliaria", "msg_vistoriadores", "msg_partes", "abrir_rescisao", "responder_contestacao"]) {
    assert.equal(acoes.ehDireto({ acao: a, args: {} }), false, `${a} devia pedir um toque`);
  }
});

test("tirar item da vistoria pede um toque: quem restaura é só o Tiago e a contato@", () => {
  // rv_restaurar_exclusao não aceita o revisor, então não há caminho de volta para quem usa
  assert.equal(POLITICAS.direto.remover_item, undefined, "remover_item não está entre as ações diretas");
  assert.equal(acoes.ehDireto({ acao: "remover_item", args: {} }), false);
  // e a proposta continua pedindo a segunda confirmação, com o aviso em destaque
  assert.equal(acoes.ehDireto({ acao: "remover_item", args: {}, segunda_confirmacao: true }), false);
});

test("ação que pede segunda confirmação nunca vai direto", () => {
  assert.equal(acoes.ehDireto({ acao: "renomear_item", args: {} }), true);
  assert.equal(acoes.ehDireto({ acao: "renomear_item", args: {}, segunda_confirmacao: true }), false);
});

test("o que roda no painel ou pede campo digitado nunca vai direto", () => {
  assert.equal(acoes.ehDireto({ acao: "trocar_foto", local: true }), false);
  assert.equal(acoes.ehDireto({ acao: "importar_entrada", local: true }), false);
  // CPF, WhatsApp e e-mail são digitados no cartão: não dá para fazer na hora
  assert.equal(acoes.ehDireto({ acao: "etapa_rescisao", args: {}, campos: [{ chave: "inq_cpf", obrig: true }] }), false);
  assert.equal(acoes.ehDireto(null), false);
  assert.equal(acoes.ehDireto({}), false);
});

test("pedido composto só vai direto se TODAS as partes forem diretas", () => {
  const nome = { acao: "renomear_item", args: {} }, texto = { acao: "corrigir_texto", args: {} };
  const foto = { acao: "trocar_foto", local: true }, liberar = { acao: "liberar", args: {} };
  assert.equal(acoes.ehDireto({ acao: "varias", passos: [nome, texto] }), true);
  assert.equal(acoes.ehDireto({ acao: "varias", passos: [nome, foto] }), false);
  assert.equal(acoes.ehDireto({ acao: "varias", passos: [nome, liberar] }), false);
  assert.equal(acoes.ehDireto({ acao: "varias", passos: [] }), false);
});

test("desligar uma linha de POLITICAS.direto devolve aquela ação ao Confirmar", () => {
  const antes = POLITICAS.direto.remover_foto;
  try {
    POLITICAS.direto.remover_foto = false;
    assert.equal(acoes.ehDireto({ acao: "remover_foto", args: {} }), false);
    assert.equal(acoes.ehDireto({ acao: "renomear_item", args: {} }), true, "as outras continuam como estavam");
  } finally {
    POLITICAS.direto.remover_foto = antes;
  }
});

test("uma proposta só: o cartão é ela mesma", () => {
  const c = { acao: "renomear_item", args: {}, resumo: "Renomear o item", rotulo: "Confirmar novo nome do item" };
  assert.deepEqual(acoes.cartaoUnico([c]), c);
  assert.equal(acoes.cartaoUnico([]), null);
  assert.equal(acoes.cartaoUnico(null as unknown as Record<string, unknown>[]), null);
});

test("pedido composto: nenhuma proposta some e o cartão mostra uma linha por parte", () => {
  const nome = { acao: "renomear_item", resumo: "Renomear de Pia para Pia/Gabinete", linhas: ["De: Pia", "Para: Pia/Gabinete"] };
  const texto = { acao: "corrigir_texto", resumo: "Corrigir o texto de 1 item", linhas: ["Cozinha › Pia: de \"x\" para \"y\""], aviso: "Sai do texto: estufada." };
  const fotos = { acao: "trocar_foto", local: true, resumo: "Trocar a foto 2" };
  const k = acoes.cartaoUnico([nome, texto, fotos])!;
  assert.equal(k.acao, "varias");
  assert.equal(k.passos.length, 3, "as três partes continuam no cartão (antes a última apagava as outras)");
  assert.deepEqual(k.passos, [nome, texto, fotos]);
  assert.match(k.rotulo, /3 coisas/);
  // uma linha por parte, com o nome da ação em português, e as linhas de cada uma logo abaixo
  assert.match(k.linhas[0], /^Item renomeado: Renomear de Pia/);
  assert.ok(k.linhas.some((l: string) => /^— De: Pia$/.test(l)), "as linhas de cada parte entram logo abaixo dela");
  assert.ok(k.linhas.some((l: string) => /^Texto corrigido: Corrigir o texto/.test(l)));
  assert.equal(k.aviso, "Sai do texto: estufada.", "o aviso de cada parte vai junto");
});

test("cartão composto herda a segunda confirmação e junta os campos digitados, sem repetir", () => {
  const a = { acao: "remover_item", resumo: "Remover o item", segunda_confirmacao: true };
  const b = { acao: "abrir_rescisao", resumo: "Abrir a rescisão", campos: [{ chave: "inq_cpf", obrig: true }] };
  const c = { acao: "etapa_rescisao", resumo: "Marcar a etapa", campos: [{ chave: "inq_cpf", obrig: true }] };
  const k = acoes.cartaoUnico([a, b, c])!;
  assert.equal(k.segunda_confirmacao, true);
  assert.equal(k.campos.length, 1, "o mesmo campo não aparece duas vezes");
  assert.equal(k.campos[0].chave, "inq_cpf");
});

test("cartão composto não estoura a lista de linhas", () => {
  const muitas = Array.from({ length: 12 }, (_, i) => ({ acao: "corrigir_texto", resumo: `parte ${i}`, linhas: ["a", "b"] }));
  const k = acoes.cartaoUnico(muitas)!;
  assert.equal(k.passos.length, 12, "todas as partes são executadas");
  assert.ok(k.linhas.length <= 20, "o cartão mostra no máximo 20 linhas");
});

test("nome em português de cada ação, para a frase de pronto e para o cartão", () => {
  assert.equal(acoes.rotuloDaAcao("renomear_item"), "Item renomeado");
  assert.equal(acoes.rotuloDaAcao("renomear_ambiente"), "Ambiente renomeado");
  assert.equal(acoes.rotuloDaAcao("definir_situacao_item"), "Situação do item definida");
  assert.equal(acoes.rotuloDaAcao("corrigir_fotos"), "Correção pelas fotos");
  assert.equal(acoes.rotuloDaAcao("coisa_nova"), "coisa nova", "ação sem nome cadastrado não quebra o cartão");
});

test("roda no painel, não no servidor", () => {
  assert.equal(acoes.ehLocal({ acao: "trocar_foto", local: true }), true);
  assert.equal(acoes.ehLocal({ acao: "importar_entrada" }), true);
  assert.equal(acoes.ehLocal({ acao: "renomear_item" }), false);
});

test("função que ainda não existe no banco é reconhecida (e vira uma frase, não um erro mudo)", () => {
  assert.equal(rpcSemFuncao({ ok: false, msg: "qualquer", codigo: "PGRST202" }), true);
  assert.equal(rpcSemFuncao({ ok: false, msg: "qualquer", codigo: "42883" }), true);
  assert.equal(rpcSemFuncao({ ok: false, msg: "Could not find the function public.rv_definir_situacao_item" }), true);
  assert.equal(rpcSemFuncao({ ok: false, msg: "Só a equipe Renova faz isso.", codigo: "42501" }), false);
  assert.equal(rpcSemFuncao({ ok: true, msg: "" }), false);
});

test("quando a equipe manda tirar defeito do texto, a política é obedecer e registrar", () => {
  assert.equal(POLITICAS.corrigirTiraDefeito, "obedece_e_registra");
  assert.equal(POLITICAS.desfazerSegundos, 10);
});
