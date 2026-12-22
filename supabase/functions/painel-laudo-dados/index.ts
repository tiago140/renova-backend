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

import { type Amostra, semIdentificacao } from "./amostra.ts";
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

type Acesso = { vistoria_id: string; email: string; papel: "gestor" | "imobiliaria" | "link"; master?: boolean; amostra?: Amostra };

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
  if (!link) {
    const am = await acharAmostra(token);
    if (am) return am;
  }
  if (!link || !TIPOS_LINK_LAUDO.includes(link.tipo)) {
    throw new ErroHttp(404, "Link não encontrado. Confira se copiou o endereço inteiro.");
  }
  if (link.cancelado_em || (link.expira_em && new Date(link.expira_em).getTime() < Date.now())) {
    throw new ErroHttp(410, "Este link expirou ou foi cancelado. Peça um novo link para a imobiliária ou para a Renova.");
  }
  return { vistoria_id: link.vistoria_id, email: "link", papel: "link" };
}

// Vistoria de amostra (rv_amostras, 22/12/2026): token próprio, fora de rv_links; os dados saem sem identificação.
async function acharAmostra(token: string): Promise<Acesso | null> {
  const { data: a } = await admin.from("rv_amostras").select("id,token,vistoria_id,codigo,descricao,fotos_fora,expira_em,cancelado_em")
    .eq("token", token).maybeSingle();
  if (!a) return null;
  if (a.cancelado_em || new Date(a.expira_em).getTime() < Date.now()) throw new ErroHttp(410, "Este link de amostra expirou ou foi cancelado.");
  return { vistoria_id: a.vistoria_id, email: "link", papel: "link",
           amostra: { id: a.id, token: a.token, codigo: a.codigo, descricao: a.descricao, fotos_fora: a.fotos_fora ?? [] } };
}

const caminhoAmostra = (am: Amostra, versao: number) => `amostras/${am.id}/v${versao}.pdf`;

// PDF da amostra: um arquivo por variante, numa pasta só dela; nunca entra em rv_laudos_pdf nem usa versão da vistoria.
async function acaoAmostra(acao: string, acesso: Acesso, corpo: Json): Promise<Json> {
  const am = acesso.amostra!;
  if (acao === "dados") {
    const d = await dados(acesso, corpo.finalidade === "web" ? "web" : "pdf");
    return semIdentificacao(d, am, d.painel_url);
  }
  const versao = versaoValida(corpo.versao);
  if (versao > 40) throw new ErroHttp(400, "Versão inválida.");
  const caminho = caminhoAmostra(am, versao);
  if (acao === "upload_url") {
    const { data, error } = await admin.storage.from(BUCKET_LAUDOS).createSignedUploadUrl(caminho, { upsert: true });
    if (error || !data) throw new ErroHttp(500, `upload: ${error?.message ?? "sem URL"}`);
    return { caminho, versao, url_assinada: data.signedUrl, token: data.token, reservada: false };
  }
  if (acao === "baixar") return { url: await assinar(BUCKET_LAUDOS, caminho, VALIDADE_WEB_S) };
  throw new ErroHttp(403, "Ação não disponível na amostra.");
}

