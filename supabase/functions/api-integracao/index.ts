// API de integração da Renova para terceiros (parceiros: Guess e quem vier) — versão 1.
// Documentação: docs/INTEGRACAO_PARCEIROS.md (seção 5) · contrato: docs/openapi_renova_integracao.yaml
//
// Base: https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/api-integracao/v1
//   GET    /saude                          sem chave
//   GET    /agendamentos?desde=&ate=        agenda:ler       agendamentos das imobiliárias da chave
//   GET    /agendamentos/{id}               agenda:ler
//   POST   /agendamentos                    agenda:escrever  pede uma vistoria (Idempotency-Key ou id_externo)
//   DELETE /agendamentos/{id}               agenda:escrever  cancela (só os criados pela própria chave/parceiro, antes da vistoria)
//   GET    /vistorias?desde=&ate=           vistorias:ler    vistorias com laudo liberado
//   GET    /vistorias/{id}                  vistorias:ler    laudo completo em JSON (ambientes, itens, medidores, chaves)
//   GET    /vistorias/{id}/fotos            fotos:ler        fotos originais por link temporário (1 h)
//   GET    /vistorias/{id}/laudo            laudos:ler       PDF do laudo por link temporário (1 h)
//   GET    /webhooks · PUT /webhooks · DELETE /webhooks · POST /webhooks/teste      webhooks
//
// Autenticação: "Authorization: Bearer nova_…" — chave criada pela Renova com rv_criar_chave_parceiro (presa a um
// parceiro e às imobiliárias permitidas). O banco guarda só o SHA-256. Cada chamada é registrada em rv_api_uso
// (só metadados). Publicar com verificação de JWT DESLIGADA:
//   supabase functions deploy api-integracao --project-ref xzpgufkdhtsyfiljvosi --no-verify-jwt
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import { assinar } from "../_compartilhado/assinatura.ts";
import { laudoPublico } from "./laudo_publico.ts";

const VERSAO = "1.0.0";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const CORS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, idempotency-key",
  "Access-Control-Allow-Methods": "GET, POST, PUT, DELETE, OPTIONS",
  "Access-Control-Expose-Headers": "x-requisicao-id",
};
const LIBERADAS = ["liberada", "em_contestacao", "encerrada"];
const GRUPOS: Record<string, string[]> = {
  "SOROCABA": ["SOROCABA"], "PAULINIA": ["PAULINIA", "COSMOPOLIS", "CAMPINAS", "VALINHOS"], "LIMEIRA": ["LIMEIRA", "AMERICANA"],
  "PIRACICABA": ["PIRACICABA", "RIO DAS PEDRAS", "CAPIVARI"], "CERQUILHO E TIETÊ": ["CERQUILHO", "TIETE"],
};
const TIPOS = ["ENTRADA", "SAIDA", "CONSTATACAO", "REVISTORIA"];

class ErroApi extends Error {
  constructor(public status: number, public codigo: string, mensagem: string) { super(mensagem); }
}
const norm = (s: unknown) => String(s ?? "").normalize("NFD").replace(/[̀-ͯ]/g, "").toUpperCase().replace(/\s+/g, " ").trim();
const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
const dia = (s: unknown) => /^\d{4}-\d{2}-\d{2}$/.test(String(s ?? "")) ? String(s) : null;

interface Alcance { chave_id: string; parceiro: string; imob_ids: string[]; escopos: string[] }

