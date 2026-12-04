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
const FIXIN_APROVADO = ["aprovado", "em_execucao", "finalizado"];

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
type Fixin = { id?: string; numero?: string | number; status?: string; status_txt?: string; total?: number | null; pdf_url?: string | null; prazo_dias?: number | null; erro?: string; pedido_em?: string; consultado_em?: string; formato?: string; pdf2_url?: string | null; expira_em?: string | null; rodada?: number; expirado?: boolean; hash_itens?: string; mudou_em?: string;
  aprovado_em?: string | null; aprovado_por?: string; aprovado_no_painel_em?: string; pagar_url?: string; rv_codigo?: string; itens?: { ambiente: string; servico: string; descricao: string | null; valor: number }[] };

/** O que vai para o orçamento: a mesma regra do laudo de saída. Entra o item com reparo escrito e também o item
 *  alterado, novo ou reprovado (o vistoriador costuma escrever o reparo dentro da descrição: "..., fazer reparo"). */
function textoReparo(i: Record<string, unknown>): string {
  const r = String(i.reparo ?? "").trim();
  if (r) return r;
  return ["alterado", "novo", "reprovado"].includes(String(i.situacao ?? "").toLowerCase()) ? String(i.descricao ?? "").trim() : "";
}

type ItemFixin = { ambiente: string; servico: string; descricao: string; responsavel: "locatario" | "locador" };

const semAcentoF = (t: unknown) => String(t ?? "").trim().toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "");
const CONECTIVOS = new Set(["de", "da", "do", "das", "dos", "e", "com", "em", "na", "no", "a", "o"]);
/** Nome do ambiente como o laudo escreve (snapshot_para_laudo.nome_padrao): iniciais maiúsculas, conectivos em minúscula. */
function nomeComoNoLaudo(t: unknown): string {
  const x = String(t ?? "").replace(/\s+/g, " ").trim();
  if (!x) return "";
  let primeira = true;
  return x.split(/(\s+|[-–/()])/).map((p) => {
    if (!p || !/\p{L}/u.test(p)) return p;
    const r = !primeira && CONECTIVOS.has(p.toLowerCase()) ? p.toLowerCase() : p === p.toUpperCase() && p.length <= 4 ? p : p[0].toUpperCase() + p.slice(1).toLowerCase();
    primeira = false;
    return r;
  }).join("");
}

/** Pedido da vistoria de saída para a FixIn no formato combinado com ela (Tiago, 04/12/2026): a versão do prestador,
 *  uma linha por reparo, sem preço e sem agrupar. `ambiente` como no laudo, `servico` = o reparo, `descricao` = o estado.
 *  Locatário e locador em áreas separadas (`responsavel`): manutenção/estrutura e desgaste natural são do locador.
 *  Faxina do ambiente vai como item dele; "faxina geral"/"limpeza geral" nas considerações vira item do ambiente "Imóvel". */
