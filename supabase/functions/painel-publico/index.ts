// Painel Renova — páginas externas por link (/l/:token), sem login.
//
// Publicar com verificação de JWT DESLIGADA (a página externa não tem login):
//   supabase functions deploy painel-publico --project-ref xzpgufkdhtsyfiljvosi --no-verify-jwt
// Por dentro usa a service role (SUPABASE_SERVICE_ROLE_KEY); o acesso é só
// pelo token do link (rv_links), validado a cada chamada pela função SQL
// rv_publico_abrir (existe, não cancelado, não expirado, vistoria liberada),
// que também registra o acesso (rv_link_acessos, ip e navegador).
//
// Rotas (contrato em painel/ESPEC.md e painel/BACKEND.md):
//   GET  ?token=…  (ou cabeçalho x-link-token)      → conteúdo da vistoria do link
//   POST {acao:"abrir", token}                      → o mesmo, sem o token na URL (não vai para logs/Referer)
//   POST {acao:"preparar_fotos", token, quantidade} → URLs assinadas de upload (contestação)
//   POST {acao:"identificar", token, nome, cpf, email}   → quem vai contestar (obrigatório antes de começar)
//   POST {acao:"contestar", token, nome, cpf, apontamentos:[…]}   (o CPF tem de ser o da identificação)
//   POST {acao:"consultar", token, cpf}                → depois de enviada: a contestação com as respostas (só leitura;
//        vale também depois do prazo do link). GET de contestação enviada devolve só o resumo, sem os itens.
//   POST {acao:"assinar", token, nome, documento}
// Erros: {"erro": "mensagem em pt-BR"} — 404 link inexistente, 410 expirado/cancelado,
// 403 vistoria ainda em revisão, 400 dados inválidos, 405 método, 429 muitas tentativas, 500 servidor.
// Limites (rv_publico_contar, publico_limites.sql): por IP e por link numa janela de 10 min; fotos preparadas para a
// contestação ficam registradas (rv_publico_uploads) e o teto de 400 vale por link contando as preparadas.
// IP gravado na assinatura/acesso: cf-connecting-ip ou x-real-ip (postos pela borda), senão o ÚLTIMO x-forwarded-for
// (o primeiro valor quem manda é o navegador). Toda resposta leva Referrer-Policy: no-referrer.

import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-link-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Referrer-Policy": "no-referrer",
};

const VALIDADE_URL_S = 3600; // URLs assinadas de leitura: 1 h
const MAX_FOTOS_APONTAMENTO = 5;
const MIN_FOTOS_APONTAMENTO = 1; // foto obrigatória em todo item contestado (12/11/2026)
const MAX_APONTAMENTOS = 100;
const MAX_PREPARADAS = 400; // fotos preparadas por link de contestação (contra abuso), contando as que não subiram
const JANELA_S = 600; // limites por janela de 10 min
const MAX_POR_IP = 600; // chamadas por IP (folgado: vários inquilinos podem sair pelo mesmo IP)
const MAX_POR_LINK = 200; // chamadas por link
const MAX_PREPARAR_POR_LINK = 40; // pedidos de URL de upload por link
const MAX_CONSULTAS_POR_LINK = 15; // tentativas de CPF na consulta (contra adivinhação)
const MAX_IDENTIFICAR_POR_LINK = 20;
const EMAIL = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
const MAX_NOME = 120;
const MAX_TEXTO = 2000;
const MAX_ID = 200;
const BUCKET_FOTOS = "vistorias";
const BUCKET_CONTESTACOES = "contestacoes";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// deno-lint-ignore no-explicit-any
type Json = any;

class ErroHttp extends Error {
  constructor(public status: number, mensagem: string) {
    super(mensagem);
  }
}

function json(corpo: unknown, status = 200): Response {
  return new Response(JSON.stringify(corpo), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" },
  });
}

const erro = (mensagem: string, status: number) => json({ erro: mensagem }, status);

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

/** CPF (11) ou CNPJ (14) com dígitos verificadores válidos. */
export function documentoValido(doc: string): boolean {
  const d = doc.replace(/\D/g, "");
  if (d.length === 11) {
    if (/^(\d)\1{10}$/.test(d)) return false;
    const dv = (n: number) => {
      let soma = 0;
      for (let i = 0; i < n; i++) soma += Number(d[i]) * (n + 1 - i);
      const r = (soma * 10) % 11;
      return r === 10 ? 0 : r;
    };
    return dv(9) === Number(d[9]) && dv(10) === Number(d[10]);
  }
  if (d.length === 14) {
    if (/^(\d)\1{13}$/.test(d)) return false;
    const dv = (n: number) => {
      const pesos = n === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
      let soma = 0;
      for (let i = 0; i < n; i++) soma += Number(d[i]) * pesos[i];
      const r = soma % 11;
      return r < 2 ? 0 : 11 - r;
    };
    return dv(12) === Number(d[12]) && dv(13) === Number(d[13]);
  }
  return false;
}

