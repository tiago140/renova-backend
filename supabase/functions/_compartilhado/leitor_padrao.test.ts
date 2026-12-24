import { test } from "node:test";
import assert from "node:assert/strict";
import { lerLaudoPadrao, linhasDaPagina } from "./leitor_padrao.ts";

// Laudo fictício no layout padrão (nenhum dado de cliente).
const RODAPE = "CRECI: 00000 - RUA DE TESTE, 1 - CENTRO - CIDADE/SP";
const laudo = (empresa: string, ambientes = 3): string[][] => [
  [empresa, "VISTORIA DE ENTRADA", "Data do Laudo:  01/02/2026 10:00  Impresso em:  03/02/2026 09:00",
    "Imóvel:  00123 | Casa | Rua Fictícia, Nº10 - Bairro -", "Cidade/SP", "Locatários(as)  Fulano de Teste.", "Beltrana de Teste.",
    `Ambientes:  ${ambientes} - TOTAL DE 4 FOTOS/VÍDEOS`, "VISUALIZAÇÃO EXTERNA DO LAUDO (TOTAL DE 4 FOTOS/VÍDEOS)",
    "CONSIDERAÇÕES INICIAIS", "Texto padrão da empresa.", "MEDIDORES", "Energia:  12345  Última leitura:  000100",
    "Água:  LIGADA  Última leitura:  NÃO INFORMADA", "Gás:  DESLIGADO  Última leitura:  NÃO INFORMADA", RODAPE],
  [empresa, "MEDIDORES  MEDIDORES", "01/02/2026 10:01:00  01/02/2026 10:02:00", "AMBIENTES", "1. Sala / Hall",
    "1.1 - Teto: laje com pintura nova, medida: 3 m,", "2. não é ambiente, é texto do teto.", "1.2 - Paredes: um porta-", RODAPE],
  [empresa, "papel em bom estado.", "1.2.1 - Ar Condicionado: completo.", "1.1 - TETO  1.2 - PAREDES", "01/02/2026 10:03:00  01/02/2026 10:04:00",
    "1.2.1 - AR CONDICIONADO COM NOME", "COMPRIDO", "01/02/2026 10:05:00", "2. Cozinha", "2.1 - Piso: cerâmica.", "3. Chaves",
    "3.1 - Quantidades: duas chaves", "CONSIDERAÇÕES FINAIS", "Texto padrão.", RODAPE],
];

test("lê o laudo inteiro e não depende do nome da empresa", () => {
  for (const nome of ["RENOVA VISTORIA", "IMOBILIÁRIA QUALQUER"]) {
    const r = lerLaudoPadrao(laudo(nome));
    assert.ok(r.ok);
    const l = r.laudo;
    assert.equal(l.empresa, nome);
    assert.equal(r.citaRenova, nome.startsWith("RENOVA"));
    assert.deepEqual([l.tipo, l.data, l.codigoImovel, l.tipoImovel], ["entrada", "01/02/2026 10:00", "00123", "Casa"]);
    assert.equal(l.endereco, "Rua Fictícia, Nº10 - Bairro - Cidade/SP");
    assert.equal(l.locatario, "Fulano de Teste., Beltrana de Teste.");
    assert.deepEqual(l.ambientes.map((a) => a.nome), ["Sala / Hall", "Cozinha", "Chaves"]);
    assert.equal(l.chaves.descricao, "duas chaves");
  }
});

test("texto do item: atravessa a página, aceita dois-pontos e número no começo da linha, e para nas fotos", () => {
  const r = lerLaudoPadrao(laudo("X"));
  assert.ok(r.ok);
  assert.deepEqual(r.laudo.ambientes[0].itens, [
    { numero: "1.1", nome: "Teto", texto: "laje com pintura nova, medida: 3 m, 2. não é ambiente, é texto do teto.", subitem: false, pai: "" },
    { numero: "1.2", nome: "Paredes", texto: "um porta-papel em bom estado.", subitem: false, pai: "" },
    { numero: "1.2.1", nome: "Ar Condicionado", texto: "completo.", subitem: true, pai: "1.2" },
  ]);
});

test("medidores: número e leitura, estado, e leitura não informada vira aviso", () => {
  const r = lerLaudoPadrao(laudo("X"));
  assert.ok(r.ok);
  assert.deepEqual(r.laudo.medidores, [
    { tipo: "energia", ligado: null, numero: "12345", leitura: "000100", naoPossui: false },
    { tipo: "agua", ligado: true, numero: "", leitura: "", naoPossui: false },
    { tipo: "gas", ligado: false, numero: "", leitura: "", naoPossui: false },
  ]);
  assert.equal(r.laudo.avisos.length, 1);
});

test("na dúvida não lê: total de ambientes, item faltando e outro layout", () => {
  const falta = lerLaudoPadrao(laudo("X", 4));
  assert.ok(!falta.ok && falta.reconhecido);
  const semItem = laudo("X").map((p) => p.filter((l) => !l.startsWith("1.1 - Teto")));
  const r = lerLaudoPadrao(semItem);
  assert.ok(!r.ok && r.reconhecido);
  const outro = lerLaudoPadrao([["Laudo de outra empresa", "Sala", "Teto: branco"]]);
  assert.ok(!outro.ok && !outro.reconhecido);
  assert.ok(!lerLaudoPadrao([]).ok);
});

test("linhas da página: ordena por posição e separa colunas", () => {
  assert.deepEqual(linhasDaPagina([
    { str: "Casa", x: 50, y: 80, w: 20 }, { str: "Data:", x: 10, y: 100, w: 20 }, { str: "01/01", x: 60, y: 100.5, w: 20 },
  ]), ["Data:  01/01", "Casa"]);
});
