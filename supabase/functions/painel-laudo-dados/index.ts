// Painel Renova — dados do laudo FINAL para o gerador de PDF (painel/api/laudo_pdf.py, Python na Vercel).
//
// Existe para que a Vercel NÃO precise da service role do Supabase: só esta função (dentro do Supabase, onde
// SUPABASE_SERVICE_ROLE_KEY já está no ambiente) lê as tabelas/Storage e registra o PDF.
//
// Publicar com verificação de JWT DESLIGADA (a autenticação é feita aqui dentro):
//   supabase functions deploy painel-laudo-dados --project-ref xzpgufkdhtsyfiljvosi --no-verify-jwt
//
// Toda chamada precisa de:
//   - `x-laudo-segredo`: segredo compartilhado com a Vercel (env LAUDO_SEGREDO lá). Aqui ele é conferido pela env
//     LAUDO_SEGREDO (se existir; comparação em tempo constante) ou pelo SHA-256 guardado em
//     privado.rv_segredos_servico (rpc rv_segredo_servico_confere, só service role — painel_rv.sql seção 15).
//   - e quem pediu: `x-usuario-jwt` (JWT do Supabase de quem está logado no painel) OU `token` no corpo (link
//     público `fotos` de rv_links — página /l/:token, sem login; o CHECK de rv_links só tem fotos/contestacao/assinatura).
// Acesso (o mesmo de antes no Python): gestor (app_eh_gestor) ou imobiliária dona (rv_eh_imob + rv_minhas_imobs +
// leitura de rv_revisoes com o JWT dela, pela RLS); sempre com a revisão 'liberada' ou posterior — exceto o ADM master
// (rv_eh_master, master_sem_travas.sql): gera e baixa o laudo em qualquer situação ("dados" devolve master: true).
//
// Rotas (POST, JSON; contrato em painel/BACKEND.md, seção "PDF do laudo"):
//   {acao:"dados", vistoria_id|token, finalidade?: "pdf"|"web"} → tudo que o conversor precisa + URLs assinadas
//        das fotos confirmadas (e da entrada de origem) e do logo (pdf: 10 min; web: 1 h, com as miniaturas)
//        + último rv_laudos_pdf (com URL assinada 1 h) + agendamento {garantia, m2} (portal_agenda via
//        app_vistorias.agenda_id; garantia cai para rv_locacoes.garantia da locação do agendamento)
//        + partes do contrato efetivas (partesDoLaudo; CPF mascarado para quem não é gestor; assinado_em de quem já
//        assinou pelo link)
//        (correções: só as vigentes, aplicada/aceita; links_tokens: gestor sempre, demais só no PDF — na web recebem
//        só `links` com as URLs do QR: externo + contestação para todos, no PDF e na web; links do laudo garantidos
//        por rv_garantir_links_laudo — regra definitiva de 29/10/2026)
//   {acao:"upload_url", vistoria_id|token, versao?}            → RESERVA a versão no banco (rv_reservar_versao_laudo_pdf:
//        a sugerida se estiver livre, senão a próxima) e devolve {versao, caminho, url_assinada} de laudos/{id}/v{n}.pdf
//        (upload SEM sobrescrever: upsert false) — use a `versao` da resposta
//   {acao:"registrar", vistoria_id|token, versao, caminho, bytes, hash, personalizacao_versao}
//        → rpc rv_registrar_laudo_pdf_v2 (service; só a versão reservada, uma vez) + URL assinada (1 h);
//          versão não reservada/já registrada → 409
//   {acao:"baixar", vistoria_id|token, versao?}                → URL assinada (1 h) do último PDF (ou da versão)
// Erros {erro}: 400 pedido inválido, 401 sem segredo/sessão, 403 segredo errado/sem acesso/não liberada,
// 404 vistoria/link/PDF inexistente, 410 link expirado, 500.

import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";

