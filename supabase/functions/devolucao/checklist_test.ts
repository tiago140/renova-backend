// deno test devolucao/checklist_test.ts
import { deepStrictEqual as eq, ok } from "node:assert/strict";
import { montarChecklist } from "./checklist.ts";

Deno.test("checklist: só itens de risco, com como estava e dica; chaves resumidas", () => {
  const r = montarChecklist({
    ambientes: [
      { nome: "Sala", itens: [{ nome: "Paredes", texto: "Pintura branca sem furos." }, { nome: "Cortina", texto: "Tecido bege." }, { nome: "Piso", texto: "" }] },
      { nome: "Banheiro", itens: [{ nome: "Box", texto: "Vidro temperado com vedação inteira." }, { nome: "Torneira", texto: "Funcionando." }] },
    ],
    chaves: { quantidade: 3, descricao: "1 controle do portão" },
  });
  eq(r.itens.map((i) => `${i.ambiente}/${i.item}`), ["Sala/Paredes", "Sala/Piso", "Banheiro/Box", "Banheiro/Torneira"]);
  eq(r.itens[1].como_estava, "Sem descrição na entrada.");
  ok(r.itens[2].dica.includes("box"));
  eq(r.chaves, "3 chaves: 1 controle do portão");
});
Deno.test("checklist: entrada vazia não quebra", () => {
  eq(montarChecklist({}), { itens: [], chaves: null });
});