async function exigirLiberada(vistoriaId: string, master = false): Promise<Json> {
  const CAMPOS = "situacao,codigo_rv,revisor_email,liberada_em,imob_id,data_laudo,medidores_posicao";
  // `chaves` (chaves_do_laudo.sql) pode ainda não existir no banco: sem a coluna, o laudo sai como antes.
  const ler = (campos: string) => admin.from("rv_revisoes").select(campos).eq("vistoria_id", vistoriaId).maybeSingle();
  // `garantia` (garantia_do_laudo.sql) idem: garantia gravada no laudo quando a vistoria não tem agendamento.
  // `assinaturas` (assinaturas_renova.sql) idem: sem a coluna, as duas assinaturas automáticas saem (padrão).
  // `ordem_ambientes` (reordenar_ambientes.sql): só para o PDF ser gerado de novo quando a ordem muda (entra no hash).
  let r = await ler(`${CAMPOS},chaves,garantia,assinaturas,ordem_ambientes`);
  if (r.error && /ordem_ambientes/.test(r.error.message)) r = await ler(`${CAMPOS},chaves,garantia,assinaturas`);
  if (r.error && /assinaturas/.test(r.error.message)) r = await ler(`${CAMPOS},chaves,garantia`);
  if (r.error && /garantia/.test(r.error.message)) r = await ler(`${CAMPOS},chaves`);
  if (r.error && /chaves/.test(r.error.message)) r = await ler(CAMPOS);
  const rev = r.data as unknown as Json | null, error = r.error;
  if (error) throw new ErroHttp(500, error.message);
  // Equipe Renova (qualquer gestor, não só o master): imprime qualquer vistoria, em qualquer situação (Tiago, 01/12/2026).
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

/** Fotos confirmadas da vistoria. O banco devolve no máximo 1.000 linhas por consulta: lê em páginas até acabar. */
async function fotosConfirmadas(vid: string): Promise<Json[]> {
  const PAG = 1000;
  const tudo: Json[] = [];
  for (let de = 0; de < 20000; de += PAG) {
    const parte = await sel(admin.from("app_fotos").select(SEL_FOTOS).eq("vistoria_id", vid).eq("confirmada", true)
      .order("id").range(de, de + PAG - 1)) ?? [];
    tudo.push(...parte);
    if (parte.length < PAG) break;
  }
  return tudo;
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
  const r = await admin.from("portal_agenda").select("codigo_rv,empresa,imob_id,garantia,m2,locacao_id,cidade,imovel_id,entrada_fotos")
    .eq("id", agendaId).maybeSingle();
  // banco sem a coluna entrada_fotos (zip_entrada.sql): segue sem as fotos do ZIP
  if (r.error) return await sel(admin.from("portal_agenda").select("codigo_rv,empresa,imob_id,garantia,m2,locacao_id,cidade,imovel_id").eq("id", agendaId)
    .maybeSingle());
  return r.data;
}

/** Garantia locatícia + m² do agendamento (o snapshot do app não traz a garantia): a do agendamento ou, sem ela, a
 *  da locação ligada (rv_locacoes). */
async function dadosAgendamento(ag: Json): Promise<Json> {
  let garantia = ag?.garantia ?? null;
  if (!garantia && ag?.locacao_id) {
    const { data: loc } = await admin.from("rv_locacoes").select("garantia").eq("id", ag.locacao_id).maybeSingle();
    garantia = loc?.garantia ?? null;
  }
  // Metragem (Tiago, 16/11/2026): vale a do cadastro do imóvel (o que a equipe corrige na ficha do imóvel); sem ela,
  // a que foi informada no agendamento.
  let m2 = ag?.m2 ?? null;
  if (ag?.imovel_id) {
    const { data: imv } = await admin.from("rv_imoveis").select("m2").eq("id", ag.imovel_id).maybeSingle();
    if (Number(imv?.m2) > 0) m2 = imv!.m2;
  }
  return { garantia, m2, cidade: ag?.cidade ?? null };   // cidade do imóvel: fecho do laudo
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

/** Quem fez a vistoria, para o cartão e para a folha de assinaturas (Tiago, 16/11/2026): em equipe, todos (o líder
 *  primeiro), cada um com a hora em que concluiu a parte dele no app; sozinho, o vistoriador e o fim da vistoria.
 *  Só nomes e horários: e-mail não sai daqui. */
async function vistoriadoresDoLaudo(linha: Json, rev: Json): Promise<{ quem: Json[]; renova: Json }> {
  const vid = linha.id;
  const fim = linha?.snapshot?.vistoria?.fim ?? null;
  const solo = String(linha.vistoriador_email ?? "").toLowerCase();
  let emails: string[] = solo ? [solo] : [];
  let lider = solo;
  const quando = new Map<string, string>();
  try {
    const { data: eq } = await admin.from("rv_equipe_vistoria").select("lider_email,membros,situacao").eq("vistoria_id", vid).maybeSingle();
    if (eq && eq.situacao === "ativa" && Array.isArray(eq.membros) && eq.membros.length > 1) {
      lider = String(eq.lider_email ?? "").toLowerCase();
      emails = [lider, ...eq.membros.map((m: string) => String(m).toLowerCase()).filter((m: string) => m !== lider)];
      const { data: ps } = await admin.from("app_vistorias_partes").select("membro_email,concluida,atualizado_em").eq("vistoria_id", vid);
      for (const p of ps ?? []) if (p.concluida && p.atualizado_em) quando.set(String(p.membro_email).toLowerCase(), String(p.atualizado_em));
    }
  } catch { /* tabelas de equipe ausentes: segue com o vistoriador da vistoria */ }
  // Assinatura desenhada (assinatura_desenhada.sql): a de cada vistoriador, feita ao concluir no app; a da Renova é
  // registrada na liberação. Banco sem a função: segue sem o desenho (vale a hora da conclusão).
  let ass: Json = {};
  try {
    const liberada = ["liberada", "em_contestacao", "encerrada"].includes(String(rev?.situacao ?? "")) ? rev?.liberada_em ?? null : null;
    const r = await admin.rpc("rv_assinaturas_da_vistoria", { p_vistoria: vid, p_liberada_em: liberada });
    if (!r.error && r.data && typeof r.data === "object") ass = r.data;
  } catch { /* segue sem o desenho */ }
  let renova: Json = ass.renova ? { assinado_em: ass.renova.assinado_em, tracos: ass.renova.tracos } : null;
  // Quem assina pela Renova (assinatura_renova_signatario.sql): nome e cargo em todos os laudos. Sem a tabela: só a empresa.
  try {
    const { data: sig } = await admin.from("rv_assinatura_renova_cfg").select("nome,cargo").eq("id", 1).maybeSingle();
    if (sig && String(sig.nome ?? "").trim()) renova = { ...(renova ?? {}), nome: String(sig.nome).trim(), cargo: String(sig.cargo ?? "").trim() };
  } catch { /* segue sem o nome */ }
  // Vistoria feita pelo web (vistoria_web.sql): não tem vistoriador; no laudo aparece a Renova e só ela assina.
  if (String(linha?.snapshot?.vistoria?.origem ?? "") === "painel") {
    return { quem: [{ nome: "Renova Vistorias", lider: false, concluiu_em: null, tracos: null }], renova };
  }
  if (!emails.length) return { quem: [], renova };
  const { data: ms } = await admin.from("portal_membros").select("email,nome").in("email", emails);
  const nome = new Map<string, string>((ms ?? []).map((m: Json) => [String(m.email).toLowerCase(), String(m.nome ?? "")]));
  const nomeSnap = String(linha?.snapshot?.vistoria?.vistoriador ?? "");
  const quem = emails.map((e) => ({
    nome: nome.get(e) || (e === solo && nomeSnap && !nomeSnap.includes("@") ? nomeSnap : e.split("@")[0]),
    lider: emails.length > 1 && e === lider,
    // assinou no app: vale a hora da assinatura e sai o desenho; senão, a hora em que concluiu
    concluiu_em: ass[e]?.assinado_em ?? quando.get(e) ?? (emails.length === 1 ? fim : null),
    tracos: ass[e]?.tracos ?? null,
  }));
  return { quem, renova };
}

/** Mesma regra do app (miniaturaNoServidor): `{vistoria}/{foto}.mini.jpg`. */
const mini = (c: string) => c.replace(/\.[^./]*$/, "") + ".mini.jpg";

/** Código do contrato (o código da imobiliária, ex.: CA0028) do agendamento. Desde 25/11/2026 o laudo mostra os DOIS:
 *  o da Renova (REVIST) no título e no rodapé, e este no cartão ("Código do contrato"). Antes ele substituía o REVIST.
 *  rv_codigo_cliente_agenda: o do agendamento → o do cadastro do imóvel → o escrito no endereço. null = sem código. */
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
    fotosConfirmadas(oid),
    sel(admin.from("rv_correcoes").select("*").eq("vistoria_id", oid).in("situacao", CORRECOES_VIGENTES).order("em")),
    agenda(ol.agenda_id),
    codigoCliente(ol.agenda_id),
  ]);
  // Contestação feita na vistoria de origem (Tiago, 28/11/2026): acompanha o laudo de saída. Só o que foi enviado;
  // sem nome, CPF nem e-mail de quem contestou (só se foi o locador ou o locatário).
  const contestacao = await contestacaoEnviada(oid);
  return {
    agenda_id: ol.agenda_id, agenda: oag,
    entrada: { snapshot: ol.snapshot, codigo_rv: orv?.codigo_rv ?? oag?.codigo_rv ?? ocli ?? null, fotos_servidor: ofotos,
               correcoes: ocorr, contestacao },
  };
}

