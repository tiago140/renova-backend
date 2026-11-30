// devolucao — checklist de devolução e pedido de orçamento do INQUILINO (link da rescisão), e as fotos para o MASTER
// montar o pré-orçamento. Tiago 06/11/2026.
//
// Publicar com verificação de JWT DESLIGADA (o link da rescisão não tem login; quem entra é conferido aqui com o
// token do link + CPF, igual à função rescisao):
//   supabase functions deploy devolucao --project-ref xzpgufkdhtsyfiljvosi --no-verify-jwt
//
// Inquilino (POST {t, cpf, acao}):
//   checklist                        itens da entrada que mais geram cobrança. As marcações ficam só no celular dele.
//   upload {nome, tipo}              link para subir uma foto na pasta privada (<rescisão>/privado/)
//   pedir_orcamento {texto, fotos[], termo_versao, aceite: true}   pedido privado (só a Renova vê)
//   meus_orcamentos                  pedidos e pré-orçamentos ENVIADOS a ele
//   apagar {pedido_id}               apaga as fotos do pedido na hora
// Master (Authorization: Bearer <JWT de gestor>):
//   fotos {pedido_id}                links (1 h) das fotos do pedido
//   fixin_pedir {pedido_id}          manda (de novo) o pedido para o App Fixin
//   fixin_sincronizar                traz da Fixin os orçamentos prontos (também pelo cron, com {cron: segredo do Vault})
// Fixin (Tiago 07/11/2026): o pedido do inquilino vai direto para o App Fixin (função renova-garantia, tipo "rescisao").
// Quando o orçamento fica pronto lá, volta como pré-orçamento ENVIADO ao inquilino (aparece no link e sai o WhatsApp).
// Expurgo: em toda chamada, apaga as fotos de pedidos com mais de 90 dias (prometido no termo).
import { createClient } from "npm:@supabase/supabase-js@2";
import { montarChecklist, type LaudoEntrada } from "./checklist.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false, autoRefreshToken: false } });
const BUCKET = "rescisoes";
export const TERMO_VERSAO = "orcamento-2026-11-07";
const FIXIN = "https://nizpjlxgxrrmakoxdlkb.supabase.co/functions/v1/renova-garantia";
const FIXIN_PRONTO = ["enviado", "aprovado", "em_execucao", "finalizado"];

class Falha extends Error { constructor(public st: number, msg: string, public extra: Record<string, unknown> = {}) { super(msg); } }

/** Link + CPF, só o inquilino (mesma regra da função rescisao: CPF conferido dentro do banco, bloqueio após 5 erros). */
async function entrarInquilino(b: Record<string, unknown>) {
  const t = String(b.t ?? "").trim();
  if (!/^[0-9a-f]{20,64}$/.test(t)) throw new Falha(404, "Link inválido.");
  const { data: rs } = await db.from("portal_rescisoes").select("id, numero, imob_id, imovel, cidade, data_limite, inq_nome, status, link_travas, entrada_laudo_lido, agenda_id").eq("tok_inq", t).limit(1);
  const r = rs?.[0];
  if (!r) throw new Falha(404, "Link inválido ou rescisão encerrada.");
  // mesma trava do link da rescisão: só a do inquilino, e só CPF digitado errado conta (rescisao/index.ts)
  const travas = ((r as any).link_travas && typeof (r as any).link_travas === "object") ? (r as any).link_travas : {};
  const tv = travas.inquilino || {};
  const falta = tv.ate ? new Date(tv.ate).getTime() - Date.now() : 0;
  if (falta > 0) { const min = Math.max(1, Math.ceil(falta / 60e3)); throw new Falha(429, `Muitas tentativas com o CPF errado. Tente de novo em ${min} minuto${min > 1 ? "s" : ""} ou fale com a imobiliária.`); }
  const { data: st } = await db.rpc("portal_pii_cpf_link", { p_rid: r.id, p_papel: "inquilino", p_cpf: String(b.cpf ?? "") });
  if (st && st !== "sem" && st !== "ok") {
    if (!String(b.cpf ?? "").replace(/\D/g, "")) throw new Falha(401, "Informe o CPF para entrar.", { pedeCpf: true });
    const n = (tv.n || 0) + 1, bloqueou = n >= 5;
    await db.from("portal_rescisoes").update({ link_travas: { ...travas, inquilino: bloqueou ? { n: 0, ate: new Date(Date.now() + 15 * 60e3).toISOString() } : { n } } }).eq("id", r.id);
    throw new Falha(401, bloqueou ? "CPF não confere. Por segurança, este link fica bloqueado por 15 minutos." : "CPF não confere com o cadastro desta rescisão.", { pedeCpf: true });
  }
  return r as Resc;
}

