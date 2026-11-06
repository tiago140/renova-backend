// deno test entrada-agenda/endereco_test.ts
import { ok } from "node:assert/strict";
import { enderecoConfere } from "./endereco.ts";
Deno.test("endereço: mesmo imóvel com códigos e grafia diferentes confere; outro número não", () => {
  ok(enderecoConfere("Rua Santo Rizzo, 147 - Piracicaba/SP", "01096 - CA2692 RUA SANTO RIZZO, 147"));
  ok(enderecoConfere("Avenida Euclides Figueiredo, 139", "00862 - AVENIDA EUCLIDES FIGUEIREDO, 139"));
  ok(!enderecoConfere("Rua Santo Rizzo, 999", "01096 - RUA SANTO RIZZO, 147"));
  ok(!enderecoConfere("Rua das Flores, 10", "00877 - RUA NUPORANGA, 325"));
});