// Consultas em paralelo (29/10/2026): antes eram ~14 idas ao banco em fila (1–6 s por laudo); agora são 3 rodadas.
async function dados(acesso: Acesso, finalidade: string): Promise<Json> {
  const vid = acesso.vistoria_id;
  // Alerta de cópia em massa (seguranca_2.sql): mais de 120 laudos na hora pela mesma conta/link avisa os masters.
  admin.rpc("rv_seguranca_volume", { p_email: acesso.email ?? "link", p_tipo: "laudo", p_limite: 120 }).then(() => {}, () => {});
  const web = finalidade === "web";
  const validade = web ? VALIDADE_WEB_S : VALIDADE_PDF_S;
  // rodada 1. Regra definitiva (29/10/2026): todo laudo liberado sai com o link/QR de fotos e o de contestação, para
  // qualquer usuário — rv_garantir_links_laudo cria os do laudo (fotos 5 anos, contestação 30 dias) se faltarem (e não
  // faz nada se a vistoria não estiver liberada).
  const [linha, rev, correcoes, fotos, ajuste, garantia] = await Promise.all([
    sel(admin.from("app_vistorias")
      .select("id,tipo,agenda_id,entrada_id,snapshot,snapshot_hash,vistoriador_email").eq("id", vid).maybeSingle()),
    exigirLiberada(vid, acesso.papel === "gestor"),
    sel(admin.from("rv_correcoes").select("*").eq("vistoria_id", vid).in("situacao", CORRECOES_VIGENTES).order("em")),
    fotosConfirmadas(vid),
    admin.from("rv_ajustes").select("valor").eq("chave", "painel_url").maybeSingle(),
    admin.rpc("rv_garantir_links_laudo", { p_vistoria: vid }),
  ]);
  if (!linha || !linha.snapshot) throw new ErroHttp(404, "Vistoria não encontrada (ou ainda sem dados do app).");
  // Saída: a classificação conferida pelo revisor contra a entrada (rv_classificacoes, 28/11/2026) vale no laudo.
  if (linha.tipo === "saida") {
    const { data: cls } = await admin.from("rv_classificacoes").select("item_id,classificacao").eq("vistoria_id", vid);
    if (cls?.length) {
      const mapa = new Map((cls as Json[]).map((c) => [String(c.item_id), String(c.classificacao)]));
      for (const it of ((linha.snapshot?.itens ?? []) as Json[])) {
        const c = mapa.get(String(it?.id));
        if (c) { it.classificacao = c; it.classificacao_conferida = true; }
      }
    }
  }
  if (garantia.error) console.error("painel-laudo-dados: rv_garantir_links_laudo", garantia.error.message.slice(0, 160));
  const emails = [...new Set([rev.revisor_email, linha.vistoriador_email]
    .filter((e) => typeof e === "string" && e.includes("@")).map((e: string) => e.toLowerCase()))];
  const oid = idOrigem(linha);
  // rodada 2
  const [ag, lsr, partes, ult, msr, origem, cli, vq] = await Promise.all([
    agenda(linha.agenda_id),
    admin.from("rv_links").select("token,tipo,papel,expira_em,do_laudo,criado_em,prazo_dias")
      .eq("vistoria_id", vid).is("cancelado_em", null).is("link_mae", null).order("criado_em", { ascending: false }),
    partesDoLaudo(vid, acesso.papel),
    ultimoPdf(vid),
    emails.length ? admin.from("portal_membros").select("email,nome").in("email", emails) : Promise.resolve({ data: [] }),
    oid ? carregarOrigem(oid) : Promise.resolve(null),
    codigoCliente(linha.agenda_id),
    vistoriadoresDoLaudo(linha, rev),
  ]);
  // Código do laudo = o da Renova (REVIST). O da imobiliária (cli) vai à parte, como "código do contrato".
  const codigo = rev.codigo_rv ?? ag?.codigo_rv ?? null;
  const imobId = rev.imob_id ?? ag?.imob_id ?? null;
  const nomes: Record<string, string> = {};
  for (const m of (msr as Json)?.data ?? []) if (m.nome && m.email) nomes[String(m.email).toLowerCase()] = m.nome;
  const entrada: Json = origem?.entrada ?? null;
  const caminhos = [...fotos, ...(entrada?.fotos_servidor ?? [])].map((f: Json) => f.storage_path).filter(Boolean);
  // rodada 3
  const [agendamento, pi, pr, urlsFotos, ultUrl] = await Promise.all([
    dadosAgendamento(ag),
    imobId ? sel(admin.from("portal_imobiliarias").select("nome,cidade,regiao,prazos_contestacao").eq("id", imobId).maybeSingle())
      .catch(() => sel(admin.from("portal_imobiliarias").select("nome,cidade").eq("id", imobId).maybeSingle())) : Promise.resolve(null),
    imobId ? admin.rpc("rv_personalizacao", { p_imob_id: imobId }) : Promise.resolve({ data: null, error: null }),
    // PDF: também o poster frame dos vídeos (`<vídeo>.mini.jpg`, se existir — createSignedUrls ignora o que não existe)
    assinarVarios(BUCKET_FOTOS, caminhos.flatMap((c) => (web || /\.mp4$/i.test(c) ? [c, mini(c)] : [c])), validade),
    ult?.caminho ? assinar(BUCKET_LAUDOS, ult.caminho, VALIDADE_WEB_S) : Promise.resolve(null),
  ]);
  if (ult?.caminho) ult.url = ultUrl;
  // Saída montada pelo PDF (sem vistoria de origem no sistema): fotos da entrada do ZIP da Guess, no bucket rescisoes.
  const entradaZip: Json = !oid && linha.tipo !== "revistoria" && ag?.entrada_fotos && typeof ag.entrada_fotos === "object" ? ag.entrada_fotos : null;
  if (entradaZip) {
    const cz: string[] = [];
    for (const a of entradaZip.ambientes ?? []) for (const i of a.itens ?? []) for (const f of i.fotos ?? []) if (f?.caminho) cz.push(String(f.caminho));
    const uz = await assinarVarios("rescisoes", cz, validade);
    Object.assign(urlsFotos as Json, uz);
  }
  agendamento.codigo_contrato = cli ?? null; // código da imobiliária: cartão "Código do contrato" do laudo
  // saída/revistoria sem garantia no próprio agendamento: a do contrato da vistoria de origem
  if (!agendamento.garantia && origem?.agenda_id) agendamento.garantia = (await dadosAgendamento(origem.agenda)).garantia;
  // vistoria sem agendamento (ou com o agendamento apagado): a garantia gravada no próprio laudo
  if (!agendamento.garantia && rev?.garantia) agendamento.garantia = rev.garantia;
  const imobiliaria: Json = { nome: ag?.empresa ?? "" };
  if (pi?.nome) imobiliaria.nome = pi.nome;
  if (pi?.regiao) imobiliaria.regiao = pi.regiao; // glossário do laudo por região (Piracicaba: "pintura usada")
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
      .eq("vistoria_id", vid).is("cancelado_em", null).is("link_mae", null).order("criado_em", { ascending: false });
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
    vistoria_id: vid, usuario: { email: acesso.email, papel: acesso.papel }, master: acesso.master === true || acesso.papel === "gestor", // equipe toda sem trava de liberação (Tiago 01/12/2026)
    linha, revisao: rev, correcoes, fotos, codigo_rv: codigo, imobiliaria, nomes, entrada, agendamento, partes,
    contestacao: linha.tipo === "saida" ? await contestacaoEnviada(vid) : [],
    ...(linha.tipo === "saida" ? await ligacaoRescisao(vid, linha.agenda_id) : {}),
    vistoriadores: vq.quem, assinatura_renova: vq.renova, entrada_zip: entradaZip,
    painel_url: painelUrl, links_tokens: linksTokens, links,
    personalizacao, personalizacao_versao: Number(personalizacao?.versao ?? 0),
    ultimo_pdf: ult, urls_fotos: urlsFotos, logo_url: logoUrl, validade_urls_s: validade,
  };
}