type Resc = { id: string; numero: number; imob_id: string; imovel: string; cidade: string | null; data_limite: string | null; inq_nome: string | null; status: string; entrada_laudo_lido: string | null; agenda_id: string | null };
type Fixin = { id?: string; numero?: string | number; status?: string; status_txt?: string; total?: number | null; pdf_url?: string | null; prazo_dias?: number | null; erro?: string; pedido_em?: string; consultado_em?: string };

async function chamarFixin(corpo: unknown) {
  const { data: seg } = await db.from("portal_segredos").select("valor").eq("chave", "fixin_token").maybeSingle();
  if (!seg?.valor) throw new Error("Integração com a Fixin não configurada.");
  const r = await fetch(FIXIN, { method: "POST", headers: { "Content-Type": "application/json", "x-renova-token": seg.valor }, body: JSON.stringify(corpo) });
  const j = await r.json().catch(() => ({ ok: false, motivo: "resposta inválida da Fixin" }));
  if (!j.ok) throw new Error("Fixin: " + (j.motivo || r.status));
  return j;
}

/** Manda o pedido do inquilino para o App Fixin (sem nome nem CPF: endereço, texto e as fotos por link de 60 dias). */
async function pedirFixin(pedidoId: string): Promise<Fixin> {
  const { data: p } = await db.from("rv_orcamento_pedidos").select("id, rescisao_id, texto, fotos, situacao, termo_versao").eq("id", pedidoId).maybeSingle();
  if (!p || p.situacao === "apagado") throw new Falha(404, "Pedido não encontrado.");
  // o termo de antes de 07/11/2026 não citava a Fixin: esses pedidos o master orça pelo painel
  if (String(p.termo_versao) < "orcamento-2026-11-07") throw new Falha(409, "Este pedido foi feito com o termo antigo, que não cita a Fixin. Orce pelo painel.");
  const { data: r } = await db.from("portal_rescisoes").select("id, numero, imob_id, imovel, cidade, data_limite").eq("id", p.rescisao_id).maybeSingle();
  if (!r) throw new Falha(404, "Rescisão não encontrada.");
  const { data: im } = await db.from("portal_imobiliarias").select("nome").eq("id", r.imob_id).maybeSingle();
  const paths = ((p.fotos ?? []) as { path: string }[]).map((f) => f.path).filter(Boolean);
  const { data: urls } = paths.length ? await db.storage.from(BUCKET).createSignedUrls(paths, 60 * 60 * 24 * 60) : { data: [] };
  const prazo = r.data_limite ? String(r.data_limite).split("-").reverse().join("/") : "";
  let fixin: Fixin;
  try {
    const j = await chamarFixin({ acao: "criar", solicitante: "Locatário (link da rescisão) · Renova", ocorrencia: {
      id: `orc-${p.id}`, tipo: "rescisao", imovel: [r.imovel, r.cidade].filter(Boolean).join(" · "),
      descricao: `Rescisão nº ${r.numero} · pré-orçamento pedido pelo locatário${prazo ? ` (prazo final ${prazo})` : ""}`,
      relato: String(p.texto ?? ""), imobiliaria: im?.nome || r.imob_id, laudo: null,
      fotos: (urls ?? []).map((x) => x.signedUrl).filter(Boolean) } });
    fixin = { ...j.orcamento, pedido_em: new Date().toISOString() };
  } catch (e) {
    fixin = { erro: String((e as Error).message || e).slice(0, 200), pedido_em: new Date().toISOString() };
  }
  await db.from("rv_orcamento_pedidos").update({ fixin }).eq("id", p.id);
  return fixin;
}

