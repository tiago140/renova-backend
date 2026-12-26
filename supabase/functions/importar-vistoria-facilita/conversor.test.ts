// Testes das regras puras da importação da Facilita. Tudo aqui é FICTÍCIO: nenhum dado de cliente.
// Rodar: deno test supabase/functions/importar-vistoria-facilita/
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  chave, converter, ErroConversao, HOST_FOTOS, lerArquivoZip, LIMITES, nomeLegivel, nomeSemComplemento, quando,
  recusaDaUrl, recusaDoArquivo, uuid5,
} from "./conversor.ts";

const VISTORIA = "11111111-2222-4333-8444-555555555555";
const BASE = `https://${HOST_FOTOS}/files/00000000000000/VISTORIA/origem-1/`;

// deno-lint-ignore no-explicit-any
type Json = any;

function foto(id: string, arquivoZip: string, extra: Json = {}): Json {
  return {
    idFoto: id, idVistoria: "origem-1", idvistoriaambiente: "", tipoCodigo: "ITEM", codigo: "", caminho: `${BASE}${id}.JPEG`,
    arquivoZip, status: 1, dataCriacao: "18/12/2026 11:40:00", ...extra,
  };
}
function item(id: string, iditem: number, observacao: string): Json {
  return { idambienteitem: id, iditem, idmaterial: 12, idpintura: 4, idcor: 13, idestado: 7, quantidade: 1, observacao };
}
/** Vistoria de mentira: uma sala com complemento, um ambiente "Chaves" e um quarto com item sem foto. */
function exemplo(): Json {
  return {
    idvistoria: "origem-1",
    datahorainicio: "18/12/2026 11:39:43",
    datahorafim: "21/12/2026 12:14:40",
    medidorenergia: "ligada", leituraenergia: "", medidoragua: "desligada", leituraagua: "0042", medidorgas: "",
    vistoriaambientes: [
      { idvistoriaambiente: "amb-sala", idambiente: 23, complemento: "de jantar", observacao: "", vistoriaambienteitens: [
        item("it-sala-teto", 23, "  Teto de laje pintado de branco, sem marcas.  "),
        item("it-sala-piso", 17, "Piso de cerâmica bege; um trincado no canto."),
      ] },
      { idvistoriaambiente: "amb-chaves", idambiente: 35, complemento: "", observacao: "", vistoriaambienteitens: [
        item("it-chaves", 32, "Duas chaves da porta de entrada."),
      ] },
      { idvistoriaambiente: "amb-quarto", idambiente: 9, complemento: "", observacao: "", vistoriaambienteitens: [
        item("it-quarto-porta", 18, "Porta de madeira."),
        item("it-quarto-piso", 17, ""),
      ] },
    ],
    vistoriafotos: [
      foto("f-energia", "00_MEDIDORES/01-MEDIDORES-ENERGIA.JPEG", { tipoCodigo: "ENERGIA", dataCriacao: "18/12/2026 11:39:50" }),
      foto("f-gas", "00_MEDIDORES/02-MEDIDORES-GAS.JPEG", { tipoCodigo: "GAS" }),
      foto("f-teto-1", "01_SALA_DE_JANTAR/01-01-TETO_01.JPEG", { idvistoriaambiente: "amb-sala", codigo: "it-sala-teto", dataCriacao: "18/12/2026 11:41:00" }),
      foto("f-piso-1", "01_SALA_DE_JANTAR/01-02-PISO_01.JPEG", { idvistoriaambiente: "amb-sala", codigo: "it-sala-piso", dataCriacao: "18/12/2026 11:42:00" }),
      foto("f-chaves-1", "02_CHAVES/02-01-QUANTIDADES_01.JPEG", { idvistoriaambiente: "amb-chaves", codigo: "it-chaves" }),
      foto("f-porta-1", "03_DORMITORIO/03-01-PORTA_DE_ENTRADA_01.JPEG", { idvistoriaambiente: "amb-quarto", codigo: "it-quarto-porta" }),
    ],
  };
}

