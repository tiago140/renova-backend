// Testes dos normalizadores e da memória da NOVA. Rodar: node --experimental-strip-types --test supabase/functions/nova-conversa/testes/
// Datas contadas a partir de um "hoje" fixo: sábado, 19/12/2026.
import { test } from "node:test";
import assert from "node:assert/strict";
import { caminhosPorIds, chavesCodigo, codigosDoTexto, combina, dataFalada, garantiaCodigo, horaDe, horaFalada, horarioAgendamento, livresDe, mesFalado, metragem, mobiliaCodigo, nomesParecidos, palavrasBusca, periodoFalado, simNao, termo, tipoImovel, tipoVistoria } from "../normalizar.ts";
import { capturar, limparMemoria, memoriaTexto } from "../memoria.ts";

const H = "2026-12-19"; // sábado

test("datas faladas para agendar (futuro)", () => {
  assert.equal(dataFalada("hoje", "futuro", H), "2026-12-19");
  assert.equal(dataFalada("amanhã", "futuro", H), "2026-12-20");
  assert.equal(dataFalada("depois de amanhã", "futuro", H), "2026-12-21");
  assert.equal(dataFalada("segunda que vem", "futuro", H), "2026-12-21");
  assert.equal(dataFalada("próxima segunda-feira", "futuro", H), "2026-12-21");
  assert.equal(dataFalada("sexta", "futuro", H), "2026-12-25");
  assert.equal(dataFalada("sábado", "futuro", H), "2026-12-26"); // dito no próprio sábado = o da semana que vem
  assert.equal(dataFalada("terça-feira", "futuro", H), "2026-12-22");
  assert.equal(dataFalada("dia 22", "futuro", H), "2026-12-22");
  assert.equal(dataFalada("dia 5", "futuro", H), "2027-01-05"); // dia 5 já passou neste mês
  assert.equal(dataFalada("22/12", "futuro", H), "2026-12-22");
  assert.equal(dataFalada("05/01", "futuro", H), "2027-01-05");
  assert.equal(dataFalada("22/12/2026", "futuro", H), "2026-12-22");
  assert.equal(dataFalada("22/12/26", "futuro", H), "2026-12-22");
  assert.equal(dataFalada("2026-12-28", "futuro", H), "2026-12-28");
  assert.equal(dataFalada("28 de dezembro", "futuro", H), "2026-12-28");
  assert.equal(dataFalada("4 de janeiro", "futuro", H), "2027-01-04");
  assert.equal(dataFalada("daqui a 3 dias", "futuro", H), "2026-12-22");
  assert.equal(dataFalada("31/02", "futuro", H), null);
  assert.equal(dataFalada("qualquer dia", "futuro", H), null);
});

test("datas faladas para consultar (passado)", () => {
  assert.equal(dataFalada("ontem", "passado", H), "2026-12-18");
  assert.equal(dataFalada("anteontem", "passado", H), "2026-12-17");
  assert.equal(dataFalada("segunda", "passado", H), "2026-12-14");
  assert.equal(dataFalada("sexta passada", "passado", H), "2026-12-18");
  assert.equal(dataFalada("dia 25", "passado", H), "2026-11-25");
  assert.equal(dataFalada("dia 10", "passado", H), "2026-12-10");
  assert.equal(dataFalada("há 2 dias", "passado", H), "2026-12-17");
});