async function autenticar(req: Request, escopo: string): Promise<Alcance> {
  const chave = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  if (!chave) throw new ErroApi(401, "sem_chave", "Envie a chave no cabeçalho Authorization: Bearer <chave>.");
  const hash = hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(chave)));
  const { data, error } = await db.rpc("rv_api_alcance", { p_hash: hash, p_escopo: escopo });
  if (error) throw new ErroApi(503, "indisponivel", "Não foi possível conferir a chave agora. Tente de novo.");
  const a = data as Record<string, unknown>;
  if (!a?.ok) {
    const c = String(a?.codigo ?? "chave_invalida");
    const st = c === "escopo_negado" || c === "chave_sem_parceiro" ? 403 : c.startsWith("limite") ? 429 : 401;
    throw Object.assign(new ErroApi(st, c, {
      chave_invalida: "Chave inválida.", chave_revogada: "Chave revogada.", escopo_negado: `Esta chave não tem o escopo ${escopo}.`,
      chave_sem_parceiro: "Esta chave não é de integração (peça à Renova uma chave de parceiro).", limite_diario: "Limite diário de chamadas atingido.",
    }[c] ?? "Acesso negado."), { chaveId: a?.chave_id });
  }
  return { chave_id: String(a.chave_id), parceiro: String(a.parceiro), imob_ids: (a.imob_ids as string[]) ?? [], escopos: (a.escopos as string[]) ?? [] };
}

async function registrar(chaveId: string | undefined, rota: string, status: number, ms: number) {
  if (!chaveId) return;
  const { error } = await db.rpc("rv_api_registrar_uso", {
    p_chave_id: chaveId, p_rota: rota, p_status: status, p_ms: Math.round(ms), p_tokens_entrada: 0, p_tokens_saida: 0,
  });
  if (error) console.error("api-integracao: uso", error.message);
}

// ---------------------------------------------------------------- imobiliárias da chave
async function imobsDaChave(a: Alcance) {
  if (!a.imob_ids.length) return [] as { id: string; nome: string; aliases: string[]; ext: string | null }[];
  const [{ data: im }, { data: ex }] = await Promise.all([
    db.from("portal_imobiliarias").select("id, nome, aliases").in("id", a.imob_ids),
    db.from("rv_ext_imobiliarias").select("imob_id, imob_ext").eq("parceiro", a.parceiro).in("imob_id", a.imob_ids),
  ]);
  const extDe = new Map((ex ?? []).map((e) => [e.imob_id as string, e.imob_ext as string]));
  return (im ?? []).map((i) => ({
    id: i.id as string, nome: i.nome as string, ext: extDe.get(i.id as string) ?? null,
    aliases: Array.isArray(i.aliases) ? (i.aliases as string[]) : typeof i.aliases === "string" ? String(i.aliases).split(/[,;\n]/) : [],
  }));
}
type Imob = Awaited<ReturnType<typeof imobsDaChave>>[number];
function imobDaLinha(l: { imob_id?: string | null; empresa?: string | null }, imobs: Imob[]): Imob | null {
  if (l.imob_id) return imobs.find((i) => i.id === l.imob_id) ?? null;
  const e = norm(l.empresa);
  return imobs.find((i) => norm(i.nome) === e || i.aliases.some((x) => norm(x) === e)) ?? null;
}

// ---------------------------------------------------------------- agendamentos
const COLS_AG = "id, dia, inicio, tipo, empresa, imob_id, imovel, bairro, cidade, m2, mobiliado, acompanhada, obs, vist_email, origem_id, origem_painel, codigo_rv, criado_em, atualizado";
function agendamentoPublico(l: Record<string, unknown>, im: Imob | null, parceiro: string) {
  const origem = String(l.origem_id ?? "");
  return {
    id: l.id, id_externo: origem.startsWith(parceiro + ":") ? origem.slice(parceiro.length + 1) : null,
    dia: l.dia, horario: String(l.inicio ?? "").slice(11, 16) || null, tipo: l.tipo,
    imobiliaria: { id_renova: im?.id ?? l.imob_id ?? null, id_parceiro: im?.ext ?? null, nome: l.empresa },
    imovel: { descricao: l.imovel, bairro: l.bairro, cidade: l.cidade }, m2: l.m2 ?? null, mobiliado: !!l.mobiliado,
    acompanhada: l.acompanhada ?? (l.tipo === "SAIDA"), obs: l.obs ?? null, tem_vistoriador: !!l.vist_email,
    codigo_rv: l.codigo_rv ?? null, criado_pela_api: l.origem_painel === "api", criado_em: l.criado_em, atualizado_em: l.atualizado,
  };
}