async function montarPedidoFixin(vistoriaId: string) {
  const { data: v } = await db.from("app_vistorias").select("id, tipo, endereco, snapshot, agenda_id").eq("id", vistoriaId).maybeSingle();
  if (!v) throw new Falha(404, "Vistoria não encontrada.");
  const snap = (v.snapshot ?? {}) as { itens?: Record<string, unknown>[]; ambientes?: Record<string, unknown>[]; vistoria?: Record<string, unknown> };
  const { data: cls } = await db.from("rv_classificacoes").select("item_id, classificacao").eq("vistoria_id", vistoriaId);
  const conferida = new Map((cls ?? []).map((c) => [String(c.item_id), String(c.classificacao)]));
  const { data: cor } = await db.from("rv_correcoes").select("item_id, texto_corrigido, em").eq("vistoria_id", vistoriaId).in("situacao", ["aplicada", "aceita"]).order("em");
  const corrigido = new Map((cor ?? []).filter((c) => String(c.texto_corrigido ?? "").trim()).map((c) => [String(c.item_id), String(c.texto_corrigido).trim()]));
  const num = (x: unknown) => Number(x ?? 0) || 0;
  const doLocador = (i: Record<string, unknown>) => {
    const c = conferida.get(String(i.id)) ?? semAcentoF(i.classificacao);
    return c === "manutencao" || c === "desgaste" || c === "ja_constava";
  };
  const limpar = (t: string) => t.replace(/^\s*a cargo do locador\s*:\s*/i, "").replace(/\s+/g, " ").trim().replace(/[.;,\s]+$/, "");
  const locatario: ItemFixin[] = [], locador: ItemFixin[] = [];
  [...(snap.ambientes ?? [])].sort((a, b) => num(a.ordem) - num(b.ordem)).forEach((a) => {
    const ambiente = [nomeComoNoLaudo(a.nome), nomeComoNoLaudo(a.complemento)].filter(Boolean).join(" – ") || "Ambiente";
    (snap.itens ?? []).filter((i) => String(i.ambiente_id) === String(a.id) && textoReparo(i)).sort((x, y) => num(x.ordem) - num(y.ordem)).forEach((i) => {
      const estado = limpar(corrigido.get(String(i.id)) ?? String(i.descricao ?? ""));
      const reparo = limpar(String(i.reparo ?? "")) || "Fazer reparo";
      const nome = nomeComoNoLaudo(i.nome);
      const loc = doLocador(i);
      const c = conferida.get(String(i.id)) ?? semAcentoF(i.classificacao);
      (loc ? locador : locatario).push({ ambiente, servico: nome ? `${nome}: ${reparo}` : reparo,
        descricao: (c === "desgaste" || c === "ja_constava" ? "Desgaste natural. " : "") + (estado || reparo), responsavel: loc ? "locador" : "locatario" });
    });
    if (a.faxina === true || String(a.faxina ?? "").toLowerCase() === "true")
      locatario.push({ ambiente, servico: "Faxina", descricao: limpar(String(a.faxina_texto ?? "")) || "Ambiente sem limpeza", responsavel: "locatario" });
  });
  const obs = String(snap.vistoria?.observacoes ?? "");
  const geral = obs.match(/[^.;\n]*(faxina|limpeza)\s+geral[^.;\n]*/i);
  if (geral) locatario.push({ ambiente: "Imóvel", servico: "Faxina geral", descricao: limpar(geral[0]) || "Faxina geral", responsavel: "locatario" });
  const itens = [...locatario, ...locador];

  const { data: rev } = await db.from("rv_revisoes").select("codigo_rv, imob_id").eq("vistoria_id", vistoriaId).maybeSingle();
  const { data: im } = rev?.imob_id ? await db.from("portal_imobiliarias").select("nome").eq("id", rev.imob_id).maybeSingle() : { data: null };
  const { data: ag } = v.agenda_id ? await db.from("portal_agenda").select("codigo_cliente").eq("id", v.agenda_id).maybeSingle() : { data: null };
  const { data: lk } = await db.from("rv_links").select("token").eq("vistoria_id", vistoriaId).eq("tipo", "fotos").is("cancelado_em", null).order("criado_em", { ascending: false }).limit(1);
  const { data: base } = await db.from("rv_ajustes").select("valor").eq("chave", "painel_url").maybeSingle();
  const laudoUrl = lk?.[0]?.token && base?.valor ? `${String(base.valor).replace(/\/+$/, "")}/l/${lk[0].token}` : "";
  const imovel = String(v.endereco ?? snap.vistoria?.endereco ?? "").trim();
  const tipoSnap = semAcentoF(snap.vistoria?.tipo_imovel);
  const tipo_imovel = /\b(ap|apto|apt|apartamento|bloco|torre|bl)\b/i.test(imovel) || tipoSnap.startsWith("apart") ? "apartamento"
    : tipoSnap ? tipoSnap : "";
  const bloco = (titulo: string, ls: ItemFixin[]) => ls.length ? [titulo, ...ls.map((x) => `[ ] ${x.ambiente} · ${x.servico} (${x.descricao})`), ""] : [];
  const relato = [`Vistoria de saída ${rev?.codigo_rv ?? ""} · ${itens.length} reparo(s)`.replace(/\s+/g, " "), "",
    ...bloco("LOCATÁRIO", locatario), ...bloco("LOCADOR (estrutura, manutenção e desgaste natural)", locador),
    ...(laudoUrl ? [`Laudo com as fotos: ${laudoUrl}`] : [])].join("\n").slice(0, 6000);
  const ocorrencia = { tipo: "rescisao", imovel, imobiliaria_id: rev?.imob_id ?? "", imobiliaria: im?.nome || rev?.imob_id || "",
    laudo: String(ag?.codigo_cliente ?? "").trim() || rev?.codigo_rv || "", descricao: "Vistoria de saída",
    tipo_imovel, padrao: "", relato, fotos: [] as string[], itens };
  // Impressão digital dos itens: muda se o laudo for corrigido depois do envio (aviso à equipe).
  const dig = await crypto.subtle.digest("SHA-1", new TextEncoder().encode(JSON.stringify(itens)));
  const hash = [...new Uint8Array(dig)].map((b) => b.toString(16).padStart(2, "0")).join("");
  return { ocorrencia, itens, hash };
}