test("períodos falados", () => {
  assert.deepEqual(periodoFalado("hoje", H), { de: H, ate: H });
  assert.deepEqual(periodoFalado("esta semana", H), { de: "2026-12-14", ate: "2026-12-20" });
  assert.deepEqual(periodoFalado("semana passada", H), { de: "2026-12-07", ate: "2026-12-13" });
  assert.deepEqual(periodoFalado("semana que vem", H), { de: "2026-12-21", ate: "2026-12-27" });
  assert.deepEqual(periodoFalado("este mês", H), { de: "2026-12-01", ate: "2026-12-31" });
  assert.deepEqual(periodoFalado("mês passado", H), { de: "2026-11-01", ate: "2026-11-30" });
  assert.deepEqual(periodoFalado("novembro", H), { de: "2026-11-01", ate: "2026-11-30" });
  assert.deepEqual(periodoFalado("fevereiro", H), { de: "2026-02-01", ate: "2026-02-28" });
  assert.deepEqual(periodoFalado("11/2026", H), { de: "2026-11-01", ate: "2026-11-30" });
  assert.deepEqual(periodoFalado("últimos 7 dias", H), { de: "2026-12-13", ate: H });
  assert.deepEqual(periodoFalado("de 01/12 a 15/12", H), { de: "2026-12-01", ate: "2026-12-15" });
  assert.deepEqual(periodoFalado("de 1 a 15", H), { de: "2026-12-01", ate: "2026-12-15" });
  assert.deepEqual(periodoFalado("entre 3 e 10 de dezembro", H), { de: "2026-12-03", ate: "2026-12-10" });
  assert.equal(mesFalado("mês passado", H), "2026-11");
  assert.equal(mesFalado("2026-10", H), "2026-10");
  assert.equal(mesFalado("", H), null);
});

test("horários falados", () => {
  assert.equal(horaFalada("9h"), "09:00");
  assert.equal(horaFalada("9 h"), "09:00");
  assert.equal(horaFalada("9h30"), "09:30");
  assert.equal(horaFalada("09:15"), "09:15");
  assert.equal(horaFalada("14hrs"), "14:00");
  assert.equal(horaFalada("às 10"), "10:00");
  assert.equal(horaFalada("nove e meia"), "09:30");
  assert.equal(horaFalada("9 e meia"), "09:30");
  assert.equal(horaFalada("dez e quinze"), "10:15");
  assert.equal(horaFalada("duas da tarde"), "14:00");
  assert.equal(horaFalada("2 da tarde"), "14:00");
  assert.equal(horaFalada("meio-dia"), "12:00");
  assert.equal(horaFalada("nove horas"), "09:00");
  assert.equal(horaFalada("de manhã"), "manha");
  assert.equal(horaFalada("cedo"), "manha");
  assert.equal(horaFalada("à tarde"), "tarde");
  assert.equal(horaFalada("Manhã"), "manha");
  assert.equal(horaFalada("25h"), null);
  assert.equal(horaFalada(""), null);
});

test("horário no formato do banco (acompanhada x período)", () => {
  assert.deepEqual(horarioAgendamento("SAIDA", false, "nove e meia"), { acompanhada: true, hora: "09:30", rotulo: "às 09:30" });
  assert.equal(horarioAgendamento("SAIDA", false, "de manhã").erro?.startsWith("Vistoria de saída é sempre acompanhada"), true);
  assert.match(horarioAgendamento("ENTRADA", true, "9h20").erro ?? "", /15 em 15/);
  assert.deepEqual(horarioAgendamento("ENTRADA", false, "9h"), { acompanhada: false, hora: "manha", rotulo: "no período da manhã" });
  assert.deepEqual(horarioAgendamento("ENTRADA", false, "à tarde"), { acompanhada: false, hora: "tarde", rotulo: "no período da tarde" });
  assert.deepEqual(horarioAgendamento("ENTRADA", "sim", "14:00"), { acompanhada: true, hora: "14:00", rotulo: "às 14:00" });
  assert.match(horarioAgendamento("ENTRADA", false, "").erro ?? "", /período/);
});

