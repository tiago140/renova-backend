// Agenda do vistoriador para o app (tela 3 — Agenda).
//
// Publicar com verificação de JWT LIGADA (padrão):
//   supabase functions deploy agenda-app --project-ref xzpgufkdhtsyfiljvosi
// (não use --no-verify-jwt). O app manda o access_token do usuário logado.
//
// Fluxo: lê o e-mail do usuário a partir do JWT, e com a service role busca em
// portal_agenda as vistorias onde lower(vist_email) = lower(email), de ontem
// até hoje+14 (horário de Brasília), ordenadas por dia/início.
// Cada um recebe só as próprias (Tiago, 03/11/2026). Gestor (cadastrado em public.gestores
// ou master ativo em public.rv_masters — a mesma regra de app_eh_gestor) pode pedir a agenda
// geral com ?geral=1 (ou POST {"geral": true}): vêm TODAS do período, e cada item leva
// `minha: true|false` — o app mostra as dos outros só para consulta.
//
// Saída e revistoria levam a vistoria de origem já guardada pelo app
// (public.app_vistorias, com snapshot), para o celular baixar e montar:
//   - portal_agenda.origem_id preenchido pelo painel → essa vistoria;
//   - PDF da vistoria inicial anexado no agendamento (entrada_pdf_path) e nada indicado → nenhuma (o app usa o PDF);
//   - senão, a mais recente do MESMO imóvel: rua, número, complemento e cidade iguais
//     (_compartilhado/mesmo_endereco.ts): entrada ou constatação para a SAÍDA, saída para a REVISTORIA.
//   Em qualquer caso, inclusive a indicada pelo painel (Tiago, 22/12/2026): endereço diferente não
//   vai para o app, e a observação avisa.
// Uma consulta só para todas as candidatas; a comparação é feita aqui.
//
// Resposta 200: [{id, dia, inicio, tipo, imobiliaria, endereco, bairro, cidade,
//                 obs, m2, mobiliado, vistoriador, lat, lng, codigo,
//                 origem?: {id, tipo, data, vistoriador, endereco},
//                 entrada?: {selo, fonte, montar, pdf, fotos}}]
//   entrada (só saída e revistoria com vistoria inicial): selo "renova" | "terceiros" | null (PDF ainda não lido ou lido
//   antes do selo) · fonte "sistema" (origem) | "pdf" · montar: dá para montar a vistoria · pdf: tem PDF para abrir ·
//   fotos: tem as fotos da entrada (ZIP).
// Erro: {"erro": "<mensagem em pt-BR>"} com status 4xx/5xx.
//
// Novidades (?novidades=1 ou POST {"modo": "novidades"}): versão leve para o app
// conferir a cada poucos minutos e na tarefa de segundo plano — só as vistorias
// do próprio vistoriador (sem a agenda geral do gestor e sem a origem):
// [{id, dia, inicio, tipo, endereco, bairro, cidade, codigo}].
//
// Em toda leitura as vistorias do próprio vistoriador ficam marcadas como
// "no app" (rv_app_marcar_recebidas → rv_agenda_atribuicoes.app_visto_em), o que
// o painel mostra para a equipe e para a imobiliária.
//
// Aceite (aceite_vistoria.sql): cada item leva `aceite: 'pendente' | 'aceita'`. Pendente = o
// vistoriador atribuído ainda precisa aceitar ou recusar no app (rv_app_aceitar / rv_app_recusar);
// só vale para o próprio vist_email — membro de equipe e agenda geral do gestor vêm como 'aceita'.
// Atribuições anteriores ao aceite (sem linha em rv_agenda_atribuicoes) também contam como aceitas.
//
// Vistoria em equipe (painel/EQUIPE_VISTORIA.md): as vistorias de uma equipe
// (public.rv_equipe_vistoria, ativa) em que o vistoriador é membro também vêm,
// e todo item de equipe leva `equipe: {vistoria_id, lider, membros: [{email, nome}]}`
// — o celular cria a vistoria com esse id (o mesmo nos 3 aparelhos).

import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";
import { coresDoAgendamento, textoCores } from "../_compartilhado/cores.ts";
import { mesmoEndereco } from "../_compartilhado/mesmo_endereco.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

const FUSO = "America/Sao_Paulo";
const DIAS_ANTES = 1;
const DIAS_DEPOIS = 14;
const LIMITE = 1000;
const LIMITE_ORIGENS = 3000;

const COLUNAS =
  "id, dia, inicio, tipo, empresa, imovel, bairro, cidade, obs, m2, mobiliado, vist_nome, vist_email, geo_lat, geo_lng, origem_id, codigo_rv, garantia, entrada_pdf_path, entrada_pdf_selo, entrada_laudo_lido, entrada_zip_path, extras, chaves_local, chaves_contato, cores_pintura, imovel_id";

