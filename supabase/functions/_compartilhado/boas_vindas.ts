// E-mail de boas-vindas da imobiliária aprovada (Tiago, 03/12/2026): ao aprovar o cadastro do cliente, o servidor
// manda ao responsável (login ADM) a aprovação, o link "Criar minha senha", o link do portal e os treinamentos em
// anexo (Guia de uso, Onboarding e Financeiro da imobiliária). Sai pela caixa do suporte no Titan, como os demais
// e-mails da Renova (email-envio). Os PDFs ficam publicados no portal (/materiais/) e são baixados na hora do envio;
// se algum não baixar, o e-mail sai assim mesmo, com o link dele no corpo.
import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";

export const PORTAL = "https://portal.renovavistoria.com.br/";

export const TREINAMENTOS = [
  { arquivo: "materiais/renova-guia-de-uso.pdf", nome: "Renova - Guia de uso do sistema.pdf", titulo: "Guia de uso do sistema" },
  { arquivo: "materiais/renova-onboarding.pdf", nome: "Renova - Onboarding de imobiliarias.pdf", titulo: "Onboarding de imobiliárias" },
  { arquivo: "materiais/renova-financeiro-imobiliaria.pdf", nome: "Renova - Financeiro da imobiliaria.pdf", titulo: "Financeiro da imobiliária" },
];