test("mobília, chaves, tipo de vistoria, tipo de imóvel, sim/não, metragem, garantia", () => {
  assert.equal(mobiliaCodigo("mobiliado"), "mobiliado");
  assert.equal(mobiliaCodigo("Semi mobiliado"), "semi");
  assert.equal(mobiliaCodigo("semi-mobiliado"), "semi");
  assert.equal(mobiliaCodigo("parcialmente mobiliado"), "semi");
  assert.equal(mobiliaCodigo("vazio"), "sem");
  assert.equal(mobiliaCodigo("não mobiliado"), "sem");
  assert.equal(mobiliaCodigo("sem móveis"), "sem");
  assert.equal(mobiliaCodigo("com móveis"), "mobiliado");
  assert.equal(mobiliaCodigo(""), "");
  assert.equal(mobiliaCodigo("talvez"), null);
  assert.equal(chavesCodigo("na portaria"), "portaria");
  assert.equal(chavesCodigo("com o locatário"), "inquilino");
  assert.equal(chavesCodigo("com o inquilino"), "inquilino");
  assert.equal(chavesCodigo("na imobiliária"), "imobiliaria");
  assert.equal(chavesCodigo("com o zelador"), "condominio");
  assert.equal(chavesCodigo("no cofre"), "cofre");
  assert.equal(chavesCodigo("com o proprietário"), "outro");
  assert.equal(chavesCodigo("xyz"), null);
  assert.equal(tipoVistoria("saída"), "SAIDA");
  assert.equal(tipoVistoria("Entrada"), "ENTRADA");
  assert.equal(tipoVistoria("revistoria"), "REVISTORIA");
  assert.equal(tipoVistoria("re-vistoria"), "REVISTORIA");
  assert.equal(tipoVistoria("constatação"), "CONSTATACAO");
  assert.equal(tipoVistoria("desocupação"), "SAIDA");
  assert.equal(tipoVistoria("outra coisa"), null);
  assert.equal(tipoImovel("apto"), "apartamento");
  assert.equal(tipoImovel("Apartamento"), "apartamento");
  assert.equal(tipoImovel("sobrado"), "sobrado");
  assert.equal(tipoImovel("sala comercial"), "comercial");
  assert.equal(tipoImovel("casa térrea"), "casa");
  assert.equal(tipoImovel("lote"), "terreno");
  assert.equal(simNao("tem"), true);
  assert.equal(simNao("não tem"), false);
  assert.equal(simNao("sim"), true);
  assert.equal(metragem("75 m²"), 75);
  assert.equal(metragem("75,5"), 75.5);
  assert.equal(metragem("1.200 m2"), 1200);
  assert.equal(metragem("muito"), null);
  assert.equal(garantiaCodigo("seguro fiança"), "fianca");
  assert.equal(garantiaCodigo("Cred Pago"), "credpago");
  assert.equal(garantiaCodigo("título de capitalização"), "titulo");
  assert.equal(garantiaCodigo("sem garantia"), "sem");
  assert.equal(garantiaCodigo("bitcoin"), null);
});

test("códigos de vistoria falados", () => {
  assert.deepEqual(codigosDoTexto("REVIST-2026-00489", H), ["REVIST-2026-00489"]);
  assert.deepEqual(codigosDoTexto("status da revist-2026-00489?", H), ["REVIST-2026-00489"]);
  assert.deepEqual(codigosDoTexto("revist 489", H), ["REVIST-2026-00489", "REVIST-2025-00489"]);
  assert.deepEqual(codigosDoTexto("código 00489", H), ["REVIST-2026-00489", "REVIST-2025-00489"]);
  assert.deepEqual(codigosDoTexto("revist 2025 12", H), ["REVIST-2025-00012"]);
  assert.deepEqual(codigosDoTexto("rua das flores 489", H), []);
});

test("nomes aproximados (vistoriador, imobiliária)", () => {
  const vs = [{ nome: "João Pereira" }, { nome: "Joana Lima" }, { nome: "Márcio Souza" }, { nome: "Marcia Alves" }];
  assert.equal(nomesParecidos("joao", vs, (v) => v.nome).unico?.nome, "João Pereira");
  assert.equal(nomesParecidos("marcio", vs, (v) => v.nome).unico?.nome, "Márcio Souza");
  assert.equal(nomesParecidos("Marcio Sousa", vs, (v) => v.nome).unico?.nome, "Márcio Souza"); // erro de digitação
  assert.equal(nomesParecidos("jo", vs, (v) => v.nome).unico, undefined); // ambíguo
  assert.equal(nomesParecidos("jo", vs, (v) => v.nome).candidatos.length, 2);
  assert.equal(nomesParecidos("zé", vs, (v) => v.nome).candidatos.length, 0);
  const ims = [{ nome: "Lopes Imóveis" }, { nome: "Imobiliária Central" }, { nome: "Central Park Imóveis" }];
  assert.equal(nomesParecidos("lopes", ims, (i) => i.nome).unico?.nome, "Lopes Imóveis");
  assert.equal(nomesParecidos("imobiliaria central", ims, (i) => i.nome).unico?.nome, "Imobiliária Central");
});