/** IP de quem chamou: os cabeçalhos postos pela borda; no x-forwarded-for, o último salto (o primeiro vem do cliente). */
function ipDe(req: Request): string {
  const borda = (req.headers.get("cf-connecting-ip") ?? req.headers.get("x-real-ip") ?? "").trim();
  if (borda) return borda.slice(0, 100);
  const saltos = (req.headers.get("x-forwarded-for") ?? "").split(",").map((x) => x.trim()).filter(Boolean);
  return (saltos[saltos.length - 1] ?? "").slice(0, 100);
}

/** Contador por janela (rv_publico_contar). Falha do banco não bloqueia ninguém. */
async function limitar(admin: SupabaseClient, chave: string, max: number): Promise<void> {
  const { data, error } = await admin.rpc("rv_publico_contar", { p_chave: chave, p_janela_s: JANELA_S, p_max: max });
  if (error) {
    console.error("painel-publico: rv_publico_contar", error.message);
    return;
  }
  if (data === false) throw new ErroHttp(429, "Muitas tentativas em pouco tempo. Espere alguns minutos e tente de novo.");
}

// ---------------------------------------------------------------------------
// Link

interface Link {
  id: string;
  tipo: "fotos" | "contestacao" | "assinatura";
  papel: string;
  vistoria_id: string;
  pessoa_id: string | null;
  expira_em: string;
}

async function abrirLink(
  admin: SupabaseClient,
  token: string,
  req: Request,
): Promise<{ link: Link; situacao: string; codigo: string | null }> {
  if (!token || token.length > 200) throw new ErroHttp(404, "Link inválido.");
  const ip = ipDe(req);
  if (ip) await limitar(admin, `ip:${ip}`, MAX_POR_IP);
  const { data, error } = await admin.rpc("rv_publico_abrir", {
    p_token: token,
    p_ip: ip,
    p_agente: (req.headers.get("user-agent") ?? "").slice(0, 500),
  });
  if (error) {
    console.error("painel-publico: rv_publico_abrir", error);
    throw new ErroHttp(500, "Não foi possível abrir o link agora. Tente de novo em instantes.");
  }
  switch (data?.estado) {
    case "ok":
      await limitar(admin, `link:${texto(data.link?.id)}`, MAX_POR_LINK);
      return { link: data.link as Link, situacao: texto(data.situacao), codigo: texto(data.codigo_rv) || null };
    case "cancelado":
      throw new ErroHttp(410, "Este link foi cancelado. Peça um novo link à Renova ou à imobiliária.");
    case "expirado":
      throw new ErroHttp(410, "Este link expirou. Peça um novo link à Renova ou à imobiliária.");
    case "em_revisao":
      throw new ErroHttp(403, "Esta vistoria ainda está em revisão pela Renova. Tente de novo mais tarde.");
    default:
      throw new ErroHttp(404, "Link não encontrado. Confira se copiou o endereço inteiro.");
  }
}

// ---------------------------------------------------------------------------
// Vistoria (a partir do snapshot do app, com as correções do painel)

interface Estrutura {
  vistoria: Json;
  ambientes: { id: string; numero: number; nome: string; itens: ItemSaida[] }[];
  itensPorId: Map<string, { ambiente_id: string; ambiente: string; item: string }>;
  snapshot: Json;
  linha: Json;
}

interface ItemSaida {
  id: string;
  numero: number;
  nome: string;
  texto: string;
  corrigido: boolean;
  estado?: string;
  situacao?: string;
  classificacao?: string;
  reparo?: string;
  fotos: { url: string; legenda: string; midia: string }[];
}

const NOME_MEDIDOR: Record<string, string> = {
  energia: "Medidor de energia",
  agua: "Medidor de água",
  gas: "Medidor de gás",
};

function lista(v: unknown): Json[] {
  return Array.isArray(v) ? v : [];
}

function nomeAmbiente(a: Json): string {
  const comp = texto(a?.complemento);
  return comp ? `${texto(a?.nome)} ${comp}` : texto(a?.nome);
}

