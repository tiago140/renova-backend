import { entradaAntigaOBastante, enderecoCanonico, importada, mesmoEndereco } from "./mesmo_endereco.ts";

const ok = (v: boolean, m: string) => { if (!v) throw new Error(m); };
const P = { imovel: "Avenida Doutor Exemplo da Silva, 1200 - AP 12 - BL 1", bairro: "Bairro Um", cidade: "Cidade Um" };

Deno.test("REVIST-2026-00635: mesma avenida, outro número e apartamento, não liga", () => {
  ok(!mesmoEndereco(P, { imovel: "Avenida Doutor Exemplo da Silva, 1500 - 901, Bairro Um, Cidade Um" }), "ligou outro prédio");
  ok(!mesmoEndereco(P, { imovel: "Avenida Doutor Exemplo da Silva, 1200 - AP 21 BL 1", cidade: "Cidade Um" }), "ligou outro ap.");
  ok(!mesmoEndereco(P, { imovel: "Avenida Doutor Exemplo da Silva, 1200" }), "ligou sem o ap.");
  ok(!mesmoEndereco(P, { imovel: "Avenida Doutor Exemplo da Silva, 1200 - AP 12 - BL 2" }), "ligou outro bloco");
});
Deno.test("outros formatos que tinham ligado errado", () => {
  ok(!mesmoEndereco({ imovel: "Avenida das Flores, 700 - APTO 5", cidade: "Cidade Um" }, { imovel: "Avenida das Flores, 900 - Bloco C apto 8, Bairro Dois, Cidade Um" }), "700 x 900");
  ok(!mesmoEndereco({ imovel: "Travessa Modelo, 30 - APTO 4 - BLOCO A" }, { imovel: "00999 - TRAVESSA: MODELO- N°. 30 - APTO. N°. 41 - BLOCO: C-" }), "ap 4 x ap 41");
});
Deno.test("o mesmo imóvel escrito de outro jeito continua ligando", () => {
  ok(mesmoEndereco(P, { imovel: "Av. Dr. Exemplo da Silva, 1200, apto 12, bloco 1, Bairro Um, Cidade Um" }), "abreviações");
  ok(mesmoEndereco(P, { imovel: P.imovel, cidade: "CIDADE UM" }), "caixa");
  ok(mesmoEndereco({ imovel: "Rua do Teste, 40 - APTO 6, BL 02", bairro: "Bairro Três", cidade: "Cidade Dois" },
    { imovel: "00998 - 100000000-111 RUA DO TESTE, Nº 40, APTO 6, BL 02, BAIRRO TRÊS, CIDADE DOIS" }), "código no começo");
  ok(enderecoCanonico("00997 - 11111 - RUA FICTICIA, 050") === "rua ficticia 50", enderecoCanonico("00997 - 11111 - RUA FICTICIA, 050"));
});
Deno.test("cidade diferente, sem número ou vazio: não liga", () => {
  ok(!mesmoEndereco({ imovel: "Rua A, 10", cidade: "Cidade A" }, { imovel: "Rua A, 10", cidade: "Cidade B" }), "cidade");
  ok(!mesmoEndereco({ imovel: "Rua Sem Numero" }, { imovel: "Rua Sem Numero" }), "sem número");
  ok(!mesmoEndereco({ imovel: "" }, { imovel: "" }), "vazio");
});
Deno.test("entrada com menos de 3 meses não serve para a saída", () => {
  ok(!entradaAntigaOBastante("2026-12-11T11:11:19Z", "2026-12-22"), "11 dias");
  ok(!entradaAntigaOBastante("2026-12-30T00:00:00Z", "2026-12-22"), "depois da saída");
  ok(entradaAntigaOBastante("2026-09-20T12:00:00Z", "2026-12-22"), "93 dias");
  ok(!entradaAntigaOBastante(null, "2026-12-22"), "sem data");
  ok(importada("importada", null) && importada(null, "guess") && !importada("finalizadaAguardandoEnvio", ""), "importada");
});
