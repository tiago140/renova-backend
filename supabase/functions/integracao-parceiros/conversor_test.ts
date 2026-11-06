// deno test --allow-env conversor_test.ts
import { deepStrictEqual as assertEquals, ok as assert } from "node:assert/strict";
import { enderecoRenova, type FotoCopiada, montarSnapshot, textoItem, uuidDe } from "./conversor.ts";
import type { FotoExt, LaudoExt } from "./tipos.ts";

const laudo: LaudoExt = {
  id: "V-00862-E", versao: 3, tipo: "ENTRADA", situacao: "CONCLUIDO",
  imovel: { codigo: "00862", endereco: "Avenida Euclides Figueiredo, 139", bairro: "Santa Terezinha", cidade: "Piracicaba", tipo: "Casa", m2: 70 },
  imobiliaria: { id: "123", nome: "Imobiliária São Judas Tadeu" },
  vistoriador: { nome: "Eduardo Luiz" },
  inicio: "2026-10-30T11:06:00-03:00", fim: "2026-10-30T11:31:00-03:00",
  ambientes: [{
    id: "A1", numero: "01", nome: "Fachada",
    itens: [
      { id: "I1", numero: "1.1", nome: "Paredes externas", texto: "Alvenaria com pintura em bom estado na cor palha.", fotos: ["F1"] },
      { id: "I2", numero: "1.2", nome: "Portão", material: "Metal", cor: "cinza", estado: "com ferrugem", fotos: ["F2"],
        subitens: [{ id: "I2a", numero: "1.2.1", nome: "Trinco", estado: "funcionando", fotos: [] }] },
    ],
  }],
  medidores: [{ tipo: "ENERGIA", situacao: "DESLIGADO", numero: "128652640", leitura: "1584", fotos: ["F3"] }],
  chaves: { quantidade: 2, descricao: "uma simples e uma gorja", fotos: [] },
  atualizado_em: "2026-10-30T14:31:00Z",
};
const foto = (id: string, item: string | null, ordem: number): FotoExt =>
  ({ id, item_id: item, ambiente_id: "A1", ordem, midia: "foto", url_original: `https://exemplo/${id}.jpg` });

Deno.test("endereço leva o código do imóvel na frente (liga a saída à entrada)", () => {
  assertEquals(enderecoRenova(laudo), "00862 - AVENIDA EUCLIDES FIGUEIREDO, 139, SANTA TEREZINHA, PIRACICABA");
});

Deno.test("texto do item: o da Guess, ou montado pelas abas", () => {
  assertEquals(textoItem(laudo.ambientes[0].itens[1]), "Metal, cinza, com ferrugem");
});

Deno.test("uuid estável: a mesma vistoria gera o mesmo id", async () => {
  assertEquals(await uuidDe("V-1"), await uuidDe("V-1"));
  assert(/^[0-9a-f-]{36}$/.test(await uuidDe("V-1")));
});

Deno.test("snapshot: ambientes, itens, subitem, medidor e fotos ligadas; foto sem cópia fica de fora", async () => {
  const vid = await uuidDe(laudo.id);
  const copiadas = new Map<string, FotoCopiada>([
    ["F1", { foto_ext: "F1", foto_id: await uuidDe("F1"), storage_path: `${vid}/f1.jpg`, sha256: "aa", bytes: 10 }],
    ["F3", { foto_ext: "F3", foto_id: await uuidDe("F3"), storage_path: `${vid}/f3.jpg`, sha256: "bb", bytes: 20 }],
  ]);
  const { snapshot, faltam } = await montarSnapshot(laudo, vid, [foto("F1", "I1", 1), foto("F2", "I2", 2), foto("F3", null, 3)], copiadas);
  assertEquals(snapshot.versao, 1);
  assertEquals(snapshot.ambientes.length, 1);
  assertEquals(snapshot.itens.length, 3);
  const trinco = snapshot.itens.find((i) => i.nome === "Trinco")!;
  assertEquals(trinco.subitem, 1);
  assertEquals(trinco.pai_id, snapshot.itens.find((i) => i.nome === "Portão")!.id);
  assertEquals(faltam, ["F2"]);
  const f1 = snapshot.fotos.find((f) => f.origem_id === "F1")!;
  assertEquals(f1.item_id, snapshot.itens.find((i) => i.nome === "Paredes externas")!.id);
  const f3 = snapshot.fotos.find((f) => f.origem_id === "F3")!;
  assertEquals(f3.item_id, `medidor:${vid}:energia`);
  assertEquals(snapshot.medidores[0], { vistoria_id: vid, tipo: "energia", ligado: 0, nao_possui: 0, numero: "128652640", leitura: "1584" });
  assertEquals(snapshot.vistoria.tipo, "entrada");
  assertEquals(snapshot.vistoria.qtd_chaves, 2);
});

Deno.test("outro parceiro gera ids diferentes e grava a origem certa", async () => {
  assert(await uuidDe("V-1", "outro") !== await uuidDe("V-1"));
  const vid = await uuidDe(laudo.id, "outro");
  const { snapshot } = await montarSnapshot(laudo, vid, [], new Map(), { parceiro: "outro", imobiliariaRenova: "SÃO JUDAS" });
  assertEquals(snapshot.vistoria.origem_externa, "outro");
  assertEquals(snapshot.vistoria.solicitante, "SÃO JUDAS");
});