function textoMedidor(m: Json): string {
  if (Number(m?.nao_possui) === 1) return "Não possui.";
  const partes: string[] = [];
  if (texto(m?.numero)) partes.push(`Nº ${texto(m.numero)}`);
  if (texto(m?.leitura)) partes.push(`leitura ${texto(m.leitura)}`);
  if (m?.ligado === 1) partes.push("ligado");
  if (m?.ligado === 0) partes.push("desligado");
  return partes.length ? partes.join(", ").replace(/^./, (c) => c.toUpperCase()) + "." : "";
}

/** Fotos confirmadas da vistoria. O banco devolve no máximo 1.000 linhas por consulta: lê em páginas até acabar. */
// deno-lint-ignore no-explicit-any
async function fotosConfirmadas(admin: SupabaseClient, vistoriaId: string): Promise<{ data: any[]; error: any }> {
  // deno-lint-ignore no-explicit-any
  const tudo: any[] = [];
  for (let de = 0; de < 20000; de += 1000) {
    const r = await admin.from("app_fotos").select("id, storage_path, confirmada").eq("vistoria_id", vistoriaId)
      .eq("confirmada", true).order("id").range(de, de + 999);
    if (r.error) return { data: tudo, error: r.error };
    tudo.push(...(r.data ?? []));
    if ((r.data ?? []).length < 1000) break;
  }
  return { data: tudo, error: null };
}

async function montarVistoria(admin: SupabaseClient, vistoriaId: string): Promise<Estrutura> {
  const { data: v, error } = await admin
    .from("app_vistorias")
    .select("id, tipo, endereco, agenda_id, vistoriador_email, criado_em, snapshot")
    .eq("id", vistoriaId)
    .maybeSingle();
  if (error) {
    console.error("painel-publico: app_vistorias", error);
    throw new ErroHttp(500, "Não foi possível carregar a vistoria agora.");
  }
  if (!v || !v.snapshot) throw new ErroHttp(404, "A vistoria deste link não está disponível.");
  const s = v.snapshot;

  const [correcoes, fotosApp, membro] = await Promise.all([
    admin.from("rv_correcoes").select("item_id, texto_corrigido, em, situacao")
      .eq("vistoria_id", vistoriaId).in("situacao", ["aplicada", "aceita"]).order("em", { ascending: false }),
    fotosConfirmadas(admin, vistoriaId),
    admin.from("portal_membros").select("nome").ilike("email", texto(v.vistoriador_email) || "-").maybeSingle(),
  ]);
  if (correcoes.error) console.error("painel-publico: rv_correcoes", correcoes.error);
  if (fotosApp.error) console.error("painel-publico: app_fotos", fotosApp.error);

  const corrigido = new Map<string, string>();
  for (const c of correcoes.data ?? []) if (!corrigido.has(c.item_id)) corrigido.set(c.item_id, c.texto_corrigido);

  // Só fotos confirmadas no servidor, não ocultas; URLs assinadas numa chamada só.
  const caminho = new Map<string, string>();
  for (const f of fotosApp.data ?? []) caminho.set(f.id, f.storage_path);
  const fotosSnap = lista(s.fotos)
    .filter((f) => Number(f?.oculta ?? 0) !== 1 && caminho.has(texto(f?.id)))
    .sort((a, b) => texto(a.capturada_em).localeCompare(texto(b.capturada_em)));
  const caminhos = fotosSnap.map((f) => caminho.get(texto(f.id))!);
  const urls = new Map<string, string>();
  if (caminhos.length) {
    const { data: ass, error: e } = await admin.storage.from(BUCKET_FOTOS).createSignedUrls(caminhos, VALIDADE_URL_S);
    if (e) console.error("painel-publico: createSignedUrls", e);
    for (const a of ass ?? []) if (a.signedUrl && a.path) urls.set(a.path, a.signedUrl);
  }
  const fotosPorItem = new Map<string, { url: string; legenda: string; midia: string }[]>();
  for (const f of fotosSnap) {
    const url = urls.get(caminho.get(texto(f.id))!);
    if (!url) continue;
    const k = texto(f.item_id);
    const l = fotosPorItem.get(k) ?? [];
    l.push({ url, legenda: `${texto(f.item)} — foto ${l.length + 1}`.replace(/^ — /, ""), midia: texto(f.midia) || "foto" });
    fotosPorItem.set(k, l);
  }

  const itensPorId = new Map<string, { ambiente_id: string; ambiente: string; item: string }>();
  const ambientesSnap = lista(s.ambientes).slice().sort((a, b) => (Number(a.ordem) || 0) - (Number(b.ordem) || 0));
  const itensSnap = lista(s.itens);
  const ambientes = ambientesSnap.map((a, ia) => {
    const nomeA = nomeAmbiente(a);
    const itens = itensSnap
      .filter((i) => texto(i.ambiente_id) === texto(a.id))
      .sort((x, y) => (Number(x.ordem) || 0) - (Number(y.ordem) || 0))
      .map((i, ii): ItemSaida => {
        const id = texto(i.id);
        itensPorId.set(id, { ambiente_id: texto(a.id), ambiente: nomeA, item: texto(i.nome) });
        const extra: Partial<ItemSaida> = {};
        for (const k of ["estado", "situacao", "classificacao", "reparo"] as const) if (texto(i[k])) extra[k] = texto(i[k]);
        return {
          id,
          numero: ii + 1,
          nome: texto(i.nome),
          texto: corrigido.get(id) ?? texto(i.descricao),
          corrigido: corrigido.has(id),
          ...extra,
          fotos: fotosPorItem.get(id) ?? [],
        };
      });
    return { id: texto(a.id), numero: ia + 1, nome: nomeA, itens };
  });

  // Medidores viram um ambiente no fim (fotos com item_id "medidor:{vistoria}:{tipo}").
  const medidores = lista(s.medidores);
  if (medidores.length) {
    const itens = medidores.map((m, i): ItemSaida => {
      const id = `medidor:${vistoriaId}:${texto(m.tipo)}`;
      const nome = NOME_MEDIDOR[texto(m.tipo)] ?? `Medidor (${texto(m.tipo)})`;
      itensPorId.set(id, { ambiente_id: "medidores", ambiente: "Medidores", item: nome });
      return {
        id,
        numero: i + 1,
        nome,
        texto: corrigido.get(id) ?? textoMedidor(m),
        corrigido: corrigido.has(id),
        fotos: fotosPorItem.get(id) ?? [],
      };
    });
    ambientes.push({ id: "medidores", numero: ambientes.length + 1, nome: "Medidores", itens });
  }

  const sv = s.vistoria ?? {};
  return {
    vistoria: {
      id: v.id,
      tipo: v.tipo,
      endereco: texto(v.endereco) || texto(sv.endereco),
      data: texto(sv.inicio) || texto(sv.agendada_para) || v.criado_em,
      vistoriador: texto(sv.vistoriador) || texto(membro.data?.nome),
    },
    ambientes,
    itensPorId,
    snapshot: s,
    linha: v,
  };
}

