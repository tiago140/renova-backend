// Renova · função "whatsapp": envia os avisos do portal pelo WhatsApp oficial (Meta Cloud API).
// - O banco põe as mensagens na fila (portal_whats) e chama {acao:'enviar'} a cada minuto (pg_cron).
// - A Meta chama esta mesma URL (webhook) para confirmar entrega/leitura e para repassar respostas dos clientes.
// - O portal (equipe) usa: estado, salvar (Master), desconectar (Master), criar_modelos, teste, avulsa, reenviar.
// Os dados da conta da Meta ficam só em portal_segredos (tabela que o navegador não lê).
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";

const GRAPH = "https://graph.facebook.com/v23.0";
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const URL_FUNCAO = (Deno.env.get("SUPABASE_URL") || "").replace(/\/$/, "") + "/functions/v1/whatsapp";

// Modelos de mensagem (a Meta exige modelo aprovado para a empresa puxar a conversa).
// Categoria UTILIDADE: aviso ligado a um serviço já contratado. Texto em português, variáveis {{n}}.
const LINK_RESC = "https://portal.renovavistoria.com.br/rescisao?t=";
// botao: true = botão fixo "Abrir o portal"; link: botão com o link pessoal da parte (o token vai como variável do botão).
const MODELOS: { nome: string; corpo: string; exemplo: string[]; botao: boolean; link?: { texto: string; base: string; exemplo: string } }[] = [
  { nome: "renova_fechamento_aprovar", botao: true, exemplo: ["outubro 2026"],
    corpo: "Olá! O fechamento das vistorias de {{1}} da Renova Vistorias está disponível no portal, aguardando a sua conferência e aprovação. Assim que for aprovado, o boleto é emitido na hora." },
  { nome: "renova_cobranca_emitida", botao: true, exemplo: ["outubro 2026", "1.250,00", "10/11/2026"],
    corpo: "Olá! A cobrança das vistorias de {{1}} da Renova Vistorias foi emitida no valor de R$ {{2}}, com vencimento em {{3}}. O boleto e o Pix estão no portal, em Financeiro." },
  { nome: "renova_boleto_vence_hoje", botao: true, exemplo: ["outubro 2026", "1.250,00"],
    corpo: "Olá! O boleto das vistorias de {{1}} da Renova Vistorias, no valor de R$ {{2}}, vence hoje. O boleto e o Pix estão no portal, em Financeiro." },
  { nome: "renova_boleto_vencido", botao: true, exemplo: ["outubro 2026", "10/11/2026"],
    corpo: "Olá! O boleto das vistorias de {{1}} da Renova Vistorias venceu em {{2}}. Você ainda pode pagar pelo mesmo link, com multa e juros, no portal, em Financeiro." },
  { nome: "renova_demonstrativo_vistoriador", botao: true, exemplo: ["Carlos", "outubro 2026"],
    corpo: "Olá, {{1}}! O seu demonstrativo de {{2}} já está no portal da Renova Vistorias. Confira e toque em Dar OK, ou aponte a divergência, para liberarmos o seu pagamento." },
  { nome: "renova_cobranca_avulsa", botao: false, exemplo: ["Maria", "350,00", "25/10/2026", "https://www.asaas.com/i/abc123"],
    corpo: "Olá, {{1}}! Aqui é da Renova Vistorias. Segue a cobrança da vistoria, no valor de R$ {{2}}, com vencimento em {{3}}. O boleto e o Pix estão neste link: {{4}} . A nota fiscal, quando emitida, chega no seu e-mail. Qualquer dúvida, é só responder esta mensagem." },
  // ---- rescisão: locador e locatário (sem dado pessoal no texto; o link pessoal vai no botão). SQL: rescisao_whatsapp_fixin.sql
  { nome: "renova_resc_link", botao: false, exemplo: ["Imobiliária Exemplo", "41"], link: { texto: "Acompanhar a rescisão", base: LINK_RESC, exemplo: "a1b2c3d4e5f6" },
    corpo: "Olá! A {{1}} abriu o acompanhamento da rescisão nº {{2}} na Renova Vistorias. Pelo link você vê as etapas, os prazos e o laudo, envia documentos e fala com a imobiliária. Para entrar, confirme o seu CPF." },
  { nome: "renova_resc_etapa", botao: false, exemplo: ["41", "Vistoria de saída"], link: { texto: "Ver o próximo passo", base: LINK_RESC, exemplo: "a1b2c3d4e5f6" },
    corpo: "Olá! A rescisão nº {{1}} avançou: a etapa \"{{2}}\" foi concluída. Veja o próximo passo e os prazos no seu link de acompanhamento." },
  { nome: "renova_resc_laudo", botao: false, exemplo: ["41"], link: { texto: "Ler o laudo", base: LINK_RESC, exemplo: "a1b2c3d4e5f6" },
    corpo: "Olá! O laudo da vistoria de saída da rescisão nº {{1}} foi liberado. Leia com calma no seu link de acompanhamento. Se discordar de algum item, você pode contestar por lá, dentro do prazo." },
  { nome: "renova_resc_mensagem", botao: false, exemplo: ["Imobiliária Exemplo", "41"], link: { texto: "Ler a mensagem", base: LINK_RESC, exemplo: "a1b2c3d4e5f6" },
    corpo: "Olá! Há uma nova mensagem da {{1}} na rescisão nº {{2}}. Para ler e responder, abra o seu link de acompanhamento." },
  { nome: "renova_resc_prazo", botao: false, exemplo: ["3", "41", "17/11/2026"], link: { texto: "Ver o que falta", base: LINK_RESC, exemplo: "a1b2c3d4e5f6" },
    corpo: "Olá! Faltam {{1}} dia(s) para o prazo final da rescisão nº {{2}}, em {{3}}. Confira no seu link o que ainda falta para entregar o imóvel sem custo extra." },
  { nome: "renova_resc_termo", botao: false, exemplo: ["41"], link: { texto: "Ler e assinar", base: LINK_RESC, exemplo: "a1b2c3d4e5f6" },
    corpo: "Olá! O termo de entrega das chaves da rescisão nº {{1}} está pronto para a sua assinatura. Leia com calma e assine pelo seu link de acompanhamento." },
  { nome: "renova_resc_orcamento", botao: false, exemplo: ["41", "311,00"], link: { texto: "Ver o pré-orçamento", base: LINK_RESC, exemplo: "a1b2c3d4e5f6" },
    corpo: "Olá! O pré-orçamento de reparo que você pediu na rescisão nº {{1}} está pronto, com total estimado de R$ {{2}}. Os detalhes estão no seu link de acompanhamento." },
];

