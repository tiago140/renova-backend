// entrada-agenda — lê no servidor o PDF da vistoria de ENTRADA ligado a um agendamento de saída (anexado na rescisão)
// e deixa a leitura pronta para o app do vistoriador ("Montar pelo PDF") — Tiago 06/11/2026.
//
// Publicar com verificação de JWT LIGADA (padrão), junto com a pasta _compartilhado:
//   supabase functions deploy entrada-agenda --project-ref xzpgufkdhtsyfiljvosi
//
// POST {agenda_id | rescisao_id, forcar?, path?} com o JWT de quem agendou (gestor da Renova ou a imobiliária do agendamento).
//   path: PDF anexado direto no agendamento ("Incluir vistoria inicial", Tiago 08/11/2026), sempre em agenda/<agenda_id>/.
//   Revistoria: o PDF é o da SAÍDA (a revistoria nasce só com os apontamentos); a rescisão não recebe a leitura.
//   200 {ok: true, laudo_lido_id, ambientes, itens, confianca, endereco_lido, aviso_endereco?}
//   200 {ok: true, sem_pdf: true}          — a rescisão ainda não tem o PDF da entrada (o painel mostra o lembrete)
//   200 {ok: true, ja_lido: true}          — o mesmo PDF já foi lido (forcar: true lê de novo)
//   200 {ok: true, terceiros: true, selo: "terceiros", ambientes: 0, itens: 0, aviso_endereco?} — PDF que não é do layout
//     padrão: fica guardado para abrir no app, sem montagem e sem IA (ajuste laudo_terceiros_ia liga a montagem por IA)
// Selo em portal_agenda.entrada_pdf_selo: renova (layout padrão, qualquer imobiliária na capa) | terceiros.
// Quem pode e qual PDF: rv_entrada_agenda_pdf (no banco). O PDF fica onde está (bucket rescisoes); a leitura vai para
// app_laudos_lidos e o id para portal_agenda.entrada_laudo_lido. Custo da IA em rv_ia_custos (origem "painel").
import { createClient } from "npm:@supabase/supabase-js@2";
import { chaveIa, ehFalha } from "../_compartilhado/anthropic.ts";
import { executarLeitura, type Laudo, validarEntradaLaudo } from "../_compartilhado/laudo.ts";
import { lerPdfPadrao, montaTerceirosComIa } from "../_compartilhado/leitor_pdf.ts";
import { enderecoConfere } from "./endereco.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (status: number, corpo: unknown) =>
  new Response(JSON.stringify(corpo), { status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });

const URL_SB = Deno.env.get("SUPABASE_URL")!;
const admin = createClient(URL_SB, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false, autoRefreshToken: false } });