async function listarAgendamentos(a: Alcance, url: URL) {
  const de = dia(url.searchParams.get("desde")) ?? new Date().toISOString().slice(0, 10);
  const ate = dia(url.searchParams.get("ate")) ?? new Date(Date.parse(de) + 30 * 864e5).toISOString().slice(0, 10);
  if ((Date.parse(ate) - Date.parse(de)) / 864e5 > 62) throw new ErroApi(400, "periodo_longo", "Período máximo: 62 dias.");
  const imobs = await imobsDaChave(a);
  const { data, error } = await db.from("portal_agenda").select(COLS_AG).gte("dia", de).lte("dia", ate).order("dia").order("inicio").limit(5000);
  if (error) throw new ErroApi(500, "erro_banco", "Falha ao ler a agenda.");
  const itens = (data ?? []).map((l) => ({ l, im: imobDaLinha(l, imobs) })).filter((x) => x.im).map((x) => agendamentoPublico(x.l, x.im, a.parceiro));
  return { status: 200, corpo: { desde: de, ate, total: itens.length, itens } };
}

async function lerAgendamento(a: Alcance, id: string) {
  const { data } = await db.from("portal_agenda").select(COLS_AG).eq("id", id).maybeSingle();
  const im = data ? imobDaLinha(data, await imobsDaChave(a)) : null;
  if (!data || !im) throw new ErroApi(404, "nao_encontrado", "Agendamento não encontrado.");
  return { status: 200, corpo: agendamentoPublico(data, im, a.parceiro) };
}

function grupoDe(cidade: string, texto: string) {
  for (const x of [` ${norm(cidade)} `, ` ${norm(texto)} `]) {
    for (const [g, cs] of Object.entries(GRUPOS)) for (const c of cs) if (x.includes(` ${c} `)) return { grupo: g, cidade: c };
  }
  return null;
}

async function criarAgendamento(a: Alcance, b: Record<string, unknown>) {
  const imobs = await imobsDaChave(a);
  const ref = b.imobiliaria as Record<string, unknown> | undefined;
  const im = imobs.find((i) => (ref?.id_renova && i.id === ref.id_renova) || (ref?.id_parceiro && i.ext === ref.id_parceiro));
  if (!im) throw new ErroApi(422, "imobiliaria_invalida", "Informe imobiliaria.id_renova ou imobiliaria.id_parceiro de uma imobiliária liberada para esta chave.");
  const tipo = norm(b.tipo);
  if (!TIPOS.includes(tipo)) throw new ErroApi(422, "tipo_invalido", `tipo deve ser ${TIPOS.join(", ")}.`);
  const d = dia(b.dia);
  if (!d) throw new ErroApi(422, "dia_invalido", "dia no formato AAAA-MM-DD.");
  const h = String(b.horario ?? "");
  if (!/^([01]\d|2[0-3]):[0-5]\d$/.test(h)) throw new ErroApi(422, "horario_invalido", "horario é obrigatório, no formato HH:MM.");
  const imv = (b.imovel ?? {}) as Record<string, unknown>;
  const endereco = String(imv.endereco ?? "").trim();
  if (endereco.length < 5) throw new ErroApi(422, "endereco_invalido", "imovel.endereco é obrigatório.");
  const codigo = String(imv.codigo ?? "").trim();
  const idExt = String(b.id_externo ?? "").trim().slice(0, 80) || null;
  // Mesmo id_externo do mesmo parceiro = o mesmo pedido: devolve o que já existe.
  if (idExt) {
    const { data: ja } = await db.from("portal_agenda").select(COLS_AG).eq("origem_id", `${a.parceiro}:${idExt}`).maybeSingle();
    if (ja) return { status: 200, corpo: agendamentoPublico(ja, im, a.parceiro) };
  }
  const cidade = String(imv.cidade ?? "").trim(), bairro = String(imv.bairro ?? "").trim();
  const g = grupoDe(cidade, `${endereco} ${bairro}`);
  const imovel = (codigo ? `${codigo} - ` : "") + [endereco, imv.complemento].map((x) => String(x ?? "").trim()).filter(Boolean).join(", ").toUpperCase();
  const linha = {
    id: "api" + crypto.randomUUID().replace(/-/g, "").slice(0, 16), dia: d, grupo: g?.grupo ?? "PIRACICABA",
    empresa: im.nome, imob_id: im.id, imovel, tipo, inicio: `${d}T${h}`, bairro: bairro || cidade || null,
    cidade: g?.cidade ?? (cidade || null), m2: Number(b.m2) > 0 ? Number(b.m2) : null, mobiliado: b.mobiliado === true,
    acompanhada: b.acompanhada === undefined ? null : b.acompanhada === true,
    obs: [String(b.obs ?? "").trim(), `Pedido via integração (${a.parceiro})`].filter(Boolean).join(" · ").slice(0, 1000),
    origem_id: idExt ? `${a.parceiro}:${idExt}` : `${a.parceiro}:`, origem_painel: "api", atualizado: new Date().toISOString(),
  };
  const { data, error } = await db.from("portal_agenda").insert(linha).select(COLS_AG).single();
  if (error) throw new ErroApi(500, "erro_banco", "Não foi possível gravar o agendamento.");
  return { status: 201, corpo: agendamentoPublico(data, im, a.parceiro) };
}