const segredos = async () => {
  const { data } = await db.from("portal_segredos").select("chave,valor").like("chave", "whats_%");
  return Object.fromEntries((data || []).map((r: any) => [r.chave, r.valor])) as Record<string, string>;
};
const cfgAvisos = async () => (await db.from("portal_avisos_cfg").select("*").eq("id", 1).maybeSingle()).data || {};
const graph = async (s: Record<string, string>, caminho: string, corpo?: unknown, metodo = corpo ? "POST" : "GET") => {
  const r = await fetch(GRAPH + caminho, { method: metodo, headers: { Authorization: "Bearer " + s.whats_token, "Content-Type": "application/json" }, body: corpo ? JSON.stringify(corpo) : undefined });
  const d = await r.json().catch(() => ({}));
  if (!r.ok || d.error) { const e: any = new Error(traduz(d.error) || "Meta: erro " + r.status); e.code = d.error?.code; throw e; }
  return d;
};
function traduz(e: any): string {
  if (!e) return "";
  const c = e.code, m = e.error_user_msg || e.error_data?.details || e.message || "";
  if (c === 190) return "O token da Meta expirou ou é inválido. Gere um token permanente (usuário do sistema) e salve de novo.";
  if (c === 132001) return "Modelo ainda não aprovado pela Meta (ou nome errado). Veja a situação dos modelos no portal.";
  if (c === 131026) return "Esse número não tem WhatsApp ou não pode receber mensagens.";
  if (c === 131047) return "Passaram 24 h desde a última mensagem do cliente; só modelo aprovado pode ser enviado.";
  if (c === 131030) return "Número fora da lista de teste. Na Meta, enquanto o app está em modo de teste, cadastre o número em 'Para'.";
  if (c === 133010) return "O número da Renova ainda não foi registrado na Meta (faltou concluir o cadastro do número).";
  if (c === 131042) return "Falta forma de pagamento na conta do WhatsApp na Meta.";
  if (c === 100 && /phone/i.test(m)) return "Identificação do número (Phone number ID) inválida.";
  return "Meta: " + m;
}
const tel = (t: string) => { let d = String(t || "").replace(/\D/g, "").replace(/^0+/, ""); if (/^\d{10,11}$/.test(d)) d = "55" + d; return /^55\d{10,11}$/.test(d) ? d : ""; };