// Serviços extras do agendamento (portal_agenda.extras — Tiago, 25/11/2026): o vistoriador vê no começo da observação,
// sem precisar de versão nova do app ("TEM VISTORIA DE TELHADO + DRONE · Chaves na portaria").
const ROTULO_EXTRA: Record<string, string> = { telhado: "VISTORIA DE TELHADO", drone: "DRONE" };
const ROTULO_CHAVES: Record<string, string> = { imobiliaria: "na imobiliária", portaria: "na portaria", inquilino: "com o inquilino", cofre: "no cofre", condominio: "no condomínio", outro: "outro lugar" };
/** Obs. para o app (Tiago 26/11/2026): extras, onde estão as chaves e a observação, sem a marca "Pedido pela imobiliária (…)". */
function obsComExtras(obs: unknown, extras: unknown, chavesLocal?: unknown, chavesContato?: unknown): string {
  const ex = (Array.isArray(extras) ? extras : []).map((e) => ROTULO_EXTRA[String(e)]).filter(Boolean);
  const o = texto(obs).replace(/\s*Pedido pela imobiliária \([^)]*\)\.?/g, "").trim();
  const ch = [ROTULO_CHAVES[texto(chavesLocal)] ?? "", texto(chavesContato)].filter(Boolean).join(", ");
  return [ex.length ? `TEM ${ex.join(" + ")}` : "", ch ? `CHAVES: ${ch}` : "", o].filter(Boolean).join(" · ");
}
/** Cores definidas pelo locador (caixa do agendamento; o que faltar, lido da observação) — entrada e constatação. */
function obsComCores(obs: string, tipo: unknown, cores: unknown, obsOriginal: unknown): string {
  if (/^(SAI|REV)/i.test(texto(tipo))) return obs;
  const t = textoCores(coresDoAgendamento(cores, obsOriginal));
  return t ? [`CORES DO LOCADOR: ${t}`, obs].filter(Boolean).join(" · ") : obs;
}

interface EquipeLinha {
  agenda_id: string;
  vistoria_id: string;
  lider_email: string;
  membros: string[];
}

interface Equipe {
  vistoria_id: string;
  lider: string;
  membros: { email: string; nome: string }[];
}

interface Linha {
  id: string;
  dia: string;
  inicio: string | null;
  tipo: string | null;
  empresa: string | null;
  imovel: string | null;
  bairro: string | null;
  cidade: string | null;
  obs: string | null;
  m2: number | string | null;
  mobiliado: boolean | null;
  vist_nome: string | null;
  vist_email: string | null;
  geo_lat: number | null;
  geo_lng: number | null;
  origem_id: string | null;
  entrada_pdf_path?: string | null;
  entrada_pdf_selo?: string | null;
  entrada_laudo_lido?: string | null;
  entrada_zip_path?: string | null;
  extras?: string[] | null;
  chaves_local?: string | null;
  chaves_contato?: string | null;
  cores_pintura?: Record<string, unknown> | null;
  codigo_rv: string | null;
  garantia: string | null;
  imovel_id?: string | null;
}

/** Vistoria inicial do cartão (selo e botões "Vistoria" e "PDF" do app). */
function entradaDe(l: Linha, temOrigem: boolean) {
  const t = (l.tipo ?? "").trim().toUpperCase();
  const pdf = !!l.entrada_pdf_path;
  if (!(t.startsWith("SA") || t.startsWith("REV")) || !(temOrigem || pdf || l.entrada_laudo_lido)) return {};
  return {
    entrada: {
      selo: temOrigem ? "renova" : l.entrada_pdf_selo ?? null, fonte: temOrigem ? "sistema" : "pdf",
      montar: temOrigem || !!l.entrada_laudo_lido, pdf, fotos: temOrigem || !!l.entrada_zip_path,
    },
  };
}

/** Vistoria guardada pelo app que pode servir de origem (sem o snapshot inteiro). */
interface Candidata {
  id: string;
  tipo: string;
  endereco: string | null;
  vistoriador_email: string | null;
  criado_em: string;
  inicio: string | null;
  agendada_para: string | null;
  vistoriador: string | null;
  agenda_id?: string | null;
  empresa?: string; // imobiliária do agendamento da candidata (para casar pelo código do imóvel)
  solicitante?: string | null; // imobiliária gravada no laudo (vistorias de parceiros não têm agendamento)
  imovel?: string; // endereço e cidade do agendamento da candidata (sem bairro no meio)
  cidade?: string;
  origem_externa?: string | null; // 'guess' etc. quando a vistoria veio de um parceiro (integracao-parceiros)
}

interface Origem {
  id: string;
  tipo: string;
  data: string;
  vistoriador: string;
  endereco: string;
}

const COLUNAS_ORIGEM =
  "id, tipo, endereco, vistoriador_email, criado_em, inicio:snapshot->vistoria->>inicio, " +
  "agendada_para:snapshot->vistoria->>agendada_para, vistoriador:snapshot->vistoria->>vistoriador, agenda_id, " +
  "solicitante:snapshot->vistoria->>solicitante, origem_externa:snapshot->vistoria->>origem_externa";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** "Rua das Acácias, 214 - Ap. 3" → "ruadasacacias214ap3". */