async function cancelarAgendamento(a: Alcance, id: string) {
  const { data } = await db.from("portal_agenda").select(COLS_AG).eq("id", id).maybeSingle();
  if (!data || !imobDaLinha(data, await imobsDaChave(a))) throw new ErroApi(404, "nao_encontrado", "Agendamento não encontrado.");
  if (!String(data.origem_id ?? "").startsWith(a.parceiro + ":")) throw new ErroApi(403, "nao_e_seu", "Só dá para cancelar agendamentos criados pela sua integração. Para os demais, fale com a Renova.");
  const { data: vs } = await db.from("app_vistorias").select("id").eq("agenda_id", id).not("snapshot", "is", null).limit(1);
  if (vs?.length) throw new ErroApi(409, "vistoria_feita", "A vistoria já foi feita; não dá para cancelar pela API.");
  const { error } = await db.from("portal_agenda").delete().eq("id", id);
  if (error) throw new ErroApi(500, "erro_banco", "Não foi possível cancelar.");
  return { status: 200, corpo: { id, cancelado: true } };
}

// ---------------------------------------------------------------- vistorias (só laudo liberado)
async function revisaoDaChave(a: Alcance, id: string) {
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw new ErroApi(404, "nao_encontrado", "Vistoria não encontrada.");
  const { data: r } = await db.from("rv_revisoes").select("vistoria_id, situacao, imob_id, codigo_rv, liberada_em, data_laudo").eq("vistoria_id", id).maybeSingle();
  if (!r || !a.imob_ids.includes(String(r.imob_id)) || !LIBERADAS.includes(String(r.situacao))) {
    throw new ErroApi(404, "nao_encontrado", "Vistoria não encontrada (ou o laudo ainda não foi liberado).");
  }
  return r;
}

async function listarVistorias(a: Alcance, url: URL) {
  const de = dia(url.searchParams.get("desde")) ?? new Date(Date.now() - 30 * 864e5).toISOString().slice(0, 10);
  const ate = dia(url.searchParams.get("ate")) ?? new Date().toISOString().slice(0, 10);
  if (!a.imob_ids.length) return { status: 200, corpo: { desde: de, ate, total: 0, itens: [] } };
  const { data: rs, error } = await db.from("rv_revisoes").select("vistoria_id, situacao, imob_id, codigo_rv, liberada_em")
    .in("imob_id", a.imob_ids).in("situacao", LIBERADAS).gte("liberada_em", de).lte("liberada_em", `${ate}T23:59:59.999-03:00`)
    .order("liberada_em", { ascending: false }).limit(1000);
  if (error) throw new ErroApi(500, "erro_banco", "Falha ao ler as vistorias.");
  const ids = (rs ?? []).map((r) => r.vistoria_id as string);
  const { data: vs } = ids.length ? await db.from("app_vistorias").select("id, tipo, endereco, agenda_id, total_fotos").in("id", ids) : { data: [] };
  const vDe = new Map((vs ?? []).map((v) => [v.id as string, v]));
  const itens = (rs ?? []).map((r) => {
    const v = vDe.get(r.vistoria_id as string);
    return { id: r.vistoria_id, codigo_rv: r.codigo_rv, situacao: r.situacao, liberada_em: r.liberada_em, imobiliaria_id_renova: r.imob_id,
      tipo: v?.tipo ?? null, imovel: v?.endereco ?? null, agendamento_id: v?.agenda_id ?? null, total_fotos: v?.total_fotos ?? null };
  });
  return { status: 200, corpo: { desde: de, ate, total: itens.length, itens } };
}

