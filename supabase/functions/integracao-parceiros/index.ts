// integracao-parceiros — porta de integração da Renova com sistemas de parceiros (a Guess é o primeiro).
// Documentação completa: docs/INTEGRACAO_PARCEIROS.md · contrato: docs/openapi_parceiros.yaml
//
// ENTRADA (parceiro → Renova): o parceiro avisa que uma vistoria ficou pronta; a Renova puxa o laudo e as fotos
// originais pela API do parceiro, copia as fotos para o bucket 'vistorias' e grava a vistoria em app_vistorias
// (status 'importada', no mesmo formato das feitas no app). O app passa a usá-la como entrada na saída.
// SAÍDA (Renova → parceiro): avisos assinados (webhooks) da caixa de saída rv_eventos_saida.
//
// Publicar com verificação de JWT DESLIGADA (a autenticação é feita aqui dentro):
//   supabase functions deploy integracao-parceiros --project-ref xzpgufkdhtsyfiljvosi --no-verify-jwt
//
// Rotas (POST, JSON):
//   /integracao-parceiros/<parceiro>/webhook   aviso do parceiro: cabeçalhos X-Parceiro-Assinatura + X-Parceiro-Data
//                                              (a Guess também pode usar X-Guess-Assinatura + X-Guess-Data)
//   /integracao-parceiros/interno              cabeçalho x-ponte-segredo (cron e equipe Renova):
//        {"acao":"processar"}                                         importa um lote + entrega avisos pendentes
//        {"acao":"carga","parceiro":"guess","de":"2023-11-01","ate":"2023-11-30"}   enfileira o histórico
//        {"acao":"enfileirar","parceiro":"guess","vistoria":"V-00724-S"}           força uma vistoria
//        {"acao":"testar","parceiro":"guess"}                         confere credenciais (lista 1 vistoria)
//
// Segredos (Supabase › Edge Functions › Secrets): PONTE_SEGREDO (o mesmo valor do Vault 'parceiros_ponte_segredo')
// e, por parceiro, PARCEIRO_<ID>_* (ver cliente.ts). SUPABASE_URL e SUPABASE_SERVICE_ROLE_KEY vêm do Supabase.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import { assinar, assinaturaValida, iguais } from "../_compartilhado/assinatura.ts";
import { baixarOriginal, configurado, lerFotos, lerLaudo, listarVistorias, varDe } from "./cliente.ts";
import { type FotoCopiada, montarSnapshot, uuidDe } from "./conversor.ts";
import type { EventoExt, FotoExt } from "./tipos.ts";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const BUCKET = "vistorias";
const LOTE = 3; // vistorias por execução (~200 fotos cada; a função tem ~150 s)
const PARALELO = 6; // fotos baixadas ao mesmo tempo
const LOTE_AVISOS = 50;
const MAX_TENTATIVAS_AVISO = 12; // ~1 dia com a espera dobrando (1, 2, 4… até 6 h)
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });
const agoraIso = () => new Date().toISOString();

const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (d: Uint8Array) => hex(await crypto.subtle.digest("SHA-256", new Uint8Array(d)));
const ehInterno = (req: Request) => iguais(req.headers.get("x-ponte-segredo") ?? "", Deno.env.get("PONTE_SEGREDO") ?? "-");
const emailIntegracao = (p: string) => `integracao.${p}@renovavistoria.com.br`;

interface Parceiro { id: string; nome: string; ativo: boolean; envia_avisos: boolean }
async function parceiro(id: string): Promise<Parceiro | null> {
  if (!/^[a-z][a-z0-9_]{1,30}$/.test(id)) return null;
  const { data } = await db.from("rv_parceiros").select("id, nome, ativo, envia_avisos").eq("id", id).maybeSingle();
  return (data as Parceiro | null) ?? null;
}

/** Imobiliária do parceiro → nome da imobiliária na Renova (para o app casar a saída com a entrada). */
async function imobRenova(p: string, imobExt: string | undefined): Promise<string | null> {
  if (!imobExt) return null;
  const { data: m } = await db.from("rv_ext_imobiliarias").select("imob_id").eq("parceiro", p).eq("imob_ext", imobExt).maybeSingle();
  if (!m?.imob_id) return null;
  const { data: i } = await db.from("portal_imobiliarias").select("nome").eq("id", m.imob_id).maybeSingle();
  return (i?.nome as string | undefined) ?? null;
}