// Parecer comparativo (30/11/2026): a rescisão desta saída (pelo agendamento) e o pré-orçamento ENVIADO feito a partir
// da própria saída (origem "saida": só itens do laudo e preços da tabela Fixin; os pedidos do inquilino não entram).
async function ligacaoRescisao(vid: string, agendaId: unknown): Promise<Json> {
  try {
    const [resc, pre, fx] = await Promise.all([
      agendaId ? sel(admin.from("portal_rescisoes").select("id,numero").eq("agenda_id", agendaId).limit(1).maybeSingle()) : null,
      sel(admin.from("rv_pre_orcamentos").select("id,itens,total,enviado_em").eq("vistoria_id", vid).eq("origem", "saida")
        .eq("situacao", "enviado").order("enviado_em", { ascending: false }).limit(1).maybeSingle()),
      sel(admin.from("rv_vistoria_orcamentos").select("fixin").eq("vistoria_id", vid).maybeSingle()),
    ]);
    const f = (fx?.fixin ?? null) as Json | null;
    return { rescisao: resc ? { id: resc.id, numero: resc.numero } : null,
             orcamento_fixin: f?.id ? { numero: f.numero ?? null, status: f.status_txt ?? f.status ?? null, total: f.total ?? null } : null,
             pre_orcamento: pre ? { id: pre.id, itens: pre.itens ?? [], total: pre.total, enviado_em: pre.enviado_em } : null };
  } catch (e) { console.error("painel-laudo-dados: rescisão/pré-orçamento", e); return {}; }
}