/** Traz da Fixin a situação dos pedidos abertos; orçamento pronto vira pré-orçamento enviado ao inquilino. */
async function sincronizarFixin(rescisaoId?: string) {
  let q = db.from("rv_orcamento_pedidos").select("id, rescisao_id, texto, situacao, fixin").in("situacao", ["recebido", "orcado"]).not("fixin->>id", "is", null);
  if (rescisaoId) q = q.eq("rescisao_id", rescisaoId);
  const { data: abertos } = await q.limit(100);
  if (!abertos?.length) return { atualizados: 0, enviados: 0 };
  const j = await chamarFixin({ acao: "status", ids: abertos.map((p) => (p.fixin as Fixin).id) });
  const porId = new Map(((j.orcamentos ?? []) as Fixin[]).map((o) => [String(o.id), o]));
  let enviados = 0;
  for (const p of abertos) {
    const o = porId.get(String((p.fixin as Fixin).id)); if (!o) continue;
    const fixin: Fixin = { ...(p.fixin as Fixin), ...o, consultado_em: new Date().toISOString() };
    await db.from("rv_orcamento_pedidos").update({ fixin }).eq("id", p.id);
    if (!FIXIN_PRONTO.includes(String(o.status)) || o.total == null) continue;
    const { data: ja } = await db.from("rv_pre_orcamentos").select("id").eq("pedido_id", p.id).limit(1);
    if (ja?.length) continue;
    const total = Number(o.total);
    const { error } = await db.from("rv_pre_orcamentos").insert({
      rescisao_id: p.rescisao_id, pedido_id: p.id, origem: "pedido", situacao: "enviado", enviado_em: new Date().toISOString(),
      itens: [{ ambiente: "", item: `Orçamento Fixin nº ${o.numero ?? ""}`.trim(), descricao: String(p.texto ?? "").slice(0, 300), servico: "Reparos pedidos", unidade: "un", qtd: 1, valor_unit: total, total }],
      total, fixin, criado_por: "fixin",
      obs: `Orçamento feito pela Fixin${o.prazo_dias ? `, prazo de execução de ${o.prazo_dias} dia(s)` : ""}. É uma estimativa: você pode contratar quem quiser.`,
    });
    if (error) { console.error("devolucao: pré-orçamento da Fixin", error); continue; }
    await db.from("rv_orcamento_pedidos").update({ situacao: "enviado" }).eq("id", p.id);
    enviados++;
  }
  return { atualizados: porId.size, enviados };
}

async function exigirGestor(req: Request) {
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  const u = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false } });
  const { data: g } = await u.rpc("app_eh_gestor");
  if (g !== true) throw new Falha(403, "Só a equipe Renova.");
  const { data: eu } = await u.rpc("app_meu_email");
  return String(eu ?? "");
}