test("uuid5 bate com o valor de referência (espaço de nomes DNS, 'python.org')", async () => {
  assert.equal(await uuid5("python.org", "6ba7b810-9dad-11d1-80b4-00c04fd430c8"), "886313e1-3b8a-5372-9b90-0c9aee199e5d");
});

test("quando: hora local do Brasil vira UTC; data inválida vira null", () => {
  assert.equal(quando("18/12/2026 11:39:50"), "2026-12-18T14:39:50.000Z");
  assert.equal(quando("31/12/2026 23:30:00"), "2027-01-01T02:30:00.000Z");
  assert.equal(quando(""), null);
  assert.equal(quando("31/02/2026 10:00:00"), null);
  assert.equal(quando("2026-12-18 11:39:50"), null);
});

test("nomes: chave, nome legível, arquivo e complemento", () => {
  assert.equal(chave("Dormitório 1 - Lado Esquerdo"), "dormitorio1ladoesquerdo");
  assert.equal(nomeLegivel("FRENTE_DO_IMOVEL"), "Frente do imóvel");
  assert.equal(nomeLegivel("AREA_DE_SERVICO"), "Área de serviço");
  assert.equal(nomeLegivel("SALA_CONSTRUCTOR"), "Sala constructor"); // palavra fora da lista fica como veio
  assert.deepEqual(lerArquivoZip("03_DORMITORIO/03-01-PORTA_DE_ENTRADA_12.JPEG"), { pasta: "DORMITORIO", posicao: 1, nome: "PORTA_DE_ENTRADA" });
  assert.deepEqual(lerArquivoZip("00_MEDIDORES/01-MEDIDORES-ENERGIA.JPEG"), { pasta: "MEDIDORES", posicao: null, nome: null });
  assert.equal(nomeSemComplemento("GARAGEM_E_HALL_DE_ENTRADA", "e hall de entrada"), "GARAGEM");
  assert.equal(nomeSemComplemento("COZINHA", ""), "COZINHA");
  assert.equal(nomeSemComplemento("COZINHA", "dos fundos"), null);
});

test("endereço da foto: só https no endereço de fotos da Facilita", () => {
  assert.equal(recusaDaUrl(`${BASE}a.JPEG`), null);
  for (const ruim of [
    `http://${HOST_FOTOS}/files/a.JPEG`,
    `https://${HOST_FOTOS}.exemplo.com/a.JPEG`,
    `https://${HOST_FOTOS}@exemplo.com/a.JPEG`,
    `https://usuario:senha@${HOST_FOTOS}/a.JPEG`,
    `https://${HOST_FOTOS}:8443/a.JPEG`,
    "https://exemplo.com/a.JPEG",
    "https://169.254.169.254/latest/meta-data/",
    "https://localhost/a.JPEG",
    "file:///etc/passwd",
    "",
    "nada",
  ]) assert.notEqual(recusaDaUrl(ruim), null, ruim);
});

test("arquivo: só JPEG, nem vazio nem acima do teto", () => {
  const jpeg = new Uint8Array(2000);
  jpeg.set([0xff, 0xd8, 0xff, 0xe0]);
  assert.equal(recusaDoArquivo("image/jpeg", jpeg), null);
  assert.equal(recusaDoArquivo("image/jpeg; charset=binary", jpeg), null);
  assert.notEqual(recusaDoArquivo("text/html", jpeg), null);
  // o conteúdo decide, não o tipo declarado (22/12/2026)
  assert.equal(recusaDoArquivo("application/octet-stream", jpeg), null);
  assert.equal(recusaDoArquivo(null, jpeg), null);
  const png = new Uint8Array(2000);
  png.set([0x89, 0x50, 0x4e, 0x47]);
  assert.notEqual(recusaDoArquivo("image/jpeg", png), null);
  assert.notEqual(recusaDoArquivo("image/jpeg", new Uint8Array(2000)), null); // não começa como JPEG
  assert.notEqual(recusaDoArquivo("image/jpeg", jpeg.slice(0, 100)), null); // pequeno demais
  const enorme = new Uint8Array(LIMITES.bytesPorFoto + 1);
  enorme.set([0xff, 0xd8, 0xff]);
  assert.notEqual(recusaDoArquivo("image/jpeg", enorme), null);
});