const LIBERADAS = ["liberada", "em_contestacao", "encerrada"];
const TIPOS_LINK_LAUDO = ["fotos"]; // rv_links.tipo: fotos | contestacao | assinatura
const CORRECOES_VIGENTES = ["aplicada", "aceita"];
const BUCKET_FOTOS = "vistorias";
const BUCKET_LAUDOS = "laudos";
const BUCKET_MARCAS = "marcas";
const VALIDADE_PDF_S = 600; // fotos/logo para gerar o PDF: 10 min
const VALIDADE_WEB_S = 3600; // página web e download do PDF: 1 h
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SEL_FOTOS = "id,storage_path,item_id";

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
    headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" },
  });
}

const URL_SB = Deno.env.get("SUPABASE_URL") ?? "";
const ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SERVICO = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const admin: SupabaseClient = createClient(URL_SB, SERVICO, { auth: { persistSession: false, autoRefreshToken: false } });

// ---------------------------------------------------------------- segredo compartilhado

async function sha256(texto: string): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(texto)));
}

function iguais(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a[i] ^ b[i];
  return d === 0;
}

const hex = (b: Uint8Array) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
const conferidos = new Set<string>(); // hashes já aceitos pelo banco nesta instância

async function conferirSegredo(recebido: string): Promise<void> {
  if (!recebido) throw new ErroHttp(401, "Chamada não autorizada.");
  const h = await sha256(recebido);
  const env = Deno.env.get("LAUDO_SEGREDO");
  if (env && iguais(h, await sha256(env))) return;
  const hh = hex(h);
  if (conferidos.has(hh)) return;
  const { data, error } = await admin.rpc("rv_segredo_servico_confere", { p_nome: "laudo", p_hash_sha256: hh });
  if (error) {
    console.error("painel-laudo-dados: rv_segredo_servico_confere", error.message);
    throw new ErroHttp(500, "Não foi possível conferir a chamada.");
  }
  if (data !== true) throw new ErroHttp(403, "Chamada não autorizada.");
  conferidos.add(hh);
}

// ---------------------------------------------------------------- acesso

type Acesso = { vistoria_id: string; email: string; papel: "gestor" | "imobiliaria" | "link"; master?: boolean };