// ================================================================ ENTRADA
/** Põe (ou volta) uma vistoria na fila. Versão igual ou menor que a já importada não entra. */
async function enfileirar(p: string, ext: string, extra: { versao?: number; imob?: string; codigo?: string; tipo?: string } = {}) {
  const { data: atual } = await db.from("rv_ext_vistorias").select("versao_ext, situacao").eq("parceiro", p).eq("vistoria_ext", ext).maybeSingle();
  if (atual?.situacao === "importada" && extra.versao !== undefined && (atual.versao_ext ?? -1) >= extra.versao) return false;
  const { error } = await db.from("rv_ext_vistorias").upsert({
    parceiro: p, vistoria_ext: ext, vistoria_id: await uuidDe(ext, p), situacao: "pendente", proxima_em: agoraIso(),
    imobiliaria_ext: extra.imob ?? null, codigo_imovel: extra.codigo ?? null, tipo: extra.tipo ?? null,
    versao_ext: extra.versao ?? atual?.versao_ext ?? null, erro: null, atualizado_em: agoraIso(),
  }, { onConflict: "parceiro,vistoria_ext" });
  if (error) throw error;
  return true;
}

async function copiarFoto(p: string, vistoriaId: string, ext: string, f: FotoExt): Promise<FotoCopiada> {
  const fotoId = await uuidDe(`${ext}/foto/${f.id}`, p);
  const caminho = `${vistoriaId}/${fotoId}.${f.midia === "video" ? "mp4" : "jpg"}`;
  const bytes = await baixarOriginal(f.url_original);
  const hash = await sha256(bytes);
  if (f.sha256 && f.sha256.toLowerCase() !== hash) throw new Error(`foto ${f.id}: hash diferente do informado pelo parceiro`);
  const { error } = await db.storage.from(BUCKET).upload(caminho, bytes, { contentType: f.midia === "video" ? "video/mp4" : "image/jpeg", upsert: true });
  if (error) throw new Error(`foto ${f.id}: ${error.message}`);
  const c: FotoCopiada = { foto_ext: f.id, foto_id: fotoId, storage_path: caminho, sha256: hash, bytes: bytes.byteLength };
  await db.from("rv_ext_fotos").upsert({ ...c, parceiro: p, vistoria_ext: ext }, { onConflict: "parceiro,vistoria_ext,foto_ext" });
  return c;
}

async function importar(p: string, ext: string, vistoriaId: string) {
  const [laudo, fotos] = await Promise.all([lerLaudo(p, ext), lerFotos(p, ext)]);
  if (!["CONCLUIDO", "FINALIZADO"].includes(laudo.situacao)) return { fotos: 0, faltam: 0, tipo: "ignorada", versao: laudo.versao };

  // Fotos já copiadas numa execução anterior não são baixadas de novo.
  const { data: ja } = await db.from("rv_ext_fotos").select("foto_ext, foto_id, storage_path, sha256, bytes").eq("parceiro", p).eq("vistoria_ext", ext);
  const copiadas = new Map<string, FotoCopiada>((ja ?? []).map((c) => [c.foto_ext as string, c as FotoCopiada]));
  const fila = fotos.itens.filter((f) => !copiadas.has(f.id));
  const erros: string[] = [];
  for (let i = 0; i < fila.length; i += PARALELO) {
    const r = await Promise.allSettled(fila.slice(i, i + PARALELO).map((f) => copiarFoto(p, vistoriaId, ext, f)));
    r.forEach((x) => x.status === "fulfilled" ? copiadas.set(x.value.foto_ext, x.value) : erros.push(String(x.reason)));
  }

  const { snapshot, faltam } = await montarSnapshot(laudo, vistoriaId, fotos.itens, copiadas, {
    parceiro: p, imobiliariaRenova: await imobRenova(p, laudo.imobiliaria?.id),
  });
  // status 'importada' (e não 'enviada'): não entra na revisão, não gera laudo da Renova nem dispara avisos.
  const { error } = await db.from("app_vistorias").upsert({
    id: vistoriaId, tipo: snapshot.vistoria.tipo, status: "importada", endereco: snapshot.vistoria.endereco,
    vistoriador_email: laudo.vistoriador?.email?.toLowerCase() || emailIntegracao(p),
    agenda_id: null, entrada_id: null, snapshot, snapshot_hash: await sha256(new TextEncoder().encode(JSON.stringify(snapshot))),
    total_fotos: snapshot.fotos.length, atualizado_em: agoraIso(),
  }, { onConflict: "id" });
  if (error) throw error;

  const linhas = snapshot.fotos.map((f) => ({
    id: f.id, vistoria_id: vistoriaId, item_id: f.item_id, storage_path: f.storage_path, sha256: f.sha256,
    bytes: f.bytes, midia: f.midia, origem: p, capturada_em: f.capturada_em, confirmada: true,
    confirmada_em: agoraIso(), vistoriador_email: emailIntegracao(p),
  }));
  for (let i = 0; i < linhas.length; i += 200) {
    const { error: e } = await db.from("app_fotos").upsert(linhas.slice(i, i + 200), { onConflict: "id" });
    if (e) throw e;
  }
  if (erros.length) console.error(`integracao-parceiros ${p}/${ext}: ${erros.length} foto(s) com erro`, erros.slice(0, 3));
  return { fotos: snapshot.fotos.length, faltam: faltam.length, tipo: String(snapshot.vistoria.tipo), versao: laudo.versao };
}