async function enviarUma(s: Record<string, string>, m: any) {
  const def = MODELOS.find((x) => x.nome === m.modelo);
  const comps: any[] = [{ type: "body", parameters: (m.params || []).map((p: string) => ({ type: "text", text: String(p ?? "").slice(0, 500) || "-" })) }];
  // botão com link pessoal (rescisão): a variável do botão é o token da parte. O botão fixo do portal não leva variável.
  if (def?.link && m.botao) comps.push({ type: "button", sub_type: "url", index: "0", parameters: [{ type: "text", text: String(m.botao) }] });
  const d = await graph(s, `/${s.whats_phone_id}/messages`, { messaging_product: "whatsapp", to: m.para, type: "template", template: { name: m.modelo, language: { code: "pt_BR" }, components: comps } });
  return d.messages?.[0]?.id || null;
}

async function enviarFila(limite = 40) {
  const s = await segredos(); if (!s.whats_token || !s.whats_phone_id) return { enviados: 0, motivo: "sem conta da Meta" };
  const { data: pend } = await db.from("portal_whats").select("*").eq("status", "pendente").order("id").limit(limite);
  let ok = 0, er = 0;
  for (const m of pend || []) {
    const { data: peguei } = await db.from("portal_whats").update({ status: "enviando", atualizado: new Date().toISOString() }).eq("id", m.id).eq("status", "pendente").select("id");
    if (!peguei?.length) continue;
    try {
      const wamid = await enviarUma(s, m);
      await db.from("portal_whats").update({ status: "enviado", wamid, enviado_em: new Date().toISOString(), erro: null, tentativas: m.tentativas + 1, atualizado: new Date().toISOString() }).eq("id", m.id); ok++;
    } catch (e: any) {
      const definitivo = [190, 132001, 131026, 131030, 133010, 131042, 100].includes(e.code) || m.tentativas + 1 >= 3;
      await db.from("portal_whats").update({ status: definitivo ? "erro" : "pendente", erro: String(e.message || e).slice(0, 300), tentativas: m.tentativas + 1, atualizado: new Date().toISOString() }).eq("id", m.id); er++;
      if (e.code === 190) break; // token ruim: nem adianta tentar as outras
    }
  }
  return { enviados: ok, erros: er };
}

// Sem a chave secreta do app salva, o aviso da Meta não tem como ser conferido: quem chama trata como "não configurado" (401).
async function assinaturaOk(req: Request, bruto: string, s: Record<string, string>) {
  if (!s.whats_app_secret) return false;
  const sig = (req.headers.get("x-hub-signature-256") || "").replace(/^sha256=/, "");
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(s.whats_app_secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const h = Array.from(new Uint8Array(await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(bruto)))).map((b) => b.toString(16).padStart(2, "0")).join("");
  return sig.length === h.length && sig === h;
}