async function nomeImobiliaria(admin: SupabaseClient, est: Estrutura): Promise<string> {
  const { data: rev } = await admin.from("rv_revisoes").select("imob_id").eq("vistoria_id", est.linha.id).maybeSingle();
  let imobId: string | null = rev?.imob_id ?? null;
  let empresa = "";
  if (est.linha.agenda_id) {
    const { data: a } = await admin.from("portal_agenda").select("empresa, imob_id").eq("id", est.linha.agenda_id).maybeSingle();
    imobId = imobId ?? a?.imob_id ?? null;
    empresa = texto(a?.empresa);
  }
  if (imobId) {
    const { data: i } = await admin.from("portal_imobiliarias").select("nome").eq("id", imobId).maybeSingle();
    if (texto(i?.nome)) return texto(i!.nome);
  }
  return empresa || texto(est.snapshot?.vistoria?.solicitante);
}

/** completo=false: só o resumo (a consulta dos itens e respostas exige o CPF de quem enviou). */
async function contestacaoDoLink(admin: SupabaseClient, linkId: string, completo = true): Promise<Json | null> {
  const { data: c } = await admin.from("rv_contestacoes").select("id, situacao, nome, enviada_em, cpf_mascarado")
    .eq("link_id", linkId).maybeSingle();
  if (!c) return null;
  if (!completo) {
    return { id: c.id, situacao: c.situacao, nome: c.nome, enviada_em: c.enviada_em, cpf_mascarado: c.cpf_mascarado,
             identificada: !!c.cpf_mascarado, consulta_por_cpf: !!c.enviada_em, apontamentos: [] };
  }
  const { data: aps } = await admin.from("rv_apontamentos")
    .select("id, ambiente_id, ambiente, item_id, item, texto, fotos, resposta, resposta_situacao, respondido_em")
    .eq("contestacao_id", c.id).is("substituido_em", null).order("criado_em");
  const todas = (aps ?? []).flatMap((a) => a.fotos ?? []);
  const urls = new Map<string, string>();
  if (todas.length) {
    const { data: ass } = await admin.storage.from(BUCKET_CONTESTACOES).createSignedUrls(todas, VALIDADE_URL_S);
    for (const a of ass ?? []) if (a.signedUrl && a.path) urls.set(a.path, a.signedUrl);
  }
  return {
    id: c.id,
    situacao: c.situacao,
    nome: c.nome,
    enviada_em: c.enviada_em,
    cpf_mascarado: c.cpf_mascarado,
    identificada: !!c.cpf_mascarado,
    apontamentos: (aps ?? []).map((a) => ({
      ...a,
      fotos: (a.fotos ?? []).map((p: string) => ({ caminho: p, url: urls.get(p) ?? null })),
    })),
  };
}

