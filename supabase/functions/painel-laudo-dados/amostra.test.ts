import assert from "node:assert/strict";
import { semDadoNoTexto, semIdentificacao } from "./amostra.ts";

const SEGREDOS = ["Maria Locadora", "José Locatário", "Imob Real", "Rua Verdadeira", "vist@renova.com", "REVIST-2026-00999", "12345678", "-23.5", "token-do-cliente", "123.456.789-09", "Revisor Tal"];
const foto = (id: string, item_id: string, extra = {}) => ({ id, item_id, midia: "foto", storage_path: `v/${id}.jpg`, vistoriador_email: "vist@renova.com", latitude: -23.5, ...extra });
const snap = () => ({
  versao: 1,
  vistoria: { id: "v", tipo: "saida", endereco: "Rua Verdadeira, 10", solicitante: "Imob Real", vistoriador: "vist@renova.com", latitude: -23.5, metragem: "100", codigo_rv: "REVIST-2026-00999" },
  ambientes: [{ id: "a1", nome: "Sala", segredo: "Imob Real" }, { id: "a2", nome: "Fachada" }],
  itens: [{ id: "i1", ambiente_id: "a1", nome: "Paredes", descricao: "Furo. Ligar (15) 99999-8888 ou vist@renova.com", copiloto: "Maria Locadora" },
    { id: "i2", ambiente_id: "a2", nome: "Portão", descricao: "Bom" }, { id: "i3", ambiente_id: "a1", nome: "Numeração", descricao: "Bom" }],
  medidores: [{ tipo: "agua", numero: "12345678", leitura: "12345678", nao_possui: 0 }],
  fotos: [foto("f1", "i1"), foto("f2", "i2"), foto("f3", "i3"), foto("f4", "medidor:v:agua"), foto("f5", "i1", { midia: "video", storage_path: "v/f5.mp4" }), foto("f6", "i1")],
});
const dados = () => {
  const s = snap();
  const fs = s.fotos.map((f) => ({ id: f.id, item_id: f.item_id, storage_path: f.storage_path }));
  return {
    linha: { id: "v", tipo: "saida", agenda_id: "g", vistoriador_email: "vist@renova.com", snapshot: s }, revisao: { situacao: "liberada", revisor_email: "vist@renova.com", revisor_nome: "Revisor Tal", codigo_rv: "REVIST-2026-00999" },
    correcoes: [{ item_id: "i1", texto_corrigido: "Furo na parede", por: "vist@renova.com", decidido_por: "Revisor Tal", situacao: "aceita" }], fotos: fs, codigo_rv: "REVIST-2026-00999",
    imobiliaria: { nome: "Imob Real" }, nomes: { "vist@renova.com": "Revisor Tal" }, partes: [{ nome: "Maria Locadora", cpf: "123.456.789-09" }, { nome: "José Locatário" }],
    entrada: { snapshot: snap(), codigo_rv: "REVIST-2026-00999", fotos_servidor: fs, correcoes: [], contestacao: [{ texto: "José Locatário" }] },
    agendamento: { endereco: "Rua Verdadeira, 10" }, contestacao: [{ texto: "José Locatário" }], vistoriadores: ["vist@renova.com"], rescisao: { numero: "REVIST-2026-00999" },
    links_tokens: { externo: "token-do-cliente" }, links: { externo: "https://p/l/token-do-cliente" }, personalizacao: { nome_exibicao: "Imob Real" },
    ultimo_pdf: { url: "https://x/Imob Real" }, logo_url: "https://x/Imob Real", campo_novo: "Maria Locadora",
    urls_fotos: Object.fromEntries(fs.flatMap((f) => [[f.storage_path, "u-" + f.id], [f.storage_path.replace(/\.\w+$/, ".mini.jpg"), "m-" + f.id]])),
  };
};
const AM = { id: "am", token: "t".repeat(40), codigo: "AMOSTRA-03", descricao: "Casa · Capivari/SP", fotos_fora: ["f6"] };

Deno.test("nenhum dado de cliente sai na amostra", () => {
  const txt = JSON.stringify(semIdentificacao(dados(), AM, "https://p"));
  for (const s of SEGREDOS) assert.ok(!txt.includes(s), `vazou: ${s}`);
  assert.ok(!txt.includes("99999-8888"));
});
Deno.test("o conteúdo técnico fica e o link é o da amostra", () => {
  const d = semIdentificacao(dados(), AM, "https://p");
  assert.equal(d.linha.snapshot.itens.length, 3);
  assert.equal(d.correcoes[0].texto_corrigido, "Furo na parede");
  assert.equal(d.linha.snapshot.vistoria.endereco, "Casa · Capivari/SP");
  assert.deepEqual(d.links, { externo: `https://p/amostra/${AM.token}` });
});
Deno.test("fotos: saem fachada, numeração, medidor, vídeo e as escolhidas à mão, inclusive o endereço delas", () => {
  const d = semIdentificacao(dados(), AM, "https://p");
  assert.deepEqual(d.fotos.map((f: { id: string }) => f.id), ["f1"]);
  assert.deepEqual(d.linha.snapshot.fotos.map((f: { id: string }) => f.id), ["f1"]);
  assert.deepEqual(d.entrada.fotos_servidor.map((f: { id: string }) => f.id), ["f1"]);
  assert.deepEqual(Object.keys(d.urls_fotos).sort(), ["v/f1.jpg", "v/f1.mini.jpg"]);
});
Deno.test("texto livre", () => {
  assert.equal(semDadoNoTexto("CPF 123.456.789-09, modelo 7411749507"), "CPF ***, modelo 7411749507");
});