async function expurgar() {
  const { data } = await db.from("rv_orcamento_pedidos").select("id, fotos").neq("situacao", "apagado").lt("apagar_em", new Date().toISOString()).limit(20);
  for (const p of data ?? []) await apagarPedido(p.id, p.fotos);
}
// ---------- Orçamento da FixIn ligado à VISTORIA (Tiago, 28/11/2026): sai do acesso rápido da lista de vistorias.
// Vão só o endereço, o código, os reparos apontados e o link do laudo: sem nome nem CPF de ninguém.
async function pedirFixinVistoria(vistoriaId: string, por: string): Promise<{ fixin: Fixin; itens: number }> {
  const { data: ja } = await db.from("rv_vistoria_orcamentos").select("fixin, itens").eq("vistoria_id", vistoriaId).maybeSingle();
  if ((ja?.fixin as Fixin | undefined)?.id) return { fixin: ja!.fixin as Fixin, itens: Number(ja!.itens ?? 0) };
  const { data: v } = await db.from("app_vistorias").select("id, tipo, endereco, snapshot").eq("id", vistoriaId).maybeSingle();
  if (!v) throw new Falha(404, "Vistoria não encontrada.");
  const snap = (v.snapshot ?? {}) as { itens?: Record<string, unknown>[]; ambientes?: Record<string, unknown>[] };
  const amb = new Map((snap.ambientes ?? []).map((a) => [String(a.id), String(a.nome ?? "")]));
  // Mesma classificação do laudo e do parecer comparativo (30/11/2026): a conferida pelo revisor vale sobre a do app.
  // Os reparos vão agrupados por responsável, para a FixIn orçar separado o que é do locatário e o que é do locador.
  const { data: cls } = await db.from("rv_classificacoes").select("item_id, classificacao").eq("vistoria_id", vistoriaId);
  const conferida = new Map((cls ?? []).map((c) => [String(c.item_id), String(c.classificacao)]));
  const semAcento = (t: unknown) => String(t ?? "").trim().toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "");
  const grupoDe = (i: Record<string, unknown>) => {
    const c = conferida.get(String(i.id)) ?? semAcento(i.classificacao);
    return c === "manutencao" ? 1 : c === "alteracao" ? 2 : c === "desgaste" || c === "ja_constava" ? 3 : 0;
  };
  const TITULOS = ["A CARGO DO LOCATÁRIO", "A CARGO DO LOCADOR (estrutura)", "ALTERAÇÃO (locador verifica se autorizou)", "DESGASTE NATURAL OU JÁ CONSTAVA NA ENTRADA (sem cobrança do locatário)"];
  const grupos: string[][] = [[], [], [], []];
  for (const i of (snap.itens ?? []).filter((x) => String(x.reparo ?? "").trim()))
    grupos[grupoDe(i)].push(`${amb.get(String(i.ambiente_id)) || "Imóvel"} › ${String(i.nome ?? "")}: ${String(i.reparo).trim()}`);
  for (const a of snap.ambientes ?? [])
    if (a.faxina === true || String(a.faxina ?? "").toLowerCase() === "true") grupos[0].push(`${String(a.nome ?? "Imóvel")} › Faxina: ${String(a.faxina_texto ?? "").trim() || "Fazer faxina"}`);
  const reparos = grupos.flat();
  if (!reparos.length) throw new Falha(409, "Esta vistoria não tem reparos apontados para orçar.");
  let nLinha = 0;
  const relatoGrupos = grupos.flatMap((g, k) => g.length ? [`${TITULOS[k]}:`, ...g.map((x) => `${++nLinha}. ${x}`), ""] : []);
  const { data: rev } = await db.from("rv_revisoes").select("codigo_rv, imob_id").eq("vistoria_id", vistoriaId).maybeSingle();
  const { data: im } = rev?.imob_id ? await db.from("portal_imobiliarias").select("nome").eq("id", rev.imob_id).maybeSingle() : { data: null };
  const { data: lk } = await db.from("rv_links").select("token").eq("vistoria_id", vistoriaId).eq("tipo", "fotos").is("cancelado_em", null).order("criado_em", { ascending: false }).limit(1);
  const { data: base } = await db.from("rv_ajustes").select("valor").eq("chave", "painel_url").maybeSingle();
  const laudo = lk?.[0]?.token && base?.valor ? `${String(base.valor).replace(/\/+$/, "")}/l/${lk[0].token}` : "";
  let fixin: Fixin;
  try {
    const j = await chamarFixin({ acao: "criar", solicitante: "Renova Vistorias (vistoria de saída)", ocorrencia: {
      id: `vist-${v.id}`, tipo: "rescisao", imovel: String(v.endereco ?? ""),
      descricao: `Vistoria de ${String(v.tipo ?? "saída")} ${rev?.codigo_rv ?? ""} · orçamento dos reparos apontados no laudo`.replace(/\s+/g, " "),
      relato: [...relatoGrupos, ...(laudo ? [`Laudo com as fotos: ${laudo}`] : [])].join("\n").slice(0, 6000),
      imobiliaria: im?.nome || rev?.imob_id || "", laudo: null, fotos: [] } });
    fixin = { ...j.orcamento, pedido_em: new Date().toISOString() };
  } catch (e) {
    fixin = { erro: String((e as Error).message || e).slice(0, 200), pedido_em: new Date().toISOString() };
  }
  const { error } = await db.from("rv_vistoria_orcamentos").upsert({ vistoria_id: vistoriaId, fixin, itens: reparos.length, pedido_por: por, atualizado_em: new Date().toISOString() });
  if (error) throw new Falha(500, "Não foi possível guardar o pedido: " + error.message);
  return { fixin, itens: reparos.length };
}