/** Laudo corrigido depois do envio à FixIn (Tiago, 04/12/2026): a FixIn não atualiza um pedido com o mesmo id, então
 *  o sistema não reenvia; só avisa a equipe, uma vez por pedido, para ela decidir se pede de novo. */
async function avisarLaudosMudados() {
  const { data: ps } = await db.from("rv_vistoria_orcamentos").select("vistoria_id, fixin").not("fixin->>id", "is", null)
    .not("fixin->>hash_itens", "is", null).is("fixin->>mudou_em", null)
    .not("fixin->>status", "in", '("finalizado","cancelado","recusado","expirado")').limit(60);
  let n = 0;
  for (const p of ps ?? []) {
    const f = p.fixin as Fixin;
    try {
      const m = await montarPedidoFixin(p.vistoria_id);
      if (m.hash === f.hash_itens) continue;
      await db.from("rv_vistoria_orcamentos").update({ fixin: { ...f, mudou_em: new Date().toISOString() }, atualizado_em: new Date().toISOString() }).eq("vistoria_id", p.vistoria_id);
      await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: `Laudo mudou depois do pedido à FixIn nº ${f.numero ?? ""}`,
        p_texto: `${m.ocorrencia.imovel.slice(0, 80)} · a FixIn não atualiza o pedido sozinha. Se precisar, peça um orçamento novo.`, p_tab: "vistorias", p_ref: p.vistoria_id });
      n++;
    } catch (e) { console.error("devolucao: laudo mudou", p.vistoria_id, e); }
  }
  return n;
}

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
async function pedirFixinVistoria(vistoriaId: string, por: string, novo = false): Promise<{ fixin: Fixin; itens: number }> {
  const { data: ja } = await db.from("rv_vistoria_orcamentos").select("fixin, itens").eq("vistoria_id", vistoriaId).maybeSingle();
  const antes = (ja?.fixin ?? null) as Fixin | null;
  // já pedido: devolve o que existe. Pedido NOVO (Tiago, 01/12/2026): o pré-orçamento fica 15 dias na FixIn; sem
  // aprovação, a partir do 14º dia (ou depois de expirado) o painel pode pedir outro, que entra como uma nova rodada.
  const idade = antes?.pedido_em ? (Date.now() - new Date(antes.pedido_em).getTime()) / 864e5 : 0;
  const novaRodada = !!antes?.id && novo && !FIXIN_APROVADO.includes(String(antes.status)) && (antes.expirado === true || idade >= 14);
  if (antes?.id && !novaRodada) return { fixin: antes, itens: Number(ja!.itens ?? 0) };
  const rodada = novaRodada ? Number(antes?.rodada ?? 1) + 1 : 1;
  const m = await montarPedidoFixin(vistoriaId);
  const reparos = m.itens;
  if (!reparos.length) throw new Falha(409, "Esta vistoria não tem reparos apontados para orçar.");
  let fixin: Fixin;
  try {
    const j = await chamarFixin({ acao: "criar", solicitante: "Renova Vistorias", ocorrencia: {
      ...m.ocorrencia, id: rodada > 1 ? `vist-${vistoriaId}-r${rodada}` : `vist-${vistoriaId}` } });
    fixin = { ...j.orcamento, pedido_em: new Date().toISOString(), formato: FORMATO_PEDIDO, rodada, hash_itens: m.hash };
  } catch (e) {
    fixin = { erro: String((e as Error).message || e).slice(0, 200), pedido_em: new Date().toISOString() };
  }
  const { error } = await db.from("rv_vistoria_orcamentos").upsert({ vistoria_id: vistoriaId, fixin, itens: reparos.length, pedido_por: por, atualizado_em: new Date().toISOString() });
  if (error) throw new Falha(500, "Não foi possível guardar o pedido: " + error.message);
  if (fixin.id) await ligarNaRescisao(vistoriaId, fixin, por, reparos.length).catch((e) => console.error("devolucao: FixIn na rescisão", e));
  return { fixin, itens: reparos.length };
}