function chaveEndereco(s: string | null): string {
  return (s ?? "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[^a-z0-9]/g, "");
}

function paraOrigem(c: Candidata): Origem {
  return {
    id: c.id,
    tipo: c.tipo,
    data: texto(c.inicio) || texto(c.agendada_para) || c.criado_em,
    vistoriador: texto(c.vistoriador) || texto(c.vistoriador_email),
    endereco: texto(c.endereco),
  };
}

/** Tipos que servem de origem: saída ← entrada/constatação; revistoria ← saída. */
function tiposOrigem(tipo: string): string[] | null {
  const t = chaveEndereco(tipo);
  if (t.startsWith("said")) return ["entrada", "constatacao"];
  if (t.startsWith("revist")) return ["saida"];
  return null;
}

/**
 * A mais recente com o mesmo endereço; sem nenhuma igual, a mais recente com o
 * mesmo começo. [candidatas] já vêm da mais nova para a mais antiga.
 */
/** Código do imóvel na imobiliária: "00862 - AVENIDA …" → "862" (sem zeros à esquerda). */
function codigoImovel(s: string | null): string {
  const m = (s ?? "").match(/^\s*(\d{3,7})\s*-/);
  return m ? m[1].replace(/^0+/, "") : "";
}

/** Por que esta vistoria NÃO serve de origem para o agendamento (nulo = serve). */
function motivoRecusa(l: Linha, c: Candidata): string | null {
  const imovel = { imovel: l.imovel, bairro: l.bairro, cidade: l.cidade };
  const mesmo = (!!c.imovel && mesmoEndereco(imovel, { imovel: c.imovel, cidade: c.cidade })) ||
    mesmoEndereco(imovel, { imovel: c.endereco });
  return mesmo ? null : "o endereço não é igual ao desta vistoria";
}

/** A mais recente que serve ([candidatas] já vêm da mais nova para a mais antiga). Na dúvida, nenhuma. */
function acharOrigem(l: Linha, tipos: string[], candidatas: Candidata[]): Candidata | null {
  return candidatas.find((c) => tipos.includes(c.tipo) && motivoRecusa(l, c) === null) ?? null;
}

function json(corpo: unknown, status = 200, extra: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(corpo), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store", ...extra },
  });
}

const erro = (mensagem: string, status: number) => json({ erro: mensagem }, status);