async function lerVistoria(a: Alcance, id: string) {
  const r = await revisaoDaChave(a, id);
  const { data: v } = await db.from("app_vistorias").select("id, tipo, endereco, agenda_id, snapshot").eq("id", id).single();
  return { status: 200, corpo: laudoPublico(v, r) };
}

async function fotosVistoria(a: Alcance, id: string) {
  await revisaoDaChave(a, id);
  const { data: v } = await db.from("app_vistorias").select("snapshot").eq("id", id).single();
  const snap = (v?.snapshot ?? {}) as { fotos?: Record<string, unknown>[] };
  const fotos = (snap.fotos ?? []).filter((f) => !f.oculta && f.storage_path);
  const caminhos = fotos.map((f) => String(f.storage_path));
  const links = new Map<string, string>();
  for (let i = 0; i < caminhos.length; i += 100) {
    const { data } = await db.storage.from("vistorias").createSignedUrls(caminhos.slice(i, i + 100), 3600);
    for (const s of data ?? []) if (s.signedUrl && s.path) links.set(s.path, s.signedUrl);
  }
  const expira = new Date(Date.now() + 3600_000).toISOString();
  return { status: 200, corpo: { vistoria_id: id, expira_em: expira, itens: fotos.map((f, ordem) => ({
    id: f.id, item_id: f.item_id ?? null, ambiente: f.ambiente ?? null, item: f.item ?? null, midia: f.midia ?? "foto", ordem,
    capturada_em: f.capturada_em ?? null, sha256: f.sha256 ?? null, bytes: f.bytes ?? null, url: links.get(String(f.storage_path)) ?? null,
  })) } };
}

async function laudoPdf(a: Alcance, id: string) {
  await revisaoDaChave(a, id);
  const { data: objs } = await db.storage.from("laudos").list(id, { limit: 100 });
  const ultimo = (objs ?? []).map((o) => ({ o, n: Number(o.name.match(/^v(\d+)\.pdf$/)?.[1] ?? -1) })).filter((x) => x.n >= 0).sort((x, y) => y.n - x.n)[0];
  if (!ultimo) throw new ErroApi(404, "laudo_em_preparo", "O PDF do laudo ainda está sendo gerado. Tente em alguns minutos.");
  const { data } = await db.storage.from("laudos").createSignedUrl(`${id}/${ultimo.o.name}`, 3600);
  return { status: 200, corpo: { vistoria_id: id, versao: ultimo.n, url: data?.signedUrl ?? null, expira_em: new Date(Date.now() + 3600_000).toISOString() } };
}