// Mesmo título codificado do email-envio (assuntoPadrao): "Renova Vistorias | Assunto", sem quebrar acentos.
function assunto(t: string): string {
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

const esc = (s: string) => s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

async function baixar(url: string): Promise<Uint8Array | null> {
  const ct = new AbortController(); const t = setTimeout(() => ct.abort(), 15000);
  try {
    const r = await fetch(url, { signal: ct.signal });
    if (!r.ok) return null;
    const b = new Uint8Array(await r.arrayBuffer());
    return b.length > 1000 && b[0] === 0x25 && b[1] === 0x50 ? b : null; // começa com "%P" (PDF)
  } catch { return null; } finally { clearTimeout(t); }
}

export interface BoasVindas { para: string; nome: string; imob: string; link: string | null }

/** Monta e manda o e-mail. Devolve quantos anexos foram. Erro de envio sobe para quem chamou. */
export async function enviarBoasVindas(o: BoasVindas): Promise<{ anexos: number; faltaram: string[] }> {
  const senha = Deno.env.get("TITAN_SENHA_SUPORTE") ?? "";
  if (!senha) throw new Error("Falta a senha da caixa do suporte (segredo TITAN_SENHA_SUPORTE).");
  const de = "suporte@renovavistoria.com.br";
  const arquivos = await Promise.all(TREINAMENTOS.map(async (t) => ({ ...t, url: PORTAL + t.arquivo, bytes: await baixar(PORTAL + t.arquivo) })));
  const anexos = arquivos.filter((a) => a.bytes).map((a) => ({ filename: a.nome, content: a.bytes!, contentType: "application/pdf", encoding: "binary" as const }));
  const faltaram = arquivos.filter((a) => !a.bytes).map((a) => a.titulo);
  const primeiro = (o.nome || "").trim().split(/\s+/)[0] || "tudo bem";

  const passoSenha = o.link
    ? `1. Crie a sua senha por este link (uso único, vale por pouco tempo):\n${o.link}\nSe o link vencer, entre no portal e use "Esqueci a senha" com o e-mail ${o.para}.`
    : `1. Este e-mail já tinha acesso ao portal: entre com a senha que você já usa. Se não lembrar, use "Esqueci a senha" na tela de entrada.`;
  const listaTxt = arquivos.map((a) => `- ${a.titulo}${a.bytes ? " (em anexo)" : `: ${a.url}`}`).join("\n");
  const texto = `Olá, ${primeiro}!

O cadastro da ${o.imob} na Renova Vistorias foi aprovado. Você é o administrador da imobiliária no portal.

${passoSenha}

2. Acesse o portal: ${PORTAL}
Entre com o e-mail ${o.para} e a sua senha. Lá você pede vistorias, acompanha a agenda, baixa as vistorias prontas, trata contestações e rescisões e aprova o fechamento do mês.

3. Treinamentos:
${listaTxt}

Dúvidas, pedidos e contestações: responda este e-mail ou fale com o suporte (suporte@renovavistoria.com.br).

Renova Vistorias`;

  const botao = (href: string, rotulo: string) => `<a href="${esc(href)}" style="display:inline-block;background:#255EC9;color:#FFFFFF;text-decoration:none;font-weight:700;padding:12px 22px;border-radius:8px">${rotulo}</a>`;
  const listaHtml = arquivos.map((a) => `<li style="margin:4px 0">${esc(a.titulo)}${a.bytes ? " <span style=\"color:#5E6B7E\">(em anexo)</span>" : ` · <a href="${esc(a.url)}">abrir</a>`}</li>`).join("");
  const html = `<!doctype html><html><body style="margin:0;background:#EEF3FC;font-family:Arial,Helvetica,sans-serif;color:#0F1F36">
<div style="max-width:600px;margin:0 auto;padding:24px 16px">
<div style="background:#0F1F36;color:#FBFCFE;border-radius:12px 12px 0 0;padding:22px 26px"><div style="font-size:22px;font-weight:800">Renova</div><div style="font-size:11px;letter-spacing:3px;color:#A9B8CC">VISTORIAS IMOBILIÁRIAS</div></div>
<div style="background:#FFFFFF;border-radius:0 0 12px 12px;padding:26px">
<p style="font-size:12px;letter-spacing:2px;color:#255EC9;font-weight:700;margin:0 0 6px">CADASTRO APROVADO</p>
<h1 style="font-size:24px;margin:0 0 14px">Bem-vindo à Renova, ${esc(primeiro)}!</h1>
<p style="font-size:15px;line-height:1.5;margin:0 0 18px">O cadastro da <b>${esc(o.imob)}</b> foi aprovado. Você é o administrador da imobiliária no portal.</p>
<p style="font-size:15px;font-weight:700;margin:0 0 8px">1. Crie a sua senha</p>
${o.link
    ? `<p style="margin:0 0 8px">${botao(o.link, "Criar minha senha")}</p><p style="font-size:13px;color:#5E6B7E;line-height:1.5;margin:0 0 18px">O link é de uso único e vale por pouco tempo. Se vencer, entre no portal e use <b>Esqueci a senha</b> com o e-mail ${esc(o.para)}.</p>`
    : `<p style="font-size:14px;line-height:1.5;margin:0 0 18px">Este e-mail já tinha acesso: entre com a senha que você já usa. Se não lembrar, use <b>Esqueci a senha</b> na tela de entrada.</p>`}
<p style="font-size:15px;font-weight:700;margin:0 0 8px">2. Acesse o portal</p>
<p style="margin:0 0 8px">${botao(PORTAL, "Abrir o portal Renova")}</p>
<p style="font-size:13px;color:#5E6B7E;line-height:1.5;margin:0 0 18px">Entre com o e-mail ${esc(o.para)}. No portal você pede vistorias, acompanha a agenda, baixa as vistorias prontas, trata contestações e rescisões e aprova o fechamento do mês.</p>
<p style="font-size:15px;font-weight:700;margin:0 0 8px">3. Treinamentos</p>
<ul style="font-size:14px;line-height:1.5;margin:0 0 18px;padding-left:20px">${listaHtml}</ul>
<p style="font-size:13px;color:#5E6B7E;line-height:1.5;margin:0">Dúvidas, pedidos e contestações: responda este e-mail ou fale com o suporte (suporte@renovavistoria.com.br).</p>
</div></div></body></html>`;

  const cliente = new SMTPClient({ connection: { hostname: "smtp.titan.email", port: 465, tls: true, auth: { username: de, password: senha } } });
  try {
    await cliente.send({ from: `Renova Vistorias <${de}>`, to: o.para, subject: assunto(`Cadastro aprovado | ${o.imob}`), content: texto, html,
      ...(anexos.length ? { attachments: anexos } : {}) });
  } finally {
    try { await cliente.close(); } catch { /* conexão já caiu */ }
  }
  return { anexos: anexos.length, faltaram };
}
