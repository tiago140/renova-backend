// deno test api-integracao/laudo_publico_test.ts
import { deepStrictEqual as eq } from "node:assert/strict";
import { laudoPublico } from "./laudo_publico.ts";

const vid = "11111111-1111-1111-1111-111111111111";
const v = { id: vid, tipo: "entrada", endereco: "00862 - RUA A, 1", agenda_id: "ag1", snapshot: {
  vistoria: { tipo_imovel: "Casa", metragem: 70, qtd_chaves: 2, desc_chaves: "duas", vistoriador: "Eduardo" },
  ambientes: [{ id: "a2", nome: "Cozinha", ordem: 1 }, { id: "a1", nome: "Sala", ordem: 0 }],
  itens: [
    { id: "i1", ambiente_id: "a1", pai_id: null, nome: "Piso", ordem: 0, descricao: "Cerâmica", estado: "bom" },
    { id: "i2", ambiente_id: "a1", pai_id: "i1", nome: "Rodapé", ordem: 1, descricao: "ok" },
    { id: "i3", ambiente_id: "a2", pai_id: null, nome: "Pia", ordem: 2, descricao: "Inox" },
  ],
  medidores: [{ tipo: "energia", ligado: 0, nao_possui: 0, numero: "123", leitura: "9" }],
  fotos: [{ id: "f1", item_id: "i1" }, { id: "f2", item_id: "i2" }, { id: "f3", item_id: null }, { id: "f4", item_id: "i3", oculta: 1 },
          { id: "f5", item_id: `medidor:${vid}:energia` }, { id: "f6", item_id: `chaves:${vid}` }],
} };
Deno.test("laudo público: ordem, numeração, subitens, fotos (oculta fica fora), medidor e chaves", () => {
  const l = laudoPublico(v, { vistoria_id: vid, situacao: "liberada", codigo_rv: "REVIST-2026-00001", imob_id: "x" }) as any;
  eq(l.ambientes.map((a: any) => `${a.numero} ${a.nome}`), ["01 Sala", "02 Cozinha"]);
  eq(l.ambientes[0].itens[0].numero, "1.1");
  eq(l.ambientes[0].itens[0].subitens[0].numero, "1.1.1");
  eq(l.ambientes[0].itens[0].fotos, ["f1"]);
  eq(l.ambientes[1].itens[0].fotos, []);
  eq(l.fotos_gerais, ["f3"]);
  eq(l.medidores[0], { tipo: "ENERGIA", situacao: "DESLIGADO", numero: "123", leitura: "9", fotos: ["f5"] });
  eq(l.chaves, { quantidade: 2, descricao: "duas", fotos: ["f6"] });
  eq(l.total_fotos, 5);
});