/** A saída é de uma rescisão: o orçamento da vistoria aparece nela (evento interno, só equipe e imobiliária veem). */
async function ligarNaRescisao(vistoriaId: string, fixin: Fixin, por: string, itens: number) {
  const { data: v } = await db.from("app_vistorias").select("agenda_id").eq("id", vistoriaId).maybeSingle();
  if (!v?.agenda_id) return;
  const { data: rs } = await db.from("portal_rescisoes").select("id").eq("agenda_id", v.agenda_id);
  for (const r of rs ?? []) {
    const { data: ja } = await db.from("portal_rescisao_eventos").select("id").eq("rescisao_id", r.id).eq("dados->>vistoria_id", vistoriaId).eq("dados->fixin->>id", String(fixin.id)).limit(1);
    if (ja?.length) continue;
    await db.from("portal_rescisao_eventos").insert({ rescisao_id: r.id, tipo: "orcamento", autor_tipo: "renova", autor_nome: por === AUTO ? "Renova (automático)" : por, interno: true,
      texto: `Orçamento dos ${itens} reparo(s) do laudo de saída pedido à FixIn${por === AUTO ? " automaticamente, na liberação do laudo" : ""}.`, dados: { fixin, vistoria_id: vistoriaId } });
  }
}

const AUTO = "automático";
/** Formato do pedido da vistoria. "pendencias-1": relação de pendências (01/12/2026). "prestador-2": uma linha por reparo,
 *  ambiente como no laudo, serviço = reparo, descrição = estado, responsável locatário × locador (04/12/2026). */
const FORMATO_PEDIDO = "prestador-2";
/** Pedido automático (Tiago, 01/12/2026): laudo de saída liberado dentro de uma rescisão → o orçamento vai sozinho
 *  para a FixIn, uma vez. Sem reparo, não pede. Falha: avisa a equipe e tenta de novo depois de 6 horas. */
async function pedirFixinAutomatico() {
  const desde = new Date(Date.now() - 30 * 864e5).toISOString();
  const { data: rs } = await db.from("portal_rescisoes").select("id, numero, agenda_id, imovel").not("agenda_id", "is", null).gte("laudo_liberado_em", desde).limit(50);
  let pedidos = 0;
  for (const r of rs ?? []) {
    const { data: vs } = await db.from("app_vistorias").select("id, tipo").eq("agenda_id", r.agenda_id).limit(3);
    for (const v of (vs ?? []).filter((x) => /sa[ií]da/i.test(String(x.tipo ?? "")))) {
      const { data: o } = await db.from("rv_vistoria_orcamentos").select("fixin").eq("vistoria_id", v.id).maybeSingle();
      const f = (o?.fixin ?? null) as (Fixin & { sem_reparos?: boolean }) | null;
      if (f?.id || f?.sem_reparos) continue;
      if (f?.erro && f.pedido_em && Date.now() - new Date(f.pedido_em).getTime() < 6 * 36e5) continue;
      try {
        const p = await pedirFixinVistoria(v.id, AUTO);
        if (p.fixin.id) { pedidos++; await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: `Orçamento pedido à FixIn · rescisão nº ${r.numero}`, p_texto: `${p.itens} reparo(s) do laudo de saída · ${String(r.imovel ?? "").slice(0, 80)} · FixIn nº ${p.fixin.numero ?? ""}`, p_tab: "rescisoes", p_ref: r.id }); }
        else if (!f?.erro) await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: `FixIn não recebeu o pedido · rescisão nº ${r.numero}`, p_texto: `${String(p.fixin.erro ?? "sem resposta").slice(0, 140)}. O sistema tenta de novo em 6 horas.`, p_tab: "rescisoes", p_ref: r.id });
      } catch (e) {
        if (e instanceof Falha && e.st === 409) await db.from("rv_vistoria_orcamentos").upsert({ vistoria_id: v.id, fixin: { sem_reparos: true, pedido_em: new Date().toISOString() }, itens: 0, pedido_por: AUTO, atualizado_em: new Date().toISOString() });
        else console.error("devolucao: pedido automático FixIn", v.id, e);
      }
    }
  }
  return pedidos;
}

/** Orçamentos FixIn guardados na linha do tempo das rescisões (pedidos pela equipe, pela imobiliária, pelas partes ou
 *  automáticos): o andamento volta sozinho e, quando o valor chega, a equipe e a imobiliária são avisadas. */