const b64 = (u: Uint8Array) => {
  let s = "";
  for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode(...u.subarray(i, i + 0x8000));
  return btoa(s);
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json(405, { erro: "Use POST." });
  // Nova tentativa automática (cron a cada 10 min): um PDF pendente por chamada.
  const bruto = await req.clone().json().catch(() => ({})) as { cron?: string };
  if (bruto.cron) {
    const { data: ok } = await admin.rpc("rv_cron_confere", { p_nome: "devolucao_cron", p_valor: String(bruto.cron) });
    if (ok !== true) return json(403, { erro: "Sem permissão." });
    const { data: pend, error: ep } = await admin.rpc("rv_entrada_leitura_pendente");
    if (ep) { console.error("entrada-agenda: pendente", ep.message); return json(500, { erro: ep.message }); }
    const pd = (Array.isArray(pend) ? pend[0] : pend) as { agenda_id: string; path: string; imovel: string | null; tipo: string | null; dono: string } | null;
    if (!pd?.agenda_id) return json(200, { ok: true, nada: true });
    const revC = String(pd.tipo ?? "").toUpperCase().startsWith("REV");
    return await lerEGuardar({ path: pd.path, nome: pd.path.split("/").pop()?.replace(/^\d+-/, "") ?? "vistoria.pdf", imovel: pd.imovel },
      pd.agenda_id, "", revC, revC ? "saída" : "entrada", pd.dono);
  }
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  const { data: u } = await admin.auth.getUser(token);
  const email = (u?.user?.email ?? "").toLowerCase();
  if (!email) return json(401, { erro: "Entre de novo no painel." });

  let corpo: { agenda_id?: string; rescisao_id?: string; forcar?: boolean; path?: string; so_conferir?: boolean };
  try {
    corpo = await req.json();
  } catch {
    return json(400, { erro: "Corpo inválido." });
  }
  let agendaId = String(corpo.agenda_id ?? "").trim();
  const rescisaoId = String(corpo.rescisao_id ?? "").trim();
  if (!agendaId && !rescisaoId) return json(400, { erro: "Falta agenda_id ou rescisao_id." });

  // Quem pode e qual PDF: o banco decide com o JWT de quem chamou.
  const doUsuario = createClient(URL_SB, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false, autoRefreshToken: false },
  });
  // Rescisão (PDF anexado antes de agendar: serve o checklist de devolução do inquilino) ou agendamento da saída.
  const { data: info, error: e1 } = rescisaoId
    ? await doUsuario.rpc("rv_entrada_rescisao_pdf", { p_rescisao: rescisaoId })
    : await doUsuario.rpc("rv_entrada_agenda_pdf", { p_agenda: agendaId });
  if (e1) return json(e1.code === "42501" ? 403 : 400, { erro: e1.message });
  const i = info as { path: string | null; nome: string | null; imovel: string | null; ja_lido: boolean; agenda_id?: string | null; tipo?: string };
  if (rescisaoId && i?.agenda_id) agendaId = i.agenda_id;
  // PDF anexado agora no agendamento: só vale dentro da pasta do próprio agendamento.
  const anexado = String(corpo.path ?? "").trim();
  if (anexado) {
    if (!agendaId || !anexado.startsWith(`agenda/${agendaId}/`) || anexado.includes("..")) return json(400, { erro: "Arquivo fora da pasta do agendamento." });
    i.path = anexado;
    i.nome = anexado.split("/").pop()?.replace(/^\d+-/, "") ?? "vistoria.pdf";
    i.ja_lido = false;
  }
  const rev = String(i?.tipo ?? "").toUpperCase().startsWith("REV");
  const nomeTipo = rev ? "saída" : "entrada";
  // Revistoria com a saída da Renova já ligada (origem_id): o app monta pela vistoria original, sem ler PDF.
  if (rev && !anexado && /^[0-9a-f-]{36}$/i.test(String((info as { origem_id?: string | null }).origem_id ?? ""))) {
    return json(200, { ok: true, origem_sistema: true });
  }
  if (!i?.path) return json(200, { ok: true, sem_pdf: true });
  if (i.ja_lido && !corpo.forcar) return json(200, { ok: true, ja_lido: true });
  // O link do PDF já vale para o app ("Abrir o PDF"), mesmo que a leitura abaixo falhe.
  // so_conferir (Importar entrada, Tiago 14/12/2026): lê o PDF só para bater o endereço, sem anexar nem guardar nada.
  const soConferir = corpo.so_conferir === true;
  if (agendaId && !soConferir) await admin.from("portal_agenda").update({ entrada_pdf_path: i.path }).eq("id", agendaId);

  return await lerEGuardar({ path: i.path, nome: i.nome, imovel: i.imovel }, agendaId, rescisaoId, rev, nomeTipo, u!.user!.id, soConferir);
});

/** Lê o PDF e guarda a leitura no agendamento (e na rescisão, se for entrada). Usado pelo painel e pela nova tentativa
 *  automática (cron, Tiago 05/12/2026: PDF anexado cuja leitura falhou ou passou do tempo é lido de novo, até 3 vezes). */