async function autorizarJwt(jwt: string, vistoriaId: string): Promise<Acesso> {
  if (!jwt) throw new ErroHttp(401, "Entre no painel para baixar o laudo.");
  if (!UUID.test(vistoriaId)) throw new ErroHttp(400, "Informe vistoria_id.");
  const { data: u, error: eu } = await admin.auth.getUser(jwt);
  if (eu || !u?.user) throw new ErroHttp(401, "Sessão inválida ou expirada. Entre de novo.");
  const email = u.user.email ?? "";
  const usuario = createClient(URL_SB, ANON, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const g = await usuario.rpc("app_eh_gestor");
  if (g.data === true) {
    const m = await usuario.rpc("rv_eh_master");
    return { vistoria_id: vistoriaId, email, papel: "gestor", master: m.data === true };
  }
  const im = await usuario.rpc("rv_eh_imob");
  if (im.data !== true) throw new ErroHttp(403, "Sem acesso a este laudo.");
  // RLS: a imobiliária só lê rv_revisoes de vistorias liberadas dela
  const { data: rev } = await usuario.from("rv_revisoes").select("situacao,imob_id").eq("vistoria_id", vistoriaId)
    .maybeSingle();
  if (!rev || !LIBERADAS.includes(rev.situacao)) {
    throw new ErroHttp(403, "Este laudo ainda não foi liberado (ou não é da sua imobiliária).");
  }
  const { data: minhas } = await usuario.rpc("rv_minhas_imobs");
  const ids = new Set(
    ((minhas ?? []) as Json[]).map((m) => (typeof m === "string" ? m : m?.rv_minhas_imobs ?? m?.imob_id)),
  );
  if (rev.imob_id && !ids.has(rev.imob_id)) throw new ErroHttp(403, "Este laudo não é da sua imobiliária.");
  return { vistoria_id: vistoriaId, email, papel: "imobiliaria" };
}

async function autorizarLink(token: string): Promise<Acesso> {
  if (!token || token.length < 16 || token.length > 200) throw new ErroHttp(404, "Link não encontrado.");
  const { data: link } = await admin.from("rv_links").select("id,tipo,vistoria_id,expira_em,cancelado_em")
    .eq("token", token).maybeSingle();
  if (!link || !TIPOS_LINK_LAUDO.includes(link.tipo)) {
    throw new ErroHttp(404, "Link não encontrado. Confira se copiou o endereço inteiro.");
  }
  if (link.cancelado_em || (link.expira_em && new Date(link.expira_em).getTime() < Date.now())) {
    throw new ErroHttp(410, "Este link expirou ou foi cancelado. Peça um novo link para a imobiliária ou para a Renova.");
  }
  return { vistoria_id: link.vistoria_id, email: "link", papel: "link" };
}

async function exigirLiberada(vistoriaId: string, master = false): Promise<Json> {
  const CAMPOS = "situacao,codigo_rv,revisor_email,liberada_em,imob_id,data_laudo,medidores_posicao";
  // `chaves` (chaves_do_laudo.sql) pode ainda não existir no banco: sem a coluna, o laudo sai como antes.
  const ler = (campos: string) => admin.from("rv_revisoes").select(campos).eq("vistoria_id", vistoriaId).maybeSingle();
  // `garantia` (garantia_do_laudo.sql) idem: garantia gravada no laudo quando a vistoria não tem agendamento.
  let r = await ler(`${CAMPOS},chaves,garantia`);
  if (r.error && /garantia/.test(r.error.message)) r = await ler(`${CAMPOS},chaves`);
  if (r.error && /chaves/.test(r.error.message)) r = await ler(CAMPOS);
  const rev = r.data as unknown as Json | null, error = r.error;
  if (error) throw new ErroHttp(500, error.message);
  // ADM master: imprime qualquer vistoria, em qualquer situação (sem trava).
  if (master) return rev ?? { situacao: "em_revisao", codigo_rv: null, revisor_email: null, liberada_em: null, imob_id: null, data_laudo: null, medidores_posicao: null, chaves: null };
  if (!rev || !LIBERADAS.includes(rev.situacao)) {
    throw new ErroHttp(403, "O laudo só fica disponível depois que a vistoria for liberada.");
  }
  return rev;
}

// ---------------------------------------------------------------- leitura

async function sel(q: PromiseLike<{ data: Json; error: Json }>): Promise<Json> {
  const { data, error } = await q;
  if (error) throw new ErroHttp(500, error.message ?? String(error));
  return data;
}

function idOrigem(linha: Json): string | null {
  const v = linha?.snapshot?.vistoria ?? {};
  for (let c of [linha?.entrada_id, v.entrada_id, v.origem_remota]) {
    if (!c) continue;
    c = String(c);
    if (c.startsWith("{")) {
      try {
        c = String(JSON.parse(c).id ?? "");
      } catch {
        continue;
      }
    }
    if (c.length === 36) return c;
  }
  return null;
}

async function agenda(agendaId: string | null): Promise<Json> {
  if (!agendaId) return null;
  return await sel(admin.from("portal_agenda").select("codigo_rv,empresa,imob_id,garantia,m2,locacao_id,cidade").eq("id", agendaId)
    .maybeSingle());
}

/** Garantia locatícia + m² do agendamento (o snapshot do app não traz a garantia): a do agendamento ou, sem ela, a
 *  da locação ligada (rv_locacoes). */
async function dadosAgendamento(ag: Json): Promise<Json> {
  let garantia = ag?.garantia ?? null;
  if (!garantia && ag?.locacao_id) {
    const { data: loc } = await admin.from("rv_locacoes").select("garantia").eq("id", ag.locacao_id).maybeSingle();
    garantia = loc?.garantia ?? null;
  }
  return { garantia, m2: ag?.m2 ?? null, cidade: ag?.cidade ?? null };   // cidade do imóvel: fecho do laudo
}

async function ultimoPdf(vistoriaId: string): Promise<Json> {
  const { data, error } = await admin.from("rv_laudos_pdf").select("*").eq("vistoria_id", vistoriaId)
    .order("versao", { ascending: false }).limit(1).maybeSingle();
  return error ? null : data;
}

async function assinar(bucket: string, caminho: string, segundos: number): Promise<string | null> {
  const { data, error } = await admin.storage.from(bucket).createSignedUrl(caminho, segundos);
  if (error) {
    console.error(`painel-laudo-dados: assinar ${bucket}`, error.message);
    return null;
  }
  return data?.signedUrl ?? null;
}

async function assinarVarios(bucket: string, caminhos: string[], segundos: number): Promise<Record<string, string>> {
  const saida: Record<string, string> = {};
  const lista = [...new Set(caminhos.filter(Boolean))];
  for (let i = 0; i < lista.length; i += 500) {
    const { data, error } = await admin.storage.from(bucket).createSignedUrls(lista.slice(i, i + 500), segundos);
    if (error) {
      console.error("painel-laudo-dados: createSignedUrls", error.message);
      continue;
    }
    for (const x of data ?? []) if (x.signedUrl && !x.error && x.path) saida[x.path] = x.signedUrl;
  }
  return saida;
}

const digitos = (v: unknown) => String(v ?? "").replace(/\D/g, "");

/** CPF mascarado (***.456.789-**); CNPJ por inteiro (12.345.678/0001-90); outro documento: só o final. */
function mascararDocumento(v: unknown): string {
  const d = digitos(v);
  if (!d) return "";
  if (d.length === 11) return `***.${d.slice(3, 6)}.${d.slice(6, 9)}-**`;
  if (d.length === 14) return `${d.slice(0, 2)}.${d.slice(2, 5)}.${d.slice(5, 8)}/${d.slice(8, 12)}-${d.slice(12)}`;
  return d.length > 3 ? `***${d.slice(-3)}` : "***";
}

/** Partes do contrato do laudo (rv_vistoria_partes_interno: as da vistoria, senão do agendamento, senão da vistoria de
 *  origem, senão as antigas de rv_locacoes) + "assinado_em" de quem já assinou pelo link (rv_assinaturas, casado pelo
 *  CPF/CNPJ). Quem não é gestor recebe o CPF mascarado (salvo se a parte marcou cpf_completo); o link público também não recebe e-mail nem WhatsApp. */
async function partesDoLaudo(vid: string, papel: Acesso["papel"]): Promise<Json[]> {
  const { data, error } = await admin.rpc("rv_vistoria_partes_interno", { p_vistoria_id: vid, p_nivel: 0 });
  if (error) {
    console.error("painel-laudo-dados: partes indisponíveis", error.message.slice(0, 120));
    return [];
  }
  const lista: Json[] = Array.isArray(data?.partes) ? data.partes : [];
  if (!lista.length) return lista;
  const { data: ass } = await admin.from("rv_assinaturas").select("documento,aceite_em").eq("vistoria_id", vid);
  const quando = new Map<string, string>();
  for (const a of ass ?? []) {
    const d = digitos(a.documento);
    if (d.length < 11 || !a.aceite_em) continue;
    const ant = quando.get(d);
    if (!ant || String(a.aceite_em) < ant) quando.set(d, String(a.aceite_em));
  }
  const ajustar = (p: Json) => {
    const d = digitos(p.documento);
    if (d.length >= 11 && quando.has(d)) p.assinado_em = quando.get(d);
    if (papel !== "gestor" && p.documento && p.cpf_completo !== true) p.documento = mascararDocumento(p.documento);
    if (papel === "link") {
      delete p.email;
      delete p.whats;
    }
  };
  for (const p of lista) {
    ajustar(p);
    for (const s of Array.isArray(p.socios) ? p.socios : []) ajustar(s);
  }
  return lista;
}

/** Mesma regra do app (miniaturaNoServidor): `{vistoria}/{foto}.mini.jpg`. */
const mini = (c: string) => c.replace(/\.[^./]*$/, "") + ".mini.jpg";

/** Código do cliente (ex.: CA0028) do agendamento — vai no laudo no lugar do REVIST (Tiago 06/11/2026).
 *  rv_codigo_cliente_agenda: o do agendamento → o do cadastro do imóvel → o escrito no endereço. null = usa o REVIST. */
async function codigoCliente(agendaId: string | null | undefined): Promise<string | null> {
  if (!agendaId) return null;
  const r = await admin.rpc("rv_codigo_cliente_agenda", { p_agenda: agendaId });
  if (r.error) return null; // função ainda não criada no banco: segue com o REVIST
  return typeof r.data === "string" && r.data.trim() ? r.data.trim() : null;
}

/** Vistoria de origem (entrada da saída / saída da revistoria): snapshot, fotos, correções e código. */
async function carregarOrigem(oid: string): Promise<Json> {
  const [ol, orv] = await Promise.all([
    sel(admin.from("app_vistorias").select("id,agenda_id,snapshot").eq("id", oid).maybeSingle()),
    sel(admin.from("rv_revisoes").select("codigo_rv").eq("vistoria_id", oid).maybeSingle()),
  ]);
  if (!ol?.snapshot) return null;
  const [ofotos, ocorr, oag, ocli] = await Promise.all([
    sel(admin.from("app_fotos").select(SEL_FOTOS).eq("vistoria_id", oid).eq("confirmada", true)),
    sel(admin.from("rv_correcoes").select("*").eq("vistoria_id", oid).in("situacao", CORRECOES_VIGENTES).order("em")),
    agenda(ol.agenda_id),
    codigoCliente(ol.agenda_id),
  ]);
  return {
    agenda_id: ol.agenda_id, agenda: oag,
    entrada: { snapshot: ol.snapshot, codigo_rv: ocli ?? orv?.codigo_rv ?? oag?.codigo_rv ?? null, fotos_servidor: ofotos,
               correcoes: ocorr },
  };
}

// Consultas em paralelo (29/10/2026): antes eram ~14 idas ao banco em fila (1–6 s por laudo); agora são 3 rodadas.
async function dados(acesso: Acesso, finalidade: string): Promise<Json> {
  const vid = acesso.vistoria_id;
  const web = finalidade === "web";
  const validade = web ? VALIDADE_WEB_S : VALIDADE_PDF_S;
  // rodada 1. Regra definitiva (29/10/2026): todo laudo liberado sai com o link/QR de fotos e o de contestação, para
  // qualquer usuário — rv_garantir_links_laudo cria os do laudo (fotos 5 anos, contestação 30 dias) se faltarem (e não
  // faz nada se a vistoria não estiver liberada).
  const [linha, rev, correcoes, fotos, ajuste, garantia] = await Promise.all([
    sel(admin.from("app_vistorias")
      .select("id,tipo,agenda_id,entrada_id,snapshot,snapshot_hash,vistoriador_email").eq("id", vid).maybeSingle()),
    exigirLiberada(vid, acesso.master === true),
    sel(admin.from("rv_correcoes").select("*").eq("vistoria_id", vid).in("situacao", CORRECOES_VIGENTES).order("em")),
    sel(admin.from("app_fotos").select(SEL_FOTOS).eq("vistoria_id", vid).eq("confirmada", true)),
    admin.from("rv_ajustes").select("valor").eq("chave", "painel_url").maybeSingle(),
    admin.rpc("rv_garantir_links_laudo", { p_vistoria: vid }),
  ]);
  if (!linha || !linha.snapshot) throw new ErroHttp(404, "Vistoria não encontrada (ou ainda sem dados do app).");
  if (garantia.error) console.error("painel-laudo-dados: rv_garantir_links_laudo", garantia.error.message.slice(0, 160));
  const emails = [...new Set([rev.revisor_email, linha.vistoriador_email]
    .filter((e) => typeof e === "string" && e.includes("@")).map((e: string) => e.toLowerCase()))];
  const oid = idOrigem(linha);
  // rodada 2
  const [ag, lsr, partes, ult, msr, origem, cli] = await Promise.all([
    agenda(linha.agenda_id),
    admin.from("rv_links").select("token,tipo,papel,expira_em,do_laudo,criado_em,prazo_dias")
      .eq("vistoria_id", vid).is("cancelado_em", null).order("criado_em", { ascending: false }),
    partesDoLaudo(vid, acesso.papel),
    ultimoPdf(vid),
    emails.length ? admin.from("portal_membros").select("email,nome").in("email", emails) : Promise.resolve({ data: [] }),
    oid ? carregarOrigem(oid) : Promise.resolve(null),
    codigoCliente(linha.agenda_id),
  ]);
  // No laudo vai o código do cliente (ex.: CA0028); sem ele, o REVIST de antes.
  const codigo = cli ?? rev.codigo_rv ?? ag?.codigo_rv ?? null;
  const imobId = rev.imob_id ?? ag?.imob_id ?? null;
  const nomes: Record<string, string> = {};
  for (const m of (msr as Json)?.data ?? []) if (m.nome && m.email) nomes[String(m.email).toLowerCase()] = m.nome;
  const entrada: Json = origem?.entrada ?? null;
  const caminhos = [...fotos, ...(entrada?.fotos_servidor ?? [])].map((f: Json) => f.storage_path).filter(Boolean);
  // rodada 3
  const [agendamento, pi, pr, urlsFotos, ultUrl] = await Promise.all([
    dadosAgendamento(ag),
    imobId ? sel(admin.from("portal_imobiliarias").select("nome,cidade,prazos_contestacao").eq("id", imobId).maybeSingle())
      .catch(() => sel(admin.from("portal_imobiliarias").select("nome,cidade").eq("id", imobId).maybeSingle())) : Promise.resolve(null),
    imobId ? admin.rpc("rv_personalizacao", { p_imob_id: imobId }) : Promise.resolve({ data: null, error: null }),
    // PDF: também o poster frame dos vídeos (`<vídeo>.mini.jpg`, se existir — createSignedUrls ignora o que não existe)
    assinarVarios(BUCKET_FOTOS, caminhos.flatMap((c) => (web || /\.mp4$/i.test(c) ? [c, mini(c)] : [c])), validade),
    ult?.caminho ? assinar(BUCKET_LAUDOS, ult.caminho, VALIDADE_WEB_S) : Promise.resolve(null),
  ]);
  if (ult?.caminho) ult.url = ultUrl;
  // saída/revistoria sem garantia no próprio agendamento: a do contrato da vistoria de origem
  if (!agendamento.garantia && origem?.agenda_id) agendamento.garantia = (await dadosAgendamento(origem.agenda)).garantia;
  // vistoria sem agendamento (ou com o agendamento apagado): a garantia gravada no próprio laudo
  if (!agendamento.garantia && rev?.garantia) agendamento.garantia = rev.garantia;
  const imobiliaria: Json = { nome: ag?.empresa ?? "" };
  if (pi?.nome) imobiliaria.nome = pi.nome;
  // personalização (mesclada com o padrão); falha = padrão Renova
  let personalizacao: Json = null;
  const prr = pr as Json;
  if (prr?.error) console.error(`painel-laudo-dados: personalização indisponível (${imobId})`, String(prr.error.message).slice(0, 120));
  else if (prr?.data && typeof prr.data === "object" && !Array.isArray(prr.data)) personalizacao = prr.data;
  const logoUrl = personalizacao?.logo_path ? await assinar(BUCKET_MARCAS, personalizacao.logo_path, validade) : null;
  // QR do PDF: "externo" = link de fotos; "contestacao" = inquilino primeiro. Ativo vem antes; sem ativo, o do laudo
  // (mesmo vencido: o QR continua no laudo e a página avisa que o prazo acabou). Cancelado nunca.
  const agora = Date.now();
  let ls: Json[] = (lsr as Json)?.data ?? [];
  if ((lsr as Json)?.error) { // banco ainda sem rv_links.prazo_dias (SQL do prazo não rodado): lê como antes
    const r2 = await admin.from("rv_links").select("token,tipo,papel,expira_em,do_laudo,criado_em")
      .eq("vistoria_id", vid).is("cancelado_em", null).order("criado_em", { ascending: false });
    ls = (r2 as Json)?.data ?? [];
  }
  const peso = (x: Json) => (new Date(x.expira_em).getTime() > agora ? 4 : 0) + (x.do_laudo ? 2 : 0);
  const melhor = (lista: Json[], extra: (x: Json) => number = () => 0) =>
    [...lista].sort((a, b) => (peso(b) + extra(b)) - (peso(a) + extra(a)))[0];
  const lk = melhor(ls.filter((x: Json) => TIPOS_LINK_LAUDO.includes(x.tipo)));
  const ct = melhor(ls.filter((x: Json) => x.tipo === "contestacao"), (x) => (x.papel === "inquilino" ? 1 : 0));
  // Prazo de contestação (Tiago, 04/11/2026): o do link do laudo, gravado na liberação; antes de liberar, o que a
  // imobiliária escolheu para o tipo (5, 10 ou 15 dias); sem escolha, o padrão Renova (snapshot_para_laudo).
  {
    const tipoV = String(linha.tipo ?? "").toLowerCase();
    const doLaudo = ls.find((x: Json) => x.tipo === "contestacao" && x.do_laudo && Number(x.prazo_dias) > 0);
    const escolhido = Number((pi as Json)?.prazos_contestacao?.[tipoV]);
    const prazo = doLaudo ? Number(doLaudo.prazo_dias) : [5, 10, 15].includes(escolhido) ? escolhido : null;
    if (prazo) imobiliaria.prazo_contestacao = prazo;
  }
  const v = ajuste?.data?.valor;
  const painelUrl = typeof v === "string" && v.startsWith("http") ? v.replace(/\/+$/, "") : null;
  const todosTokens: Json = {};
  if (lk) todosTokens.externo = lk.token;
  if (ct) todosTokens.contestacao = ct.token;
  // Tokens crus: gestor sempre; no PDF também para os demais (os dois links já vão impressos no QR do PDF).
  // URLs dos QR (externo + contestação): iguais para todos, no PDF e na web (não muda por tipo de usuário).
  const gestor = acesso.papel === "gestor";
  const linksTokens: Json = gestor || !web ? todosTokens : {};
  const links: Json = {};
  if (painelUrl) {
    for (const [k, t] of Object.entries(todosTokens)) links[k] = `${painelUrl}/l/${t}`;
  }
  rev.revisor_nome = nomes[String(rev.revisor_email ?? "").toLowerCase()] ?? null;
  return {
    vistoria_id: vid, usuario: { email: acesso.email, papel: acesso.papel }, master: acesso.master === true,
    linha, revisao: rev, correcoes, fotos, codigo_rv: codigo, imobiliaria, nomes, entrada, agendamento, partes,
    painel_url: painelUrl, links_tokens: linksTokens, links,
    personalizacao, personalizacao_versao: Number(personalizacao?.versao ?? 0),
    ultimo_pdf: ult, urls_fotos: urlsFotos, logo_url: logoUrl, validade_urls_s: validade,
  };
}

function versaoValida(v: unknown): number {
  const n = Number(v);
  if (!Number.isInteger(n) || n < 1 || n > 100000) throw new ErroHttp(400, "Versão inválida.");
  return n;
}

async function uploadUrl(acesso: Acesso, corpo: Json): Promise<Json> {
  await exigirLiberada(acesso.vistoria_id, acesso.master === true);
  const sugerida = corpo.versao != null ? versaoValida(corpo.versao) : null;
  // A versão é reservada no banco (dois pedidos ao mesmo tempo recebem versões diferentes).
  const { data: v, error: er } = await admin.rpc("rv_reservar_versao_laudo_pdf", {
    p_vistoria_id: acesso.vistoria_id, p_versao_sugerida: sugerida, p_por: acesso.email,
  });
  const versao = Number(v);
  if (er || !Number.isInteger(versao) || versao < 1) throw new ErroHttp(500, `reservar versão: ${er?.message ?? "sem versão"}`);
  const caminho = `${acesso.vistoria_id}/v${versao}.pdf`;
  const { data, error } = await admin.storage.from(BUCKET_LAUDOS).createSignedUploadUrl(caminho, { upsert: false });
  if (error || !data) throw new ErroHttp(500, `upload: ${error?.message ?? "sem URL"}`);
  return { caminho, versao, url_assinada: data.signedUrl, token: data.token, reservada: true };
}

async function registrar(acesso: Acesso, corpo: Json): Promise<Json> {
  await exigirLiberada(acesso.vistoria_id, acesso.master === true);
  const versao = versaoValida(corpo.versao);
  const caminho = `${acesso.vistoria_id}/v${versao}.pdf`;
  if (corpo.caminho !== caminho) throw new ErroHttp(400, "Caminho do PDF inválido.");
  const bytes = Number(corpo.bytes);
  const hash = typeof corpo.hash === "string" ? corpo.hash : "";
  if (!Number.isInteger(bytes) || bytes <= 0 || !hash || hash.length > 200) throw new ErroHttp(400, "Dados do PDF inválidos.");
  const pv = Number.isInteger(Number(corpo.personalizacao_versao)) ? Number(corpo.personalizacao_versao) : 0;
  const { data: r, error } = await admin.rpc("rv_registrar_laudo_pdf_v2", {
    p_vistoria_id: acesso.vistoria_id, p_versao: versao, p_caminho: caminho, p_bytes: bytes, p_hash: hash,
    p_gerado_por: acesso.email, p_personalizacao_versao: pv,
  });
  if (error?.code === "P0001") throw new ErroHttp(409, error.message);
  if (error) throw new ErroHttp(500, `rv_registrar_laudo_pdf_v2: ${error.message}`);
  const registro: Json = { versao, caminho, bytes, personalizacao_versao: pv, ...(r ?? {}) };
  const saida: Json = { registro };
  if (r?.id) {
    const { data: lin } = await admin.from("rv_laudos_pdf").select("gerado_em").eq("id", r.id).maybeSingle();
    if (lin?.gerado_em) registro.gerado_em = lin.gerado_em;
  }
  saida.url = await assinar(BUCKET_LAUDOS, registro.caminho, VALIDADE_WEB_S);
  return saida;
}

async function baixar(acesso: Acesso, corpo: Json): Promise<Json> {
  await exigirLiberada(acesso.vistoria_id, acesso.master === true);
  // com `versao`: o arquivo dessa versão (ex.: enviado mas não registrado); sem: o último registrado
  const ult = corpo.versao != null
    ? { caminho: `${acesso.vistoria_id}/v${versaoValida(corpo.versao)}.pdf`, versao: Number(corpo.versao) }
    : await ultimoPdf(acesso.vistoria_id);
  if (!ult?.caminho) throw new ErroHttp(404, "Nenhum PDF gerado ainda.");
  const url = await assinar(BUCKET_LAUDOS, ult.caminho, VALIDADE_WEB_S);
  if (!url) throw new ErroHttp(404, "PDF não encontrado no armazenamento.");
  return { registro: ult, url };
}

// ---------------------------------------------------------------- HTTP

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ erro: "Use POST." }, 405);
  try {
    await conferirSegredo(req.headers.get("x-laudo-segredo") ?? "");
    let corpo: Json;
    try {
      corpo = await req.json();
    } catch {
      throw new ErroHttp(400, "Corpo JSON inválido.");
    }
    if (!corpo || typeof corpo !== "object" || Array.isArray(corpo)) throw new ErroHttp(400, "Corpo JSON inválido.");
    const acao = String(corpo.acao ?? "");
    if (!["dados", "upload_url", "registrar", "baixar"].includes(acao)) throw new ErroHttp(400, "Ação inválida.");
    const acesso = corpo.token
      ? await autorizarLink(String(corpo.token))
      : await autorizarJwt((req.headers.get("x-usuario-jwt") ?? "").trim(), String(corpo.vistoria_id ?? ""));
    if (acao === "dados") return json(await dados(acesso, corpo.finalidade === "web" ? "web" : "pdf"));
    if (acao === "upload_url") return json(await uploadUrl(acesso, corpo));
    if (acao === "registrar") return json(await registrar(acesso, corpo));
    return json(await baixar(acesso, corpo));
  } catch (e) {
    if (e instanceof ErroHttp) {
      if (e.status >= 500) console.error("painel-laudo-dados:", e.message);
      return json({ erro: e.status >= 500 ? "Erro no servidor do laudo." : e.message }, e.status);
    }
    console.error("painel-laudo-dados: falha", e);
    return json({ erro: "Erro no servidor do laudo." }, 500);
  }
});