// ---------------------------------------------------------------------------
// Rotas

/** Link de contestação já enviada, mesmo depois do prazo: só para a consulta (pelo CPF). */
async function linkConsulta(admin: SupabaseClient, token: string): Promise<{ link: Link; situacao: string; codigo: string | null } | null> {
  if (!token || token.length > 200) return null;
  const { data } = await admin.rpc("rv_publico_link_consulta", { p_token: token });
  if (!data?.id) return null;
  return { link: data as Link, situacao: texto(data.situacao), codigo: texto(data.codigo_rv) || null };
}

/** abrirLink; para contestação já enviada com o link vencido, abre só para consulta. */
async function abrirParaConsulta(admin: SupabaseClient, token: string, req: Request) {
  try {
    return { ...(await abrirLink(admin, token, req)), vencido: false };
  } catch (e) {
    if (e instanceof ErroHttp && e.status === 410) {
      const c = await linkConsulta(admin, token);
      if (c) return { ...c, vencido: true };
    }
    throw e;
  }
}

/** Locador e locatário pelo MESMO link (Tiago, 28/11/2026): cada parte tem, por dentro, a sua linha de link e a sua
 *  contestação (rv_publico_link_da_parte). Devolve o link que vale para este CPF; `criar` só na identificação. */
async function linkDaParte<T extends { id: string }>(admin: SupabaseClient, link: T, cpf: unknown, declarado: unknown, criar: boolean): Promise<T> {
  const d = texto(cpf).replace(/\D/g, "");
  if (d.length !== 11) return link;
  const parte = ["locador", "locatario"].includes(texto(declarado)) ? texto(declarado) : null;
  const { data, error } = await admin.rpc("rv_publico_link_da_parte", { p_link_id: link.id, p_cpf: d, p_declarado: parte, p_criar: criar });
  if (error) {
    if (error.code === "22023") throw new ErroHttp(400, error.message);
    console.error("painel-publico: rv_publico_link_da_parte", error);
    return link;
  }
  return data?.link_id ? { ...link, id: String(data.link_id) } : link;
}

async function rotaGet(admin: SupabaseClient, req: Request, token: string): Promise<Response> {
  const { link, situacao, codigo, vencido } = await abrirParaConsulta(admin, token, req);
  const est = await montarVistoria(admin, link.vistoria_id);
  const corpo: Json = {
    link: { tipo: link.tipo, papel: link.papel, expira_em: link.expira_em, vencido },
    situacao_revisao: situacao,
    imobiliaria: { nome: await nomeImobiliaria(admin, est) },
    vistoria: { ...est.vistoria, codigo_rv: codigo },
    ambientes: est.ambientes,
  };
  if (link.tipo === "contestacao") {
    corpo.contestacao = await contestacaoDoLink(admin, link.id, false);
    corpo.limites = { fotos_por_apontamento: MAX_FOTOS_APONTAMENTO, texto: MAX_TEXTO, nome: MAX_NOME };
  }
  if (link.tipo === "assinatura") {
    const { data: a } = await admin.from("rv_assinaturas").select("aceite_em, nome").eq("link_id", link.id).maybeSingle();
    if (a) corpo.assinatura = { aceite_em: a.aceite_em, nome: a.nome };
  }
  return json(corpo);
}