async function lerEGuardar(i: { path: string; nome: string | null; imovel: string | null }, agendaId: string, rescisaoId: string,
  rev: boolean, nomeTipo: string, criadoPor: string, soConferir = false) {
  const { data: arq, error: e2 } = await admin.storage.from("rescisoes").download(i.path);
  if (e2 || !arq) return json(404, { erro: `Não achei o PDF da ${nomeTipo} no armazenamento.` });
  const bytes = new Uint8Array(await arq.arrayBuffer());
  if (bytes.byteLength > 30 * 1024 * 1024) return json(413, { erro: "PDF maior que 30 MB." });

  // Laudo no layout padrão da Renova (qualquer imobiliária na capa): leitor fixo, sem IA e sem custo.
  const padrao = await lerPdfPadrao(bytes);
  const selo = padrao.ok || padrao.reconhecido ? "renova" : "terceiros";
  if (selo === "terceiros" && !(await montaTerceirosComIa())) {
    const bate = enderecoConfere(padrao.texto, i.imovel ?? "");
    const aviso = bate ? {} : { aviso_endereco: `Não achei o endereço do agendamento ("${i.imovel}") no PDF. Confira se é o laudo certo.` };
    if (soConferir) {
      return json(200, { ok: true, conferencia: true, terceiros: true, confere: bate, endereco_lido: "", endereco_agenda: i.imovel ?? "", tipo: "outro", ...aviso });
    }
    // Sem a leitura de um PDF anterior: o app não pode montar pelo laudo que foi trocado.
    if (agendaId) {
      const { error } = await admin.from("portal_agenda").update({ entrada_laudo_lido: null, entrada_pdf_path: i.path, entrada_pdf_selo: selo }).eq("id", agendaId);
      if (error) { console.error("entrada-agenda: selo terceiros", error.message); return json(500, { erro: "Não foi possível guardar o PDF no agendamento." }); }
    }
    return json(200, { ok: true, terceiros: true, selo, ambientes: 0, itens: 0, ...aviso });
  }
  let l: Laudo;
  if (padrao.ok) l = padrao.laudo;
  else {
    console.log("entrada-agenda: leitura por IA,", padrao.reconhecido ? "layout padrão incompleto:" : "outro layout:", padrao.motivo);
    const r = await lerComIa(bytes, i.nome, nomeTipo);
    if (r instanceof Response) return r;
    l = r;
  }

  // Só conferir (Importar entrada): devolve o endereço lido e se bate com o do agendamento, sem guardar a leitura.
  if (soConferir) {
    const bate = enderecoConfere(l.endereco, i.imovel ?? "");
    return json(200, {
      ok: true, conferencia: true, confere: bate, endereco_lido: l.endereco, endereco_agenda: i.imovel ?? "", tipo: l.tipo,
      ...(bate ? {} : { aviso_endereco: `O endereço do PDF ("${l.endereco}") parece diferente do agendamento ("${i.imovel}"). Confira se é a entrada certa.` }),
    });
  }

  const { data: lido, error: e3 } = await admin.from("app_laudos_lidos").insert({
    criado_por: criadoPor, nome_arquivo: i.nome ?? "entrada.pdf", tipo: l.tipo, endereco: l.endereco,
    codigo_imovel: l.codigoImovel, data_laudo: l.data, dados: l, confianca: l.confianca,
  }).select("id").single();
  if (e3 || !lido) { console.error("entrada-agenda: não guardou a leitura", e3?.message); return json(500, { erro: "Leu, mas não conseguiu guardar a leitura." }); }
  if (agendaId) await admin.from("portal_agenda").update({ entrada_laudo_lido: lido.id, entrada_pdf_path: i.path, entrada_pdf_selo: selo }).eq("id", agendaId);
  // A mesma leitura serve o checklist de devolução do inquilino (link da rescisão) — só a da entrada.
  if (!rev) {
    if (rescisaoId) await admin.from("portal_rescisoes").update({ entrada_laudo_lido: lido.id }).eq("id", rescisaoId);
    else await admin.from("portal_rescisoes").update({ entrada_laudo_lido: lido.id }).eq("agenda_id", agendaId);
  }

  const itens = l.ambientes.reduce((t, a) => t + a.itens.length, 0);
  const confere = enderecoConfere(l.endereco, i.imovel ?? "");
  return json(200, {
    ok: true, laudo_lido_id: lido.id, ambientes: l.ambientes.length, itens, confianca: l.confianca, tipo: l.tipo,
    endereco_lido: l.endereco, selo,
    ...(confere ? {} : { aviso_endereco: `O endereço do PDF ("${l.endereco}") parece diferente do agendamento ("${i.imovel}"). Confira se é a entrada certa.` }),
    ...(rev
      ? (l.tipo !== "saida" && l.tipo !== "outro" ? { aviso_tipo: `O PDF parece ser de ${l.tipo}, não de saída.` } : {})
      : (l.tipo !== "entrada" && l.tipo !== "constatacao" && l.tipo !== "outro" ? { aviso_tipo: `O PDF parece ser de ${l.tipo}, não de entrada.` } : {})),
  });
}

/** Leitura por IA (laudo fora do layout padrão). */
async function lerComIa(bytes: Uint8Array, nome: string | null, nomeTipo: string): Promise<Laudo | Response> {
  // PDF acima de ~11 MB (o limite da leitura é ~15 MB em base64): a Nova lê só o TEXTO do laudo, sem as fotos
  // (Tiago, 05/12/2026: laudos de entrada com fotos embutidas passavam do limite e ficavam sem leitura).
  let corpoLeitura: Record<string, unknown> = { pdfBase64: b64(bytes), nomeArquivo: nome ?? "entrada.pdf" };
  if (bytes.byteLength > 11 * 1024 * 1024) {
    try {
      const { extractText, getDocumentProxy } = await import("npm:unpdf@0.12.1");
      const doc = await getDocumentProxy(bytes);
      const { text } = await extractText(doc, { mergePages: true });
      const t = String(Array.isArray(text) ? text.join("\n") : text ?? "").replace(/[ \t]+/g, " ").trim();
      if (t.length < 200) return json(422, { erro: `O PDF da ${nomeTipo} é grande demais e não tem texto para ler (parece ser só imagem).` });
      corpoLeitura = { texto: t.slice(0, 180_000), nomeArquivo: nome ?? "entrada.pdf" };
    } catch (e) {
      console.error("entrada-agenda: texto do PDF grande", e instanceof Error ? e.message : e);
      return json(413, { erro: `O PDF da ${nomeTipo} passa do limite de leitura e não deu para tirar o texto dele.` });
    }
  }
  const entrada = validarEntradaLaudo(corpoLeitura);
  if (ehFalha(entrada)) return json(entrada.status, { erro: entrada.mensagem });
  const ia = await chaveIa();
  if (!ia) return json(500, { erro: "Servidor sem a chave da IA." });
  const r = await executarLeitura(ia, entrada, { origem: "painel" });
  if (ehFalha(r)) return json(r.status, { erro: r.mensagem });
  return r.laudo;
}