async function processarEntrada() {
  const { data: lote, error } = await db.rpc("rv_ext_pegar_lote", { p_limite: LOTE });
  if (error) throw error;
  const feitos: unknown[] = [];
  for (const g of (lote ?? []) as { parceiro: string; vistoria_ext: string; vistoria_id: string; tentativas: number }[]) {
    const onde = { parceiro: g.parceiro, vistoria_ext: g.vistoria_ext };
    if (!configurado(g.parceiro)) {
      await db.from("rv_ext_vistorias").update({ situacao: "pendente", proxima_em: new Date(Date.now() + 30 * 60_000).toISOString(), erro: "parceiro sem credenciais configuradas", atualizado_em: agoraIso() }).match(onde);
      continue;
    }
    try {
      const r = await importar(g.parceiro, g.vistoria_ext, g.vistoria_id);
      const incompleta = r.faltam > 0;
      await db.from("rv_ext_vistorias").update({
        situacao: r.tipo === "ignorada" ? "ignorada" : incompleta ? (g.tentativas >= 6 ? "erro" : "pendente") : "importada",
        importada_em: incompleta ? null : agoraIso(),
        proxima_em: new Date(Date.now() + 10 * 60_000).toISOString(), // faltou foto: tenta de novo em 10 min (links novos)
        total_fotos: r.fotos + r.faltam, fotos_ok: r.fotos, tipo: r.tipo, versao_ext: r.versao,
        erro: incompleta ? `${r.faltam} foto(s) sem cópia` : null, atualizado_em: agoraIso(),
      }).match(onde);
      feitos.push({ ...onde, ...r });
    } catch (e) {
      await db.from("rv_ext_vistorias").update({
        situacao: g.tentativas >= 6 ? "erro" : "pendente",
        proxima_em: new Date(Date.now() + Math.min(360, 5 * 2 ** g.tentativas) * 60_000).toISOString(),
        erro: String((e as Error)?.message ?? e).slice(0, 500), atualizado_em: agoraIso(),
      }).match(onde);
      feitos.push({ ...onde, erro: String(e).slice(0, 200) });
    }
  }
  return feitos;
}

/** Carga do histórico: uma página por chamada (o cron continua de onde parou). */
async function cargaPasso(p: string, de: string, ate: string) {
  await db.from("rv_ext_carga").upsert({ parceiro: p, de, ate }, { onConflict: "parceiro,de,ate", ignoreDuplicates: true });
  const { data: c } = await db.from("rv_ext_carga").select("*").eq("parceiro", p).eq("de", de).eq("ate", ate).single();
  if (c.concluida) return { concluida: true, enfileiradas: c.enfileiradas };
  let n = 0;
  const pagina = await listarVistorias(p, { situacao: "CONCLUIDO,FINALIZADO", de, ate, cursor: c.cursor_ext ?? undefined });
  for (const v of pagina.itens) {
    if (await enfileirar(p, v.id, { versao: v.versao, imob: v.imobiliaria?.id, codigo: v.codigo_imovel, tipo: v.tipo })) n++;
  }
  await db.from("rv_ext_carga").update({
    cursor_ext: pagina.proximo_cursor, enfileiradas: c.enfileiradas + n, concluida: !pagina.proximo_cursor, atualizado_em: agoraIso(),
  }).eq("id", c.id);
  return { concluida: !pagina.proximo_cursor, enfileiradas: c.enfileiradas + n };
}