// ---------------------------------------------------------------- webhooks do próprio parceiro
async function meuWebhook(a: Alcance) {
  const { data } = await db.from("rv_webhooks").select("id, url, eventos, ativo, falhas_seguidas, segredo_id, criado_em").eq("parceiro", a.parceiro).eq("criado_por", `api:${a.chave_id}`).maybeSingle();
  return data;
}
async function rotaWebhooks(a: Alcance, metodo: string, sub: string | undefined, b: Record<string, unknown>) {
  const w = await meuWebhook(a);
  const { data: p } = await db.from("rv_parceiros").select("envia_avisos").eq("id", a.parceiro).single();
  const publico = (x: typeof w) => x && { id: x.id, url: x.url, eventos: x.eventos, ativo: x.ativo, falhas_seguidas: x.falhas_seguidas, avisos_ligados_pela_renova: !!p?.envia_avisos };
  if (metodo === "GET" && !sub) return { status: 200, corpo: publico(w) ?? { configurado: false } };
  if (metodo === "DELETE" && !sub) {
    if (w) await db.from("rv_webhooks").update({ ativo: false }).eq("id", w.id);
    return { status: 200, corpo: { desligado: true } };
  }
  if (metodo === "PUT" && !sub) {
    const url = String(b.url ?? ""), eventos = (Array.isArray(b.eventos) ? b.eventos : []).map(String);
    if (!/^https:\/\/[^\s]+$/.test(url)) throw new ErroApi(422, "url_invalida", "url precisa começar com https://");
    const { data: validos } = await db.rpc("rv_eventos_validos");
    if (!eventos.length || eventos.some((e) => !(validos as string[]).includes(e))) throw new ErroApi(422, "eventos_invalidos", `eventos: ${(validos as string[]).join(", ")}`);
    if (w) {
      await db.from("rv_webhooks").update({ url, eventos, ativo: true, falhas_seguidas: 0 }).eq("id", w.id);
      return { status: 200, corpo: { ...publico({ ...w, url, eventos, ativo: true, falhas_seguidas: 0 }), segredo: "(o mesmo de antes)" } };
    }
    const { data: novo, error } = await db.rpc("rv_criar_webhook", { p_parceiro: a.parceiro, p_url: url, p_eventos: eventos, p_imob_ids: a.imob_ids.length ? a.imob_ids : null });
    if (error) throw new ErroApi(500, "erro_banco", "Não foi possível cadastrar o webhook.");
    await db.from("rv_webhooks").update({ criado_por: `api:${a.chave_id}` }).eq("id", (novo as { id: string }).id);
    return { status: 201, corpo: { ...(novo as object), aviso: "Guarde o segredo: ele não é mostrado de novo.", avisos_ligados_pela_renova: !!p?.envia_avisos } };
  }
  if (metodo === "POST" && sub === "teste") {
    if (!w) throw new ErroApi(404, "sem_webhook", "Cadastre o webhook antes (PUT /v1/webhooks).");
    const { data: segredo } = await db.rpc("rv_webhook_segredo", { p_segredo: w.segredo_id });
    const corpo = JSON.stringify({ id_evento: crypto.randomUUID(), evento: "teste.ping", ocorrido_em: new Date().toISOString(), versao_api: "1", imobiliaria: null, dados: { mensagem: "Teste da Renova" } });
    const data = new Date().toISOString();
    try {
      const r = await fetch(w.url, { method: "POST", redirect: "manual", signal: AbortSignal.timeout(10_000), body: corpo, headers: {
        "Content-Type": "application/json", "X-Renova-Evento": "teste.ping", "X-Renova-Data": data, "X-Renova-Assinatura": await assinar(String(segredo ?? ""), data, corpo) } });
      await r.body?.cancel();
      return { status: 200, corpo: { enviado: true, status_resposta: r.status, ok: r.status >= 200 && r.status < 300 } };
    } catch (e) {
      return { status: 200, corpo: { enviado: false, erro: String((e as Error)?.message ?? e).slice(0, 200) } };
    }
  }
  throw new ErroApi(405, "metodo_nao_permitido", "Use GET, PUT ou DELETE em /v1/webhooks, ou POST em /v1/webhooks/teste.");
}

// ---------------------------------------------------------------- roteador
function escopoDe(metodo: string, r: string[]): string | null {
  if (r[0] === "agendamentos") return metodo === "GET" ? "agenda:ler" : "agenda:escrever";
  if (r[0] === "vistorias") return r[2] === "fotos" ? "fotos:ler" : r[2] === "laudo" ? "laudos:ler" : "vistorias:ler";
  if (r[0] === "webhooks") return "webhooks";
  return null;
}