test("busca por palavras sem acento e número exato", () => {
  const ps = palavrasBusca("status da vistoria da Rua São João, 10");
  assert.deepEqual(ps, ["sao", "joao", "10"]);
  assert.equal(combina(ps, "Rua São João, 10 - Centro"), true);
  assert.equal(combina(ps, "Rua São João, 105 - Centro"), false);
  assert.equal(combina(palavrasBusca("a do Fulano Silva"), "Locatário: Fulano da Silva"), true);
});

test("montagem das consultas (lotes e filtros)", () => {
  const ids = Array.from({ length: 513 }, (_, i) => `rv-${i}`);
  const c = caminhosPorIds("app_vistorias", "agenda_id,status", "agenda_id", ids, "situacao=neq.anulada");
  assert.equal(c.length, 6);
  assert.ok(c.every((x) => x.length < 3000));
  assert.ok(c[0].startsWith('app_vistorias?select=agenda_id,status&agenda_id=in.("rv-0","rv-1"'));
  assert.ok(c[0].endsWith("&situacao=neq.anulada&limit=1000"));
  assert.equal(caminhosPorIds("t", "a", "b", ["x", "x", ""]).length, 1);
  assert.ok(!caminhosPorIds("t", "a", "id", ["5c3e0f1a-0000-4000-8000-000000000001"], "", false)[0].includes('"'));
  assert.equal(termo("Rua (São) João, 10"), encodeURIComponent("*Rua*São*João*10*"));
  assert.equal(horaDe("2026-12-21T09:30"), "09:30");
  assert.equal(horaDe("Manhã"), "manhã");
  assert.equal(horaDe("Tarde"), "tarde");
  assert.equal(horaDe(null), "sem hora");
  assert.equal(livresDe([]), "08:00 às 16:00");
  assert.equal(livresDe(["10:00"]), "08:00 às 08:30, 11:30 às 16:00");
  assert.equal(livresDe(["08:00", "09:30", "11:00", "12:30", "14:00", "15:30"]), "nenhum");
});

test("memória da conversa", () => {
  const vid = "5c3e0f1a-1234-4abc-8def-000000000001";
  const m = capturar({}, "buscar_vistoria", { texto: "rua x 10" }, `- vistoria_id ${vid} | Rua X, 10 - Centro, Cidade | saida | finalizada no app | data 18/12/2026 | código REVIST-2026-00489 | revisão: LIBERADA`);
  assert.equal(m.vistoria_id, vid);
  assert.equal(m.codigo, "REVIST-2026-00489");
  assert.equal(m.endereco, "Rua X, 10 - Centro, Cidade");
  const m2 = capturar(m, "vistorias_do_dia", { dia: "ontem" }, "2026-12-18 | Filtro: vistoriador João Pereira: 5 agendadas; feitas 4");
  assert.equal(m2.dia, "2026-12-18");
  assert.equal(m2.vistoriador, "João Pereira");
  assert.equal(m2.vistoria_id, vid); // o que já estava continua
  const m3 = capturar(m2, "buscar_vistoria", { texto: "zzz" }, "Nenhuma vistoria nem agendamento encontrado");
  assert.deepEqual(m3, m2); // busca vazia não apaga o contexto
  const m4 = capturar({}, "buscar_agendamento", {}, "- agenda_id rv-abc123def | 21/12/2026 09:30 | ENTRADA | Rua Y, 20, Cidade | Imob | vistoriador a definir");
  assert.equal(m4.agenda_id, "rv-abc123def");
  assert.equal(m4.endereco, "Rua Y, 20, Cidade");
  // o que vem do navegador é conferido campo a campo
  assert.deepEqual(limparMemoria({ vistoria_id: "x' or 1=1", codigo: "REVIST-2026-00489", endereco: "Rua A, 1 fulano@x.com 123.456.789-00", extra: "y", dia: "amanhã" }), { codigo: "REVIST-2026-00489", endereco: "Rua A, 1" });
  assert.deepEqual(limparMemoria(null), {});
  assert.deepEqual(limparMemoria([1, 2]), {});
  assert.match(memoriaTexto(m2), /vistoria_id .* \| código REVIST-2026-00489 \| endereço Rua X, 10/);
  assert.equal(memoriaTexto({}), "");
});