// Apontamentos das contestações ENVIADAS de uma vistoria, com a resposta da Renova. Sem nome, CPF nem e-mail de quem
// contestou (só se foi o locador ou o locatário). Usado na origem (entrada) e, no parecer comparativo, na própria saída.
async function contestacaoEnviada(vid: string): Promise<Json[]> {
  try {
    const cs: Json[] = (await sel(admin.from("rv_contestacoes").select("id,parte,papel,enviada_em").eq("vistoria_id", vid).not("enviada_em", "is", null).order("enviada_em"))) ?? [];
    if (!cs.length) return [];
    const aps: Json[] = (await sel(admin.from("rv_apontamentos").select("contestacao_id,ambiente,item,texto,resposta_situacao,resposta,criado_em")
      .in("contestacao_id", cs.map((c) => c.id)).is("substituido_em", null).order("criado_em"))) ?? [];
    const de = new Map(cs.map((c) => [c.id, c]));
    return aps.map((a) => {
      const c = de.get(a.contestacao_id) ?? {};
      return { parte: c.parte ?? (c.papel === "locador" ? "locador" : "locatario"), enviada_em: c.enviada_em ?? null,
               ambiente: a.ambiente ?? "", item: a.item ?? "", texto: a.texto ?? "", situacao: a.resposta_situacao ?? null, resposta: a.resposta ?? "" };
    });
  } catch (e) { console.error("painel-laudo-dados: contestação", e); return []; }
}

