// Envio de e-mail pelo Titan (Tiago, 25/11/2026).
//
// O e-mail da Renova fica no Titan (MX mx1/mx2.titan.email; SPF "include:spf.titan.email"). O robô antigo tentava
// mandar pelo Gmail e nunca entregou nada (portal_emails todo em erro desde 19/10). Aqui o servidor manda direto pelo
// SMTP do Titan (smtp.titan.email:465, SSL), com a caixa do setor:
//   suporte    → suporte@renovavistoria.com.br     (segredo TITAN_SENHA_SUPORTE)
//   financeiro → financeiro@renovavistoria.com.br  (segredo TITAN_SENHA_FINANCEIRO)
//   comercial  → comercial@renovavistoria.com.br   (segredo TITAN_SENHA_COMERCIAL)
// As senhas ficam só nos segredos do Supabase (Edge Functions › Secrets); nunca vão para log nem resposta.
//
// Ações (POST JSON):
//   {acao:"teste", setor?}  → manda um e-mail de teste da caixa do setor para ela mesma.
//   {acao:"fila"}           → manda os e-mails pendentes de rv_emails (contestação em HTML; contestacao_emails.sql).
//                             Chamada pelo pg_cron a cada minuto (rv_emails_disparar), só quando há pendente.
// Quem pode chamar: servidor→servidor (header x-ia-segredo, mesmo segredo da IA) ou gestor logado.
import { createClient } from "npm:@supabase/supabase-js@2";
import { PDFDocument, StandardFonts, rgb } from "npm:pdf-lib@1.17.1";
import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-ia-segredo",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const SETORES: Record<string, { email: string; nome: string; segredo: string }> = {
  suporte: { email: "suporte@renovavistoria.com.br", nome: "Renova Vistorias", segredo: "TITAN_SENHA_SUPORTE" },
  financeiro: { email: "financeiro@renovavistoria.com.br", nome: "Renova Vistorias - Financeiro", segredo: "TITAN_SENHA_FINANCEIRO" },
  comercial: { email: "comercial@renovavistoria.com.br", nome: "Renova Vistorias - Comercial", segredo: "TITAN_SENHA_COMERCIAL" },
};

class ErroHttp extends Error {
  constructor(public status: number, msg: string) { super(msg); }
}

function json(obj: unknown, status = 200) {
  return new Response(JSON.stringify(obj), { status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });
}