// ================================================================ SAÍDA (avisos para o parceiro)
interface Entrega {
  entrega_id: number; tentativas: number; url: string; segredo_id: string | null; webhook_id: string; parceiro: string;
  evento_id: string; evento: string; imob_id: string | null; dados: Record<string, unknown>; ocorrido_em: string;
}

const segredos = new Map<string, string>();
async function segredoDe(id: string | null): Promise<string> {
  if (!id) return "";
  if (!segredos.has(id)) {
    const { data } = await db.rpc("rv_webhook_segredo", { p_segredo: id });
    segredos.set(id, (data as string | null) ?? "");
  }
  return segredos.get(id)!;
}

/** Corpo do aviso (documentado na seção 6 do MD). */
export async function corpoAviso(e: Entrega, imobExt: string | null) {
  return {
    id_evento: e.evento_id, evento: e.evento, ocorrido_em: e.ocorrido_em, versao_api: "1",
    imobiliaria: { id_renova: e.imob_id, id_parceiro: imobExt }, dados: e.dados,
  };
}

async function entregar(e: Entrega): Promise<{ ok: boolean; status: number | null; erro: string | null }> {
  const { data: m } = await db.from("rv_ext_imobiliarias").select("imob_ext").eq("parceiro", e.parceiro).eq("imob_id", e.imob_id ?? "").limit(1);
  const corpo = JSON.stringify(await corpoAviso(e, (m?.[0]?.imob_ext as string | undefined) ?? null));
  const data = agoraIso();
  const segredo = await segredoDe(e.segredo_id);
  if (!segredo) return { ok: false, status: null, erro: "destino sem segredo de assinatura" };
  try {
    const r = await fetch(e.url, {
      method: "POST", redirect: "manual",
      headers: {
        "Content-Type": "application/json", "User-Agent": "RenovaVistorias-Avisos/1.0",
        "X-Renova-Evento": e.evento, "X-Renova-Id-Evento": e.evento_id, "X-Renova-Data": data,
        "X-Renova-Tentativa": String(e.tentativas), "X-Renova-Assinatura": await assinar(segredo, data, corpo),
      },
      body: corpo, signal: AbortSignal.timeout(10_000),
    });
    await r.body?.cancel();
    return { ok: r.status >= 200 && r.status < 300, status: r.status, erro: r.status >= 300 ? `HTTP ${r.status}` : null };
  } catch (x) {
    return { ok: false, status: null, erro: String((x as Error)?.message ?? x).slice(0, 300) };
  }
}

async function processarSaida() {
  const { data, error } = await db.rpc("rv_webhook_pegar_lote", { p_limite: LOTE_AVISOS });
  if (error) throw error;
  const lote = (data ?? []) as Entrega[];
  let entregues = 0, falhas = 0;
  for (let i = 0; i < lote.length; i += 10) {
    await Promise.all(lote.slice(i, i + 10).map(async (e) => {
      const r = await entregar(e);
      if (r.ok) entregues++; else falhas++;
      const desistir = !r.ok && e.tentativas >= MAX_TENTATIVAS_AVISO;
      await db.from("rv_webhook_entregas").update({
        situacao: r.ok ? "entregue" : desistir ? "falhou" : "pendente", ultimo_status: r.status, ultimo_erro: r.erro,
        entregue_em: r.ok ? agoraIso() : null,
        proxima_em: new Date(Date.now() + Math.min(360, 2 ** e.tentativas) * 60_000).toISOString(),
      }).eq("id", e.entrega_id);
      const { data: w } = await db.from("rv_webhooks").select("falhas_seguidas").eq("id", e.webhook_id).single();
      await db.from("rv_webhooks").update({ falhas_seguidas: r.ok ? 0 : (w?.falhas_seguidas ?? 0) + 1 }).eq("id", e.webhook_id);
    }));
  }
  return { entregues, falhas };
}