function versaoValida(v: unknown): number {
  const n = Number(v);
  if (!Number.isInteger(n) || n < 1 || n > 100000) throw new ErroHttp(400, "Versão inválida.");
  return n;
}

async function uploadUrl(acesso: Acesso, corpo: Json): Promise<Json> {
  await exigirLiberada(acesso.vistoria_id, acesso.papel === "gestor");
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
  await exigirLiberada(acesso.vistoria_id, acesso.papel === "gestor");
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
  await exigirLiberada(acesso.vistoria_id, acesso.papel === "gestor");
  // com `versao`: o arquivo dessa versão (ex.: enviado mas não registrado); sem: o último registrado
  const ult = corpo.versao != null
    ? { caminho: `${acesso.vistoria_id}/v${versaoValida(corpo.versao)}.pdf`, versao: Number(corpo.versao) }
    : await ultimoPdf(acesso.vistoria_id);
  if (!ult?.caminho) throw new ErroHttp(404, "Nenhum PDF gerado ainda.");
  const url = await assinar(BUCKET_LAUDOS, ult.caminho, VALIDADE_WEB_S);
  if (!url) throw new ErroHttp(404, "PDF não encontrado no armazenamento.");
  return { registro: ult, url };
}

// ---------------------------------------------------------------- laudo de contestação (contestacao_laudo.sql)
// PDF só com os itens contestados e as respostas (Tiago, 13/11/2026). Um documento por vistoria, com todas as
// contestações já respondidas. A prévia é gerada pela equipe Renova; "Confirmar e salvar" é a RPC
// rv_contestacao_laudo_confirmar (painel). Arquivo: bucket "laudos", {vistoria}/contestacao/vN.pdf.
const BUCKET_CONTESTACOES = "contestacoes";
const fmtDataHora = (iso: unknown): string => {
  const d = new Date(String(iso ?? ""));
  if (isNaN(d.getTime())) return "";
  return new Intl.DateTimeFormat("pt-BR", { timeZone: "America/Sao_Paulo", day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit" })
    .format(d).replace(",", "");
};
function exigirGestor(acesso: Acesso): void {
  if (acesso.papel !== "gestor") throw new ErroHttp(403, "Só a equipe Renova gera o laudo de contestação.");
}

/** Número ("1.2", "1.2.1") e posição de cada item, na ordem do laudo (mesma regra do painel e do PDF). */
function ordemDosItens(snapshot: Json): Map<string, { numero: string; pos: number }> {
  const n = (v: unknown) => Number(v) || 0;
  const t = (v: unknown) => (v == null ? "" : String(v));
  const porOrdem = (a: Json, b: Json) => n(a.ordem) - n(b.ordem) || t(a.id).localeCompare(t(b.id));
  const ambientes = [...((snapshot?.ambientes ?? []) as Json[])].sort(porOrdem);
  const itens = [...((snapshot?.itens ?? []) as Json[])].sort(porOrdem);
  const ids = new Set(itens.map((i) => t(i.id)));
  const m = new Map<string, { numero: string; pos: number }>();
  let pos = 0;
  ambientes.forEach((a, ai) => {
    const doAmb = itens.filter((i) => t(i.ambiente_id) === t(a.id));
    doAmb.filter((i) => !i.pai_id || !ids.has(t(i.pai_id))).forEach((p, pi) => {
      m.set(t(p.id), { numero: `${ai + 1}.${pi + 1}`, pos: pos++ });
      doAmb.filter((x) => t(x.pai_id) === t(p.id)).forEach((x, si) => m.set(t(x.id), { numero: `${ai + 1}.${pi + 1}.${si + 1}`, pos: pos++ }));
    });
  });
  return m;
}

async function contestacaoDados(acesso: Acesso): Promise<Json> {
  exigirGestor(acesso);
  await exigirLiberada(acesso.vistoria_id, acesso.papel === "gestor");
  const vid = acesso.vistoria_id;
  const [cs, vist, cor] = await Promise.all([
    sel(admin.from("rv_contestacoes").select("id,papel,nome,enviada_em,situacao,cpf_mascarado").eq("vistoria_id", vid)
      .not("enviada_em", "is", null).order("enviada_em")),
    sel(admin.from("app_vistorias").select("snapshot").eq("id", vid).maybeSingle()),
    sel(admin.from("rv_correcoes").select("item_id,texto_original,texto_corrigido,avisos,em,situacao").eq("vistoria_id", vid)
      .in("situacao", CORRECOES_VIGENTES).order("em", { ascending: false })),
  ]);
  const contestacoes = (cs ?? []) as Json[];
  if (!contestacoes.length) return { contestacoes: [], pendentes: 0 };
  const aps = ((await sel(admin.from("rv_apontamentos")
    .select("id,contestacao_id,ambiente,item_id,item,texto,fotos,resposta,resposta_situacao,respondido_em,criado_em")
    .in("contestacao_id", contestacoes.map((c) => c.id)).is("substituido_em", null).order("criado_em"))) ?? []) as Json[];
  const snapshot = (vist as Json)?.snapshot ?? {};
  const ordem = ordemDosItens(snapshot);
  const descricao = new Map<string, string>(((snapshot?.itens ?? []) as Json[]).map((i) => [String(i.id), String(i.descricao ?? "")]));
  const correcoes = (cor ?? []) as Json[];
  const vigente = new Map<string, string>();
  for (const c of correcoes) if (!vigente.has(c.item_id)) vigente.set(c.item_id, String(c.texto_corrigido ?? ""));
  const caminhos = aps.flatMap((a) => (Array.isArray(a.fotos) ? a.fotos : []) as string[]).filter(Boolean);
  const urls = caminhos.length ? await assinarVarios(BUCKET_CONTESTACOES, caminhos, VALIDADE_PDF_S) : {};
  const prontas: Json[] = [];
  let pendentes = 0;
  for (const c of contestacoes) {
    const meus = aps.filter((a) => a.contestacao_id === c.id);
    if (!meus.length || meus.some((a) => !a.resposta_situacao)) { pendentes++; continue; }   // só contestação toda respondida
    meus.sort((a, b) => (ordem.get(String(a.item_id))?.pos ?? 1e9) - (ordem.get(String(b.item_id))?.pos ?? 1e9));
    const ultima = meus.map((a) => String(a.respondido_em ?? "")).sort().pop();
    prontas.push({
      id: c.id, nome: c.nome ?? "", papel: c.papel ?? "outro", cpf_mascarado: c.cpf_mascarado ?? "",
      enviada_em: fmtDataHora(c.enviada_em), respondida_em: fmtDataHora(ultima),
      apontamentos: meus.map((a) => {
        const item = String(a.item_id ?? "");
        // correção feita na resposta deste apontamento (rv_responder_apontamento_v2 anota o id nos avisos)
        const corr = correcoes.find((x) => x.item_id === item && JSON.stringify(x.avisos ?? "").includes(String(a.id)));
        return {
          id: a.id, item_id: item, numero: ordem.get(item)?.numero ?? "", ambiente: a.ambiente ?? "", item: a.item ?? "",
          texto_laudo: item ? (vigente.get(item) ?? descricao.get(item) ?? "") : "",
          texto_antes: corr ? String(corr.texto_original ?? "") : "",
          texto: a.texto ?? "", resposta_situacao: a.resposta_situacao, resposta: a.resposta ?? "",
          fotos: ((Array.isArray(a.fotos) ? a.fotos : []) as string[]).map((f) => urls[f]).filter(Boolean),
        };
      }),
    });
  }
  return { contestacoes: prontas, pendentes };
}

async function contestacaoUploadUrl(acesso: Acesso): Promise<Json> {
  exigirGestor(acesso);
  const { data: ult } = await admin.from("rv_contestacao_laudos").select("versao").eq("vistoria_id", acesso.vistoria_id)
    .order("versao", { ascending: false }).limit(1).maybeSingle();
  // a versão conta também arquivos enviados e não registrados (o upload não sobrescreve)
  for (let versao = Number(ult?.versao ?? 0) + 1, t = 0; t < 5; versao++, t++) {
    const caminho = `${acesso.vistoria_id}/contestacao/v${versao}.pdf`;
    const { data, error } = await admin.storage.from(BUCKET_LAUDOS).createSignedUploadUrl(caminho, { upsert: false });
    if (data && !error) return { caminho, versao, url_assinada: data.signedUrl };
  }
  throw new ErroHttp(500, "upload do laudo de contestação: sem URL");
}

async function contestacaoRegistrar(acesso: Acesso, corpo: Json): Promise<Json> {
  exigirGestor(acesso);
  const versao = versaoValida(corpo.versao);
  const caminho = `${acesso.vistoria_id}/contestacao/v${versao}.pdf`;
  const bytes = Number(corpo.bytes);
  if (corpo.caminho !== caminho || !Number.isInteger(bytes) || bytes <= 0) throw new ErroHttp(400, "Dados do laudo de contestação inválidos.");
  const ids = (Array.isArray(corpo.contestacoes) ? corpo.contestacoes : []).filter((x: unknown) => typeof x === "string" && UUID.test(x));
  const { data, error } = await admin.from("rv_contestacao_laudos").insert({
    vistoria_id: acesso.vistoria_id, versao, caminho, bytes, contestacoes: ids, itens: Number(corpo.itens) || 0, gerado_por: acesso.email,
  }).select("id,versao,gerado_em").single();
  if (error) throw new ErroHttp(500, `rv_contestacao_laudos: ${error.message}`);
  return { registro: data, url: await assinar(BUCKET_LAUDOS, caminho, VALIDADE_WEB_S) };
}

/** Link para abrir: com `id`, aquela versão (prévia só para o gestor); sem, o último confirmado. */
async function contestacaoBaixar(acesso: Acesso, corpo: Json): Promise<Json> {
  if (acesso.papel === "link") throw new ErroHttp(403, "Entre no painel para abrir o laudo de contestação.");
  let q = admin.from("rv_contestacao_laudos").select("id,versao,caminho,confirmado_em").eq("vistoria_id", acesso.vistoria_id);
  q = typeof corpo.id === "string" && UUID.test(corpo.id) ? q.eq("id", corpo.id) : q.not("confirmado_em", "is", null);
  const { data: l } = await q.order("versao", { ascending: false }).limit(1).maybeSingle();
  if (!l || (!l.confirmado_em && acesso.papel !== "gestor")) throw new ErroHttp(404, "Laudo de contestação não encontrado.");
  const url = await assinar(BUCKET_LAUDOS, l.caminho, VALIDADE_WEB_S);
  if (!url) throw new ErroHttp(404, "Arquivo do laudo de contestação não encontrado.");
  return { registro: { id: l.id, versao: l.versao, confirmado_em: l.confirmado_em }, url };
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
    if (!["dados", "upload_url", "registrar", "baixar", "contestacao_dados", "contestacao_upload_url", "contestacao_registrar", "contestacao_baixar"].includes(acao)) throw new ErroHttp(400, "Ação inválida.");
    const acesso = corpo.token
      ? await autorizarLink(String(corpo.token))
      : await autorizarJwt((req.headers.get("x-usuario-jwt") ?? "").trim(), String(corpo.vistoria_id ?? ""));
    if (acesso.amostra) return json(await acaoAmostra(acao, acesso, corpo));
    if (acao === "dados") return json(await dados(acesso, corpo.finalidade === "web" ? "web" : "pdf"));
    if (acao === "upload_url") return json(await uploadUrl(acesso, corpo));
    if (acao === "registrar") return json(await registrar(acesso, corpo));
    if (acao === "contestacao_dados") return json(await contestacaoDados(acesso));
    if (acao === "contestacao_upload_url") return json(await contestacaoUploadUrl(acesso));
    if (acao === "contestacao_registrar") return json(await contestacaoRegistrar(acesso, corpo));
    if (acao === "contestacao_baixar") return json(await contestacaoBaixar(acesso, corpo));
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