/** Traz da FixIn a situação dos orçamentos de vistoria ainda abertos (ou de uma vistoria só). */
async function sincronizarFixinVistorias(vistoriaId?: string) {
  let q = db.from("rv_vistoria_orcamentos").select("vistoria_id, fixin").not("fixin->>id", "is", null);
  q = vistoriaId ? q.eq("vistoria_id", vistoriaId) : q.not("fixin->>status", "in", '("finalizado","cancelado","recusado")');
  const { data: abertos } = await q.limit(100);
  if (!abertos?.length) return 0;
  const j = await chamarFixin({ acao: "status", ids: abertos.map((p) => (p.fixin as Fixin).id) });
  const porId = new Map(((j.orcamentos ?? []) as Fixin[]).map((o) => [String(o.id), o]));
  for (const p of abertos) {
    const o = porId.get(String((p.fixin as Fixin).id)); if (!o) continue;
    await db.from("rv_vistoria_orcamentos").update({ fixin: { ...(p.fixin as Fixin), ...o, consultado_em: new Date().toISOString() }, atualizado_em: new Date().toISOString() }).eq("vistoria_id", p.vistoria_id);
  }
  return porId.size;
}

async function apagarPedido(id: string, fotos: { path: string }[]) {
  const paths = (fotos ?? []).map((f) => f.path).filter(Boolean);
  if (paths.length) await db.storage.from(BUCKET).remove(paths);
  await db.from("rv_orcamento_pedidos").update({ situacao: "apagado", fotos: [], apagado_em: new Date().toISOString() }).eq("id", id);
}