/** Data (YYYY-MM-DD) no fuso de Brasília, deslocada em [dias]. */
function diaBrasilia(dias: number): string {
  const agora = new Date(Date.now() + dias * 86_400_000);
  // en-CA formata como YYYY-MM-DD.
  return new Intl.DateTimeFormat("en-CA", {
    timeZone: FUSO,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).format(agora);
}

/** Escapa % e _ para usar o e-mail num ILIKE como comparação exata sem caixa. */
const escaparLike = (s: string) => s.replace(/[\\%_]/g, (c) => `\\${c}`);

function texto(v: unknown): string {
  return typeof v === "string" ? v.trim() : "";
}

function numero(v: unknown): number | null {
  if (typeof v === "number" && Number.isFinite(v)) return v;
  if (typeof v === "string" && v.trim() !== "") {
    const n = Number(v.replace(",", "."));
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

/** Equipes ativas dos agendamentos [ids], com o nome de cada membro. */
// deno-lint-ignore no-explicit-any
async function equipesDe(admin: any, ids: string[]): Promise<Map<string, Equipe>> {
  const mapa = new Map<string, Equipe>();
  const linhas: EquipeLinha[] = [];
  // Em blocos (a agenda geral do gestor pode ter muitos ids na URL).
  for (let i = 0; i < ids.length; i += 150) {
    const r = await admin.from("rv_equipe_vistoria").select("agenda_id, vistoria_id, lider_email, membros")
      .eq("situacao", "ativa").in("agenda_id", ids.slice(i, i + 150));
    if (r.error) {
      console.error("agenda-app: erro lendo equipes dos agendamentos", r.error);
      return mapa;
    }
    linhas.push(...((r.data ?? []) as EquipeLinha[]));
  }
  if (linhas.length === 0) return mapa;
  const emails = [...new Set(linhas.flatMap((e) => e.membros))];
  const nomes = new Map<string, string>();
  if (emails.length > 0) {
    const m = await admin.from("portal_membros").select("email, nome").in("email", emails);
    for (const x of m.data ?? []) nomes.set(texto(x.email).toLowerCase(), texto(x.nome));
  }
  for (const e of linhas) {
    mapa.set(e.agenda_id, {
      vistoria_id: e.vistoria_id,
      lider: e.lider_email,
      membros: e.membros.map((m) => ({ email: m, nome: nomes.get(m) || m })),
    });
  }
  return mapa;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "GET" && req.method !== "POST") return erro("Método não permitido.", 405);

  const url = Deno.env.get("SUPABASE_URL");
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !servico) return erro("Servidor da agenda sem configuração.", 500);

  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  if (!token) return erro("Entre com seu e-mail no app para ver a agenda.", 401);

  const admin = createClient(url, servico, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // Quem é o usuário (o gateway já validou a assinatura do JWT; aqui pegamos o e-mail).
  const { data: dadosUsuario, error: erroUsuario } = await admin.auth.getUser(token);
  const email = texto(dadosUsuario?.user?.email).toLowerCase();
  if (erroUsuario || !email) return erro("Sessão expirada. Entre de novo com seu e-mail.", 401);

  const params = new URL(req.url).searchParams;
  let corpoPost: Record<string, unknown> | null = null;
  if (req.method === "POST") {
    try {
      corpoPost = await req.clone().json();
    } catch {
      corpoPost = null;
    }
  }

  // Laudo da Renova em PDF (Tiago 05/11/2026): o app lê no PDF o link do laudo (/painel/l/<token>) e o código
  // REVIST-AAAA-NNNNN; aqui achamos a vistoria original no banco para o celular baixar com TODAS as fotos em
  // resolução cheia (em vez de ler o texto do PDF). O download em si continua checando permissão (app_baixar_vistoria).
  if (corpoPost?.modo === "origem_laudo") {
    const tokens = (Array.isArray(corpoPost.tokens) ? corpoPost.tokens : [])
      .map((t) => texto(String(t ?? ""))).filter((t) => /^[A-Za-z0-9_-]{16,64}$/.test(t)).slice(0, 10);
    const codigo = texto(String(corpoPost.codigo ?? "")).toUpperCase();
    let vid: string | null = null;
    if (tokens.length) {
      const r = await admin.from("rv_links").select("vistoria_id").in("token", tokens).not("vistoria_id", "is", null).limit(1);
      if (r.error) console.error("agenda-app: origem_laudo tokens", r.error);
      vid = texto((r.data?.[0] as { vistoria_id?: string } | undefined)?.vistoria_id ?? null) || null;
    }
    if (!vid && /^REVIST-\d{4}-\d{3,6}$/.test(codigo)) {
      const r = await admin.from("app_vistorias").select("id").eq("snapshot->vistoria->>codigo_rv", codigo)
        .not("snapshot", "is", null).order("atualizado_em", { ascending: false }).limit(1);
      if (r.error) console.error("agenda-app: origem_laudo codigo", r.error);
      vid = texto((r.data?.[0] as { id?: string } | undefined)?.id ?? null) || null;
      if (!vid) {
        const a = await admin.from("portal_agenda").select("id").eq("codigo_rv", codigo).limit(1);
        const ag = texto((a.data?.[0] as { id?: string } | undefined)?.id ?? null);
        if (ag) {
          const r2 = await admin.from("app_vistorias").select("id").eq("agenda_id", ag).not("snapshot", "is", null)
            .order("atualizado_em", { ascending: false }).limit(1);
          vid = texto((r2.data?.[0] as { id?: string } | undefined)?.id ?? null) || null;
        }
      }
    }
    // PDF de outra empresa (ex.: Guess): a Nova leu o código do imóvel e a imobiliária; se essa vistoria já foi
    // importada pela integração (integracao-parceiros), o app baixa a do servidor, com as fotos originais.
    const codImovel = texto(String(corpoPost.codigo_imovel ?? "")).replace(/^0+/, "");
    if (!vid && /^\d{1,7}$/.test(codImovel)) {
      const emp = chaveEndereco(texto(String(corpoPost.empresa ?? "")));
      const tipos = texto(String(corpoPost.tipo ?? "")).toLowerCase() === "saida" ? ["saida"] : ["entrada", "constatacao"];
      const r = await admin.from("app_vistorias").select(COLUNAS_ORIGEM).in("tipo", tipos).not("snapshot", "is", null)
        .like("endereco", `%${codImovel} -%`).order("atualizado_em", { ascending: false }).limit(50);
      if (r.error) console.error("agenda-app: origem_laudo codigo_imovel", r.error);
      const cands = (r.data ?? []) as unknown as Candidata[];
      const ags = [...new Set(cands.map((c) => texto(c.agenda_id ?? null)).filter(Boolean))];
      const empDe = new Map<string, string>();
      if (ags.length) {
        const a = await admin.from("portal_agenda").select("id, empresa").in("id", ags);
        for (const x of (a.data ?? []) as { id: string; empresa: string | null }[]) empDe.set(x.id, texto(x.empresa));
      }
      const achada = cands.find((c) => {
        if (codigoImovel(c.endereco) !== codImovel) return false;
        const ce = chaveEndereco(empDe.get(texto(c.agenda_id ?? null)) || texto(c.solicitante ?? null));
        return !!emp && !!ce && ce === emp; // sem imobiliária igual não arrisca (código se repete entre imobiliárias)
      });
      vid = achada?.id ?? null;
    }
    if (!vid) return json({ id: null });
    const v = await admin.from("app_vistorias").select(COLUNAS_ORIGEM).eq("id", vid).not("snapshot", "is", null).maybeSingle();
    if (v.error || !v.data) return json({ id: null });
    return json(paraOrigem(v.data as unknown as Candidata));
  }

  // Entrada em PDF anexada na rescisão (Tiago 06/11/2026): a leitura feita no servidor (função entrada-agenda) e o link
  // do PDF, para o app oferecer "Montar pelo PDF" ou "Abrir o PDF". Só o vistoriador do agendamento ou gestor.
  if (corpoPost?.modo === "entrada_pdf") {
    const agId = texto(String(corpoPost.agenda_id ?? ""));
    if (!agId) return json({ tem: false });
    const a = await admin.from("portal_agenda").select("id, vist_email, entrada_laudo_lido, entrada_pdf_path, entrada_pdf_selo").eq("id", agId).maybeSingle();
    if (a.error || !a.data) return json({ tem: false }); // coluna ainda não criada ou agendamento sumiu
    const ag = a.data as { vist_email: string | null; entrada_laudo_lido: string | null; entrada_pdf_path: string | null; entrada_pdf_selo: string | null };
    let pode = texto(ag.vist_email).toLowerCase() === email;
    if (!pode) {
      const g1 = await admin.from("gestores").select("email").ilike("email", escaparLike(email)).limit(1);
      const g2 = await admin.from("rv_masters").select("email").eq("ativo", true).ilike("email", escaparLike(email)).limit(1);
      pode = (g1.data ?? []).length > 0 || (g2.data ?? []).length > 0;
    }
    if (!pode) return erro("Esta vistoria não é sua.", 403);
    if (!ag.entrada_laudo_lido && !ag.entrada_pdf_path) return json({ tem: false });
    let laudo: unknown = null;
    if (ag.entrada_laudo_lido) {
      const l = await admin.from("app_laudos_lidos").select("dados").eq("id", ag.entrada_laudo_lido).maybeSingle();
      laudo = (l.data as { dados?: unknown } | null)?.dados ?? null;
    }
    let url: string | null = null;
    if (ag.entrada_pdf_path) {
      const u = await admin.storage.from("rescisoes").createSignedUrl(ag.entrada_pdf_path, 60 * 60 * 24);
      url = u.data?.signedUrl ?? null;
    }
    return json({ tem: !!(laudo || url), laudo_lido_id: ag.entrada_laudo_lido, laudo, url, selo: ag.entrada_pdf_selo });
  }

  // Fotos da entrada vindas do ZIP da Guess (Tiago 26/11/2026): o índice ambiente → item → fotos, com link (24 h) de
  // cada foto, para o app mostrar a ENTRADA em cada item da saída e o vistoriador fotografar no mesmo ângulo.
  if (corpoPost?.modo === "entrada_fotos") {
    const agId = texto(String(corpoPost.agenda_id ?? ""));
    if (!agId) return json({ tem: false });
    const a = await admin.from("portal_agenda").select("id, vist_email, entrada_fotos").eq("id", agId).maybeSingle();
    if (a.error || !a.data) return json({ tem: false });
    const ag = a.data as { vist_email: string | null; entrada_fotos: Record<string, unknown> | null };
    let pode = texto(ag.vist_email).toLowerCase() === email;
    if (!pode) {
      const g1 = await admin.from("gestores").select("email").ilike("email", escaparLike(email)).limit(1);
      const g2 = await admin.from("rv_masters").select("email").eq("ativo", true).ilike("email", escaparLike(email)).limit(1);
      pode = (g1.data ?? []).length > 0 || (g2.data ?? []).length > 0;
    }
    if (!pode) return erro("Esta vistoria não é sua.", 403);
    const idx = ag.entrada_fotos as { ambientes?: { nome?: string; numero?: number; itens?: { nome?: string; numero?: string; texto?: string; fotos?: { caminho?: string; data?: string | null }[] }[] }[] } | null;
    if (!idx?.ambientes?.length) return json({ tem: false });
    const caminhos = idx.ambientes.flatMap((x) => (x.itens ?? []).flatMap((i) => (i.fotos ?? []).map((f) => texto(f.caminho ?? null)))).filter(Boolean);
    const urls = new Map<string, string>();
    for (let i = 0; i < caminhos.length; i += 500) {
      const u = await admin.storage.from("rescisoes").createSignedUrls(caminhos.slice(i, i + 500), 60 * 60 * 24);
      for (const x of u.data ?? []) if (x.path && x.signedUrl) urls.set(x.path, x.signedUrl);
    }
    return json({
      tem: true,
      ambientes: idx.ambientes.map((x) => ({
        nome: texto(x.nome ?? null), numero: x.numero ?? 0,
        itens: (x.itens ?? []).map((i) => ({
          nome: texto(i.nome ?? null), numero: texto(i.numero ?? null),
          // descrição do item na entrada (Importar entrada: vem do JSON), para o app mostrar igual ao original no comparativo
          texto: texto(i.texto ?? null),
          fotos: (i.fotos ?? []).map((f) => ({ caminho: texto(f.caminho ?? null), data: f.data ?? null, url: urls.get(texto(f.caminho ?? null)) ?? null })),
        })),
      })),
    });
  }

  let novidades = params.get("novidades") === "1";
  let geral = params.get("geral") === "1";
  if (corpoPost) {
    novidades = novidades || corpoPost.modo === "novidades";
    geral = geral || corpoPost.geral === true;
  }

  const de = diaBrasilia(-DIAS_ANTES);
  const ate = diaBrasilia(DIAS_DEPOIS);

  const consulta = () =>
    admin
      .from("portal_agenda")
      .select(COLUNAS)
      .gte("dia", de)
      .lte("dia", ate)
      .order("dia", { ascending: true })
      .order("inicio", { ascending: true, nullsFirst: false })
      .limit(LIMITE);

  // Vistorias de TREINO (Tiago, 23/11/2026): no 1º acesso cria a entrada e a saída de treino do vistoriador
  // (Renova · Rua Luiza Lopes de Melo Braga, 366 · Sorocaba, fictícia) e liga a saída à entrada quando ela é concluída.
  if (!novidades) {
    const t = await admin.rpc("rv_treino_garantir", { p_email: email });
    if (t.error) console.error("agenda-app: treino", t.error.message);
  }

  const proprias = await consulta().ilike("vist_email", escaparLike(email));
  if (proprias.error) {
    console.error("agenda-app: erro lendo portal_agenda", proprias.error);
    return erro("Não foi possível ler a agenda agora. Tente de novo em instantes.", 500);
  }
  let linhas = (proprias.data ?? []) as Linha[];

  // Equipes em que o vistoriador está: o agendamento chega a todos os membros.
  const equipesMinhas = await admin
    .from("rv_equipe_vistoria")
    .select("agenda_id, vistoria_id, lider_email, membros")
    .eq("situacao", "ativa")
    .contains("membros", [email]);
  if (equipesMinhas.error) console.error("agenda-app: erro lendo equipes", equipesMinhas.error);
  const faltamDaEquipe = ((equipesMinhas.data ?? []) as EquipeLinha[])
    .map((e) => e.agenda_id)
    .filter((id) => !linhas.some((l) => l.id === id));
  if (faltamDaEquipe.length > 0) {
    const daEquipe = await consulta().in("id", faltamDaEquipe);
    if (daEquipe.error) console.error("agenda-app: erro lendo agenda da equipe", daEquipe.error);
    linhas = [...linhas, ...((daEquipe.data ?? []) as Linha[])].sort((a, b) =>
      a.dia === b.dia ? texto(a.inicio).localeCompare(texto(b.inicio)) : a.dia.localeCompare(b.dia)
    );
  }

  // "Já está no app": marca as próprias (só as do painel Renova; ver atribuicao_auto.sql).
  const minhas = linhas.filter((l) => texto(l.vist_email).toLowerCase() === email);
  if (minhas.length > 0) {
    const marcar = await admin.rpc("rv_app_marcar_recebidas", { p_email: email, p_ids: minhas.map((l) => l.id) });
    if (marcar.error) console.error("agenda-app: erro marcando recebidas", marcar.error);
  }

  // Aceite pendente das próprias (rv_agenda_atribuicoes.aceite).
  const aceites = new Map<string, "pendente" | "aceita">();
  if (minhas.length > 0) {
    const ac = await admin.from("rv_agenda_atribuicoes").select("agenda_id, aceite").in("agenda_id", minhas.map((l) => l.id));
    if (ac.error) console.error("agenda-app: erro lendo aceite", ac.error);
    for (const r of ac.data ?? []) {
      aceites.set(texto(r.agenda_id), r.aceite === "pendente" || r.aceite === "vencida" ? "pendente" : "aceita");
    }
  }
  const aceiteDe = (l: Linha) => (texto(l.vist_email).toLowerCase() === email ? aceites.get(l.id) ?? "aceita" : "aceita");

  if (novidades) {
    const equipesN = await equipesDe(admin, linhas.map((l) => l.id));
    return json(linhas.map((l) => ({
      id: l.id,
      dia: l.dia,
      inicio: texto(l.inicio),
      tipo: texto(l.tipo).toUpperCase(),
      endereco: texto(l.imovel),
      bairro: texto(l.bairro),
      cidade: texto(l.cidade),
      codigo: texto(l.codigo_rv) || null,
      aceite: aceiteDe(l),
      ...(equipesN.has(l.id) ? { equipe: equipesN.get(l.id) } : {}),
    })));
  }

  // Próprias e da equipe: as que o vistoriador faz. As outras (agenda geral) são só para consulta.
  const minhasIds = new Set(linhas.map((l) => l.id));
  const g = await admin.from("gestores").select("email").ilike("email", escaparLike(email)).limit(1);
  let gestor = !g.error && (g.data ?? []).length > 0;
  if (!gestor) {
    const m = await admin.from("rv_masters").select("email").eq("ativo", true).ilike("email", escaparLike(email)).limit(1);
    gestor = !m.error && (m.data ?? []).length > 0;
  }
  if (gestor && !(await mfaOk(admin, (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, ""), email))) gestor = false;
  if (geral) {
    if (gestor) {
      const todas = await consulta();
      if (todas.error) {
        console.error("agenda-app: erro lendo portal_agenda (gestor)", todas.error);
        return erro("Não foi possível ler a agenda agora. Tente de novo em instantes.", 500);
      }
      linhas = (todas.data ?? []) as Linha[];
    } else {
      return erro("A agenda geral é só para gestor.", 403);
    }
  }

  // Nome do vistoriador: vist_nome da agenda ou o nome cadastrado em portal_membros.
  const emails = [...new Set(linhas.map((l) => texto(l.vist_email).toLowerCase()).filter(Boolean))];
  const nomes = new Map<string, string>();
  if (emails.length > 0) {
    const m = await admin.from("portal_membros").select("email, nome").in("email", emails);
    if (!m.error) {
      for (const r of m.data ?? []) {
        const e = texto(r.email).toLowerCase();
        const n = texto(r.nome);
        if (e && n) nomes.set(e, n);
      }
    }
  }

  // Origem das saídas/revistorias: uma consulta para as candidatas por endereço
  // e outra (só se preciso) para as indicadas pelo painel.
  // Entrada com entrada anterior indicada pelo painel (replicação entrada → entrada, Tiago 26/11/2026): só a indicada.
  const ehReplicacao = (l: Linha) => chaveEndereco(texto(l.tipo)).startsWith("entr") && UUID.test(texto(l.origem_id).toLowerCase());
  const comOrigem = linhas.filter((l) => tiposOrigem(texto(l.tipo)) !== null || ehReplicacao(l));
  const origens = new Map<string, Origem>();
  const recusadas = new Map<string, string>();
  if (comOrigem.length > 0) {
    const cand = await admin
      .from("app_vistorias")
      .select(COLUNAS_ORIGEM)
      .in("tipo", ["entrada", "constatacao", "saida"])
      .not("snapshot", "is", null)
      .order("atualizado_em", { ascending: false })
      .limit(LIMITE_ORIGENS);
    if (cand.error) console.error("agenda-app: erro lendo app_vistorias", cand.error);
    // Mais recente primeiro pela data da vistoria (não pela última sincronização).
    const quando = (c: Candidata) => Date.parse(paraOrigem(c).data) || 0;
    const candidatas = ((cand.data ?? []) as unknown as Candidata[]).sort((a, b) => quando(b) - quando(a));
    // Imobiliária de cada candidata (pelo agendamento dela), para casar pelo código do imóvel.
    const ags = [...new Set(candidatas.map((c) => texto(c.agenda_id ?? null)).filter(Boolean))];
    const empresaDe = new Map<string, { empresa: string; imovel: string; cidade: string }>();
    const lerAgendas = async (lista: string[]) => { for (let i = 0; i < lista.length; i += 300) {
      const r = await admin.from("portal_agenda").select("id, empresa, imovel, cidade").in("id", lista.slice(i, i + 300));
      if (r.error) { console.error("agenda-app: erro lendo empresas das origens", r.error); break; }
      for (const a of (r.data ?? []) as { id: string; empresa: string | null; imovel: string | null; cidade: string | null }[]) {
        empresaDe.set(a.id, { empresa: texto(a.empresa), imovel: texto(a.imovel), cidade: texto(a.cidade) });
      }
    } };
    const completar = (c: Candidata) => {
      const a = empresaDe.get(texto(c.agenda_id ?? null));
      c.empresa = a?.empresa || texto(c.solicitante ?? null);
      c.imovel = a?.imovel ?? "";
      c.cidade = a?.cidade ?? "";
    };
    await lerAgendas(ags);
    // Sem agendamento (vistoria de parceiro, ex.: Guess): a imobiliária vem do próprio laudo.
    candidatas.forEach(completar);
    const porId = new Map(candidatas.map((c) => [c.id, c]));
    const faltam = [...new Set(comOrigem.map((l) => texto(l.origem_id).toLowerCase()))]
      .filter((id) => UUID.test(id) && !porId.has(id));
    if (faltam.length > 0) {
      const ind = await admin.from("app_vistorias").select(COLUNAS_ORIGEM).in("id", faltam);
      if (ind.error) console.error("agenda-app: erro lendo origem indicada", ind.error);
      const indicadas = (ind.data ?? []) as unknown as Candidata[];
      await lerAgendas([...new Set(indicadas.map((c) => texto(c.agenda_id ?? null)).filter((x) => x && !empresaDe.has(x)))]);
      for (const c of indicadas) { completar(c); porId.set(c.id, c); }
    }
    for (const l of comOrigem) {
      const treino = texto(l.id).startsWith("treino-"); // treino: só a entrada de treino da própria pessoa
      const apontada = porId.get(texto(l.origem_id).toLowerCase());
      // Entrada → entrada (replicar os ambientes de outra unidade) é escolha da equipe: não passa por esta conferência.
      const motivo = apontada && !treino && !ehReplicacao(l) ? motivoRecusa(l, apontada) : null;
      if (motivo) {
        recusadas.set(l.id, `ATENÇÃO: a vistoria inicial indicada não foi ligada porque ${motivo}. Avise o escritório`);
        console.warn("agenda-app: origem recusada", l.id, motivo);
      }
      const indicada = motivo ? undefined : apontada;
      // PDF da vistoria inicial anexado no agendamento (sem origem indicada): vale o PDF, sem procurar pelo endereço.
      const comPdf = !indicada && texto(l.entrada_pdf_path ?? null) !== "";
      const tiposL = tiposOrigem(texto(l.tipo));
      const achada = indicada ?? (!tiposL || comPdf || treino ? null : acharOrigem(l, tiposL, candidatas));
      if (achada) recusadas.delete(l.id); // havia outra certa
      if (achada) origens.set(l.id, paraOrigem(achada));
    }
  }

  const equipes = await equipesDe(admin, linhas.map((l) => l.id));

  // Inteligência de dados (Tiago, 27/11/2026): "guiando os vistoriadores no que olhar". Nos agendamentos da pessoa de
  // hoje em diante, o que já apareceu no mesmo imóvel, no prédio e no bairro vai no começo da observação (sem APK novo).
  const dicas = new Map<string, string>();
  try {
    const hojeSp = new Date(Date.now() - 3 * 3600_000).toISOString().slice(0, 10);
    const ids = linhas.filter((l) => minhasIds.has(l.id) && texto(l.dia) >= hojeSp).map((l) => l.id).slice(0, 200);
    if (ids.length) {
      const r = await admin.rpc("rv_intel_dicas_texto", { p_ids: ids });
      if (r.error) console.error("agenda-app: dicas", r.error.message);
      for (const [k, v] of Object.entries((r.data ?? {}) as Record<string, string>)) if (v) dicas.set(k, v);
      // Saída: o que foi contestado na entrada do mesmo imóvel, com a resposta da Renova (Tiago, 28/11/2026)
      const c = await admin.rpc("rv_contestacao_entrada_texto", { p_ids: ids });
      if (c.error) console.error("agenda-app: contestação da entrada", c.error.message);
      for (const [k, v] of Object.entries((c.data ?? {}) as Record<string, string>)) if (v) dicas.set(k, [v, dicas.get(k)].filter(Boolean).join(" | "));
    }
  } catch (e) {
    console.error("agenda-app: dicas", e instanceof Error ? e.message : e);
  }

  // Tipo do imóvel do cadastro (rv_imoveis.tipo) para o app já abrir preenchido (Tiago, 28/11/2026: tipo obrigatório).
  const tipos = new Map<string, string>();
  try {
    const ids = [...new Set(linhas.map((l) => texto(l.imovel_id)).filter(Boolean))];
    for (let i = 0; i < ids.length; i += 300) {
      const r = await admin.from("rv_imoveis").select("id, tipo").in("id", ids.slice(i, i + 300));
      for (const x of (r.data ?? []) as { id: string; tipo: string | null }[]) if (x.tipo) tipos.set(String(x.id), String(x.tipo));
    }
  } catch (e) {
    console.error("agenda-app: tipo do imóvel", e instanceof Error ? e.message : e);
  }

  const saida = linhas.map((l) => ({
    id: l.id,
    dia: l.dia,
    inicio: texto(l.inicio),
    tipo: texto(l.tipo).toUpperCase(),
    imobiliaria: texto(l.empresa),
    endereco: texto(l.imovel),
    bairro: texto(l.bairro),
    cidade: texto(l.cidade),
    obs: [recusadas.get(l.id) ?? "", dicas.get(l.id) ?? "", obsComCores(obsComExtras(l.obs, l.extras, l.chaves_local, l.chaves_contato), l.tipo, l.cores_pintura, l.obs)]
      .filter(Boolean).join(" · "),
    m2: numero(l.m2),
    mobiliado: l.mobiliado === true,
    tipo_imovel: tipos.get(texto(l.imovel_id)) ?? null,
    vistoriador: texto(l.vist_nome) || nomes.get(texto(l.vist_email).toLowerCase()) || "",
    lat: numero(l.geo_lat),
    lng: numero(l.geo_lng),
    codigo: texto(l.codigo_rv) || null, // código de acompanhamento do painel novo (RV-AAAA-NNNNN)
    // Garantia da locação (fianca, titulo, credaluga, garantidora…): o app exige pintura nova quando pede.
    garantia: texto(l.garantia) || null,
    aceite: aceiteDe(l),
    minha: minhasIds.has(l.id),
    ...(origens.has(l.id) ? { origem: origens.get(l.id) } : {}),
    ...entradaDe(l, origens.has(l.id)),
    ...(equipes.has(l.id) ? { equipe: equipes.get(l.id) } : {}),
  }));

  // O app mostra o botão "Ver agenda geral" só para gestor.
  return json(saida, 200, { "X-Agenda-Gestor": gestor ? "1" : "0", "Access-Control-Expose-Headers": "X-Agenda-Gestor" });
});