async function rotaPrepararFotos(admin: SupabaseClient, req: Request, b: Json): Promise<Response> {
  const { link: linkBase, situacao } = await abrirLink(admin, texto(b.token), req);
  if (linkBase.tipo !== "contestacao") throw new ErroHttp(400, "Este link não é de contestação.");
  if (!["liberada", "em_contestacao"].includes(situacao)) throw new ErroHttp(400, "A contestação desta vistoria está encerrada.");
  const link = await linkDaParte(admin, linkBase, b.cpf, null, false);
  const qtd = numero(b.quantidade);
  if (qtd === null || !Number.isInteger(qtd) || qtd < 1 || qtd > MAX_FOTOS_APONTAMENTO) {
    throw new ErroHttp(400, `Envie de 1 a ${MAX_FOTOS_APONTAMENTO} fotos por apontamento.`);
  }
  const { data: c, error } = await admin.rpc("rv_publico_contestacao", { p_link_id: link.id });
  if (error || !c) {
    console.error("painel-publico: rv_publico_contestacao", error);
    throw new ErroHttp(500, "Não foi possível preparar o envio das fotos.");
  }
  if (c.situacao !== "aberta") throw new ErroHttp(400, "Esta contestação já foi respondida e não pode mais ser alterada.");
  const { count: ident } = await admin.from("rv_contestacao_identidade").select("contestacao_id", { count: "exact", head: true })
    .eq("contestacao_id", c.id);
  if (!ident) throw new ErroHttp(400, "Informe nome, CPF e e-mail antes de contestar.");
  await limitar(admin, `preparar:${link.id}`, MAX_PREPARAR_POR_LINK);
  const { data: existentes } = await admin.storage.from(BUCKET_CONTESTACOES).list(c.id, { limit: MAX_PREPARADAS + 1 });
  if ((existentes?.length ?? 0) + qtd > MAX_PREPARADAS) throw new ErroHttp(400, "Limite de fotos desta contestação atingido.");
  // Toda URL preparada conta para o teto do link (antes só as fotos que terminavam de subir).
  const caminhos = Array.from({ length: qtd }, () => `${c.id}/${crypto.randomUUID()}.jpg`);
  const { data: cabe, error: eu } = await admin.rpc("rv_publico_registrar_uploads", {
    p_link_id: link.id, p_contestacao_id: c.id, p_caminhos: caminhos, p_max: MAX_PREPARADAS,
  });
  if (eu) {
    console.error("painel-publico: rv_publico_registrar_uploads", eu);
    throw new ErroHttp(500, "Não foi possível preparar o envio das fotos.");
  }
  if (cabe !== true) throw new ErroHttp(400, "Limite de fotos desta contestação atingido.");
  const uploads = [];
  for (const caminho of caminhos) {
    const { data: u, error: e } = await admin.storage.from(BUCKET_CONTESTACOES).createSignedUploadUrl(caminho);
    if (e || !u) {
      console.error("painel-publico: createSignedUploadUrl", e);
      throw new ErroHttp(500, "Não foi possível preparar o envio das fotos.");
    }
    uploads.push({ caminho, url_assinada_upload: u.signedUrl, token_upload: u.token });
  }
  return json({ contestacao_id: c.id, uploads });
}

