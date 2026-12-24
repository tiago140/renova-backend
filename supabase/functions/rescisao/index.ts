// rescisao: acesso do inquilino e do proprietário à esteira da rescisão (link + CPF), envio de mensagens,
// evidências e reclamações, pedido de orçamento de reparo na Fixin, e ações da equipe/imobiliária (orçamento Fixin, status).
import { createClient } from "npm:@supabase/supabase-js@2";
import { fetchIa } from "../_compartilhado/anthropic.ts"; // chave sem workspace: o servidor resolve sozinho (25/11/2026)
import { registrarChamada } from "../_compartilhado/custos.ts";
import JSZip from "npm:jszip@3.10.1";
import { mfaOk } from "../_compartilhado/mfa.ts";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const URL_SB = Deno.env.get("SUPABASE_URL")!;
const db = createClient(URL_SB, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const FIXIN = "https://nizpjlxgxrrmakoxdlkb.supabase.co/functions/v1/renova-garantia";
const dig = (s: unknown) => String(s ?? "").replace(/\D/g, "");
const TIPOS_PUB = ["mensagem", "evidencia", "reclamacao", "lgpd"];
const masc = (cpf: string) => { const d = dig(cpf); return d.length === 11 ? `***.${d.slice(3, 6)}.${d.slice(6, 9)}-**` : ""; };

async function assinar(paths: string[]) {
  const ps = (paths || []).filter(Boolean); if (!ps.length) return {} as Record<string, string>;
  const { data } = await db.storage.from("rescisoes").createSignedUrls(ps, 60 * 60 * 6);
  const out: Record<string, string> = {}; (data || []).forEach((x: any) => { if (x.signedUrl && x.path) out[x.path] = x.signedUrl; });
  return out;
}
// registra quem abriu (no máximo 1 registro a cada 6 horas por pessoa), para a Renova saber quem viu o quê e por quê
async function registrarAcesso(rid: string, tipo: string, nome: string, como: string) {
  const desde = new Date(Date.now() - 6 * 3600e3).toISOString();
  const { count } = await db.from("portal_rescisao_eventos").select("id", { count: "exact", head: true }).eq("rescisao_id", rid).eq("tipo", "acesso").eq("autor_tipo", tipo).gte("criado_em", desde);
  if (!count) await db.from("portal_rescisao_eventos").insert({ rescisao_id: rid, tipo: "acesso", autor_tipo: tipo, autor_nome: nome, texto: `Abriu o acompanhamento (${como})`, interno: true });
}
const PARA_OK = ["renova", "imobiliaria", "inquilino", "locador", "vistoriador", "corretora"];
async function avaliar(rid: string, de: string, deNome: string, notas: any[]) {
  const rows = (Array.isArray(notas) ? notas : []).filter((n: any) => PARA_OK.includes(n.para) && n.para !== de && Number.isFinite(+n.nota) && +n.nota >= 0 && +n.nota <= 10)
    .map((n: any) => ({ rescisao_id: rid, de_tipo: de, de_nome: deNome, para_tipo: n.para, nota: Math.round(+n.nota), comentario: String(n.comentario || "").slice(0, 1000) || null, criado_em: new Date().toISOString() }));
  if (!rows.length) throw Object.assign(new Error("Dê uma nota de 0 a 10."), { st: 400 });
  const { error } = await db.from("portal_avaliacoes").upsert(rows, { onConflict: "rescisao_id,de_tipo,para_tipo" }); if (error) throw error;
  return rows.length;
}
// PDFs do processo para a IA ler (até 5 arquivos, 20 MB no total)
const CAT_LB: Record<string, string> = { contrato: "Contrato de locação", vist_entrada: "Vistoria de entrada", vist_saida: "Vistoria de saída", constatacao: "Constatação", contestacao: "Contestação", comprovante: "Comprovante", apolice: "Apólice", orcamento: "Orçamento", comparativo: "Comparativo entrada × saída", termo: "Termo de entrega das chaves", outro: "Outro" };
async function pdfsDe(r: any, cats: string[], max = 5) {
  const { data: docs } = await db.from("portal_resc_docs").select("categoria,nome,path,tipo,bytes").eq("rescisao_id", r.id).order("criado_em");
  const lista = (docs || []).filter((d: any) => /pdf/i.test(d.tipo || d.nome || "") && cats.includes(d.categoria)).sort((a: any, b: any) => cats.indexOf(a.categoria) - cats.indexOf(b.categoria));
  if (r.laudo_path && !lista.some((d: any) => d.categoria === "vist_saida")) lista.unshift({ categoria: "vist_saida", nome: "Laudo de saída", path: r.laudo_path, tipo: "application/pdf" });
  const out: any[] = []; let tot = 0;
  for (const d of lista) {
    if (out.length >= max) break;
    const { data: arq } = await db.storage.from("rescisoes").download(d.path); if (!arq) continue;
    const buf = await arq.arrayBuffer(); if (tot + buf.byteLength > 20 * 1024 * 1024) continue; tot += buf.byteLength;
    out.push({ type: "text", text: `Documento: ${CAT_LB[d.categoria] || d.categoria} · ${d.nome}` });
    out.push({ type: "document", source: { type: "base64", media_type: "application/pdf", data: b64(buf) } });
  }
  return { blocos: out, lidos: out.length / 2, todos: (docs || []).map((d: any) => ({ categoria: CAT_LB[d.categoria] || d.categoria, nome: d.nome })) };
}
function b64(buf: ArrayBuffer) { let s = ""; const u = new Uint8Array(buf); for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode(...u.subarray(i, i + 0x8000)); return btoa(s); }
async function contexto(r: any) {
  const [{ data: evs }, { data: im }, { data: avs }] = await Promise.all([
    db.from("portal_rescisao_eventos").select("tipo,autor_tipo,texto,interno,criado_em,dados").eq("rescisao_id", r.id).neq("tipo", "acesso").order("criado_em").limit(150),
    db.from("portal_imobiliarias").select("nome,cnpj,cidade").eq("id", r.imob_id).maybeSingle(),
    db.from("portal_avaliacoes").select("de_tipo,para_tipo,nota,comentario").eq("rescisao_id", r.id)]);
  return { imobiliaria: im?.nome, numero: r.numero, imovel: r.imovel, cidade: r.cidade, contrato: r.contrato, inquilino: "Inquilino", proprietario: "Proprietário",
    data_aviso: r.data_aviso, prazo_dias: r.prazo_dias, data_limite: r.data_limite, vistoria_em: r.vistoria_em, laudo_liberado: r.laudo_liberado_em, status: r.status, etapas: r.etapas,
    contas: (r.contas || []).map((c: any) => ({ conta: c.nome, status: c.status, inquilino_informou: c.informado || null })), calculo: r.calculo ? { itens: r.calculo.itens, obs: r.calculo.obs, publicado: r.calculo.publicado } : null,
    avaliacoes: avs || [], linha_do_tempo: (evs || []).map((e: any) => ({ em: e.criado_em, tipo: e.tipo, autor: e.autor_tipo, interno: e.interno, texto: semPii(String(e.texto || ""), r).slice(0, 500), fixin: e.dados?.fixin ? { status: e.dados.fixin.status_txt, total: e.dados.fixin.total } : undefined })) };
}
async function claudeDocs(system: string, blocos: any[], max = 4000) {
  const key = (Deno.env.get("CORRECA0_ANTHROPIC_API_KEY") || Deno.env.get("CORRECAO_ANTHROPIC_API_KEY") || Deno.env.get("ANTHROPIC_API_KEY")) || await segredo("anthropic_api_key"); if (!key) throw new Error("IA sem chave configurada.");
  const inicio = Date.now();
  const r = await fetchIa("https://api.anthropic.com/v1/messages", { method: "POST", headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" }, body: JSON.stringify({ model: "claude-sonnet-5-5", max_tokens: max, system, messages: [{ role: "user", content: blocos }] }) });
  const j = await r.json().catch(() => ({})); if (!r.ok) throw new Error("IA: " + (j?.error?.message || r.status));
  await registrarChamada("rescisao_docs", j, inicio);
  const txt = (j.content || []).map((c: any) => c.text || "").join(""); const i = txt.indexOf("{"), f = txt.lastIndexOf("}");
  try { return JSON.parse(txt.slice(i, f + 1)); } catch { return { resumo: txt.slice(0, 3000) }; }
}
async function iaRelatorio(r: any) {
  const ctx = await contexto(r); const p = await pdfsDe(r, ["vist_saida", "vist_entrada", "comparativo", "contestacao", "constatacao", "contrato"], 5);
  const system = `Você é o auditor de qualidade da Renova Vistorias. Leia todo o processo de rescisão (dados, linha do tempo, avaliações e os PDFs anexos) e escreva um relatório para a imobiliária, em português do Brasil, direto e verificável. Não invente nada que não esteja nos dados ou nos documentos.
Responda SOMENTE com JSON: {"titulo":"...","resumo":"4 a 6 frases","nota_geral":0-10,"qualidade":[{"aspecto":"Cumprimento dos prazos|Comunicação com as partes|Vistoria e laudo|Documentação|Cálculo e acerto|Satisfação (avaliações)","nota":0-10,"comentario":"..."}],"fatos":[{"data":"AAAA-MM-DD","texto":"marco do processo"}],"documentos":[{"nome":"...","avaliacao":"o que o documento mostra e se está completo"}],"divergencias":["entre entrada e saída, ou entre partes"],"pendencias":["..."],"recomendacoes":["..."],"conclusao":"..."}`;
  const blocos = [{ type: "text", text: "Dados do processo (JSON):\n" + JSON.stringify(ctx) + "\nDocumentos cadastrados: " + JSON.stringify(p.todos) + `\nPDFs anexados para leitura: ${p.lidos}.` }, ...p.blocos];
  return { ...(await claudeDocs(system, blocos, 5000)), pdfs_lidos: p.lidos, em: new Date().toISOString() };
}
async function iaSinistro(s: any, r: any) {
  const ctx = await contexto(r); const p = await pdfsDe(r, ["vist_saida", "vist_entrada", "comparativo", "contestacao", "apolice", "contrato", "constatacao"], 5);
  const { data: docs } = await db.from("portal_resc_docs").select("categoria,nome").in("id", s.docs?.length ? s.docs : ["00000000-0000-0000-0000-000000000000"]);
  const system = `Você é analista de sinistros de seguro-fiança/garantia locatícia, avaliando para a imobiliária e a corretora um pedido de indenização após a desocupação. Português do Brasil. Use só os dados e os PDFs.
Considere: débitos (aluguéis, encargos, contas, IPTU, condomínio), danos (comparação entrada × saída; desgaste natural não é indenizável), prazos de comunicação, documentação obrigatória (contrato, apólice, vistoria de entrada e de saída assinadas, comprovantes de débito, orçamentos, notificação/contestação do inquilino, termo de entrega das chaves), coerência dos valores.
Responda SOMENTE com JSON: {"risco":"baixo|medio|alto","score":0-100,"resumo":"...","pontos_fortes":["..."],"pontos_fracos":["..."],"documentos_faltando":["..."],"valor_estimado":numero ou null,"itens":[{"item":"...","valor":numero ou null,"indenizavel":"sim|nao|talvez","motivo":"..."}],"recomendacao":"..."}
"risco" é o risco de o sinistro ser NEGADO ou glosado (alto = provável negativa).`;
  const blocos = [{ type: "text", text: "Sinistro: " + JSON.stringify({ apolice: s.apolice, valor_pedido: s.valor_pedido, obs: s.obs, debitos: s.debitos || [], documentos_enviados: docs || [] }) + "\nRescisão (JSON): " + JSON.stringify(ctx) + "\nDocumentos do processo: " + JSON.stringify(p.todos) }, ...p.blocos];
  return { ...(await claudeDocs(system, blocos, 3500)), pdfs_lidos: p.lidos, em: new Date().toISOString() };
}
async function hashHex(t: string) { const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t)); return [...new Uint8Array(h)].map(x => x.toString(16).padStart(2, "0")).join(""); }
async function notificarCorretora(s: any, r: any, assunto: string, texto: string) {
  if (!s.contato_id) return;
  const { data: c } = await db.from("portal_imob_corretoras").select("email,contato_nome,tok").eq("id", s.contato_id).maybeSingle(); if (!c?.email) return;
  const link = `https://portal.renovavistoria.com.br/corretora?t=${c.tok}`;
  await db.from("portal_emails").insert({ para: c.email, assunto, texto: `Olá, ${c.contato_nome}.\n\n${texto}\n\nAcesse o painel (confirme com este e-mail): ${link}\n\nRenova Vistorias`, tab: "corretora", ref: s.id, origem: "sinistro", status: "pendente" });
}

// ZIP único do sinistro, organizado em pastas item a item, com índice
const PASTAS: [string, string][] = [["contrato", "01 Contrato de locação"], ["apolice", "02 Apólice"], ["vist_entrada", "03 Vistoria de entrada"], ["vist_saida", "04 Vistoria de saída"], ["comparativo", "05 Comparativo entrada x saída"], ["termo", "06 Termo de entrega das chaves"], ["constatacao", "07 Constatação"], ["contestacao", "08 Notificação e contestação"], ["orcamento", "09 Orçamentos de reparo"], ["comprovante", "10 Contas de consumo"], ["debito", "11 Débitos"], ["outro", "12 Outros"]];
const limpa = (t: string) => String(t || "").normalize("NFD").replace(/[̀-ͯ]/g, "").replace(/[^\w.\- ]+/g, "_").replace(/\s+/g, " ").trim().slice(0, 90);
const brl = (v: any) => (+v || 0).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const fmtD = (d: any) => d ? String(d).slice(0, 10).split("-").reverse().join("/") : "—";
async function montarZip(s: any, r: any) {
  const [{ data: docs }, { data: im }, { data: evs }] = await Promise.all([
    db.from("portal_resc_docs").select("*").eq("rescisao_id", r.id).order("criado_em"),
    db.from("portal_imobiliarias").select("nome,cnpj").eq("id", r.imob_id).maybeSingle(),
    db.from("portal_rescisao_eventos").select("tipo,autor_tipo,autor_nome,texto,criado_em").eq("rescisao_id", r.id).eq("interno", false).neq("tipo", "acesso").order("criado_em")]);
  const contas = (r.contas || []) as any[], debs = (s.debitos || []) as any[];
  const itens: { pasta: string; nome: string; path: string; rot: string }[] = [];
  const pastaDe = (cat: string) => (PASTAS.find(p => p[0] === cat) || PASTAS[PASTAS.length - 1])[1];
  for (const d of docs || []) {
    let pasta = pastaDe(d.categoria), rot = CAT_LB[d.categoria] || d.categoria;
    if (d.categoria === "comprovante") { const c = contas.find((x: any) => x.id === d.item); pasta += "/" + limpa(c?.nome || d.item || "conta"); rot = "Comprovante · " + (c?.nome || d.item || ""); }
    if (d.categoria === "debito") { const i = debs.findIndex((x: any) => x.id === d.item); const db0 = debs[i]; pasta += "/" + String(i + 1).padStart(2, "0") + " " + limpa(db0?.desc || "débito"); rot = "Comprovante do débito · " + (db0?.desc || ""); }
    itens.push({ pasta, nome: limpa(d.nome), path: d.path, rot });
  }
  if (r.laudo_path && !(docs || []).some((d: any) => d.path === r.laudo_path)) itens.push({ pasta: pastaDe("vist_saida"), nome: "laudo-saida.pdf", path: r.laudo_path, rot: "Vistoria de saída (laudo)" });
  for (const c of contas) if (c.comprovante?.path && !(docs || []).some((d: any) => d.path === c.comprovante.path)) itens.push({ pasta: pastaDe("comprovante") + "/" + limpa(c.nome), nome: limpa(c.comprovante.nome || "comprovante"), path: c.comprovante.path, rot: "Comprovante · " + c.nome + " (enviado pelo inquilino)" });
  const z = new JSZip(); const usados = new Set<string>(); let tot = 0, n = 0; const ok: any[] = [];
  for (const it of itens) {
    const { data: arq } = await db.storage.from("rescisoes").download(it.path); if (!arq) continue;
    const buf = new Uint8Array(await arq.arrayBuffer()); if (tot + buf.byteLength > 180 * 1024 * 1024) continue; tot += buf.byteLength;
    let k = `${it.pasta}/${it.nome}`, i = 1; while (usados.has(k)) k = `${it.pasta}/${i++}-${it.nome}`; usados.add(k);
    z.file(k, buf); n++; ok.push({ ...it, arquivo: k, bytes: buf.byteLength });
  }
  const esc = (t: any) => String(t ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" } as any)[c]);
  const totDeb = debs.reduce((t: number, d: any) => t + (+d.valor || 0), 0);
  const indice = `<!doctype html><meta charset="utf-8"><title>Sinistro ${s.numero}</title><style>body{font:14px/1.5 Arial,sans-serif;color:#182F50;max-width:900px;margin:24px auto;padding:0 16px}h1{margin:0}h2{margin:22px 0 6px;font-size:15px;text-transform:uppercase;letter-spacing:.04em}table{width:100%;border-collapse:collapse}td,th{border-bottom:1px solid #E4E6DF;padding:6px;text-align:left;vertical-align:top}th{background:#182F50;color:#fff}.s{color:#5E6B7E}</style>
<h1>Sinistro nº ${s.numero}</h1><p class="s">${esc(im?.nome)} · CNPJ ${esc(im?.cnpj || "—")} · gerado em ${new Date().toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo" })} pela Renova Vistorias</p>
<h2>Imóvel e partes</h2><table><tr><td>Imóvel</td><td>${esc(r.imovel)} · ${esc(r.cidade || "")}</td></tr><tr><td>Contrato</td><td>${esc(r.contrato || "—")}</td></tr><tr><td>Apólice</td><td>${esc(s.apolice || "—")}</td></tr><tr><td>Inquilino</td><td>${esc(r.inq_nome)}</td></tr><tr><td>Proprietário</td><td>${esc(r.loc_nome || "—")}</td></tr><tr><td>Aviso prévio · prazo final</td><td>${fmtD(r.data_aviso)} · ${fmtD(r.data_limite)}</td></tr><tr><td>Entrega das chaves</td><td>${fmtD(r.data_desocupacao)}</td></tr><tr><td>Vistoria de saída</td><td>${fmtD(r.vistoria_em)}</td></tr></table>
${s.obs ? `<h2>Resumo da imobiliária</h2><p>${esc(s.obs)}</p>` : ""}
<h2>Débitos (${brl(totDeb)})</h2><table><tr><th>#</th><th>Descrição</th><th>Vencimento</th><th>Valor</th></tr>${debs.map((d: any, i: number) => `<tr><td>${i + 1}</td><td>${esc(d.desc)}</td><td>${fmtD(d.venc)}</td><td>${brl(d.valor)}</td></tr>`).join("") || "<tr><td colspan=4>Nenhum débito lançado.</td></tr>"}</table>
${r.calculo?.publicado ? `<h2>Cálculo da rescisão</h2><table>${(r.calculo.itens || []).map((i: any) => `<tr><td>${esc(i.desc)}</td><td>${i.tipo === "credito" ? "− " : ""}${brl(i.valor)}</td></tr>`).join("")}</table>` : ""}
<h2>Contas de consumo</h2><table>${contas.map((c: any) => `<tr><td>${esc(c.nome)}</td><td>${c.status === "ok" ? "quitada (conferida)" : c.status === "nao_aplica" ? "não se aplica" : c.informado ? "informada pelo inquilino" : "pendente"}</td></tr>`).join("")}</table>
${s.risco ? `<h2>Análise de risco (IA)</h2><p><b>${esc(s.risco.risco)}${s.risco.score != null ? " · " + s.risco.score + "/100" : ""}</b> · ${esc(s.risco.resumo || "")}</p>` : ""}
<h2>Arquivos (${ok.length})</h2><table><tr><th>Pasta</th><th>Documento</th><th>Arquivo</th></tr>${ok.map(o => `<tr><td>${esc(o.pasta)}</td><td>${esc(o.rot)}</td><td><a href="${esc(o.arquivo)}">${esc(o.nome)}</a></td></tr>`).join("")}</table>
<h2>Linha do tempo</h2><table>${(evs || []).map((e: any) => `<tr><td class="s">${new Date(e.criado_em).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo" })}</td><td>${esc(e.autor_tipo)}</td><td>${esc(e.texto || "")}</td></tr>`).join("")}</table>`;
  z.file("00 INDICE.html", indice);
  const bin = await z.generateAsync({ type: "uint8array", compression: "DEFLATE", compressionOptions: { level: 3 } });
  const path = `${r.id}/sinistro/sinistro-${s.numero}.zip`;
  const up = await db.storage.from("rescisoes").upload(path, bin, { contentType: "application/zip", upsert: true }); if (up.error) throw up.error;
  const ids = (docs || []).map((d: any) => d.id);
  await db.from("portal_sinistros").update({ zip_path: path, zip_em: new Date().toISOString(), zip_bytes: bin.byteLength, docs: ids, atualizado: new Date().toISOString() }).eq("id", s.id);
  return { path, bytes: bin.byteLength, arquivos: n, docs: ids };
}

// O que o inquilino ou o proprietário envia pelo link também entra nos "Documentos do processo" (categoria Comprovante),
// de onde sai o pacote do sinistro: ninguém precisa baixar e anexar de novo. O arquivo é o mesmo do histórico.
async function guardarNosDocs(rid: string, papel: string, nome: string, anexos: any[], rotulo?: string) {
  if (!anexos?.length) return;
  try {
    const { data: ja } = await db.from("portal_resc_docs").select("path").eq("rescisao_id", rid).in("path", anexos.map((a) => a.path));
    const tem = new Set((ja || []).map((d: any) => d.path));
    const novos = anexos.filter((a) => !tem.has(a.path)).map((a) => ({
      rescisao_id: rid, categoria: "comprovante", nome: (rotulo ? rotulo + " · " : "") + (a.nome || "arquivo"), path: a.path, tipo: a.tipo || null,
      enviado_tipo: papel, enviado_por: nome, partes_veem: false }));
    if (novos.length) { const { error } = await db.from("portal_resc_docs").insert(novos); if (error) console.error("guardarNosDocs", error.message); }
  } catch (e) { console.error("guardarNosDocs", e); }
}

// nome de quem está no link (o fiador vê o mesmo que o locatário, sem as ações que são só do locatário)
const nomeDe = (r: any, papel: string) => papel === "inquilino" ? r.inq_nome : papel === "fiador" ? (r.fiador?.nome || "Fiador") : (r.loc_nome || "Proprietário");
const rotuloDe = (papel: string) => papel === "locador" ? "proprietário" : papel === "fiador" ? "fiador" : "inquilino";
// confere o link + CPF; devolve a rescisão e o papel (inquilino/locador/fiador)
async function entrar(b: any) {
  const t = String(b.t || "").trim(); if (!/^[0-9a-f]{20,64}$/.test(t)) throw Object.assign(new Error("Link inválido."), { st: 404 });
  const { data: rs } = await db.from("portal_rescisoes").select("*").or(`tok_inq.eq.${t},tok_loc.eq.${t},tok_fia.eq.${t}`).limit(1);
  const r = rs?.[0]; if (!r) throw Object.assign(new Error("Link inválido ou rescisão encerrada."), { st: 404 });
  const papel = r.tok_inq === t ? "inquilino" : r.tok_fia === t ? "fiador" : "locador";
  if (papel === "fiador" && !String(r.fiador?.nome || "").trim()) throw Object.assign(new Error("Link inválido ou rescisão encerrada."), { st: 404 });
  // Trava de tentativas: uma para o inquilino e outra para o proprietário (o erro de um não bloqueia o outro), e só
  // CPF digitado errado conta. Abrir o link sem CPF apenas pede o CPF (Tiago, 18/11/2026).
  const travas = (r.link_travas && typeof r.link_travas === "object") ? r.link_travas : {};
  const tv = travas[papel] || {};
  const falta = tv.ate ? new Date(tv.ate).getTime() - Date.now() : 0;
  if (falta > 0) {
    const min = Math.max(1, Math.ceil(falta / 60e3));
    throw Object.assign(new Error(`Muitas tentativas com o CPF errado. Tente de novo em ${min} minuto${min > 1 ? "s" : ""} ou fale com a imobiliária.`), { st: 429, espera: min });
  }
  // CPF conferido dentro do banco (cofre LGPD): o servidor nunca recebe o CPF cadastrado
  const { data: cpfSt } = await db.rpc("portal_pii_cpf_link", { p_rid: r.id, p_papel: papel, p_cpf: String(b.cpf || "") });
  const cpfCad = cpfSt && cpfSt !== "sem";
  if (cpfCad) {
    if (cpfSt !== "ok") {
      if (!String(b.cpf || "").replace(/\D/g, "")) throw Object.assign(new Error("Informe o CPF para entrar."), { st: 401, pedeCpf: true });
      const n = (tv.n || 0) + 1, bloqueou = n >= 5;
      await db.from("portal_rescisoes").update({ link_travas: { ...travas, [papel]: bloqueou ? { n: 0, ate: new Date(Date.now() + 15 * 60e3).toISOString() } : { n } } }).eq("id", r.id);
      throw Object.assign(new Error(bloqueou ? "CPF não confere. Por segurança, este link fica bloqueado por 15 minutos." : `CPF não confere com o cadastro desta rescisão. Restam ${5 - n} tentativa${5 - n > 1 ? "s" : ""}.`), { st: 401, pedeCpf: true });
    }
    if (tv.n || tv.ate) await db.from("portal_rescisoes").update({ link_travas: { ...travas, [papel]: {} } }).eq("id", r.id);
  }
  if (b.acao === "abrir") await registrarAcesso(r.id, papel, nomeDe(r, papel), cpfCad ? "link + CPF conferido" : "link (sem CPF cadastrado)");
  return { r, papel };
}
async function visao(r: any, papel: string) {
  const [{ data: evs }, { data: im }] = await Promise.all([
    db.from("portal_rescisao_eventos").select("id,tipo,autor_tipo,autor_nome,texto,anexos,dados,criado_em").eq("rescisao_id", r.id).eq("interno", false).order("criado_em"),
    db.from("portal_imobiliarias").select("nome,extra").eq("id", r.imob_id).maybeSingle()]);
  const paths = [...(evs || []).flatMap((e: any) => (e.anexos || []).map((a: any) => a.path)), ...(r.contas || []).map((c: any) => c.comprovante?.path)].filter(Boolean);
  if (r.laudo_liberado_em && r.laudo_path) paths.push(r.laudo_path);
  const [{ data: docs }, { data: avs }] = await Promise.all([
    db.from("portal_resc_docs").select("id,categoria,nome,path,tipo,criado_em").eq("rescisao_id", r.id).eq("partes_veem", true).order("criado_em"),
    db.from("portal_avaliacoes").select("para_tipo,nota,comentario").eq("rescisao_id", r.id).eq("de_tipo", papel)]);
  // termo de entrega das chaves: os dois veem a situação; só o locatário lê o texto e assina
  const { data: termos } = await db.from("portal_resc_termos").select("id,tipo,texto,dados,status,criado_em,assinado_em,assinado_nome").eq("rescisao_id", r.id).neq("status", "cancelado").order("criado_em");
  (docs || []).forEach((d: any) => paths.push(d.path));
  const urls = await assinar(paths);
  const anex = (as: any[]) => (as || []).map((a: any) => ({ nome: a.nome, tipo: a.tipo, url: urls[a.path] || null }));
  return {
    papel, numero: r.numero, imobiliaria: im?.nome || "", imob_tel: im?.extra?.telefone || null,
    imovel: r.imovel, cidade: r.cidade, contrato: r.contrato,
    inquilino: { nome: r.inq_nome, cpf: r.pii_mask?.inq_cpf || "" }, locador: { nome: r.loc_nome || "" }, fiador: r.fiador?.nome ? { nome: r.fiador.nome } : null,
    data_aviso: r.data_aviso, prazo_dias: r.prazo_dias, data_limite: r.data_limite, data_desocupacao: r.data_desocupacao,
    vistoria_em: r.vistoria_em, vistoria_obs: r.vistoria_obs, etapa: r.etapa, etapas: r.etapas, status: r.status,
    contas: (r.contas || []).map((c: any) => ({ ...c, comprovante: c.comprovante ? { nome: c.comprovante.nome, url: urls[c.comprovante.path] || null } : null })),
    calculo: r.calculo?.publicado ? { publicado: true, itens: r.calculo.itens || [], obs: r.calculo.obs || null } : { publicado: false },
    laudo: r.laudo_liberado_em ? { url: (r.laudo_path && urls[r.laudo_path]) || r.laudo_url || null, liberado_em: r.laudo_liberado_em } : null,
    termos: (termos || []).map((t: any) => ({ id: t.id, tipo: t.tipo, status: t.status, criado_em: t.criado_em, data_entrega: t.dados?.data_entrega || null,
      assinado_em: t.assinado_em, assinado_nome: papel === "inquilino" ? t.assinado_nome : null, texto: papel === "inquilino" ? t.texto : null })),
    documentos: (docs || []).map((d: any) => ({ id: d.id, categoria: d.categoria, nome: d.nome, tipo: d.tipo, criado_em: d.criado_em, url: urls[d.path] || null })),
    comparativo: r.comparativo ? { pedidos: (r.comparativo.pedidos || []).map((p: any) => ({ por: p.por, em: p.em, status: p.status || "pedido" })) } : null,
    minhas_avaliacoes: avs || [],
    aluguel_dia: (() => { const v = Number(r.calculo?.aluguel_v ?? String(r.calculo?.aluguel || "").replace(/\./g, "").replace(",", ".")); return v > 0 ? Math.round(v / 30 * 100) / 100 : null; })(),
    eventos: (evs || []).filter((e: any) => e.tipo !== "acesso").map((e: any) => ({ ...e, anexos: anex(e.anexos), dados: e.dados?.fixin ? { fixin: { numero: e.dados.fixin.numero, status_txt: e.dados.fixin.status_txt, total: e.dados.fixin.total } } : null })),
  };
}
async function pedirFixin(r: any, texto: string, anexos: any[], solicitante: string) {
  const { data: seg } = await db.from("portal_segredos").select("valor").eq("chave", "fixin_token").maybeSingle();
  if (!seg?.valor) throw new Error("Integração com a Fixin não configurada.");
  const urls = await assinar((anexos || []).map((a: any) => a.path));
  const { count } = await db.from("portal_rescisao_eventos").select("id", { count: "exact", head: true }).eq("rescisao_id", r.id).eq("tipo", "orcamento");
  const { data: im } = await db.from("portal_imobiliarias").select("nome").eq("id", r.imob_id).maybeSingle();
  const corpo = { acao: "criar", solicitante, ocorrencia: { id: `resc-${r.id}-${(count || 0) + 1}`, tipo: "rescisao", imovel: [r.imovel, r.cidade].filter(Boolean).join(" · "), descricao: `Rescisão nº ${r.numero} · reparo antes da entrega das chaves (prazo final ${String(r.data_limite).split("-").reverse().join("/")})`, relato: texto, imobiliaria: im?.nome || r.imob_id, laudo: r.contrato || null, fotos: Object.values(urls) } };
  const resp = await fetch(FIXIN, { method: "POST", headers: { "Content-Type": "application/json", "x-renova-token": seg.valor }, body: JSON.stringify(corpo) });
  const j = await resp.json().catch(() => ({ ok: false, motivo: "resposta inválida da Fixin" }));
  if (!j.ok) throw new Error("Fixin: " + (j.motivo || resp.status));
  return { ...j.orcamento, pedido_em: new Date().toISOString() };
}


/* ===== LGPD: nada de dado pessoal para a IA nem nas mensagens automáticas ===== */
const RE_PII: [RegExp, string][] = [
  [/\b\d{3}\.?\d{3}\.?\d{3}-?\d{2}\b/g, "[CPF]"], [/\b\d{2}\.?\d{3}\.?\d{3}\/?\d{4}-?\d{2}\b/g, "[CNPJ]"],
  [/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/g, "[E-MAIL]"], [/(?:\+?55\s?)?\(?\d{2}\)?\s?9?\d{4}[-\s]?\d{4}\b/g, "[TELEFONE]"],
  [/\b\d{1,2}\.?\d{3}\.?\d{3}-?[\dxX]\b/g, "[RG]"]];
function semPii(t: string, r?: any) {
  let x = String(t || "");
  for (const [re, rot] of RE_PII) x = x.replace(re, rot);
  const nomes: [string, string][] = [[r?.inq_nome, "Inquilino"], [r?.loc_nome, "Proprietário"], [r?.fiador?.nome, "Fiador"]];
  const escRe = (p: string) => p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  for (const [n, rot] of nomes) { const ps = String(n || "").trim().split(/\s+/).filter(Boolean); if (!ps.length) continue;
    x = x.replace(new RegExp(ps.map(escRe).join("\\s+"), "gi"), rot);
    for (const p of [ps[0], ps.length > 1 ? ps[ps.length - 1] : ""]) if (p.length > 2) x = x.replace(new RegExp("(^|[^\\p{L}])" + escRe(p) + "(?![\\p{L}])", "giu"), "$1" + rot); }
  return x;
}
const temPii = (t: string) => RE_PII.slice(0, 4).some(([re]) => new RegExp(re.source).test(String(t || "").replace(/https?:\/\/\S+/g, "")));
const LINK_BASE = "https://portal.renovavistoria.com.br/rescisao?t=";

/* ===== Nova mediadora: lê cada mensagem/reclamação das partes, sem dados pessoais, e avisa a imobiliária com dicas ===== */
async function novaMediar(r: any, papel: string, tipo: string, texto: string) {
  try {
    const [{ data: evs }, ls] = await Promise.all([
      db.from("portal_rescisao_eventos").select("tipo,autor_tipo,texto,interno,criado_em").eq("rescisao_id", r.id).neq("tipo", "acesso").order("criado_em", { ascending: false }).limit(30), licoes()]);
    const hoje = new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });
    const ctx = { hoje, etapa: r.etapa, caminho: r.etapas?._caminho || null, data_aviso: r.data_aviso, data_limite: r.data_limite, vistoria_em: r.vistoria_em, laudo_liberado: !!r.laudo_liberado_em,
      contas: (r.contas || []).map((c: any) => ({ conta: c.nome, status: c.status, informado: c.informado || null })), calculo_publicado: !!r.calculo?.publicado,
      conversa: (evs || []).reverse().filter((e: any) => !e.interno || e.tipo === "nova").map((e: any) => ({ em: e.criado_em, de: e.autor_tipo, tipo: e.tipo, texto: semPii(e.texto, r).slice(0, 500) })) };
    const system = `Você é a Nova, a assistente de IA da Renova Vistorias. Aqui você atua como MEDIADORA nas rescisões de locação: lê a mensagem nova do ${rotuloDe(papel)} e o histórico, percebe insatisfação, reclamação, tom agressivo, ameaça (Procon, advogado, justiça), discordância sobre cobrança/reparo/laudo, prazo estourando ou mal-entendido, e orienta a IMOBILIÁRIA a evitar o conflito.
Regras: português do Brasil, simples e cordial. Use a Lei do Inquilinato quando ajudar (art. 23, III: devolver como recebeu, salvo desgaste natural; art. 22, V: laudo de entrada; art. 4º: multa proporcional). Rescisão não é reforma: só se cobra o que difere do laudo de entrada. Não invente fatos. Nunca escreva CPF, RG, telefone, e-mail ou endereço completo. Nunca prometa valor, prazo ou desconto. Não decida pela imobiliária.
Lições da Renova (siga quando se aplicarem):
${ls.length ? ls.slice(-30).map((l: any, i: number) => `${i + 1}. ${l.texto}`).join("\n") : "(nenhuma)"}
Responda SOMENTE com JSON: {"nivel":"ok|atencao|conflito","motivo":"curto (ex.: discorda da cobrança de pintura)","resumo":"1 a 2 frases do que está acontecendo","dicas":["2 a 4 dicas práticas para a imobiliária conduzir"],"resposta_sugerida":"mensagem calma e neutra que a imobiliária pode mandar no chat do link, ou null se não precisar"}
"ok" = conversa normal, sem sinal de problema.`;
    const user = `Mensagem nova (${tipo}) do ${rotuloDe(papel)}: ${semPii(texto, r).slice(0, 2000)}\n\nContexto da rescisão (JSON): ${JSON.stringify(ctx)}`;
    const txt = await claude(system, user, 1200);
    const i = txt.indexOf("{"), f = txt.lastIndexOf("}"); let o: any; try { o = JSON.parse(txt.slice(i, f + 1)); } catch { return; }
    if (!o || !["atencao", "conflito"].includes(o.nivel)) return;
    const resp = o.resposta_sugerida && !temPii(o.resposta_sugerida) ? String(o.resposta_sugerida).slice(0, 1500) : null;
    const dicas = (Array.isArray(o.dicas) ? o.dicas : []).map((d: any) => semPii(String(d), r).slice(0, 300)).slice(0, 4);
    await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "nova", autor_tipo: "sistema", autor_nome: "Nova", interno: true,
      texto: `Nova · ${o.nivel === "conflito" ? "risco de conflito" : "atenção"}: ${semPii(String(o.resumo || o.motivo || ""), r).slice(0, 400)}`,
      dados: { nova: { nivel: o.nivel, motivo: semPii(String(o.motivo || ""), r).slice(0, 160), resumo: semPii(String(o.resumo || ""), r).slice(0, 500), dicas, resposta: resp, de: papel, em: new Date().toISOString() } } });
    const tit = `Nova: ${o.nivel === "conflito" ? "risco de conflito" : "atenção"} na rescisão nº ${r.numero}`, sub = `${rotuloDe(papel)} · ${semPii(String(o.motivo || ""), r).slice(0, 120)}`;
    await db.rpc("portal_notificar", { p_para: "imob:" + r.imob_id, p_titulo: tit, p_texto: sub, p_tab: "rescisoes", p_ref: r.id });
    if (o.nivel === "conflito") await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: tit, p_texto: sub, p_tab: "rescisoes", p_ref: r.id });
  } catch (_) { /* a mediação nunca atrapalha o envio da mensagem */ }
}
const emSegundoPlano = (p: Promise<unknown>) => { try { (globalThis as any).EdgeRuntime?.waitUntil?.(p); } catch { /* ok */ } };