// ================================================================ entrada HTTP
Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ erro: "use POST" }, 405);
  const partes = new URL(req.url).pathname.split("/").filter(Boolean);
  const i = partes.indexOf("integracao-parceiros");
  const rota = partes.slice(i + 1);
  const corpo = await req.text();

  // 1) Aviso do parceiro
  if (rota.length === 2 && rota[1] === "webhook") {
    const p = await parceiro(rota[0]);
    if (!p) return json({ erro: "parceiro desconhecido" }, 404);
    const assinatura = req.headers.get("x-parceiro-assinatura") ?? req.headers.get(`x-${p.id}-assinatura`) ?? "";
    const data = req.headers.get("x-parceiro-data") ?? req.headers.get(`x-${p.id}-data`) ?? "";
    if (!(await assinaturaValida(corpo, data, assinatura, varDe(p.id, "WEBHOOK_SEGREDO")))) return json({ erro: "assinatura inválida" }, 401);
    let ev: EventoExt;
    try {
      ev = JSON.parse(corpo);
    } catch {
      return json({ erro: "JSON inválido" }, 400);
    }
    if (!ev.id_evento || !ev.vistoria_id || !ev.evento) return json({ erro: "faltam id_evento, evento ou vistoria_id" }, 400);
    const { error } = await db.from("rv_ext_eventos").insert({
      parceiro: p.id, id_evento: ev.id_evento, evento: ev.evento, vistoria_ext: ev.vistoria_id, versao: ev.versao ?? null, corpo: ev,
    });
    if (error?.code === "23505") return json({ ok: true, repetido: true }); // já recebido: 200 e ignora
    if (error) return json({ erro: "falha ao gravar" }, 500); // 5xx = o parceiro reenvia
    if (ev.evento === "vistoria.cancelada") {
      await db.from("rv_ext_vistorias").update({ situacao: "ignorada", atualizado_em: agoraIso() }).eq("parceiro", p.id).eq("vistoria_ext", ev.vistoria_id);
    } else {
      await enfileirar(p.id, ev.vistoria_id, { versao: ev.versao, imob: ev.imobiliaria_id, codigo: ev.codigo_imovel });
    }
    return json({ ok: true, ativo: p.ativo }); // responde rápido; a importação roda no cron
  }

  // 2) Chamadas internas
  if (rota[0] !== "interno") return json({ erro: "rota inexistente" }, 404);
  if (!ehInterno(req)) return json({ erro: "não autorizado" }, 401);
  let b: Record<string, unknown>;
  try {
    b = JSON.parse(corpo || "{}");
  } catch {
    return json({ erro: "JSON inválido" }, 400);
  }
  try {
    if (b.acao === "processar") {
      const entrada = b.entrada === false ? [] : await processarEntrada();
      let carga = null;
      if (b.entrada !== false) {
        const { data: cs } = await db.from("rv_ext_carga").select("parceiro, de, ate, rv_parceiros!inner(ativo)").eq("concluida", false).eq("rv_parceiros.ativo", true).order("de").limit(1);
        const c = cs?.[0] as { parceiro: string; de: string; ate: string } | undefined;
        if (c && configurado(c.parceiro)) carga = await cargaPasso(c.parceiro, c.de, c.ate);
      }
      const saida = b.saida === false ? null : await processarSaida();
      return json({ ok: true, entrada, carga, saida });
    }
    const p = await parceiro(String(b.parceiro ?? ""));
    if (!p) return json({ erro: "parceiro desconhecido" }, 404);
    if (b.acao === "carga" && b.de && b.ate) return json({ ok: true, ...(await cargaPasso(p.id, String(b.de), String(b.ate))) });
    if (b.acao === "enfileirar" && b.vistoria) return json({ ok: true, entrou: await enfileirar(p.id, String(b.vistoria)) });
    if (b.acao === "testar") {
      if (!configurado(p.id)) return json({ ok: false, erro: `faltam os segredos PARCEIRO_${p.id.toUpperCase()}_*` });
      const l = await listarVistorias(p.id, { limite: "1" });
      return json({ ok: true, exemplo: l.itens[0] ?? null });
    }
    return json({ erro: "ação desconhecida" }, 400);
  } catch (e) {
    console.error("integracao-parceiros", e);
    return json({ erro: String((e as Error)?.message ?? e).slice(0, 300) }, 500);
  }
});