Deno.serve(async (req) => {
  const requisicaoId = crypto.randomUUID();
  const cab = { ...CORS, "Content-Type": "application/json; charset=utf-8", "x-requisicao-id": requisicaoId };
  const resp = (status: number, corpo: unknown) => new Response(JSON.stringify(corpo), { status, headers: cab });
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
  const url = new URL(req.url);
  const partes = url.pathname.split("/").filter(Boolean);
  const r = partes.slice(partes.indexOf("v1") + 1);
  if (!partes.includes("v1")) return resp(404, { erro: { codigo: "rota_inexistente", mensagem: "Use /v1/... (ex.: GET /v1/saude)." } });
  if (r[0] === "saude") return resp(200, { ok: true, versao: VERSAO, servico: "api-integracao Renova" });
  const escopo = escopoDe(req.method, r);
  if (!escopo) return resp(404, { erro: { codigo: "rota_inexistente", mensagem: "Rota inexistente. Veja a documentação." } });

  const inicio = performance.now();
  let chaveId: string | undefined, status = 500;
  try {
    const a = await autenticar(req, escopo);
    chaveId = a.chave_id;
    let b: Record<string, unknown> = {};
    if (req.method === "POST" || req.method === "PUT") {
      const t = await req.text();
      if (t.length > 1_000_000) throw new ErroApi(413, "corpo_grande", "Corpo maior que 1 MB.");
      try { b = t ? JSON.parse(t) : {}; } catch { throw new ErroApi(400, "json_invalido", "JSON inválido."); }
    }
    // Idempotency-Key: o mesmo valor devolve a mesma resposta (24 h)
    const idem = req.method === "POST" && r[0] === "agendamentos" ? (req.headers.get("idempotency-key") ?? "").slice(0, 120) : "";
    if (idem) {
      const { data: ja } = await db.from("rv_api_idempotencia").select("status, resposta, criado_em").eq("chave_id", a.chave_id).eq("valor", idem).maybeSingle();
      if (ja && Date.now() - Date.parse(ja.criado_em) < 864e5) { status = ja.status; return resp(ja.status, ja.resposta); }
    }
    let out: { status: number; corpo: unknown };
    const m = req.method;
    if (r[0] === "agendamentos" && !r[1] && m === "GET") out = await listarAgendamentos(a, url);
    else if (r[0] === "agendamentos" && !r[1] && m === "POST") out = await criarAgendamento(a, b);
    else if (r[0] === "agendamentos" && r[1] && !r[2] && m === "GET") out = await lerAgendamento(a, r[1]);
    else if (r[0] === "agendamentos" && r[1] && !r[2] && m === "DELETE") out = await cancelarAgendamento(a, r[1]);
    else if (r[0] === "vistorias" && !r[1] && m === "GET") out = await listarVistorias(a, url);
    else if (r[0] === "vistorias" && r[1] && !r[2] && m === "GET") out = await lerVistoria(a, r[1]);
    else if (r[0] === "vistorias" && r[1] && r[2] === "fotos" && m === "GET") out = await fotosVistoria(a, r[1]);
    else if (r[0] === "vistorias" && r[1] && r[2] === "laudo" && m === "GET") out = await laudoPdf(a, r[1]);
    else if (r[0] === "webhooks") out = await rotaWebhooks(a, m, r[1], b);
    else throw new ErroApi(405, "metodo_nao_permitido", "Método não permitido nesta rota.");
    if (idem) await db.from("rv_api_idempotencia").upsert({ chave_id: a.chave_id, valor: idem, rota: r.join("/"), status: out.status, resposta: out.corpo });
    status = out.status;
    return resp(out.status, out.corpo);
  } catch (e) {
    if (e instanceof ErroApi) {
      status = e.status;
      chaveId = chaveId ?? (e as unknown as { chaveId?: string }).chaveId;
      return resp(e.status, { erro: { codigo: e.codigo, mensagem: e.message, requisicao_id: requisicaoId } });
    }
    console.error("api-integracao", requisicaoId, e);
    return resp(500, { erro: { codigo: "erro_interno", mensagem: "Erro interno.", requisicao_id: requisicaoId } });
  } finally {
    await registrar(chaveId, r.join("/").replace(/[0-9a-f-]{36}|api[0-9a-f]{16}/gi, "{id}"), status, performance.now() - inicio);
  }
});