/* ===== IA da rescisão: lê tudo, aponta riscos, sugere o próximo passo e escreve as mensagens. Aprende com as lições guardadas. ===== */
const ETAPAS_TXT = "aviso (aviso prévio) → agendamento (agendar vistoria de saída, até 14 dias antes do prazo final) → vistoria (vistoria de saída, até 10 dias antes) → reparos (desocupação, ajustes e reparos pelo laudo, até 6 dias antes) → contestacao (contestações e revistoria; a imobiliária decide o caminho, até 3 dias antes). Caminho TUDO CERTO (etapas._caminho=ok): contas (até 2 dias antes) → calculo (1 dia antes) → acerto (no prazo final) → chaves (entrega das chaves no prazo final). Caminho COM PENDÊNCIAS (etapas._caminho=pend, rescisão em negociação): chaves (entrega forçada no prazo final, gera orçamento Fixin) → orcamento (orçamento final dos danos, +5 dias) → contas (+5) → calculo (+10) → sinistro (garantia, +15). Enquanto em negociação, informe as partes com cuidado para evitar conflito.";
async function segredo(k: string) { const { data } = await db.from("portal_segredos").select("valor").eq("chave", k).maybeSingle(); return data?.valor || null; }
async function licoes() { try { return JSON.parse(await segredo("resc_playbook") || "[]"); } catch { return []; } }
async function claude(system: string, user: string, max = 2500) {
  const key = (Deno.env.get("CORRECA0_ANTHROPIC_API_KEY") || Deno.env.get("CORRECAO_ANTHROPIC_API_KEY") || Deno.env.get("ANTHROPIC_API_KEY")) || await segredo("anthropic_api_key"); if (!key) throw new Error("IA sem chave configurada.");
  const inicio = Date.now();
  const r = await fetchIa("https://api.anthropic.com/v1/messages", { method: "POST", headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" }, body: JSON.stringify({ model: "claude-sonnet-5-5", max_tokens: max, system, messages: [{ role: "user", content: user }] }) });
  const j = await r.json().catch(() => ({})); if (!r.ok) throw new Error("IA: " + (j?.error?.message || r.status));
  await registrarChamada("rescisao_texto", j, inicio);
  return (j.content || []).map((c: any) => c.text || "").join("");
}
async function iaAnalisar(r: any, pergunta: string, quem: string) {
  const [{ data: evs }, { data: im }, ls] = await Promise.all([
    db.from("portal_rescisao_eventos").select("tipo,autor_tipo,autor_nome,texto,interno,criado_em,dados").eq("rescisao_id", r.id).order("criado_em", { ascending: false }).limit(80),
    db.from("portal_imobiliarias").select("nome").eq("id", r.imob_id).maybeSingle(), licoes()]);
  const hoje = new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });
  const ctx = { hoje, imobiliaria: im?.nome, numero: r.numero, imovel: r.imovel, cidade: r.cidade, inquilino: "Inquilino", proprietario: "Proprietário", tem_whats_inquilino: !!r.pii_mask?.inq_whats, tem_whats_proprietario: !!r.pii_mask?.loc_whats,
    data_aviso: r.data_aviso, prazo_dias: r.prazo_dias, data_limite: r.data_limite, vistoria_em: r.vistoria_em, vistoria_obs: r.vistoria_obs, laudo_liberado: !!r.laudo_liberado_em, status: r.status,
    etapas_concluidas: r.etapas, contas: (r.contas || []).map((c: any) => ({ conta: c.nome, status: c.status, inquilino_informou: c.informado || null })), calculo: r.calculo,
    linha_do_tempo: (evs || []).reverse().map((e: any) => ({ em: e.criado_em, tipo: e.tipo, autor: e.autor_tipo, interno: e.interno, texto: semPii(String(e.texto || ""), r).slice(0, 600), fixin: e.dados?.fixin ? { numero: e.dados.fixin.numero, status: e.dados.fixin.status_txt, total: e.dados.fixin.total } : undefined })) };
  const system = `Você é o assistente de rescisões da Renova Vistorias (Sorocaba/SP), que faz a gestão da desocupação de imóveis alugados para imobiliárias. Fale português do Brasil, simples e direto.
Esteira padrão: ${ETAPAS_TXT}. Prazo final = data do aviso + prazo (normalmente 30 dias): até lá o inquilino entrega tudo sem prejuízo.
Regras: siga a Lei do Inquilinato (multa proporcional ao tempo que falta, art. 4º; imóvel devolvido como recebido salvo desgaste natural, art. 23). Não invente fatos que não estão nos dados. Seja firme e cordial com o inquilino e o proprietário. Nunca prometa valores que não estão no cálculo.
Lições que a Renova já ensinou (siga sempre que se aplicarem):
${ls.length ? ls.slice(-40).map((l: any, i: number) => `${i + 1}. ${l.texto}`).join("\n") : "(nenhuma ainda)"}
Status da rescisão (campo "status"): "tranquila" = andando sem atrito; "risco" = sinais de que vai virar conflito (reclamação, tom irritado, discordância de valores ou da vistoria, parte sumida perto do prazo, atraso); "conflito" = já há disputa aberta (contestação forte, negociação, recusa de pagar, ameaça); "sinistro" = garantia acionada ou a caminho; "satisfatorio" = concluída ou praticamente concluída sem disputa.
Responda SOMENTE com um JSON válido, sem texto fora dele, neste formato:
{"situacao":"ok|atencao|critico","status":"tranquila|risco|conflito|sinistro|satisfatorio","status_motivo":"1 frase: por que este status","resumo":"2 a 4 frases sobre onde a rescisão está","riscos":[{"nivel":"alto|medio|baixo","texto":"..."}],"proximas_acoes":[{"acao":"...","quem":"Renova|Imobiliária|Inquilino|Proprietário","ate":"AAAA-MM-DD ou null"}],"etapa_sugerida":"chave da etapa que deveria estar em andamento","mensagens":{"inquilino":"mensagem de WhatsApp pronta ou null","proprietario":"mensagem pronta ou null"},"resposta":"resposta à pergunta da equipe, ou null"}`;
  const user = `Quem está pedindo: ${quem}.\n${pergunta ? "Pergunta da equipe: " + pergunta + "\n" : ""}Dados da rescisão (JSON):\n${JSON.stringify(ctx)}`;
  const txt = await claude(system, user);
  const i = txt.indexOf("{"), f = txt.lastIndexOf("}"); let out: any = null; try { out = JSON.parse(txt.slice(i, f + 1)); } catch { out = { situacao: "atencao", resumo: txt.slice(0, 1500), riscos: [], proximas_acoes: [], mensagens: {} }; }
  return { ...out, em: new Date().toISOString() };
}