test("converter: contagens, nomes, vínculos e resumo", async () => {
  const c = await converter(exemplo(), VISTORIA);
  assert.equal(c.id_origem, "origem-1");
  assert.equal(c.fim, "2026-12-21T15:14:40.000Z");
  assert.deepEqual(c.ambientes.map((a) => [a.nome, a.complemento, a.ordem]), [["Sala", "de jantar", 1], ["Chaves", "", 2], ["Dormitório", "", 3]]);
  assert.deepEqual(c.itens.map((i) => i.nome), ["Teto", "Piso", "Quantidades", "Porta de entrada", "Piso"]);
  // o item sem foto ("Piso" do dormitório) recebeu o nome de outro item com o mesmo código na vistoria
  assert.deepEqual(c.resumo.itens_sem_foto, ["Dormitório / Piso"]);
  assert.equal(c.resumo.itens_sem_descricao, 1);
  // medidores: energia ligada, água desligada com leitura; gás não existe, então a foto do gás fica de fora
  assert.deepEqual(c.medidores.map((m) => [m.tipo, m.ligado, m.leitura]), [["energia", 1, ""], ["agua", 0, "0042"]]);
  assert.equal(c.resumo.fotos_na_origem, 6);
  assert.equal(c.fotos.length, 5);
  assert.equal(c.resumo.fora.length, 1);
  assert.match(c.resumo.fora[0], /medidor de gas/);
  const energia = c.fotos.find((f) => f.id_origem === "f-energia")!;
  assert.equal(energia.item_id, `medidor:${VISTORIA}:energia`);
  assert.equal(energia.item, "Medidor de energia");
  const teto = c.fotos.find((f) => f.id_origem === "f-teto-1")!;
  assert.equal(teto.item_id, c.itens[0].id);
  assert.equal(teto.ambiente, "Sala de jantar");
  assert.equal(teto.destino, `${VISTORIA}/${teto.id}.jpg`);
  assert.equal(teto.capturada_em, "2026-12-18T14:41:00.000Z");
  // ordem das fotos: pela hora da captura
  assert.equal(c.fotos[0].id_origem, "f-energia");
  // todos os itens pertencem a um ambiente do snapshot
  const ids = new Set(c.ambientes.map((a) => a.id));
  assert.ok(c.itens.every((i) => ids.has(i.ambiente_id)));
});

test("converter: a descrição entra idêntica à da origem, sem tirar nem pôr", async () => {
  const origem = exemplo();
  const c = await converter(origem, VISTORIA);
  const esperado = origem.vistoriaambientes.flatMap((a: Json) => a.vistoriaambienteitens.map((i: Json) => i.observacao));
  assert.deepEqual(c.itens.map((i) => i.descricao), esperado);
  assert.equal(c.itens[0].descricao, "  Teto de laje pintado de branco, sem marcas.  ");
});

test("converter: códigos sem de-para ficam vazios e são avisados; nada é inventado", async () => {
  const c = await converter(exemplo(), VISTORIA);
  for (const i of c.itens) assert.deepEqual([i.material, i.pintura, i.cor, i.estado, i.ficha, i.situacao], ["", "", "", "", "", ""]);
  assert.deepEqual(c.resumo.codigos_sem_depara, { idmaterial: [12], idpintura: [4], idcor: [13], idestado: [7] });
  assert.ok(c.resumo.avisos.some((a) => /códigos sem tradução/.test(a)));
});

test("converter: 'Chaves' entra como ambiente e o resumo avisa", async () => {
  const c = await converter(exemplo(), VISTORIA);
  assert.ok(c.ambientes.some((a) => a.nome === "Chaves"));
  assert.ok(c.resumo.avisos.some((a) => /chaves como ambiente/.test(a)));
});