async function sha256hex(t: string) {
  const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t));
  return [...new Uint8Array(h)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Título padrão dos e-mails (Tiago, 01/12/2026): "Renova Vistorias | Assunto | Código", sempre nesse formato.
 *  O título chegava "todo zoado" porque a biblioteca de envio codifica acento de um jeito que vários programas de
 *  e-mail não entendem (deixa espaço e quebra de linha dentro do trecho codificado). Aqui o título já sai codificado
 *  no padrão dos e-mails (RFC 2047, base64, em pedaços curtos), só com caracteres simples: a biblioteca não mexe mais. */
export function assuntoPadrao(assunto: string): string {
  let t = String(assunto ?? "").replace(/[\r\n\t]+/g, " ").replace(/\s*[·•|]\s*/g, " | ").replace(/\s+/g, " ").trim();
  t = t.replace(/^renova vistorias\s*[|:\-–]?\s*/i, "");
  if (!t) return "Renova Vistorias";
  if (/^[\x20-\x7E]*$/.test(t)) return `Renova Vistorias | ${t}`;
  const enc = new TextEncoder(), pedacos: string[] = [];
  let atual = "";
  for (const ch of Array.from(t)) {
    if (enc.encode(atual + ch).length > 39) { pedacos.push(atual); atual = ""; }
    atual += ch;
  }
  if (atual) pedacos.push(atual);
  const b64 = (x: string) => btoa(String.fromCharCode(...enc.encode(x)));
  return "Renova Vistorias | " + pedacos.map((x) => `=?UTF-8?B?${b64(x)}?=`).join(" ");
}

/** Manda um e-mail de texto pela caixa do setor. Devolve só o resultado, nunca a senha. */
export interface Anexo { filename: string; content: Uint8Array; contentType: string }
export async function enviarTitan(setor: string, para: string, assunto: string, texto: string, html?: string, anexos?: Anexo[]) {
  const s = SETORES[setor];
  if (!s) throw new ErroHttp(400, `Setor desconhecido: ${setor}`);
  const senha = Deno.env.get(s.segredo) ?? "";
  if (!senha) throw new ErroHttp(503, `Falta a senha da caixa ${s.email} (segredo ${s.segredo} no Supabase).`);
  const cliente = new SMTPClient({
    connection: { hostname: "smtp.titan.email", port: 465, tls: true, auth: { username: s.email, password: senha } },
  });
  try {
    await cliente.send({ from: `${s.nome} <${s.email}>`, to: para, subject: assuntoPadrao(assunto), content: texto, ...(html ? { html } : {}),
      ...(anexos?.length ? { attachments: anexos.map((a) => ({ ...a, encoding: "binary" as const })) } : {}) });
  } finally {
    try { await cliente.close(); } catch { /* conexão já caiu */ }
  }
  return { de: s.email, para };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    if (req.method !== "POST") throw new ErroHttp(405, "Use POST.");
    const url = Deno.env.get("SUPABASE_URL")!;
    const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const anon = Deno.env.get("SUPABASE_ANON_KEY")!;
    const admin = createClient(url, servico, { auth: { persistSession: false, autoRefreshToken: false } });

    const segredo = req.headers.get("x-ia-segredo");
    if (segredo) {
      const { data: ok } = await admin.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: await sha256hex(segredo) });
      if (ok !== true) throw new ErroHttp(403, "Segredo inválido.");
    } else {
      const auth = req.headers.get("Authorization") ?? "";
      if (!/^Bearer\s+\S+/i.test(auth)) throw new ErroHttp(401, "Entre no painel.");
      const usuario = createClient(url, anon, { auth: { persistSession: false, autoRefreshToken: false }, global: { headers: { Authorization: auth } } });
      const { data: gestor } = await usuario.rpc("app_eh_gestor");
      if (gestor !== true) throw new ErroHttp(403, "Só a equipe Renova.");
    }

    const corpo = await req.json().catch(() => ({}));
    const acao = String(corpo?.acao ?? "");
    if (acao === "teste") {
      const setor = String(corpo?.setor ?? "suporte");
      const s = SETORES[setor];
      if (!s) throw new ErroHttp(400, `Setor desconhecido: ${setor}`);
      const quando = new Date().toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo" });
      const r = await enviarTitan(setor, s.email, "Teste de envio do portal Renova",
        `Teste automático do portal Renova (${quando}).\n\nSe este e-mail chegou, o portal já consegue enviar pela caixa ${s.email}.`);
      return json({ ok: true, ...r });
    }
    if (acao === "fila") {
      const { data, error } = await admin.rpc("rv_emails_pegar", { p_limite: 20 });
      if (error) throw new ErroHttp(500, `Fila: ${error.message}`);
      let ok = 0, falhas = 0;
      for (const e of (data ?? []) as DadosEmail[]) {
        try {
          const m = montarEmail(e);
          let anexos: Anexo[] | undefined;
          if (e.tipo === "contest_laudo") {
            if (!e.laudo_caminho) throw new Error("Laudo de contestação não encontrado.");
            const dl = await admin.storage.from("laudos").download(e.laudo_caminho);
            if (dl.error || !dl.data) throw new Error(`Não deu para ler o PDF: ${dl.error?.message ?? "vazio"}`);
            anexos = [{ filename: `Laudo de contestação ${e.codigo ?? ""}`.trim().replace(/[^\w .-]+/g, "-") + ".pdf",
                        content: new Uint8Array(await dl.data.arrayBuffer()), contentType: "application/pdf" }];
          }
          await enviarTitan(e.setor || "suporte", e.para, m.assunto, m.texto, m.html, anexos);
          await admin.rpc("rv_emails_feito", { p_id: e.id, p_ok: true });
          ok++;
        } catch (err) {
          falhas++;
          const msg = err instanceof Error ? err.message : String(err);
          await admin.rpc("rv_emails_feito", { p_id: e.id, p_ok: false, p_erro: msg });
          console.error("email-envio: falhou o e-mail", e.id, e.tipo, msg);
        }
      }
      // Avisos do portal (portal_emails: fechamento, cobrança, laudo liberado, rescisão, aviso geral…), por setor.
      const { data: dp, error: ep } = await admin.rpc("rv_portal_emails_pegar", { p_limite: 30 });
      if (ep) console.error("email-envio: fila do portal:", ep.message);
      for (const e of (dp ?? []) as AvisoPortal[]) {
        try {
          const m = (e.origem ?? "").startsWith("campanha:") ? montarCampanha(e) : (e.origem ?? "").startsWith("resc_parte") ? montarParte(e) : montarAviso(e);
          await enviarTitan(e.setor === "financeiro" ? "financeiro" : "suporte", e.para, m.assunto, m.texto, m.html);
          await admin.rpc("rv_portal_emails_feito", { p_id: e.id, p_ok: true });
          ok++;
        } catch (err) {
          falhas++;
          const msg = err instanceof Error ? err.message : String(err);
          await admin.rpc("rv_portal_emails_feito", { p_id: e.id, p_ok: false, p_erro: msg });
          console.error("email-envio: falhou o aviso", e.id, msg);
        }
      }
      return json({ ok: true, enviados: ok, falhas });
    }
    if (acao === "fechamento_docs") {
      // Documentos do fechamento aprovado, pela caixa do financeiro, em anexo (PDF): fatura, boleto e nota fiscal.
      // tipo "docs" (padrão) = fatura + boleto (+ nota, se já existir); tipo "nota" = só a nota, quando sai depois.
      // `para` (lista) = envio de teste só para esses endereços; sem `para`, vai aos contatos do cadastro
      // (responsável financeiro, gestor da operação e dono; na falta, o e-mail financeiro).
      const mes = String(corpo?.mes ?? ""), imob = String(corpo?.imob ?? ""); const tipo = corpo?.tipo === "nota" ? "nota" : "docs";
      if (!/^\d{4}-\d{2}$/.test(mes) || !imob) throw new ErroHttp(400, "Informe mes (AAAA-MM) e imob.");
      const [{ data: lote }, { data: im }] = await Promise.all([
        admin.from("portal_lotes").select("mes,imob_id,total,desconto_valor,desconto_desc,desconto_portal,desconto_pct,desconto_motivo,aprovado,aprovado_em,cobranca,nota_fiscal,pix,vencimento").eq("mes", mes).eq("imob_id", imob).maybeSingle(),
        admin.from("portal_imobiliarias").select("id,nome,cidade,regiao,cnpj,extra,email_fin,contato_fin_nome,contato_fin_email,contato_op_email,contato_dono_email").eq("id", imob).maybeSingle()]);
      if (!lote || !im) throw new ErroHttp(404, "Fechamento não encontrado.");
      const teste = Array.isArray(corpo?.para) && corpo.para.length > 0;
      if (!teste && !lote.aprovado) throw new ErroHttp(400, "O fechamento ainda não foi aprovado.");
      const ehEmail = (x: unknown) => /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(String(x ?? "").trim());
      const dest = [...new Set((teste ? corpo.para : [im.contato_fin_email, im.contato_op_email, im.contato_dono_email]).map((x: unknown) => String(x ?? "").trim().toLowerCase()).filter(ehEmail))] as string[];
      if (!dest.length && !teste) for (const x of String(im.email_fin ?? "").split(/[;,\s]+/)) if (ehEmail(x) && !dest.includes(x.toLowerCase())) dest.push(x.toLowerCase());
      if (!dest.length) throw new ErroHttp(400, "Cadastre os contatos da imobiliária (financeiro, operação ou dono) para enviar os documentos.");
      const baixar = async (u: string | null | undefined, nome: string): Promise<Anexo | null> => {
        if (!u || !/^https:\/\//.test(u)) return null;
        try {
          const r = await fetch(u, { signal: AbortSignal.timeout(20000) }); if (!r.ok) return null;
          const b = new Uint8Array(await r.arrayBuffer());
          if (b.length < 5 || b.length > 8_000_000 || String.fromCharCode(...b.slice(0, 4)) !== "%PDF") return null;
          return { filename: nome, content: b, contentType: "application/pdf" };
        } catch { return null; }
      };
      const ref = `${im.nome} ${mes}`.replace(/[^\w .-]+/g, "-");
      const notaOk = !!(lote.nota_fiscal?.pdf && !["ERRO", "ERROR", "CANCELED"].includes(lote.nota_fiscal.status));
      const nota = notaOk ? await baixar(lote.nota_fiscal.pdf, `Nota fiscal ${lote.nota_fiscal?.numero ?? ""} ${ref}.pdf`.replace(/\s+/g, " ")) : null;
      if (tipo === "nota" && !nota) throw new ErroHttp(400, "A nota fiscal deste fechamento ainda não tem PDF.");
      const anexos: Anexo[] = [];
      if (tipo === "docs") {
        const { data: linhas, error: el } = await admin.from("portal_vistorias").select("inicio,imovel,tipo,frustrada,m2,m2_txt,valor_manual,moveis,ativo").eq("mes", mes).eq("imob_id", imob).eq("cobrar", true).order("inicio");
        if (el) throw new ErroHttp(500, `Linhas do fechamento: ${el.message}`);
        // deno-lint-ignore no-explicit-any
        const vivas = (linhas ?? []).filter((r: any) => r.ativo !== false);
        if (vivas.length) anexos.push({ filename: `Fatura ${ref}.pdf`, content: await faturaPdf(lote, im, vivas), contentType: "application/pdf" });
        const boleto = await baixar(lote.cobranca?.boleto, `Boleto ${ref}.pdf`); if (boleto) anexos.push(boleto);
      }
      if (nota) anexos.push(nota);
      const m = montarFechamentoDocs(lote, im, { teste, tipo, fatura: anexos.some((a) => a.filename.startsWith("Fatura")), boleto: anexos.some((a) => a.filename.startsWith("Boleto")), nota: !!nota });
      let ok = 0; const falhou: string[] = [];
      for (const para of dest) { try { await enviarTitan("financeiro", para, m.assunto, m.texto, m.html, anexos); ok++; } catch (e) { falhou.push(e instanceof Error ? e.message : String(e)); } }
      if (!teste) await admin.from("portal_fechamento_envios").upsert({ mes, imob_id: imob, tipo, em: new Date().toISOString(), para: dest.length, enviados: ok, com_nota: !!nota, anexos: anexos.map((a) => a.filename), erro: falhou[0] ?? null }, { onConflict: "mes,imob_id,tipo" });
      return json({ ok: falhou.length === 0, enviados: ok, falhas: falhou.length, erros: falhou.slice(0, 3), anexos: anexos.map((a) => a.filename), teste, tipo });
    }
    throw new ErroHttp(400, "Ação desconhecida.");
  } catch (e) {
    const status = e instanceof ErroHttp ? e.status : 500;
    const msg = e instanceof Error ? e.message : String(e);
    console.error("email-envio:", status, msg);
    return json({ ok: false, erro: msg }, status);
  }
});