async function laudoDaEntrada(r: { entrada_laudo_lido: string | null; agenda_id: string | null }): Promise<LaudoEntrada | null> {
  let id = r.entrada_laudo_lido;
  if (!id && r.agenda_id) {
    const { data } = await db.from("portal_agenda").select("entrada_laudo_lido").eq("id", r.agenda_id).maybeSingle();
    id = (data?.entrada_laudo_lido as string | null) ?? null;
  }
  if (!id) return null;
  const { data } = await db.from("app_laudos_lidos").select("dados").eq("id", id).maybeSingle();
  return (data?.dados as LaudoEntrada | null) ?? null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, motivo: "Use POST." }, 405);
  let b: Record<string, unknown>;
  try { b = await req.json(); } catch { return json({ ok: false, motivo: "Corpo inválido." }, 400); }
  try {
    await expurgar().catch((e) => console.error("devolucao: expurgo", e));

    // ---------- cron (Vault 'devolucao_cron') ou equipe: Fixin
    if (b.acao === "fixin_sincronizar") {
      const { data: okCron } = b.cron ? await db.rpc("rv_cron_confere", { p_nome: "devolucao_cron", p_valor: String(b.cron) }) : { data: false };
      if (okCron !== true) await exigirGestor(req);
      const vist = await sincronizarFixinVistorias().catch((e) => { console.error("devolucao: Fixin vistorias", e); return 0; });
      return json({ ok: true, ...(await sincronizarFixin()), vistorias: vist });
    }
    if (b.acao === "fixin_vistoria" || b.acao === "fixin_vistoria_pedir") {
      const por = await exigirGestor(req);
      const vid = String(b.vistoria_id ?? "");
      if (!/^[0-9a-f-]{36}$/i.test(vid)) throw new Falha(400, "Vistoria inválida.");
      if (b.acao === "fixin_vistoria_pedir") return json({ ok: true, ...(await pedirFixinVistoria(vid, por)) });
      await sincronizarFixinVistorias(vid).catch((e) => console.error("devolucao: Fixin vistoria", e));
      const { data: o } = await db.from("rv_vistoria_orcamentos").select("fixin, itens, criado_em").eq("vistoria_id", vid).maybeSingle();
      const { data: sv } = await db.from("app_vistorias").select("snapshot").eq("id", vid).maybeSingle();
      const n = (((sv?.snapshot ?? {}) as { itens?: Record<string, unknown>[] }).itens ?? []).filter((i) => String(i.reparo ?? "").trim()).length;
      return json({ ok: true, fixin: (o?.fixin as Fixin | undefined) ?? null, itens: o?.itens ?? n, reparos: n });
    }
    if (b.acao === "fixin_pedir") {
      await exigirGestor(req);
      return json({ ok: true, fixin: await pedirFixin(String(b.pedido_id ?? "")) });
    }
    // ---------- master
    if (b.acao === "fotos") {
      await exigirGestor(req);
      const { data: p } = await db.from("rv_orcamento_pedidos").select("fotos").eq("id", String(b.pedido_id ?? "")).maybeSingle();
      const paths = ((p?.fotos ?? []) as { path: string; nome?: string }[]).map((f) => f.path);
      const { data: urls } = paths.length ? await db.storage.from(BUCKET).createSignedUrls(paths, 3600) : { data: [] };
      return json({ ok: true, fotos: (urls ?? []).map((x, i) => ({ url: x.signedUrl, nome: (p?.fotos as { nome?: string }[])[i]?.nome ?? null })) });
    }

    // ---------- inquilino
    const r = await entrarInquilino(b);
    if (b.acao === "checklist") {
      const l = await laudoDaEntrada(r);
      if (!l) return json({ ok: true, sem_entrada: true });
      return json({ ok: true, ...montarChecklist(l) });
    }
    if (r.status !== "ativa") throw new Falha(409, "Esta rescisão não está mais ativa.");
    if (b.acao === "upload") {
      if (!/^image\//.test(String(b.tipo ?? ""))) throw new Falha(400, "Envie fotos.");
      const nome = String(b.nome ?? "foto").normalize("NFD").replace(/[^\w.\-]+/g, "_").slice(-60);
      const path = `${r.id}/privado/${crypto.randomUUID()}-${nome}`;
      const { data, error } = await db.storage.from(BUCKET).createSignedUploadUrl(path);
      if (error) throw error;
      return json({ ok: true, path, token: data.token });
    }
    if (b.acao === "pedir_orcamento") {
      if (b.aceite !== true || b.termo_versao !== TERMO_VERSAO) throw new Falha(400, "Leia e aceite o termo para enviar.");
      const fotos = (Array.isArray(b.fotos) ? b.fotos : []).slice(0, 20)
        .map((f) => ({ path: String((f as { path?: string }).path ?? ""), nome: String((f as { nome?: string }).nome ?? "").slice(0, 120) }))
        .filter((f) => f.path.startsWith(`${r.id}/privado/`));
      const texto = String(b.texto ?? "").trim().slice(0, 2000);
      if (!fotos.length && !texto) throw new Falha(400, "Escreva o que quer orçar ou envie fotos.");
      const { data: novo, error } = await db.from("rv_orcamento_pedidos").insert({
        rescisao_id: r.id, nome: r.inq_nome, texto, fotos, termo_versao: TERMO_VERSAO, termo_aceito_em: new Date().toISOString(),
      }).select("id").single();
      if (error) throw error;
      await pedirFixin(novo.id).catch((e) => console.error("devolucao: Fixin", e)); // falhou: o master manda de novo pelo painel
    }
    if (b.acao === "apagar") {
      const { data: p } = await db.from("rv_orcamento_pedidos").select("id, fotos").eq("id", String(b.pedido_id ?? "")).eq("rescisao_id", r.id).maybeSingle();
      if (!p) throw new Falha(404, "Pedido não encontrado.");
      await apagarPedido(p.id, p.fotos);
    }
    if (["pedir_orcamento", "apagar", "meus_orcamentos"].includes(String(b.acao))) {
      if (b.acao === "meus_orcamentos") await sincronizarFixin(r.id).catch((e) => console.error("devolucao: Fixin", e));
      const [{ data: ps }, { data: os }] = await Promise.all([
        db.from("rv_orcamento_pedidos").select("id, texto, fotos, situacao, criado_em, apagar_em, fixin").eq("rescisao_id", r.id).order("criado_em", { ascending: false }),
        db.from("rv_pre_orcamentos").select("id, itens, total, obs, enviado_em, fixin").eq("rescisao_id", r.id).eq("situacao", "enviado").order("enviado_em", { ascending: false }),
      ]);
      return json({ ok: true, termo_versao: TERMO_VERSAO,
        pedidos: (ps ?? []).map((p) => ({ ...p, fotos: (p.fotos as unknown[]).length,
          fixin: p.fixin && (p.fixin as Fixin).id ? { numero: (p.fixin as Fixin).numero, status_txt: (p.fixin as Fixin).status_txt } : null })),
        orcamentos: (os ?? []).map((o) => ({ ...o, fixin: undefined, pdf_url: (o.fixin as Fixin | null)?.pdf_url ?? null })) });
    }
    throw new Falha(400, "Ação desconhecida.");
  } catch (e) {
    if (e instanceof Falha) return json({ ok: false, motivo: e.message, ...e.extra }, e.st);
    console.error("devolucao", e);
    return json({ ok: false, motivo: "Não foi possível agora. Tente de novo." }, 500);
  }
});