test("converter: os mesmos ids a cada vez (retomar não duplica) e ids diferentes por vistoria", async () => {
  const a = await converter(exemplo(), VISTORIA), b = await converter(exemplo(), VISTORIA);
  assert.deepEqual(a.fotos.map((f) => f.id), b.fotos.map((f) => f.id));
  assert.deepEqual(a.itens.map((f) => f.id), b.itens.map((f) => f.id));
  assert.equal(a.ambientes[0].id, await uuid5(`${VISTORIA}:ambiente:amb-sala`));
  assert.equal(a.itens[0].id, await uuid5(`${VISTORIA}:item:it-sala-teto`));
  assert.equal(a.fotos.find((f) => f.id_origem === "f-teto-1")!.id, await uuid5(`${VISTORIA}:foto:f-teto-1`));
  const outra = await converter(exemplo(), "99999999-2222-4333-8444-555555555555");
  assert.notEqual(outra.fotos[0].id, a.fotos[0].id);
});

test("converter: foto de outro endereço, repetida ou apontando item errado fica de fora, com o motivo", async () => {
  const o = exemplo();
  o.vistoriafotos.push(
    foto("f-fora", "01_SALA_DE_JANTAR/01-01-TETO_02.JPEG", { idvistoriaambiente: "amb-sala", codigo: "it-sala-teto", caminho: "https://exemplo.com/x.JPEG" }),
    foto("f-teto-1", "01_SALA_DE_JANTAR/01-01-TETO_03.JPEG", { idvistoriaambiente: "amb-sala", codigo: "it-sala-teto" }),
    foto("f-troca", "01_SALA_DE_JANTAR/01-01-TETO_04.JPEG", { idvistoriaambiente: "amb-sala", codigo: "it-sala-piso" }),
    foto("f-pos", "01_SALA_DE_JANTAR/01-09-RODAPE_01.JPEG", { idvistoriaambiente: "amb-sala" }),
    foto("f-solta", "09_OUTRO/09-01-TETO_01.JPEG", { idvistoriaambiente: "amb-que-nao-existe" }),
  );
  const c = await converter(o, VISTORIA);
  assert.equal(c.fotos.length, 5);
  const fora = c.resumo.fora.join("\n");
  assert.match(fora, /fora da Facilita/);
  assert.match(fora, /repetida/);
  assert.match(fora, /aponta um item e o código da origem aponta outro/);
  assert.match(fora, /o item 9 não existe/);
  assert.match(fora, /sem ambiente ou item correspondente/);
  assert.equal(c.resumo.fora.length, 6);
});

test("converter: arquivo fora do padrão usa o código da origem para achar o item", async () => {
  const o = exemplo();
  o.vistoriafotos.push(foto("f-livre", "01_SALA_DE_JANTAR/IMG_0001.JPEG", { idvistoriaambiente: "amb-sala", codigo: "it-sala-piso" }));
  const c = await converter(o, VISTORIA);
  assert.equal(c.fotos.find((f) => f.id_origem === "f-livre")!.item_id, c.itens[1].id);
});

test("converter: ambiente e item sem foto nenhuma ficam com nome provisório e aviso", async () => {
  const o = exemplo();
  o.vistoriaambientes.push({ idvistoriaambiente: "amb-novo", idambiente: 77, complemento: "", vistoriaambienteitens: [item("it-novo", 99, "Texto.")] });
  const c = await converter(o, VISTORIA);
  assert.equal(c.ambientes[3].nome, "Ambiente 4");
  assert.equal(c.itens[5].nome, "Item 1");
  assert.equal(c.resumo.avisos.filter((a) => /não dá para saber o nome/.test(a)).length, 2);
});

test("converter: recusa o que não é vistoria da Facilita e o que passa do teto", async () => {
  await assert.rejects(converter(null, VISTORIA), ErroConversao);
  await assert.rejects(converter([], VISTORIA), ErroConversao);
  await assert.rejects(converter({ qualquer: 1 }, VISTORIA), ErroConversao);
  await assert.rejects(converter({ idvistoria: "x", vistoriaambientes: [] }, VISTORIA), ErroConversao);
  const o = exemplo();
  o.vistoriafotos = Array.from({ length: LIMITES.fotos + 1 }, (_, i) => foto(`f${i}`, "01_SALA_DE_JANTAR/01-01-TETO_01.JPEG", { idvistoriaambiente: "amb-sala" }));
  await assert.rejects(converter(o, VISTORIA), /Fotos demais/);
});