async function sincronizarFixinRescisoes() {
  const { data: evs } = await db.from("portal_rescisao_eventos").select("id, rescisao_id, dados").eq("tipo", "orcamento").not("dados->fixin->>id", "is", null)
    .not("dados->fixin->>status", "in", '("finalizado","rejeitado","cancelado","recusado")').order("criado_em", { ascending: false }).limit(100);
  if (!evs?.length) return 0;
  const j = await chamarFixin({ acao: "status", ids: evs.map((e) => ((e.dados as { fixin: Fixin }).fixin).id) });
  const porId = new Map(((j.orcamentos ?? []) as Fixin[]).map((o) => [String(o.id), o]));
  let n = 0;
  for (const e of evs) {
    const d = e.dados as { fixin: Fixin; vistoria_id?: string }, o = porId.get(String(d.fixin.id)); if (!o) continue;
    const mudou = o.status !== d.fixin.status || (o.total ?? null) !== (d.fixin.total ?? null);
    await db.from("portal_rescisao_eventos").update({ dados: { ...d, fixin: { ...d.fixin, ...o, consultado_em: new Date().toISOString() } } }).eq("id", e.id);
    if (!mudou) continue;
    n++;
    const { data: r } = await db.from("portal_rescisoes").select("id, numero, imob_id, imovel").eq("id", e.rescisao_id).maybeSingle();
    if (!r) continue;
    const pronto = FIXIN_PRONTO.includes(String(o.status)) && o.total != null;
    const tit = pronto && o.status === "enviado" ? `Orçamento FixIn pronto · rescisão nº ${r.numero}` : `FixIn nº ${o.numero ?? ""}: ${o.status_txt ?? o.status} · rescisão nº ${r.numero}`;
    const txt = `${o.total != null ? "R$ " + Number(o.total).toLocaleString("pt-BR", { minimumFractionDigits: 2 }) + " · " : ""}${String(r.imovel ?? "").slice(0, 80)}`;
    await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: tit, p_texto: txt, p_tab: "rescisoes", p_ref: r.id });
    if (pronto) await db.rpc("portal_notificar", { p_para: "imob:" + r.imob_id, p_titulo: tit, p_texto: txt, p_tab: "rescisoes", p_ref: r.id });
  }
  return n;
}