async function rotaContestar(admin: SupabaseClient, req: Request, b: Json): Promise<Response> {
  const { link: linkBase, situacao } = await abrirLink(admin, texto(b.token), req);
  if (linkBase.tipo !== "contestacao") throw new ErroHttp(400, "Este link não é de contestação.");
  if (!["liberada", "em_contestacao"].includes(situacao)) throw new ErroHttp(400, "A contestação desta vistoria está encerrada.");
  const link = await linkDaParte(admin, linkBase, b.cpf, null, false);
  const nome = texto(b.nome);
  if (nome.length < 2 || nome.length > MAX_NOME) throw new ErroHttp(400, "Informe seu nome (até 120 caracteres).");
  const { data: confere } = await admin.rpc("rv_publico_cpf_confere", { p_link_id: link.id, p_cpf: texto(b.cpf) });
  if (confere !== true) throw new ErroHttp(400, "Informe nome, CPF e e-mail antes de enviar (o CPF tem de ser o mesmo da identificação).");
  const aps = Array.isArray(b.apontamentos) ? b.apontamentos : null;
  if (!aps || aps.length === 0) throw new ErroHttp(400, "Inclua pelo menos um item contestado.");
  if (aps.length > MAX_APONTAMENTOS) throw new ErroHttp(400, `No máximo ${MAX_APONTAMENTOS} itens por contestação.`);

  const { data: c, error } = await admin.rpc("rv_publico_contestacao", { p_link_id: link.id });
  if (error || !c) {
    console.error("painel-publico: rv_publico_contestacao", error);
    throw new ErroHttp(500, "Não foi possível registrar a contestação agora.");
  }
  if (c.situacao !== "aberta") throw new ErroHttp(400, "Esta contestação já foi respondida e não pode mais ser alterada.");

  const est = await montarVistoria(admin, link.vistoria_id);
  // Fotos que realmente estão na pasta desta contestação.
  const { data: arquivos } = await admin.storage.from(BUCKET_CONTESTACOES).list(c.id, { limit: 1000 });
  const naPasta = new Set((arquivos ?? []).map((f) => `${c.id}/${f.name}`));
  const padrao = new RegExp(`^${c.id}/[0-9a-f-]{36}\\.jpg$`, "i");

  const limpos = [];
  for (const [n, a] of aps.entries()) {
    const pos = `Item ${n + 1}`;
    if (typeof a !== "object" || a === null) throw new ErroHttp(400, `${pos}: dados inválidos.`);
    const itemId = texto(a.item_id);
    const ambienteId = texto(a.ambiente_id);
    if (!itemId || itemId.length > MAX_ID || ambienteId.length > MAX_ID) throw new ErroHttp(400, `${pos}: item inválido.`);
    const ref = est.itensPorId.get(itemId);
    if (!ref) throw new ErroHttp(400, `${pos}: este item não existe na vistoria.`);
    if (ambienteId && ambienteId !== ref.ambiente_id) throw new ErroHttp(400, `${pos}: ambiente não confere com o item.`);
    const t = texto(a.texto);
    if (t.length < 3) throw new ErroHttp(400, `${pos}: descreva o que você contesta.`);
    if (t.length > MAX_TEXTO) throw new ErroHttp(400, `${pos}: texto passou de ${MAX_TEXTO} caracteres.`);
    const fotos = a.fotos === undefined || a.fotos === null ? [] : a.fotos;
    if (!Array.isArray(fotos)) throw new ErroHttp(400, `${pos}: fotos inválidas.`);
    if (fotos.length < MIN_FOTOS_APONTAMENTO) throw new ErroHttp(400, `${pos}: junte pelo menos uma foto.`);
    if (fotos.length > MAX_FOTOS_APONTAMENTO) throw new ErroHttp(400, `${pos}: no máximo ${MAX_FOTOS_APONTAMENTO} fotos.`);
    const unicas = [...new Set(fotos.map((f: unknown) => texto(f)))];
    for (const f of unicas) {
      if (!padrao.test(f)) throw new ErroHttp(400, `${pos}: foto fora da pasta desta contestação.`);
      if (!naPasta.has(f)) throw new ErroHttp(400, `${pos}: uma das fotos não terminou de enviar. Envie de novo.`);
    }
    limpos.push({ ambiente_id: ref.ambiente_id, ambiente: ref.ambiente, item_id: itemId, item: ref.item, texto: t, fotos: unicas });
  }

  const { data: gravada, error: e2 } = await admin.rpc("rv_publico_contestar", {
    p_link_id: link.id,
    p_nome: nome,
    p_apontamentos: limpos,
  });
  if (e2) {
    console.error("painel-publico: rv_publico_contestar", e2);
    if (e2.code === "22023") throw new ErroHttp(400, e2.message);
    throw new ErroHttp(500, "Não foi possível registrar a contestação agora.");
  }
  return json({ ok: true, contestacao: await contestacaoDoLink(admin, link.id), enviada_em: gravada?.enviada_em });
}

async function rotaIdentificar(admin: SupabaseClient, req: Request, b: Json): Promise<Response> {
  const { link, situacao } = await abrirLink(admin, texto(b.token), req);
  if (link.tipo !== "contestacao") throw new ErroHttp(400, "Este link não é de contestação.");
  if (!["liberada", "em_contestacao"].includes(situacao)) throw new ErroHttp(400, "A contestação desta vistoria está encerrada.");
  const nome = texto(b.nome);
  if (nome.split(/\s+/).length < 2 || nome.length > MAX_NOME) throw new ErroHttp(400, "Escreva seu nome completo (nome e sobrenome).");
  const cpf = texto(b.cpf).replace(/\D/g, "");
  if (cpf.length !== 11 || !documentoValido(cpf)) throw new ErroHttp(400, "CPF inválido. Confira os números.");
  const email = texto(b.email).toLowerCase();
  if (!EMAIL.test(email) || email.length > 200) throw new ErroHttp(400, "E-mail inválido. Confira o endereço.");
  await limitar(admin, `identificar:${link.id}`, MAX_IDENTIFICAR_POR_LINK);
  // a parte desta pessoa (locador ou locatário): pelo CPF nas partes do laudo, senão pelo que ela declarar
  const daParte = await linkDaParte(admin, link, cpf, b.parte, true);
  const { data, error } = await admin.rpc("rv_publico_identificar", { p_link_id: daParte.id, p_nome: nome, p_cpf: cpf, p_email: email });
  if (error) {
    console.error("painel-publico: rv_publico_identificar", error);
    if (error.code === "22023") throw new ErroHttp(400, error.message);
    throw new ErroHttp(500, "Não foi possível registrar seus dados agora.");
  }
  const { data: parte } = await admin.rpc("rv_publico_declarar_parte", { p_link_id: daParte.id, p_parte: ["locador", "locatario"].includes(texto(b.parte)) ? texto(b.parte) : null });
  return json({ ok: true, cpf_mascarado: data?.cpf_mascarado, email_mascarado: data?.email_mascarado, parte: parte ?? null });
}