// ---------------------------------------------------------------------------
// Modelos em HTML (arte aprovada pelo Tiago em 25/11/2026). Tabelas e estilo na linha: é o que os leitores de
// e-mail (Gmail, Outlook, celular) mostram igual.

interface DadosEmail {
  id: number; tipo: string; para: string; setor: string; nome: string | null; papel: string | null; enviada_em: string | null;
  codigo: string | null; tipo_vistoria: string; endereco: string; imob_nome: string | null; imob_whats: string | null;
  imob_email: string | null; itens: number; mantidos: number; corrigidos: number; nps_token: string | null; vistoria_id: string | null; link?: string | null;
  laudo_caminho?: string | null; laudo_versao?: number | null;
}

const PORTAL = "https://portal.renovavistoria.com.br";
const PETROLEO = "#0f6e6e";
const MAR = "#1b2e4f", LAR = "#F26B1D", FUNDO = "#f2f4f8", TXT = "#26324a", SUAVE = "#6b7486";
const CUIDADOS: [string, string][] = [
  ["Ar-condicionado", "limpe os filtros a cada 30 dias e faça a higienização completa com técnico habilitado ao menos uma vez por ano."],
  ["Banheiros", "ventile o ambiente após o banho para evitar mofo e não descarte papel, absorventes ou outros objetos no vaso sanitário."],
  ["Calhas, ralos e sifões", "limpe periodicamente para evitar entupimentos, infiltrações e mau cheiro, principalmente antes da época de chuvas."],
  ["Pisos e mobília", "use protetores nos pés dos móveis, evite arrastá-los e limpe com produtos neutros, sem materiais abrasivos."],
  ["Portas, azulejos e rejunte", "evite pregos e fitas adesivas, limpe o rejunte com produto adequado e não deixe as portas baterem com o vento."],
  ["Teto", "observe sinais de umidade, manchas ou trincas e comunique a administradora assim que surgirem, evitando danos maiores."],
  ["Tela de proteção", "verifique periodicamente a fixação e o estado da tela; não apoie objetos nela nem permita que crianças ou animais se pendurem."],
  ["Aquecedor", "faça a manutenção preventiva anual com técnico habilitado e mantenha o ambiente ventilado."],
];
const TIPO_VIST: Record<string, string> = { entrada: "Entrada", saida: "Saída", revistoria: "Revistoria", constatacao: "Constatação" };