/** Traz da FixIn a situação dos orçamentos de vistoria ainda abertos (ou de uma vistoria só). */
async function sincronizarFixinVistorias(vistoriaId?: string) {
  let q = db.from("rv_vistoria_orcamentos").select("vistoria_id, fixin").not("fixin->>id", "is", null);
  q = vistoriaId ? q.eq("vistoria_id", vistoriaId) : q.not("fixin->>status", "in", '("finalizado","cancelado","recusado","expirado")');
  const { data: abertos } = await q.limit(100);
  if (!abertos?.length) return 0;
  const j = await chamarFixin({ acao: "status", ids: abertos.map((p) => (p.fixin as Fixin).id) });
  const porId = new Map(((j.orcamentos ?? []) as Fixin[]).map((o) => [String(o.id), o]));
  for (const p of abertos) {
    const o = porId.get(String((p.fixin as Fixin).id));
    if (!o) {
      // a FixIn não devolveu mais este pedido: passou dos 15 dias sem aprovação e foi excluído lá
      const f = p.fixin as Fixin, fim = f.expira_em ? new Date(f.expira_em).getTime() : f.pedido_em ? new Date(f.pedido_em).getTime() + 15 * 864e5 : 0;
      if (!f.expirado && !FIXIN_APROVADO.includes(String(f.status)) && fim && Date.now() > fim)
        await db.from("rv_vistoria_orcamentos").update({ fixin: { ...f, expirado: true, status: "expirado", status_txt: "Expirado (15 dias)", pdf_url: null, pdf2_url: null, consultado_em: new Date().toISOString() }, atualizado_em: new Date().toISOString() }).eq("vistoria_id", p.vistoria_id);
      continue;
    }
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
      const auto = await pedirFixinAutomatico().catch((e) => { console.error("devolucao: pedido automático FixIn", e); return 0; });
      const vist = await sincronizarFixinVistorias().catch((e) => { console.error("devolucao: Fixin vistorias", e); return 0; });
      const resc = await sincronizarFixinRescisoes().catch((e) => { console.error("devolucao: Fixin rescisões", e); return 0; });
      const mudados = await avisarLaudosMudados().catch((e) => { console.error("devolucao: laudos mudados", e); return 0; });
      return json({ ok: true, ...(await sincronizarFixin()), vistorias: vist, pedidos_automaticos: auto, rescisoes: resc, laudos_mudados: mudados });
    }
    if (b.acao === "fixin_vistoria" || b.acao === "fixin_vistoria_pedir") {
      const por = await exigirGestor(req);
      const vid = String(b.vistoria_id ?? "");
      if (!/^[0-9a-f-]{36}$/i.test(vid)) throw new Falha(400, "Vistoria inválida.");
      if (b.acao === "fixin_vistoria_pedir") return json({ ok: true, ...(await pedirFixinVistoria(vid, por, b.novo === true)) });
      await sincronizarFixinVistorias(vid).catch((e) => console.error("devolucao: Fixin vistoria", e));
      const { data: o } = await db.from("rv_vistoria_orcamentos").select("fixin, itens, criado_em").eq("vistoria_id", vid).maybeSingle();
      const { data: sv } = await db.from("app_vistorias").select("snapshot").eq("id", vid).maybeSingle();
      const n = (((sv?.snapshot ?? {}) as { itens?: Record<string, unknown>[] }).itens ?? []).filter((i) => textoReparo(i)).length;
      return json({ ok: true, fixin: (o?.fixin as Fixin | undefined) ?? null, itens: o?.itens ?? n, reparos: n });
    }
    // Aprovar (Tiago, 01/12/2026): a equipe aprova o orçamento da vistoria. Vale sempre o Orçamento 1, o mais barato
    // (o Orçamento 2 é 30% acima, por regra da FixIn). O pré-orçamento vira orçamento FixIn definitivo; o pagamento
    // e a cobrança ficam todos com a FixIn.
    if (b.acao === "fixin_vistoria_aprovar") {
      const por = await exigirGestor(req);
      const vid = String(b.vistoria_id ?? "");
      if (!/^[0-9a-f-]{36}$/i.test(vid)) throw new Falha(400, "Vistoria inválida.");
      const { data: a } = await db.from("rv_vistoria_orcamentos").select("fixin, itens").eq("vistoria_id", vid).maybeSingle();
      const f = (a?.fixin ?? null) as Fixin | null;
      if (!f?.id) throw new Falha(409, "Esta vistoria ainda não tem orçamento pedido à FixIn.");
      if (FIXIN_APROVADO.includes(String(f.status))) return json({ ok: true, fixin: f, itens: a?.itens ?? 0, ja: true });
      if (f.expirado) throw new Falha(409, "Este orçamento passou dos 15 dias e foi excluído da FixIn. Peça um novo.");
      let j: { orcamento?: Fixin };
      try { j = await chamarFixin({ acao: "aprovar", id: f.id }); }
      catch (e) { throw new Falha(409, String((e as Error).message || e).replace(/^Fixin:\s*/, "FixIn: ")); }
      const fixin: Fixin = { ...f, ...(j.orcamento ?? {}), aprovado_por: por, aprovado_no_painel_em: new Date().toISOString(), consultado_em: new Date().toISOString() };
      await db.from("rv_vistoria_orcamentos").update({ fixin, atualizado_em: new Date().toISOString() }).eq("vistoria_id", vid);
      const { data: evs } = await db.from("portal_rescisao_eventos").select("id, rescisao_id, dados").eq("dados->>vistoria_id", vid).eq("dados->fixin->>id", String(f.id));
      for (const e of evs ?? []) {
        await db.from("portal_rescisao_eventos").update({ dados: { ...(e.dados as Record<string, unknown>), fixin } }).eq("id", e.id);
        await db.from("portal_rescisao_eventos").insert({ rescisao_id: e.rescisao_id, tipo: "orcamento", autor_tipo: "renova", autor_nome: por, interno: true,
          texto: `Orçamento FixIn nº ${fixin.numero ?? ""} aprovado${fixin.total != null ? " · R$ " + Number(fixin.total).toLocaleString("pt-BR", { minimumFractionDigits: 2 }) : ""}. Pagamento e execução seguem direto com a FixIn.` });
      }
      await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: `Orçamento FixIn nº ${fixin.numero ?? ""} aprovado`, p_texto: `${fixin.total != null ? "R$ " + Number(fixin.total).toLocaleString("pt-BR", { minimumFractionDigits: 2 }) + " · " : ""}aprovado por ${por}`, p_tab: "vistorias", p_ref: vid });
      return json({ ok: true, fixin, itens: a?.itens ?? 0 });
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