const STATUS_OK = ["tranquila", "risco", "conflito", "sinistro", "satisfatorio"];
async function salvarIa(r: any, ia: any) {
  const st = STATUS_OK.includes(ia.status) ? ia.status : null;
  await db.from("portal_rescisoes").update({ calculo: { ...(r.calculo || {}), ia_ultima: { situacao: ia.situacao, resumo: ia.resumo, em: ia.em } },
    ia_situacao: st, ia_motivo: String(ia.status_motivo || ia.resumo || "").slice(0, 400) || null, ia_em: ia.em }).eq("id", r.id);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, motivo: "use POST" }, 405);
  let b: any = {}; try { b = await req.json(); } catch { return json({ ok: false, motivo: "pedido inválido" }, 400); }
  try {
    // ===== IA sozinha (pg_cron a cada 15 min → rv_resc_ia_disparar): analisa as rescisões com movimento novo =====
    if (b.acao === "ia_lote") {
      const seg = req.headers.get("x-ia-segredo") || "";
      const { data: ok } = await db.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: await hashHex(seg) });
      if (!seg || ok !== true) return json({ ok: false, motivo: "Segredo inválido." }, 403);
      const { data: ids } = await db.rpc("rv_resc_ia_candidatas", { p_lim: 4 });
      const feitas: any[] = [];
      for (const id of (ids || []) as string[]) {
        const { data: r } = await db.from("portal_rescisoes").select("*").eq("id", id).maybeSingle(); if (!r) continue;
        try { const ia = await iaAnalisar(r, "", "rotina automática"); await salvarIa(r, ia); feitas.push({ id, status: ia.status }); }
        catch (e) { await db.from("portal_rescisoes").update({ ia_em: new Date().toISOString() }).eq("id", id); feitas.push({ id, erro: String(e).slice(0, 200) }); }
      }
      return json({ ok: true, feitas });
    }
    // ===== equipe Renova / imobiliária (login do portal) =====
    if (["avisar_parte", "orcamento_equipe", "fixin_atualizar", "ia_analisar", "ia_aprender", "ia_licoes", "relatorio", "sinistro_analisar", "sinistro_enviar", "sinistro_zip", "corretora_chave", "importar_pdf", "anexar_contestacao"].includes(b.acao)) {
      const auth = req.headers.get("Authorization") || "";
      const u = createClient(URL_SB, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
      const { data: eu } = await u.auth.getUser(); if (!eu?.user) return json({ ok: false, motivo: "Faça login." }, 401);
      const { data: gest0 } = await db.from("gestores").select("email").eq("email", String(eu.user.email || "").toLowerCase()).maybeSingle();
      const gest = gest0 && (await mfaOk(db, auth.replace(/^Bearer\s+/i, ""), String(eu.user.email || ""))) ? gest0 : null;
      if (b.acao === "corretora_chave") { // só o Master gera a chave da API da corretora (mostrada uma única vez)
        const { data: master } = await u.rpc("portal_nivel_em", { p: ["master"] }); if (!master) return json({ ok: false, motivo: "Só o Master." }, 403);
        const { data: c } = await db.from("portal_corretoras").select("id,nome").eq("id", b.corretora_id).maybeSingle(); if (!c) return json({ ok: false, motivo: "Corretora não encontrada." }, 404);
        if (b.revogar) { await db.from("portal_corretora_chaves").upsert({ corretora_id: c.id, api_hash: null, api_fim: null, gerada_em: new Date().toISOString(), gerada_por: eu.user.email }); return json({ ok: true }); }
        const chave = "rvc_" + crypto.randomUUID().replace(/-/g, "") + crypto.randomUUID().replace(/-/g, "");
        await db.from("portal_corretora_chaves").upsert({ corretora_id: c.id, api_hash: await hashHex(chave), api_fim: chave.slice(-4), gerada_em: new Date().toISOString(), gerada_por: eu.user.email });
        return json({ ok: true, chave });
      }
      if (String(b.acao).startsWith("sinistro_")) {
        const { data: s } = await u.from("portal_sinistros").select("*").eq("id", b.sinistro_id).maybeSingle(); if (!s) return json({ ok: false, motivo: "Sinistro não encontrado." }, 404);
        const { data: rr } = await db.from("portal_rescisoes").select("*").eq("id", s.rescisao_id).maybeSingle();
        if (b.acao === "sinistro_analisar") { const { data: ds } = await db.from("portal_resc_docs").select("id").eq("rescisao_id", s.rescisao_id); const s2 = { ...s, docs: (ds || []).map((d: any) => d.id) }; const risco = await iaSinistro(s2, rr); await db.from("portal_sinistros").update({ risco, atualizado: new Date().toISOString() }).eq("id", s.id); return json({ ok: true, risco }); }
        if (b.acao === "sinistro_zip") { const zz = await montarZip(s, rr); const { data: su } = await db.storage.from("rescisoes").createSignedUrl(zz.path, 3600, { download: `sinistro-${s.numero}.zip` }); return json({ ok: true, url: su?.signedUrl, zip_path: zz.path, bytes: zz.bytes, arquivos: zz.arquivos }); }
        // Sem corretora cadastrada no portal (Tiago, 25/11/2026): o fluxo não trava. O portal monta o ZIP, devolve o link para
        // baixar e marca como enviado "por fora"; a imobiliária manda à seguradora pelo canal dela.
        const fora = (!s.corretora_id || !s.contato_id) && b.sem_corretora === true;
        if ((!s.corretora_id || !s.contato_id) && !fora) return json({ ok: false, motivo: "Escolha a corretora e o contato antes de enviar." }, 400);
        const zz = await montarZip(s, rr); s.docs = zz.docs;
        if (!zz.arquivos) return json({ ok: false, motivo: "Nenhum documento no processo." }, 400);
        await db.from("portal_sinistros").update({ status: "enviado", enviado_em: new Date().toISOString(), atualizado: new Date().toISOString() }).eq("id", s.id);
        await db.from("portal_sinistro_eventos").insert({ sinistro_id: s.id, tipo: "status", autor_tipo: gest ? "renova" : "imobiliaria", autor_nome: eu.user.email, texto: fora ? `ZIP com ${zz.arquivos} arquivo(s) baixado para envio por fora do portal (sem corretora cadastrada). Sinistro marcado como enviado.` : `Sinistro enviado à corretora com ${zz.arquivos} arquivo(s) num ZIP único, organizado item a item.` });
        await db.from("portal_rescisao_eventos").insert({ rescisao_id: s.rescisao_id, tipo: "sistema", autor_tipo: "sistema", texto: fora ? `Sinistro nº ${s.numero}: ZIP baixado e enviado por fora do portal.` : `Sinistro nº ${s.numero} enviado à corretora.`, interno: true });
        const { data: im } = await db.from("portal_imobiliarias").select("nome").eq("id", s.imob_id).maybeSingle();
        if (!fora) await notificarCorretora(s, rr, `Sinistro nº ${s.numero} · ${im?.nome || ""}`, `${im?.nome || "A imobiliária"} enviou o sinistro nº ${s.numero} do imóvel ${rr?.imovel || ""}, com ${zz.arquivos} arquivo(s) num ZIP único.`);
        await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: `Sinistro nº ${s.numero} enviado`, p_texto: `${im?.nome || ""} · ${rr?.imovel || ""}`, p_tab: "rescisoes", p_ref: s.rescisao_id });
        if (fora) { const { data: su } = await db.storage.from("rescisoes").createSignedUrl(zz.path, 3600, { download: `sinistro-${s.numero}.zip` }); return json({ ok: true, url: su?.signedUrl, fora: true }); }
        return json({ ok: true });
      }
      const { data: r } = await u.from("portal_rescisoes").select("*").eq("id", b.id).maybeSingle(); // RLS: só quem pode ver
      if (!r) return json({ ok: false, motivo: "Rescisão não encontrada." }, 404);
      if (b.acao === "ia_analisar") {
        const ia = await iaAnalisar(r, String(b.pergunta || "").slice(0, 1500), gest ? "equipe Renova" : "imobiliária");
        if (!b.pergunta) await salvarIa(r, ia);
        return json({ ok: true, ia });
      }
      if (b.acao === "ia_licoes") return json({ ok: true, licoes: await licoes() });
      if (b.acao === "avisar_parte") { // aviso sem nenhum dado: "tem novidade, entre pelo seu link". O contato sai do cofre só aqui dentro.
        const papel = b.papel === "locador" ? "locador" : b.papel === "fiador" ? "fiador" : "inquilino";
        if (papel === "fiador" && !String(r.fiador?.nome || "").trim()) return json({ ok: false, motivo: "Esta rescisão não tem fiador cadastrado." }, 400);
        const desde = new Date(Date.now() - 10 * 60e3).toISOString();
        const { count } = await db.from("portal_emails").select("id", { count: "exact", head: true }).eq("origem", "resc_parte").eq("ref", `${r.id}:${papel}`).gte("criado_em", desde);
        const { data: pii } = await db.rpc("portal_pii_servico", { p_rid: r.id, p_motivo: `aviso por e-mail ao ${rotuloDe(papel)} (${eu.user.email})` });
        const email = String(pii?.[papel === "locador" ? "loc_email" : papel === "fiador" ? "fia_email" : "inq_email"] || "").trim();
        const { data: im } = await db.from("portal_imobiliarias").select("nome").eq("id", r.imob_id).maybeSingle();
        if (!email) {
          if (gest) await db.rpc("portal_notificar", { p_para: "imob:" + r.imob_id, p_titulo: `Mande o link ao ${rotuloDe(papel)} · rescisão nº ${r.numero}`, p_texto: "A Renova escreveu no chat do link. Como o contato é protegido, só a imobiliária pode avisar pelo WhatsApp.", p_tab: "rescisoes", p_ref: r.id });
          return json({ ok: true, email: false });
        }
        if (!count) {
          const primeiro = String(nomeDe(r, papel) || "").trim().split(/\s+/)[0] || "";
          const novo = b.motivo === "link";
          const texto = `Olá${primeiro ? ", " + primeiro : ""}.\n\n${novo ? `A ${im?.nome || "imobiliária"} criou, com a Renova Vistorias, o acompanhamento da sua rescisão.` : "Há uma novidade no acompanhamento da sua rescisão."} Por segurança, os detalhes ficam só no seu link de acompanhamento:\n${LINK_BASE}${papel === "locador" ? r.tok_loc : papel === "fiador" ? r.tok_fia : r.tok_inq}\n\nPara entrar, confirme com o seu CPF.\n\nRenova Vistorias, em nome de ${im?.nome || "sua imobiliária"}`;
          await db.from("portal_emails").insert({ para: email, assunto: `Rescisão nº ${r.numero} · ${novo ? "seu link de acompanhamento" : "nova mensagem"}`, texto, tab: "rescisoes", ref: `${r.id}:${papel}`, origem: "resc_parte", status: "pendente" });
        }
        return json({ ok: true, email: true });
      }
      if (b.acao === "anexar_contestacao") {
        // Laudos de contestação confirmados (entrada, saída e revistoria do contrato) entram sozinhos no documento
        // "Contestação" da rescisão (Tiago, 13/11/2026). Pode ser chamada toda vez que a rescisão é aberta: só anexa
        // o que ainda não está lá e troca a versão antiga quando há uma confirmada mais nova.
        const { data: ls, error: el } = await db.rpc("rv_contestacao_laudos_da_rescisao", { p_rescisao: r.id });
        if (el) return json({ ok: true, anexados: 0 });   // banco ainda sem contestacao_laudo.sql
        const { data: atuais } = await db.from("portal_resc_docs").select("id,item,path").eq("rescisao_id", r.id)
          .eq("categoria", "contestacao").like("item", "laudo-contestacao:%");
        const NOME_TIPO: Record<string, string> = { entrada: "vistoria de entrada", saida: "vistoria de saída", revistoria: "revistoria", constatacao: "constatação" };
        let anexados = 0;
        for (const l of (ls ?? []) as any[]) {
          const base = `laudo-contestacao:${l.vistoria_id}:`, marca = base + l.laudo_id;
          if ((atuais ?? []).some((d: any) => d.item === marca)) continue;
          const dl = await db.storage.from("laudos").download(l.caminho); if (dl.error || !dl.data) continue;
          const buf = new Uint8Array(await dl.data.arrayBuffer());
          const nome = `Contestação da ${NOME_TIPO[l.tipo] || "vistoria"}.pdf`;
          const path = `${r.id}/docs/${crypto.randomUUID()}-contestacao-${l.tipo || "vistoria"}.pdf`;
          const up = await db.storage.from("rescisoes").upload(path, buf, { contentType: "application/pdf" }); if (up.error) continue;
          const ins = await db.from("portal_resc_docs").insert({ rescisao_id: r.id, categoria: "contestacao", item: marca, nome, path, tipo: "application/pdf", bytes: buf.byteLength, enviado_tipo: "renova", enviado_por: "sistema", partes_veem: false });
          if (ins.error) { await db.storage.from("rescisoes").remove([path]); continue; }
          for (const velho of (atuais ?? []).filter((d: any) => String(d.item).startsWith(base))) {
            await db.from("portal_resc_docs").delete().eq("id", velho.id); await db.storage.from("rescisoes").remove([velho.path]);
          }
          await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "vistoria", autor_tipo: "renova", autor_nome: "sistema", texto: `Laudo de contestação anexado: ${nome.replace(/\.pdf$/, "")}.`, interno: true });
          anexados++;
        }
        return json({ ok: true, anexados });
      }
      if (b.acao === "importar_pdf") { // puxa o PDF do laudo pelo link do sistema de vistorias (Guess) e guarda no processo
        const url = String(b.url || "").trim(); if (!/^https:\/\//.test(url)) return json({ ok: false, motivo: "Use um link https." }, 400);
        const cat = ["vist_entrada", "vist_saida", "constatacao", "contestacao", "comparativo", "contrato", "comprovante", "apolice", "orcamento", "termo", "outro"].includes(b.categoria) ? b.categoria : "vist_saida";
        const resp = await fetch(url, { redirect: "follow", headers: { "User-Agent": "RenovaPortal/1.0" } }).catch(() => null);
        if (!resp || !resp.ok) return json({ ok: false, motivo: "Não consegui abrir o link" + (resp ? ` (${resp.status})` : "") + ". Baixe o PDF e envie pelo botão." }, 400);
        const ct = resp.headers.get("content-type") || ""; const buf = await resp.arrayBuffer();
        const ehPdf = /pdf/i.test(ct) || new TextDecoder().decode(buf.slice(0, 5)) === "%PDF-";
        if (!ehPdf) return json({ ok: false, motivo: "O link abre uma página, não o PDF. No sistema de vistorias, use o link de download do PDF (ou baixe e envie pelo botão).", pagina: true }, 400);
        if (buf.byteLength > 40 * 1024 * 1024) return json({ ok: false, motivo: "PDF maior que 40 MB." }, 400);
        const nome = (b.nome || (cat === "vist_entrada" ? "vistoria-entrada" : cat === "vist_saida" ? "vistoria-saida" : cat)) + ".pdf";
        const path = `${r.id}/docs/${crypto.randomUUID()}-${nome}`;
        const up = await db.storage.from("rescisoes").upload(path, new Uint8Array(buf), { contentType: "application/pdf" }); if (up.error) throw up.error;
        const quem = gest ? "renova" : "imobiliaria";
        const { data: d } = await db.from("portal_resc_docs").insert({ rescisao_id: r.id, categoria: cat, nome, path, tipo: "application/pdf", bytes: buf.byteLength, enviado_tipo: quem, enviado_por: eu.user.email, partes_veem: false }).select().single();
        if (cat === "vist_saida") await db.from("portal_rescisoes").update({ laudo_path: path, laudo_url: url, atualizado: new Date().toISOString() }).eq("id", r.id);
        await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "vistoria", autor_tipo: quem, autor_nome: eu.user.email, texto: `PDF importado do sistema de vistorias: ${CAT_LB[cat]}.`, interno: true });
        return json({ ok: true, doc: d });
      }
      if (b.acao === "relatorio") { const rel = await iaRelatorio(r); await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "sistema", autor_tipo: gest ? "renova" : "imobiliaria", autor_nome: eu.user.email, texto: `Relatório do processo gerado pela IA (nota ${rel.nota_geral ?? "—"}/10).`, interno: true }); return json({ ok: true, relatorio: rel }); }
      if (b.acao === "ia_aprender") {
        if (!gest) return json({ ok: false, motivo: "Só a equipe Renova ensina a IA." }, 403);
        const ls = await licoes(); const txt = String(b.licao || "").trim().slice(0, 600);
        if (b.remover != null) ls.splice(Number(b.remover), 1); else if (txt) ls.push({ texto: txt, por: eu.user.email, em: new Date().toISOString(), rescisao: r.numero });
        await db.from("portal_segredos").upsert({ chave: "resc_playbook", valor: JSON.stringify(ls.slice(-200)) }, { onConflict: "chave" });
        return json({ ok: true, licoes: ls });
      }
      if (b.acao === "orcamento_equipe") {
        const texto = String(b.texto || "").slice(0, 4000); if (!texto.trim()) return json({ ok: false, motivo: "Descreva o que precisa de reparo." }, 400);
        const quem = String(b.autor_tipo) === "imobiliaria" ? "imobiliaria" : "renova";
        const fixin = await pedirFixin(r, texto, b.anexos || [], `${eu.user.email} (${quem === "renova" ? "Renova" : "imobiliária"} · rescisão)`);
        await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "orcamento", autor_tipo: quem, autor_nome: eu.user.email, texto, anexos: b.anexos || [], dados: { fixin } });
        return json({ ok: true, fixin });
      }
      const { data: evs } = await db.from("portal_rescisao_eventos").select("id,dados").eq("rescisao_id", r.id).eq("tipo", "orcamento");
      const abertos = (evs || []).filter((e: any) => e.dados?.fixin?.id && !["finalizado", "rejeitado"].includes(e.dados.fixin.status));
      if (!abertos.length) return json({ ok: true, atualizados: 0 });
      const { data: seg } = await db.from("portal_segredos").select("valor").eq("chave", "fixin_token").maybeSingle();
      const resp = await fetch(FIXIN, { method: "POST", headers: { "Content-Type": "application/json", "x-renova-token": seg?.valor || "" }, body: JSON.stringify({ acao: "status", ids: abertos.map((e: any) => e.dados.fixin.id) }) });
      const j = await resp.json().catch(() => ({})); const porId = new Map((j.orcamentos || []).map((o: any) => [o.id, o]));
      let n = 0; for (const e of abertos) { const o: any = porId.get(e.dados.fixin.id); if (!o) continue; await db.from("portal_rescisao_eventos").update({ dados: { ...e.dados, fixin: { ...e.dados.fixin, ...o, consultado_em: new Date().toISOString() } } }).eq("id", e.id); n++; }
      return json({ ok: true, atualizados: n });
    }

    // ===== inquilino / proprietário (link + CPF) =====
    const { r, papel } = await entrar(b);
    const nome = nomeDe(r, papel);
    if (b.acao === "abrir") return json({ ok: true, ...(await visao(r, papel)) });
    if (b.acao === "ciente") {
      const et = { ...(r.etapas || {}), _ciente: { ...((r.etapas || {})._ciente || {}), [papel]: new Date().toISOString() } };
      await db.from("portal_rescisoes").update({ etapas: et, atualizado: new Date().toISOString() }).eq("id", r.id);
      await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "aviso", autor_tipo: papel, autor_nome: nome, texto: papel === "locador" ? "Leu e entendeu: a rescisão não é uma reforma; tudo segue o laudo de entrada." : "Confirmou que entendeu as etapas e os prazos." });
      return json({ ok: true, ...(await visao({ ...r, etapas: et }, papel)) });
    }
    if (b.acao === "avaliar") { const n = await avaliar(r.id, papel, nome, b.notas); return json({ ok: true, avaliadas: n, ...(await visao(r, papel)) }); }
    if (b.acao === "termo_assinar") { // assinatura eletrônica do termo de entrega das chaves: só o locatário, pelo link com CPF conferido
      if (papel !== "inquilino") return json({ ok: false, motivo: "Só o locatário assina este termo." }, 403);
      const nomeAss = String(b.nome || "").replace(/\s+/g, " ").trim().slice(0, 120);
      if (nomeAss.split(" ").length < 2 || nomeAss.length < 5) return json({ ok: false, motivo: "Digite o seu nome completo para assinar." }, 400);
      if (b.aceito !== true) return json({ ok: false, motivo: "Marque que leu e concorda com o termo." }, 400);
      const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim().slice(0, 60) || null;
      const ua = (req.headers.get("user-agent") || "").slice(0, 300) || null;
      const { data: tt, error: et } = await db.from("portal_resc_termos").update({ status: "assinado", assinado_em: new Date().toISOString(), assinado_nome: nomeAss, assinado_ip: ip, assinado_ua: ua })
        .eq("id", String(b.termo || "")).eq("rescisao_id", r.id).eq("status", "aguardando").select("id,texto_sha256").maybeSingle();
      if (et) throw et;
      if (!tt) return json({ ok: false, motivo: "Este termo já foi assinado ou foi cancelado. Atualize a página." }, 409);
      await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "termo", autor_tipo: papel, autor_nome: nome, texto: `Assinou o termo de entrega das chaves (assinatura eletrônica pelo link, com CPF conferido). Nome informado: ${nomeAss}.`, dados: { termo: tt.id, sha256: tt.texto_sha256 } });
      return json({ ok: true, ...(await visao(r, papel)) });
    }
    // Rescisão encerrada ou cancelada: o canal continua aberto para mensagem e reclamação (sem arquivos nem pedidos novos).
    const encerrada = r.status !== "ativa";
    if (encerrada && !(b.acao === "enviar" && ["mensagem", "reclamacao", "lgpd"].includes(b.tipo))) return json({ ok: false, motivo: "Esta rescisão já foi encerrada. Você ainda pode mandar mensagem por aqui ou falar com a imobiliária." }, 400);
    if (b.acao === "upload") {
      const nomeArq = String(b.nome || "arquivo").normalize("NFD").replace(/[^\w.\-]+/g, "_").slice(-80);
      // foto (inclusive HEIC do iPhone, que alguns navegadores mandam sem tipo), vídeo, PDF, Word e Excel
      const tipoOk = /^(image\/|application\/pdf|video\/)/.test(String(b.tipo || "")) || /\.(heic|heif|jpe?g|png|webp|gif|pdf|mp4|mov|m4v|webm|docx?|xlsx?|odt|ods)$/i.test(nomeArq);
      if (!tipoOk) return json({ ok: false, motivo: "Envie foto, vídeo, PDF, Word ou Excel." }, 400);
      const path = `${r.id}/${papel}/${crypto.randomUUID()}-${nomeArq}`;
      const { data, error } = await db.storage.from("rescisoes").createSignedUploadUrl(path);
      if (error) throw error;
      return json({ ok: true, path, token: data.token });
    }
    const anexos = (Array.isArray(b.anexos) ? b.anexos : []).filter((a: any) => String(a?.path || "").startsWith(`${r.id}/${papel}/`)).slice(0, 10).map((a: any) => ({ path: a.path, nome: String(a.nome || "").slice(0, 120), tipo: String(a.tipo || "").slice(0, 60) }));
    const texto = String(b.texto || "").slice(0, 4000);
    if (b.acao === "enviar") {
      const tipo = TIPOS_PUB.includes(b.tipo) ? b.tipo : "mensagem";
      if (!texto.trim() && !anexos.length) return json({ ok: false, motivo: "Escreva algo ou anexe um arquivo." }, 400);
      await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo, autor_tipo: papel, autor_nome: nome, texto, anexos: encerrada ? [] : anexos });
      if (tipo === "evidencia" && !encerrada) await guardarNosDocs(r.id, papel, nome, anexos);
      if (tipo === "lgpd") await db.rpc("portal_notificar", { p_para: "imob:" + r.imob_id, p_titulo: `Pedido de privacidade (LGPD) · rescisão nº ${r.numero}`, p_texto: `${rotuloDe(papel)}: ${texto.slice(0, 140)}. Responda pelo chat do link.`, p_tab: "rescisoes", p_ref: r.id });
      else if (texto.trim()) emSegundoPlano(novaMediar(r, papel, tipo, texto));
      return json({ ok: true, ...(await visao(r, papel)) });
    }
    if (b.acao === "comparativo") {
      const cp = { ...(r.comparativo || {}), status: "pedido", pedidos: [...((r.comparativo || {}).pedidos || []), { por: papel, nome, em: new Date().toISOString(), status: "pedido", texto: texto || null }] };
      await db.from("portal_rescisoes").update({ comparativo: cp, atualizado: new Date().toISOString() }).eq("id", r.id);
      await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "comparativo", autor_tipo: papel, autor_nome: nome, texto: "Pediu o comparativo entre a vistoria de entrada e a de saída." + (texto ? " " + texto : ""), anexos });
      await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: "Pedido de comparativo", p_texto: `${nome} (${rotuloDe(papel)}) · rescisão nº ${r.numero}`, p_tab: "rescisoes", p_ref: r.id });
      await db.rpc("portal_notificar", { p_para: "imob:" + r.imob_id, p_titulo: "Pedido de comparativo", p_texto: `${nome} pediu o comparativo · rescisão nº ${r.numero}`, p_tab: "rescisoes", p_ref: r.id });
      return json({ ok: true, ...(await visao({ ...r, comparativo: cp }, papel)) });
    }
    if (b.acao === "conta" && papel === "inquilino") {
      const contas = Array.isArray(r.contas) ? r.contas : []; const i = contas.findIndex((c: any) => c.id === b.conta);
      if (i < 0) return json({ ok: false, motivo: "Conta não encontrada." }, 404);
      const st = ["paga", "transferida"].includes(b.status) ? b.status : "paga";
      contas[i] = { ...contas[i], informado: st, informado_em: new Date().toISOString(), comprovante: anexos[0] || contas[i].comprovante || null, obs_inq: texto || null };
      await db.from("portal_rescisoes").update({ contas, atualizado: new Date().toISOString() }).eq("id", r.id);
      await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "evidencia", autor_tipo: papel, autor_nome: nome, texto: `${contas[i].nome}: ${st === "transferida" ? "titularidade transferida" : "conta paga"}${texto ? " · " + texto : ""}`, anexos });
      await guardarNosDocs(r.id, papel, nome, anexos, contas[i].nome);
      return json({ ok: true, ...(await visao({ ...r, contas }, papel)) });
    }
    if (b.acao === "orcamento" && papel === "fiador") return json({ ok: false, motivo: "O pedido de orçamento é feito pelo locatário." }, 403);
    if (b.acao === "orcamento") {
      if (!texto.trim()) return json({ ok: false, motivo: "Descreva o que precisa de reparo." }, 400);
      let fixin: any = null, aviso = "";
      try { fixin = await pedirFixin(r, texto, anexos, `${nome} (${papel === "inquilino" ? "inquilino" : "proprietário"} · rescisão)`); } catch (e) { aviso = String((e as any).message || e); }
      await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "orcamento", autor_tipo: papel, autor_nome: nome, texto, anexos, dados: fixin ? { fixin } : { erro: aviso } });
      return json({ ok: true, fixin: fixin ? { numero: fixin.numero, status_txt: fixin.status_txt } : null, aviso, ...(await visao(r, papel)) });
    }
    return json({ ok: false, motivo: "ação desconhecida" }, 400);
  } catch (e) {
    const st = (e as any)?.st || 500;
    return json({ ok: false, motivo: String((e as any)?.message || e).slice(0, 300), pede_cpf: !!(e as any)?.pedeCpf, espera_min: (e as any)?.espera || null }, st);
  }
});