const esc = (t: unknown) => String(t ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
const primeiroNome = (n: string | null) => (n ?? "").trim().split(/\s+/)[0] ?? "";
const dataHora = (iso: string | null) => (iso ? new Date(iso).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit" }).replace(",", " às") : "");

function casca(pre: string, corpo: string, fin = false) {
  return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head><body style="margin:0;background:${FUNDO}">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${FUNDO};padding:24px 0;font-family:Arial,Helvetica,sans-serif"><tr><td align="center">
<div style="display:none;max-height:0;overflow:hidden">${esc(pre)}</div>
<table role="presentation" width="600" cellpadding="0" cellspacing="0" style="max-width:600px;width:100%;background:#ffffff;border-radius:14px;overflow:hidden">
<tr><td style="background:${MAR};padding:22px 28px"><span style="font-size:22px;font-weight:bold;color:#ffffff;letter-spacing:.5px">Renova</span><span style="font-size:11px;color:#c9d2e3;letter-spacing:2px;margin-left:8px">${fin ? "VISTORIAS · FINANCEIRO" : "VISTORIAS"}</span></td></tr>
<tr><td style="height:4px;background:${fin ? PETROLEO : LAR}"></td></tr>
${corpo}
<tr><td style="padding:18px 28px 24px;border-top:1px solid #e6e9ef;font-size:12px;color:${SUAVE};line-height:18px">${fin
  ? "Renova Vistorias · Financeiro · financeiro@renovavistoria.com.br<br>Dúvidas sobre valores? Responda este e-mail."
  : "Renova Vistorias · suporte@renovavistoria.com.br<br>Este e-mail foi enviado automaticamente pelo portal da Renova."}</td></tr>
</table></td></tr></table></body></html>`;
}
const bloco = (t: string) => `<tr><td style="padding:26px 28px 6px;color:${TXT};font-size:15px;line-height:23px">${t}</td></tr>`;
const selo = (t: string, cor: string) => `<span style="display:inline-block;background:${cor};color:#fff;font-size:12px;font-weight:bold;padding:5px 11px;border-radius:999px;letter-spacing:.3px">${t}</span>`;
const titulo = (t: string) => `<h1 style="font-size:23px;color:${MAR};margin:16px 0 10px">${t}</h1>`;
function ficha(linhas: [string, string][]) {
  const tr = linhas.filter(([, b]) => b).map(([a, b]) => `<tr><td style="padding:6px 0;color:${SUAVE};font-size:13px;width:130px">${esc(a)}</td><td style="padding:6px 0;color:${TXT};font-size:13px;font-weight:bold">${esc(b)}</td></tr>`).join("");
  return `<tr><td style="padding:10px 28px"><table width="100%" cellpadding="0" cellspacing="0" style="background:#f6f8fb;border-radius:10px;padding:8px 16px">${tr}</table></td></tr>`;
}
const botao = (t: string, href: string, cor = LAR) => `<tr><td style="padding:14px 28px 8px"><a href="${esc(href)}" style="display:inline-block;background:${cor};color:#fff;text-decoration:none;font-weight:bold;font-size:15px;padding:13px 24px;border-radius:10px">${t}</a></td></tr>`;
function guia() {
  const itens = CUIDADOS.map(([a, b]) => `<tr><td style="padding:7px 0;border-bottom:1px solid #f0e3d8;font-size:13.5px;line-height:20px;color:${TXT}"><b style="color:${LAR}">${a}:</b> ${b}</td></tr>`).join("");
  return `<tr><td style="padding:18px 28px 8px"><table width="100%" cellpadding="0" cellspacing="0" style="background:#fff7f1;border:1px solid #f6d6bf;border-radius:12px;padding:16px 18px">
<tr><td style="font-size:17px;font-weight:bold;color:${LAR};padding-bottom:4px">DICAS PARA UMA LOCAÇÃO TRANQUILA</td></tr>
<tr><td style="font-size:13px;color:${SUAVE};padding-bottom:8px">Guia prático de uso do imóvel · as mesmas orientações do laudo de entrada</td></tr>${itens}</table></td></tr>`;
}
function nps(token: string) {
  const cel = Array.from({ length: 11 }, (_, n) => `<td align="center" style="padding:2px"><a href="${PORTAL}/avaliar.html?t=${encodeURIComponent(token)}&amp;n=${n}" style="display:block;width:38px;line-height:38px;border-radius:8px;text-decoration:none;font-weight:bold;font-size:14px;color:#fff;background:${n <= 6 ? "#d9534f" : n <= 8 ? "#f0ad4e" : "#2e9e5b"}">${n}</a></td>`).join("");
  return `<tr><td style="padding:22px 28px 6px"><table width="100%" cellpadding="0" cellspacing="0" style="background:#f6f8fb;border-radius:12px;padding:16px 14px">
<tr><td style="font-size:16px;font-weight:bold;color:${MAR};padding:0 4px 4px">Avalie nosso serviço</td></tr>
<tr><td style="font-size:13px;color:${SUAVE};padding:0 4px 10px">De 0 a 10, quanto você recomendaria a Renova Vistorias? É só tocar na nota.</td></tr>
<tr><td><table cellpadding="0" cellspacing="0" align="center"><tr>${cel}</tr></table></td></tr>
<tr><td style="font-size:11px;color:${SUAVE};padding:6px 4px 0"><span style="float:left">Nada provável</span><span style="float:right">Muito provável</span></td></tr></table></td></tr>`;
}

const reais = (v: unknown) => "R$ " + Number(v ?? 0).toLocaleString("pt-BR", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const MESES = ["janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro"];
const mesExtenso = (m: string) => `${MESES[Number(m.slice(5, 7)) - 1] ?? m} de ${m.slice(0, 4)}`;
const diaBr = (d: unknown) => { const t = String(d ?? "").slice(0, 10); return /^\d{4}-\d{2}-\d{2}$/.test(t) ? t.split("-").reverse().join("/") : ""; };
/** E-mail dos documentos do fechamento aprovado (caixa do financeiro). */
// deno-lint-ignore no-explicit-any
export function montarFechamentoDocs(lote: any, im: any, o: { teste?: boolean; tipo?: string; fatura?: boolean; boleto?: boolean; nota?: boolean } = {}): { assunto: string; html: string; texto: string } {
  const mes = mesExtenso(String(lote.mes)); const cob = lote.cobranca ?? null; const nf = lote.nota_fiscal ?? null;
  const valor = cob?.valor ?? (Number(lote.total ?? 0) - Number(lote.desconto_portal ?? 0));
  const venc = diaBr(cob?.vencimento ?? lote.pix?.vencimento ?? lote.vencimento);
  const nome = primeiroNome(im.contato_fin_nome); const ola = nome ? `Olá, ${esc(nome)}.` : "Olá.";
  const tag = o.teste ? selo("E-MAIL DE TESTE", LAR) + " " : "";
  if (o.tipo === "nota") {
    const html = casca(`Nota fiscal do fechamento de ${mes}.`,
      bloco(`${tag}${selo("NOTA FISCAL", PETROLEO)}${titulo(`Nota fiscal do fechamento de ${esc(mes)}`)}${ola} Segue <b>em anexo (PDF)</b> a nota fiscal do fechamento de <b>${esc(im.nome)}</b> referente a ${esc(mes)}.`)
      + ficha([["Imobiliária", String(im.nome ?? "")], ["Referência", mes], ["Nota fiscal", nf?.numero ? `nº ${nf.numero}` : "em anexo"], ["Valor", reais(valor)]])
      + bloco(`<span style="font-size:13px;color:${SUAVE}">A fatura e o boleto deste fechamento foram enviados no e-mail anterior.</span>`), true);
    return { assunto: `Nota fiscal do fechamento de ${mes} | ${im.nome}`, html,
      texto: `${o.teste ? "[E-MAIL DE TESTE] " : ""}Olá${nome ? ", " + nome : ""}. Segue em anexo a nota fiscal${nf?.numero ? " nº " + nf.numero : ""} do fechamento de ${im.nome} referente a ${mes}.\n\nRenova Vistorias · Financeiro` };
  }
  const lista = [o.fatura ? "a fatura" : "", o.boleto ? "o boleto" : "", o.nota ? "a nota fiscal" : ""].filter(Boolean);
  const juntos = lista.length > 1 ? lista.slice(0, -1).join(", ") + " e " + lista[lista.length - 1] : (lista[0] ?? "");
  const frase = (juntos ? `${lista.length > 1 ? "Seguem" : "Segue"} <b>em anexo (PDF)</b> ${juntos}.` : "Os documentos estão no portal.")
    + (o.nota ? "" : " <b>A nota fiscal será enviada em outro e-mail assim que for emitida.</b>");
  const html = casca(`Fechamento de ${mes}: ${lista.map((x) => x.replace(/^(a|o) /, "")).join(", ") || "documentos"}.`,
    bloco(`${tag}${selo("FECHAMENTO APROVADO", PETROLEO)}${titulo(`Documentos do fechamento de ${esc(mes)}`)}${ola} O fechamento de <b>${esc(im.nome)}</b> referente a ${esc(mes)} foi aprovado. ${frase}`)
    + ficha([["Imobiliária", String(im.nome ?? "")], ["Referência", mes], ["Valor", reais(valor)], ["Vencimento", venc], ["Nota fiscal", o.nota ? (nf?.numero ? `nº ${nf.numero}` : "em anexo") : "será enviada depois"]])
    + (cob?.link ? botao("Pagar por boleto ou Pix", String(cob.link), PETROLEO) : "")
    + botao("Conferir no portal", `${PORTAL}/`, MAR)
    + bloco(`<span style="font-size:13px;color:${SUAVE}">Em caso de divergência, responda este e-mail antes do vencimento.</span>`), true);
  const texto = `${o.teste ? "[E-MAIL DE TESTE] " : ""}Olá${nome ? ", " + nome : ""}. O fechamento de ${im.nome} referente a ${mes} foi aprovado.\n\nValor: ${reais(valor)}${venc ? `\nVencimento: ${venc}` : ""}\nEm anexo: ${lista.map((x) => x.replace(/^(a|o) /, "")).join(", ") || "nenhum documento"}.${o.nota ? "" : "\nA nota fiscal será enviada em outro e-mail assim que for emitida."}\nPortal: ${PORTAL}/${cob?.link ? `\nPagamento (boleto ou Pix): ${cob.link}` : ""}\n\nRenova Vistorias · Financeiro`;
  return { assunto: `Fechamento de ${mes} | ${im.nome}`, html, texto };
}

const TIPO_FAT: Record<string, string> = { ENTRADA: "Entrada", SAIDA: "Saída", REVISTORIA: "Revistoria", CONSTATACAO: "Constatação", TELHADO: "Telhado", AVULSA: "Avulsa" };
/** Fatura do fechamento em PDF (mesmos dados da "Fatura (PDF)" do portal: linhas cobradas, descontos, taxa e total). */
// deno-lint-ignore no-explicit-any
export async function faturaPdf(lote: any, im: any, linhas: any[]): Promise<Uint8Array> {
  const pdf = await PDFDocument.create(); const f = await pdf.embedFont(StandardFonts.Helvetica); const fb = await pdf.embedFont(StandardFonts.HelveticaBold);
  const L = 595.28, A = 841.89, M = 40; const marinho = rgb(0.094, 0.184, 0.314), cinza = rgb(0.37, 0.42, 0.49), linhaCor = rgb(0.86, 0.89, 0.93), fundo = rgb(0.96, 0.97, 0.98), verde = rgb(0.06, 0.43, 0.43);
  // só caracteres que a fonte padrão do PDF tem
  const limpo = (t: unknown) => String(t ?? "").replace(/[‐-―]/g, "-").replace(/[‘’]/g, "'").replace(/[“”]/g, '"').replace(/\s+/g, " ").replace(/[^\x20-\x7E -ÿ]/g, "").trim();
  // deno-lint-ignore no-explicit-any
  const cabe = (t: string, fonte: any, tam: number, larg: number) => { let x = limpo(t); if (fonte.widthOfTextAtSize(x, tam) <= larg) return x; while (x.length > 1 && fonte.widthOfTextAtSize(x + "...", tam) > larg) x = x.slice(0, -1); return x + "..."; };
  const dia = (t: unknown) => { const x = String(t ?? "").slice(0, 10); return /^\d{4}-\d{2}-\d{2}$/.test(x) ? x.split("-").reverse().join("/") : limpo(t).slice(0, 10); };
  const mes = mesExtenso(String(lote.mes)); const cob = lote.cobranca ?? null;
  const sub = linhas.reduce((s, r) => s + Number(r.valor_manual ?? 0) + Number(r.moveis ?? 0), 0);
  const desc = Number(lote.desconto_valor ?? 0), descP = Number(lote.desconto_portal ?? 0), taxa = Number(cob?.taxa ?? 0);
  const total = (lote.total != null ? Number(lote.total) : sub - desc) - descP;
  const aPagar = taxa && cob?.valor ? Number(cob.valor) : total;
  const venc = diaBr(cob?.vencimento ?? lote.pix?.vencimento ?? lote.vencimento);
  const num = `FAT-${String(lote.mes).replace("-", "")}-${String(lote.imob_id).slice(0, 12).toUpperCase()}`;
  let pg = pdf.addPage([L, A]); let y = A;
  // deno-lint-ignore no-explicit-any
  const txt = (t: string, x: number, yy: number, tam = 9, fonte: any = f, cor = marinho) => pg.drawText(limpo(t), { x, y: yy, size: tam, font: fonte, color: cor });
  // deno-lint-ignore no-explicit-any
  const dir = (t: string, xDir: number, yy: number, tam = 9, fonte: any = f, cor = marinho) => { const x = limpo(t); pg.drawText(x, { x: xDir - fonte.widthOfTextAtSize(x, tam), y: yy, size: tam, font: fonte, color: cor }); };
  // cabeçalho
  pg.drawRectangle({ x: 0, y: A - 62, width: L, height: 62, color: marinho }); pg.drawRectangle({ x: 0, y: A - 66, width: L, height: 4, color: verde });
  txt("Renova", M, A - 38, 20, fb, rgb(1, 1, 1)); txt("VISTORIAS · FINANCEIRO", M + 78, A - 36, 8, f, rgb(0.79, 0.82, 0.89));
  dir(`Nº ${num}`, L - M, A - 30, 10, fb, rgb(1, 1, 1)); dir(`Emissão: ${new Date().toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" })}`, L - M, A - 46, 8.5, f, rgb(0.79, 0.82, 0.89));
  y = A - 96; txt("Fatura de serviços", M, y, 17, fb); y -= 15; txt(`Vistorias imobiliárias · fechamento de ${mes}`, M, y, 9.5, f, cinza);
  if (venc) { dir(`Vencimento: ${venc}`, L - M, A - 92, 10.5, fb); }
  if (lote.aprovado) dir(`Aprovada pela imobiliária${lote.aprovado_em ? " em " + dia(lote.aprovado_em) : ""}`, L - M, A - 107, 8.5, fb, verde);
  // prestador e tomador
  y -= 18; const hCx = 62; pg.drawRectangle({ x: M, y: y - hCx, width: L - 2 * M, height: hCx, color: fundo });
  const meio = L / 2 + 6;
  txt("Prestador", M + 10, y - 14, 8.5, fb); txt("RENOVA GESTÃO DE SERVIÇOS IMOBILIÁRIOS LTDA", M + 10, y - 26, 8); txt("CNPJ 31.821.337/0001-93", M + 10, y - 37, 8, f, cinza); txt("Av. Ipanema, 348 · Sala 01 · Vila Nova Sorocaba · Sorocaba/SP", M + 10, y - 48, 7.5, f, cinza);
  const cnpjT = String(im.extra?.cnpj ?? im.cnpj ?? "");
  txt("Tomador", meio, y - 14, 8.5, fb); txt(cabe(String(im.extra?.razao_social || im.nome || lote.imob_id), f, 8, L - M - meio - 10), meio, y - 26, 8);
  if (cnpjT) txt(`CNPJ ${cnpjT}`, meio, y - 37, 8, f, cinza); if (im.cidade || im.regiao) txt(String(im.cidade || im.regiao), meio, y - (cnpjT ? 48 : 37), 8, f, cinza);
  y -= hCx + 18;
  // tabela
  const cData = M + 4, cImov = M + 58, cTipo = M + 322, dM2 = M + 412, dVal = M + 468, dMov = L - M - 4; const lImov = cTipo - cImov - 8;
  const cabecalho = () => { pg.drawRectangle({ x: M, y: y - 5, width: L - 2 * M, height: 17, color: marinho }); const br = rgb(1, 1, 1);
    txt("Data", cData, y, 8, fb, br); txt("Imóvel", cImov, y, 8, fb, br); txt("Tipo", cTipo, y, 8, fb, br); dir("M2", dM2, y, 8, fb, br); dir("Valor", dVal, y, 8, fb, br); dir("Móveis", dMov, y, 8, fb, br); y -= 18; };
  const novaPagina = () => { pg = pdf.addPage([L, A]); y = A - M - 8; };
  cabecalho();
  for (const r of linhas) {
    if (y < M + 30) { novaPagina(); cabecalho(); }
    txt(dia(r.inicio), cData, y, 8); txt(cabe(String(r.imovel ?? ""), f, 8, lImov), cImov, y, 8);
    txt(r.frustrada ? "Frustrada" : (TIPO_FAT[String(r.tipo)] ?? limpo(r.tipo)), cTipo, y, 8); dir(String(r.m2 ?? r.m2_txt ?? ""), dM2, y, 8, f, cinza);
    dir(reais(r.valor_manual), dVal, y, 8, fb); if (Number(r.moveis ?? 0)) dir(reais(r.moveis), dMov, y, 8);
    pg.drawLine({ start: { x: M, y: y - 4 }, end: { x: L - M, y: y - 4 }, thickness: 0.5, color: linhaCor }); y -= 14;
  }
  // totais
  const porTipo = new Map<string, number>(); for (const r of linhas) { const k = r.frustrada ? "Frustrada" : (TIPO_FAT[String(r.tipo)] ?? limpo(r.tipo)); porTipo.set(k, (porTipo.get(k) ?? 0) + 1); }
  const resumo: [string, string][] = [[`${linhas.length} vistorias (${[...porTipo].map(([k, n]) => `${k}: ${n}`).join(" · ")})`, reais(sub)]];
  if (desc) resumo.push([`Desconto${lote.desconto_desc ? " · " + lote.desconto_desc : ""}`, `- ${reais(desc)}`]);
  if (descP) resumo.push([`Desconto${lote.desconto_pct ? " de " + String(Number(lote.desconto_pct)).replace(".", ",") + "%" : ""}${lote.desconto_motivo ? " · " + lote.desconto_motivo : ""}`, `- ${reais(descP)}`]);
  if (taxa) resumo.push([`Taxa do boleto${cob?.com_nota ? " e da nota fiscal" : ""}`, `+ ${reais(taxa)}`]);
  if (y < M + 40 + resumo.length * 15 + 70) novaPagina();
  y -= 8; const xT = L / 2 - 20;
  for (const [a, b] of resumo) { txt(cabe(a, f, 8.5, L - M - xT - 80), xT, y, 8.5, f, cinza); dir(b, L - M - 6, y, 9, fb); pg.drawLine({ start: { x: xT, y: y - 5 }, end: { x: L - M, y: y - 5 }, thickness: 0.5, color: linhaCor }); y -= 16; }
  pg.drawRectangle({ x: xT - 6, y: y - 8, width: L - M - xT + 6, height: 22, color: marinho }); txt("TOTAL A PAGAR", xT, y - 1, 9.5, fb, rgb(1, 1, 1)); dir(reais(aPagar), L - M - 6, y - 2, 12, fb, rgb(1, 1, 1));
  y -= 36; txt("Pagamento", M, y, 11, fb); y -= 14;
  txt(`Pagamento${venc ? " até " + venc : ""}, ${lote.pix && !cob ? "por Pix" : "por boleto bancário ou Pix"}, conforme o contrato.`, M, y, 8.5); y -= 12;
  txt("Em caso de atraso, a partir do dia seguinte ao vencimento: multa de 2% e juros de 1% ao mês.", M, y, 8.5); y -= 16;
  txt("Relatório detalhado das vistorias disponível no Portal Renova (Financeiro), onde cada linha pode ser conferida e comentada.", M, y, 7.5, f, cinza);
  const pags = pdf.getPages(); pags.forEach((p, k) => { const t = `Renova Vistorias · ${num} · página ${k + 1} de ${pags.length}`; p.drawText(limpo(t), { x: M, y: 22, size: 7, font: f, color: cinza }); });
  return await pdf.save();
}

export function montarEmail(e: DadosEmail): { assunto: string; html: string; texto: string } {
  const nome = primeiroNome(e.nome);
  const vist = [TIPO_VIST[e.tipo_vistoria] ?? "", e.codigo ?? ""].filter(Boolean).join(" · ");
  const base: [string, string][] = [["Imóvel", e.endereco], ["Vistoria", vist], ["Administradora", e.imob_nome ?? ""]];
  const itens = `${e.itens} ${e.itens === 1 ? "item" : "itens"}`;
  const contatoImob = [e.imob_nome, e.imob_whats, e.imob_email].filter(Boolean).join(" · ");
  // link de acompanhamento (o mesmo do laudo; locador e locatário entram com o próprio CPF)
  const acomp = e.link ? botao("Acompanhar a contestação", e.link, LAR) + bloco(`<span style="font-size:12px;color:#777">Abra o link e informe o seu CPF para ver cada item e as respostas da Renova.</span>`) : "";
  const acompTxt = e.link ? ` Acompanhe pelo link, informando o seu CPF: ${e.link}` : "";
  switch (e.tipo) {
    case "contest_recebida_loc":
      return {
        assunto: `Contestação recebida${e.codigo ? " | " + e.codigo : ""}`,
        texto: `Olá${nome ? `, ${nome}` : ""}. Sua contestação foi recebida e está em análise pela Renova Vistorias. Assim que terminarmos, você recebe um novo e-mail.${acompTxt}`,
        html: casca("Sua contestação foi recebida e está em análise.",
          bloco(`${selo("CONTESTAÇÃO RECEBIDA", MAR)}${titulo(`Obrigado por entrar em contato${nome ? `, ${esc(nome)}` : ""}!`)}Sua contestação foi <b>recebida</b> e já está <b>em análise</b> pela equipe da Renova Vistorias. Conferimos cada item com as fotos e os registros da vistoria e, assim que terminarmos, você recebe um novo e-mail.`)
          + ficha([...base, ["Itens contestados", `${itens} · enviada em ${dataHora(e.enviada_em)}`]]) + acomp + guia()),
      };
    case "contest_recebida_prop":
      return {
        assunto: `Contestação recebida${e.codigo ? " | " + e.codigo : ""}`,
        texto: `Olá${nome ? `, ${nome}` : ""}. Sua contestação já está com um especialista da Renova. Fale direto com a Renova: suporte@renovavistoria.com.br.${acompTxt}`,
        html: casca("Atendimento exclusivo da Renova para o proprietário.",
          bloco(`${selo("ATENDIMENTO EXCLUSIVO", LAR)}${titulo(`${nome ? `${esc(nome)}, recebemos` : "Recebemos"} sua contestação`)}Como proprietário, você tem um <b>canal direto</b> com a nossa equipe. Sua contestação já está com um especialista da Renova, que acompanha pessoalmente cada item e retorna assim que concluir a análise.`)
          + ficha([...base, ["Itens contestados", `${itens} · enviada em ${dataHora(e.enviada_em)}`]]) + acomp
          + bloco(`<b style="color:${MAR}">Fale direto com a Renova</b><br>Responda este e-mail ou escreva para <a href="mailto:suporte@renovavistoria.com.br" style="color:${LAR};font-weight:bold">suporte@renovavistoria.com.br</a>. Seu atendimento tem prioridade.`)
          + botao("Falar com a Renova", "mailto:suporte@renovavistoria.com.br", MAR)),
      };
    case "contest_avaliada_loc":
      return {
        assunto: `Contestação analisada${e.codigo ? " | " + e.codigo : ""}`,
        texto: `Olá${nome ? `, ${nome}` : ""}. Sua contestação foi avaliada com sucesso. Entre em contato com a administradora do seu contrato${e.imob_nome ? ` (${e.imob_nome})` : ""} para mais informações.${acompTxt}`,
        html: casca("Sua contestação foi avaliada.",
          bloco(`${selo("CONTESTAÇÃO AVALIADA", "#2e9e5b")}${titulo("Sua contestação foi avaliada com sucesso")}Olá${nome ? `, ${esc(nome)}` : ""}. Concluímos a análise da sua contestação. Para saber o resultado e os próximos passos, <b>entre em contato com a administradora do seu contrato</b>.`)
          + ficha([...base, ["Contato", contatoImob]]) + acomp + (e.nps_token ? nps(e.nps_token) : "")),
      };
    case "contest_avaliada_prop":
      return {
        assunto: `Contestação analisada${e.codigo ? " | " + e.codigo : ""}`,
        texto: `Olá${nome ? `, ${nome}` : ""}. Concluímos a análise da sua contestação. Fale direto com a Renova: suporte@renovavistoria.com.br.${acompTxt}`,
        html: casca("A Renova concluiu a análise da sua contestação.",
          bloco(`${selo("ATENDIMENTO EXCLUSIVO", LAR)}${titulo("Concluímos a análise da sua contestação")}Olá${nome ? `, ${esc(nome)}` : ""}. Nosso especialista concluiu a análise de cada item. Para o resultado e os próximos passos, fale com a administradora do contrato ou direto com a Renova, pelo seu canal exclusivo.`)
          + ficha([...base, ["Itens analisados", itens]]) + acomp
          + botao("Falar com a Renova", "mailto:suporte@renovavistoria.com.br", MAR)),
      };
    case "contest_avaliada_imob": {
      const quem = e.papel === "locador" ? "pelo proprietário" : "pela locatária ou locatário";
      const resumo = [itens, e.mantidos ? `${e.mantidos} mantido${e.mantidos === 1 ? "" : "s"}` : "", e.corrigidos ? `${e.corrigidos} corrigido${e.corrigidos === 1 ? "" : "s"} no laudo` : ""].filter(Boolean).join(" · ");
      return {
        assunto: `Contestação analisada${e.codigo ? " | " + e.codigo : ""}`,
        texto: `A Renova concluiu a análise da contestação enviada ${quem}${e.nome ? ` (${e.nome})` : ""}. Veja a análise no portal: ${PORTAL}/#painelv=/contestacoes`,
        html: casca("A Renova concluiu a análise de uma contestação do seu contrato.",
          bloco(`${selo("CÓPIA PARA A ADMINISTRADORA", MAR)}${titulo("Contestação analisada pela Renova")}A Renova concluiu a análise da contestação enviada ${quem}${e.nome ? ` <b>${esc(e.nome)}</b>` : ""}. ${e.papel === "locador" ? "" : "O locatário foi orientado a falar com a administradora para saber o resultado."}`)
          + ficha([...base, ["Itens analisados", resumo]])
          + botao("Ver a análise da Renova", `${PORTAL}/#painelv=/contestacoes`)),
      };
    }
    case "contest_laudo":
      return {
        assunto: `Laudo de contestação${e.codigo ? " | " + e.codigo : ""}`,
        texto: `Olá. Segue em anexo o laudo de contestação da vistoria ${vist}${e.endereco ? ` (${e.endereco})` : ""}, com os itens contestados e a análise da Renova Vistorias.\n\nDúvidas? Responda este e-mail.`,
        html: casca("Segue em anexo o laudo de contestação.",
          bloco(`${selo("LAUDO DE CONTESTAÇÃO", MAR)}${titulo("Laudo de contestação em anexo")}Olá. Segue <b>em anexo (PDF)</b> o laudo de contestação desta vistoria, com cada item contestado e a análise da Renova Vistorias.`)
          + ficha([...base, ["Itens analisados", itens], ["Versão do laudo", e.laudo_versao ? String(e.laudo_versao) : ""]])
          + bloco(`Dúvidas? É só responder este e-mail ou escrever para <a href="mailto:suporte@renovavistoria.com.br" style="color:${LAR};font-weight:bold">suporte@renovavistoria.com.br</a>.`)),
      };
    default:
      throw new Error(`Tipo de e-mail desconhecido: ${e.tipo}`);
  }
}

// ---------------------------------------------------------------------------
// Avisos do portal (portal_emails). Só há assunto e texto: o modelo escolhe selo, cor e botão pelo assunto e destaca
// o valor ("R$ …") e o vencimento ("vencimento dd/mm/aaaa") quando o texto traz.

interface AvisoPortal {
  id: number; para: string; assunto: string; texto: string | null; tab: string | null; ref: string | null;
  origem: string | null; setor: string; imob_nome: string | null;
}

function seloAviso(assunto: string): [string, string] {
  const a = assunto.toLowerCase();
  if (a.startsWith("lembrete")) return ["LEMBRETE", LAR];
  if (a.includes("vence hoje")) return ["VENCE HOJE", "#c0392b"];
  if (a.includes("pagamento") && a.includes("recebido")) return ["PAGAMENTO RECEBIDO", "#2e9e5b"];
  if (a.includes("repasse") && a.includes("pago")) return ["REPASSE PAGO", "#2e9e5b"];
  if (a.includes("cobrança") || a.includes("boleto")) return ["COBRANÇA", PETROLEO];
  if (a.includes("demonstrativo")) return ["DEMONSTRATIVO", PETROLEO];
  if (a.includes("fechamento")) return ["FECHAMENTO DO MÊS", PETROLEO];
  if (a.includes("laudo liberado")) return ["LAUDO LIBERADO", "#2e9e5b"];
  if (a.includes("contesta")) return ["CONTESTAÇÃO", MAR];
  if (a.includes("rescis")) return ["RESCISÃO", MAR];
  return ["AVISO DA RENOVA", MAR];
}
function botaoAviso(assunto: string, fin: boolean): string {
  const a = assunto.toLowerCase();
  if (a.includes("aguardando") || a.includes("disponível") && a.includes("fechamento")) return "Conferir e aprovar";
  if (a.includes("vence hoje")) return "Pagar agora";
  if (a.includes("cobrança")) return "Abrir boleto e Pix";
  if (a.includes("confira o seu fechamento") || a.includes("demonstrativo")) return "Conferir e dar OK";
  return fin ? "Ver no portal" : "Abrir o portal";
}

export function montarAviso(e: AvisoPortal): { assunto: string; html: string; texto: string } {
  const fin = e.setor === "financeiro";
  const geral = (e.origem ?? "").startsWith("aviso:");
  const texto = (e.texto ?? "").trim();
  const [rot, cor] = geral ? ["AVISO DA RENOVA", MAR] : seloAviso(e.assunto);
  const valor = texto.match(/R\$\s?[\d.,]+/)?.[0]?.replace(/\s/, " ");
  const venc = texto.match(/vencimento\s+(\d{2}\/\d{2}\/\d{4})/i)?.[1];
  const ola = e.imob_nome ? `Olá, equipe da <b>${esc(e.imob_nome)}</b>.<br>` : "";
  const corpoTexto = esc(texto).replace(/\n/g, "<br>");
  const caixaValor = valor
    ? `<tr><td style="padding:10px 28px"><table width="100%" cellpadding="0" cellspacing="0" style="background:#eef7f7;border:1px solid #cfe7e7;border-radius:12px;padding:16px 18px">
<tr><td style="font-size:12px;color:${SUAVE};letter-spacing:.5px">VALOR</td><td align="right" style="font-size:12px;color:${SUAVE};letter-spacing:.5px">${venc ? "VENCIMENTO" : ""}</td></tr>
<tr><td style="font-size:28px;font-weight:bold;color:${PETROLEO}">${esc(valor)}</td><td align="right" style="font-size:18px;font-weight:bold;color:${MAR}">${esc(venc ?? "")}</td></tr></table></td></tr>`
    : "";
  return {
    assunto: e.assunto,
    texto: `${e.imob_nome ? `Olá, equipe da ${e.imob_nome}.\n` : ""}${texto}\n\nPortal Renova: ${PORTAL}`,
    html: casca(e.assunto,
      bloco(`${selo(rot, cor)}${titulo(esc(e.assunto))}${ola}${corpoTexto}`) + caixaValor
      + botao(geral ? "Abrir o portal" : botaoAviso(e.assunto, fin), PORTAL, fin ? LAR : MAR), fin),
  };
}

// ---------------------------------------------------------------------------
// Aviso às partes da rescisão (locatário, proprietário e fiador). O texto nunca traz dado pessoal: só a novidade e o
// link de acompanhamento (a pessoa entra confirmando o CPF). Tiago, 05/12/2026.
export function montarParte(e: AvisoPortal): { assunto: string; html: string; texto: string } {
  const texto = (e.texto ?? "").trim();
  const link = texto.match(/https:\/\/portal\.renovavistoria\.com\.br\/rescisao\?t=[0-9a-f]+/)?.[0] ?? `${PORTAL}/rescisao`;
  const semLink = texto.replace(link, "").replace(/\n{3,}/g, "\n\n");
  const paragrafos = semLink.split(/\n\n+/).map((x) => x.trim()).filter(Boolean)
    .filter((x) => !/^Por segurança, os detalhes ficam/i.test(x) && !/^Para entrar, confirme/i.test(x));
  const assinatura = paragrafos.length > 1 && /^Renova Vistorias/.test(paragrafos[paragrafos.length - 1]) ? paragrafos.pop()! : "Renova Vistorias";
  const corpo = paragrafos.map((x) => esc(x).replace(/\n/g, "<br>")).join("<br><br>");
  const titulo2 = e.assunto.replace(/\s·\srescisão nº.*$/, "");
  return {
    assunto: e.assunto,
    texto,
    html: casca(titulo2,
      bloco(`${selo("RESCISÃO", MAR)}${titulo(esc(titulo2))}${corpo}`)
      + botao("Abrir meu acompanhamento", link, LAR)
      + `<tr><td style="padding:4px 28px 18px;font-size:12.5px;color:${SUAVE};line-height:19px">Por segurança, os detalhes ficam só no link. Para entrar, confirme com o seu CPF. Este link é pessoal: não compartilhe.<br>${esc(assinatura)}</td></tr>`),
  };
}

// ---------------------------------------------------------------------------
// Campanha "A nova Renova" (aprovada pelo Tiago em 25/11/2026): 30/11, 01/12 e 02/12 às 9h, pela suporte@, para o
// grupo "todos" de cada imobiliária. origem = "campanha:<dia>:<imob>"; a arte fica no portal (img/campanha).

const CAMPANHA: Record<string, { pre: string; paragrafos: string[]; antesAgora?: [string, string][]; guia?: string[]; fecho?: string[] }> = {
  "1": {
    pre: "Algo novo está chegando…",
    paragrafos: [
      "Estamos preparando uma mudança grande na forma como a sua imobiliária trabalha com a Renova. Nada de manual novo, nada de complicação. Só mais agilidade.",
      "Fique de olho no seu e-mail nos próximos dias.",
    ],
  },
  "2": {
    pre: "Falta pouco.",
    paragrafos: [
      "Passamos os últimos meses refazendo tudo por dentro: o app, o painel, a forma como o laudo é produzido e entregue. Tudo para que a sua equipe gaste menos tempo esperando e mais tempo fechando contrato.",
      "Amanhã, você vai ver.",
    ],
  },
  "3": {
    pre: "Chegou a nova Renova.",
    paragrafos: ["Hoje apresentamos o resultado. Veja o que mudou:"],
    antesAgora: [
      ["O laudo podia levar dias para chegar.", "A inteligência artificial revisa cada laudo, e a vistoria é liberada em até 40 minutos depois de realizada."],
      ["Acompanhar uma vistoria era perguntar “e aí, já foi?”.", "Você acompanha o status no painel, do agendamento ao laudo pronto."],
      ["A contestação ia e voltava por WhatsApp.", "Locador, locatário e imobiliária recebem por e-mail cada etapa da contestação e a avaliação final."],
      ["Os detalhes do imóvel (telhado, drone, chaves) se perdiam no caminho.", "Os detalhes ficam registrados no agendamento, e as chaves são fotografadas em todo laudo."],
      ["Os avisos chegavam para qualquer pessoa da equipe.", "O financeiro recebe o que é do financeiro, e o operacional recebe o que é do operacional."],
    ],
    guia: [
      "Na rescisão, a sua imobiliária envia um link para o inquilino, que acompanha tudo pelo celular:",
      "• a data final e o prazo de cada etapa, sempre à vista;",
      "• um checklist de devolução montado a partir da vistoria de entrada;",
      "• o pedido de orçamento de reparo e a contestação do laudo, no mesmo lugar.",
      "Menos ligação, menos dúvida e menos retrabalho para a sua equipe. O link é gerado no painel, na própria rescisão.",
    ],
    fecho: ["Qualquer dúvida, é só responder este e-mail."],
  },
};

export function montarCampanha(e: AvisoPortal): { assunto: string; html: string; texto: string } {
  const dia = (e.origem ?? "").split(":")[1] ?? "";
  const c = CAMPANHA[dia];
  if (!c) throw new Error(`Campanha desconhecida: ${e.origem}`);
  const img = `${PORTAL}/img/campanha/nova-renova-${dia}.jpg`;
  const ola = e.imob_nome ? `Olá, equipe da <b>${esc(e.imob_nome)}</b>.` : "Olá!";
  const p = (t: string) => `<p style="margin:0 0 14px">${t}</p>`;
  let corpo = `<tr><td style="padding:0;line-height:0"><a href="${PORTAL}"><img src="${img}" width="600" alt="${esc(c.pre)}" style="display:block;width:100%;max-width:600px;height:auto;border:0"></a></td></tr>`;
  corpo += bloco(p(ola) + c.paragrafos.map(p).join(""));
  let txt = `${e.imob_nome ? `Olá, equipe da ${e.imob_nome}.` : "Olá!"}\n\n${c.paragrafos.join("\n\n")}`;
  if (c.antesAgora) {
    const linhas = c.antesAgora.map(([a, b]) => `<tr><td style="padding:12px 0;border-bottom:1px solid #e6e9ef">
<div style="font-size:12px;color:${SUAVE};letter-spacing:.5px">ANTES</div><div style="font-size:14px;color:${SUAVE};line-height:20px;margin-bottom:8px">${esc(a)}</div>
<div style="font-size:12px;color:${LAR};font-weight:bold;letter-spacing:.5px">AGORA</div><div style="font-size:15px;color:${TXT};line-height:22px;font-weight:bold">${esc(b)}</div></td></tr>`).join("");
    corpo += `<tr><td style="padding:0 28px"><table width="100%" cellpadding="0" cellspacing="0">${linhas}</table></td></tr>`;
    txt += "\n\n" + c.antesAgora.map(([a, b]) => `Antes: ${a}\nAgora: ${b}`).join("\n\n");
  }
  if (c.guia) {
    corpo += `<tr><td style="padding:26px 28px 6px"><div style="font-size:12px;font-weight:bold;color:${LAR};letter-spacing:2px">NOVIDADE</div>
<h2 style="font-size:22px;color:${MAR};margin:6px 0 0">Guia da Rescisão</h2></td></tr>
<tr><td style="padding:12px 28px 0"><a href="${PORTAL}"><img src="${PORTAL}/img/campanha/guia-rescisao.jpg" width="544" alt="Guia da Rescisão no celular do inquilino" style="display:block;width:100%;max-width:544px;height:auto;border:0;border-radius:12px"></a></td></tr>`;
    corpo += bloco(c.guia.map(p).join(""));
    txt += "\n\nNOVIDADE: Guia da Rescisão\n" + c.guia.join("\n");
  }
  if (c.fecho) {
    corpo += bloco(c.fecho.map(p).join(""));
    txt += "\n\n" + c.fecho.map((t) => t.replace(/<[^>]+>/g, "")).join("\n\n");
  }
  if (dia === "3") corpo += botao("Acessar o novo painel", PORTAL, LAR);
  corpo += `<tr><td style="height:14px"></td></tr>`;
  txt += `\n\nPortal Renova: ${PORTAL}\n\nEquipe Renova Vistorias`;
  return { assunto: e.assunto, texto: txt, html: casca(c.pre, corpo) };
}