async function rotaConsultar(admin: SupabaseClient, req: Request, b: Json): Promise<Response> {
  const { link } = await abrirParaConsulta(admin, texto(b.token), req);
  if (link.tipo !== "contestacao") throw new ErroHttp(400, "Este link não é de contestação.");
  await limitar(admin, `consulta:${link.id}`, MAX_CONSULTAS_POR_LINK);
  const cpf = texto(b.cpf).replace(/\D/g, "");
  if (cpf.length !== 11) throw new ErroHttp(400, "Informe o CPF de quem enviou a contestação.");
  const daParte = await linkDaParte(admin, link, cpf, null, false);
  const { data: confere } = await admin.rpc("rv_publico_cpf_confere", { p_link_id: daParte.id, p_cpf: cpf });
  if (confere !== true) throw new ErroHttp(403, "Este CPF não é o de quem enviou a contestação.");
  return json({ ok: true, contestacao: await contestacaoDoLink(admin, daParte.id, true) });
}

async function rotaAssinar(admin: SupabaseClient, req: Request, b: Json): Promise<Response> {
  const { link } = await abrirLink(admin, texto(b.token), req);
  if (link.tipo !== "assinatura") throw new ErroHttp(400, "Este link não é de assinatura.");
  const nome = texto(b.nome);
  if (nome.length < 3 || nome.length > MAX_NOME) throw new ErroHttp(400, "Informe seu nome completo (até 120 caracteres).");
  const documento = texto(b.documento).replace(/\D/g, "");
  if (!documentoValido(documento)) throw new ErroHttp(400, "CPF ou CNPJ inválido. Confira os números.");
  const { data, error } = await admin.rpc("rv_publico_assinar", {
    p_link_id: link.id,
    p_nome: nome,
    p_documento: documento,
    p_ip: ipDe(req), // borda (cf-connecting-ip / x-real-ip) ou o último x-forwarded-for
    p_agente: (req.headers.get("user-agent") ?? "").slice(0, 500),
  });
  if (error) {
    console.error("painel-publico: rv_publico_assinar", error);
    if (error.code === "22023") throw new ErroHttp(400, error.message);
    throw new ErroHttp(500, "Não foi possível registrar a assinatura agora.");
  }
  const a = data?.assinatura ?? {};
  return json({
    ok: true,
    ja_assinado: data?.ja_assinado === true,
    assinatura: { aceite_em: a.aceite_em, nome: a.nome, hash_snapshot: a.hash_snapshot },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  // Token também por cabeçalho (x-link-token) ou no corpo do POST, para não ficar na URL; ?token= continua valendo.
  const tokenCabecalho = texto(req.headers.get("x-link-token"));
  const url = Deno.env.get("SUPABASE_URL");
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !servico) return erro("Servidor sem configuração.", 500);
  const admin = createClient(url, servico, { auth: { persistSession: false, autoRefreshToken: false } });

  try {
    if (req.method === "GET") {
      return await rotaGet(admin, req, tokenCabecalho || texto(new URL(req.url).searchParams.get("token")));
    }
    if (req.method !== "POST") return erro("Método não permitido.", 405);
    let b: Json;
    try {
      b = await req.json();
    } catch {
      return erro("Corpo da requisição não é um JSON válido.", 400);
    }
    if (typeof b !== "object" || b === null || Array.isArray(b)) return erro("Corpo da requisição inválido.", 400);
    if (!texto(b.token) && tokenCabecalho) b.token = tokenCabecalho;
    switch (b.acao) {
      case "preparar_fotos":
        return await rotaPrepararFotos(admin, req, b);
      case "identificar":
        return await rotaIdentificar(admin, req, b);
      case "contestar":
        return await rotaContestar(admin, req, b);
      case "consultar":
        return await rotaConsultar(admin, req, b);
      case "assinar":
        return await rotaAssinar(admin, req, b);
      case undefined:
      case null:
      case "abrir":
        return await rotaGet(admin, req, texto(b.token));
      default:
        return erro("Ação desconhecida.", 400);
    }
  } catch (e) {
    if (e instanceof ErroHttp) return erro(e.message, e.status);
    console.error("painel-publico: erro inesperado", e);
    return erro("Erro inesperado no servidor. Tente de novo.", 500);
  }
});