async function webhook(b: any) {
  const ST: Record<string, string> = { sent: "enviado", delivered: "entregue", read: "lido", failed: "erro" };
  const ordem = ["pendente", "enviando", "enviado", "entregue", "lido"];
  for (const en of b.entry || []) for (const ch of en.changes || []) {
    const v = ch.value || {};
    for (const st of v.statuses || []) {
      const novo = ST[st.status]; if (!novo || !st.id) continue;
      const { data: m } = await db.from("portal_whats").select("id,status").eq("wamid", st.id).maybeSingle(); if (!m) continue;
      if (novo !== "erro" && ordem.indexOf(novo) <= ordem.indexOf(m.status)) continue; // não volta de "lido" para "entregue"
      await db.from("portal_whats").update({ status: novo, erro: novo === "erro" ? traduz(st.errors?.[0]) || "falhou" : null, atualizado: new Date().toISOString() }).eq("id", m.id);
    }
    const nomes = Object.fromEntries((v.contacts || []).map((c: any) => [c.wa_id, c.profile?.name]));
    for (const msg of v.messages || []) {
      const de = msg.from, nome = nomes[de] || de;
      const txt = msg.type === "text" ? msg.text?.body : msg.type === "button" ? msg.button?.text : `(${msg.type})`;
      const { data: ult } = await db.from("portal_whats").select("nome,origem").eq("para", de).order("id", { ascending: false }).limit(1).maybeSingle();
      await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: `WhatsApp de ${ult?.nome || nome}`, p_texto: `${String(txt || "").slice(0, 400)}\n(+${de} · responda pelo WhatsApp da Renova)`, p_tab: "config", p_ref: null });
    }
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const url = new URL(req.url);
  // 1) Meta confirmando o webhook
  if (req.method === "GET") {
    const s = await segredos();
    if (url.searchParams.get("hub.mode") === "subscribe" && s.whats_verify && url.searchParams.get("hub.verify_token") === s.whats_verify) return new Response(url.searchParams.get("hub.challenge") || "", { status: 200 });
    return new Response("forbidden", { status: 403 });
  }
  const bruto = await req.text(); let b: any = {}; try { b = JSON.parse(bruto || "{}"); } catch { /* vazio */ }
  // 2) Meta avisando entrega, leitura ou resposta
  if (b.object === "whatsapp_business_account") {
    const s = await segredos();
    if (!s.whats_app_secret) return new Response("Webhook não configurado", { status: 401 });
    if (!(await assinaturaOk(req, bruto, s))) return new Response("assinatura inválida", { status: 401 });
    try { await webhook(b); } catch (e) { console.error(e); }
    return new Response("ok", { status: 200 });
  }
  // 3) disparo automático (pg_cron, a cada minuto)
  if (b.acao === "enviar") {
    const s = await segredos();
    if (!s.whats_cron || b.token !== s.whats_cron) return json({ ok: false, motivo: "token" }, 403);
    return json({ ok: true, ...(await enviarFila()) });
  }
  // 4) equipe Renova pelo portal
  const tok = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await db.auth.getUser(tok);
  const quem = (u?.user?.email || "").toLowerCase();
  if (!quem) return json({ ok: false, motivo: "Faça login." }, 401);
  const { data: eu } = await db.from("gestores").select("papel,papeis").eq("email", quem).maybeSingle();
  const meus: string[] = eu ? [eu.papel, ...((eu as any).papeis || [])] : [];
  const master = meus.includes("master"), fin = meus.some((n) => ["master", "adm", "financeiro"].includes(n));
  if (!fin) return json({ ok: false, motivo: "Só o Master, o Adm e o Financeiro mexem no WhatsApp." }, 403);
  if (!(await mfaOk(db, tok, quem))) return json({ ok: false, motivo: MSG_MFA }, 403);
  try {
    const s = await segredos();
    if (b.acao === "estado") {
      const out: any = { ok: true, conectado: !!(s.whats_token && s.whats_phone_id), webhook: URL_FUNCAO, master, tem_app_secret: !!s.whats_app_secret, modelos_portal: MODELOS.map((m) => ({ nome: m.nome, corpo: m.corpo })) };
      if (master) out.verify = s.whats_verify || null;
      if (out.conectado) {
        try { const n = await graph(s, `/${s.whats_phone_id}?fields=display_phone_number,verified_name,quality_rating,code_verification_status,name_status,messaging_limit_tier`); out.numero = { tel: n.display_phone_number, nome: n.verified_name, qualidade: n.quality_rating, nome_status: n.name_status, limite: n.messaging_limit_tier }; } catch (e: any) { out.erro_numero = e.message; }
        if (s.whats_waba_id) { try { const t = await graph(s, `/${s.whats_waba_id}/message_templates?fields=name,status,language,rejected_reason&limit=100`); out.modelos = (t.data || []).map((x: any) => ({ nome: x.name, status: x.status, idioma: x.language, motivo: x.rejected_reason })); } catch (e: any) { out.erro_modelos = e.message; } }
      }
      return json(out);
    }
    if (b.acao === "salvar") {
      if (!master) return json({ ok: false, motivo: "Só o Master conecta a conta da Meta." }, 403);
      const novo: Record<string, string> = {};
      for (const [k, campo, re] of [["whats_token", "token", /^[A-Za-z0-9_\-]{40,600}$/], ["whats_phone_id", "phone_id", /^\d{6,25}$/], ["whats_waba_id", "waba_id", /^\d{6,25}$/], ["whats_app_secret", "app_secret", /^[a-f0-9]{20,64}$/i]] as [string, string, RegExp][]) {
        const v = String(b[campo] ?? "").trim(); if (!v) continue;
        if (!re.test(v)) return json({ ok: false, motivo: `O campo "${campo}" não parece certo. Confira se copiou inteiro.` }, 400);
        novo[k] = v;
      }
      const teste = { ...s, ...novo };
      if (!teste.whats_token || !teste.whats_phone_id || !teste.whats_waba_id) return json({ ok: false, motivo: "Preencha o token, o Phone number ID e o WhatsApp Business Account ID." }, 400);
      const n = await graph(teste, `/${teste.whats_phone_id}?fields=display_phone_number,verified_name`); // confere antes de gravar
      for (const [chave, valor] of Object.entries(novo)) { const { error } = await db.from("portal_segredos").upsert({ chave, valor }, { onConflict: "chave" }); if (error) throw error; }
      try { await graph(teste, `/${teste.whats_waba_id}/subscribed_apps`, {}); } catch { /* assina o app para receber os avisos; se falhar, o webhook manual resolve */ }
      return json({ ok: true, numero: { tel: n.display_phone_number, nome: n.verified_name } });
    }
    if (b.acao === "desconectar") {
      if (!master) return json({ ok: false, motivo: "Só o Master." }, 403);
      await db.from("portal_segredos").delete().in("chave", ["whats_token", "whats_phone_id", "whats_waba_id", "whats_app_secret"]);
      await db.from("portal_avisos_cfg").update({ whats_ativo: false }).eq("id", 1);
      return json({ ok: true });
    }
    if (!s.whats_token || !s.whats_phone_id) return json({ ok: false, motivo: "Conecte primeiro a conta da Meta." }, 400);
    if (b.acao === "criar_modelos") {
      const c: any = await cfgAvisos(); const portal = c.portal_url || "https://gestao-renova.vercel.app/";
      const { data: ex } = { data: await graph(s, `/${s.whats_waba_id}/message_templates?fields=name&limit=100`) };
      const ja = new Set((ex.data || []).map((x: any) => x.name)); const out: any[] = [];
      for (const m of MODELOS) {
        if (ja.has(m.nome)) { out.push({ nome: m.nome, ok: true, ja: true }); continue; }
        const comps: any[] = [{ type: "BODY", text: m.corpo, example: { body_text: [m.exemplo] } }, { type: "FOOTER", text: "Renova Vistorias" }];
        if (m.botao) comps.push({ type: "BUTTONS", buttons: [{ type: "URL", text: "Abrir o portal", url: portal }] });
        else if (m.link) comps.push({ type: "BUTTONS", buttons: [{ type: "URL", text: m.link.texto, url: m.link.base + "{{1}}", example: [m.link.base + m.link.exemplo] }] });
        try { const r = await graph(s, `/${s.whats_waba_id}/message_templates`, { name: m.nome, language: "pt_BR", category: "UTILITY", components: comps }); out.push({ nome: m.nome, ok: true, status: r.status }); }
        catch (e: any) { out.push({ nome: m.nome, ok: false, erro: e.message }); }
      }
      return json({ ok: true, modelos: out });
    }
    if (b.acao === "teste") {
      const para = tel(b.para); if (!para) return json({ ok: false, motivo: "Número inválido. Use DDD + número." }, 400);
      const nome = String(b.nome || "Tiago").split(" ")[0];
      const { data: m, error } = await db.from("portal_whats").insert({ para, nome: "teste", origem: "teste:" + quem, modelo: "renova_demonstrativo_vistoriador", params: [nome, "teste"], resumo: "Mensagem de teste" }).select().single();
      if (error) throw error;
      try { const wamid = await enviarUma(s, m); await db.from("portal_whats").update({ status: "enviado", wamid, enviado_em: new Date().toISOString(), tentativas: 1 }).eq("id", m.id); return json({ ok: true }); }
      catch (e: any) { await db.from("portal_whats").update({ status: "erro", erro: e.message, tentativas: 1 }).eq("id", m.id); return json({ ok: false, motivo: e.message }); }
    }
    if (b.acao === "avulsa") {
      const { data: a } = await db.from("portal_avulsas").select("*").eq("id", b.id).maybeSingle();
      if (!a?.cobranca?.link) return json({ ok: false, motivo: "Gere a cobrança antes de enviar." }, 400);
      const { data: cl } = await db.from("portal_clientes_avulsos").select("nome,telefone").eq("id", a.cliente_id).maybeSingle();
      const para = tel(cl?.telefone || ""); if (!para) return json({ ok: false, motivo: "O cliente não tem WhatsApp válido no cadastro." }, 400);
      const brl = (v: number) => Number(v || 0).toLocaleString("pt-BR", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
      const venc = String(a.cobranca.vencimento || a.vencimento || "").slice(0, 10).split("-").reverse().join("/");
      const { data: m, error } = await db.from("portal_whats").insert({ para, nome: cl?.nome, origem: "avulsa:" + a.id, modelo: "renova_cobranca_avulsa", params: [String(cl?.nome || "").trim().split(" ")[0] || "tudo bem", brl(a.cobranca.valor ?? a.valor), venc, a.cobranca.link], resumo: "Cobrança avulsa" }).select().single();
      if (error) throw error;
      try { const wamid = await enviarUma(s, m); await db.from("portal_whats").update({ status: "enviado", wamid, enviado_em: new Date().toISOString(), tentativas: 1 }).eq("id", m.id); return json({ ok: true }); }
      catch (e: any) { await db.from("portal_whats").update({ status: "erro", erro: e.message, tentativas: 1 }).eq("id", m.id); return json({ ok: false, motivo: e.message }); }
    }
    if (b.acao === "reenviar") {
      const { error } = await db.from("portal_whats").update({ status: "pendente", tentativas: 0, erro: null }).eq("id", b.id).eq("status", "erro"); if (error) throw error;
      return json({ ok: true, ...(await enviarFila(5)) });
    }
    return json({ ok: false, motivo: "ação desconhecida" }, 400);
  } catch (e: any) { return json({ ok: false, motivo: String(e?.message || e) }, 200); }
});
