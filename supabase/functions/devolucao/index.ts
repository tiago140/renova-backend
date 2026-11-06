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
export const TERMO_VERSAO = "orcamento-2026-11-06";

class Falha extends Error { constructor(public st: number, msg: string, public extra: Record<string, unknown> = {}) { super(msg); } }

/** Link + CPF, só o inquilino (mesma regra da função rescisao: CPF conferido dentro do banco, bloqueio após 5 erros). */
async function entrarInquilino(b: Record<string, unknown>) {
  const t = String(b.t ?? "").trim();
  if (!/^[0-9a-f]{20,64}$/.test(t)) throw new Falha(404, "Link inválido.");
  const { data: rs } = await db.from("portal_rescisoes").select("id, imob_id, imovel, inq_nome, status, tentativas, bloqueado_ate, entrada_laudo_lido, agenda_id").eq("tok_inq", t).limit(1);
  const r = rs?.[0];
  if (!r) throw new Falha(404, "Link inválido ou rescisão encerrada.");
  if (r.bloqueado_ate && new Date(r.bloqueado_ate).getTime() > Date.now()) throw new Falha(429, "Muitas tentativas. Tente de novo em alguns minutos.");
  const { data: st } = await db.rpc("portal_pii_cpf_link", { p_rid: r.id, p_papel: "inquilino", p_cpf: String(b.cpf ?? "") });
  if (st && st !== "sem" && st !== "ok") {
    const n = (r.tentativas || 0) + 1;
    await db.from("portal_rescisoes").update({ tentativas: n >= 5 ? 0 : n, bloqueado_ate: n >= 5 ? new Date(Date.now() + 15 * 60e3).toISOString() : null }).eq("id", r.id);
    throw new Falha(401, b.cpf ? "CPF não confere com o cadastro desta rescisão." : "Informe o CPF para entrar.", { pedeCpf: true });
  }
  return r as { id: string; imovel: string; inq_nome: string | null; status: string; entrada_laudo_lido: string | null; agenda_id: string | null };
}

async function expurgar() {
  const { data } = await db.from("rv_orcamento_pedidos").select("id, fotos").neq("situacao", "apagado").lt("apagar_em", new Date().toISOString()).limit(20);
  for (const p of data ?? []) await apagarPedido(p.id, p.fotos);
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

    // ---------- master
    if (b.acao === "fotos") {
      const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
      const u = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false } });
      const { data: g } = await u.rpc("app_eh_gestor");
      if (g !== true) throw new Falha(403, "Só a equipe Renova.");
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
      const { error } = await db.from("rv_orcamento_pedidos").insert({
        rescisao_id: r.id, nome: r.inq_nome, texto, fotos, termo_versao: TERMO_VERSAO, termo_aceito_em: new Date().toISOString(),
      });
      if (error) throw error;
    }
    if (b.acao === "apagar") {
      const { data: p } = await db.from("rv_orcamento_pedidos").select("id, fotos").eq("id", String(b.pedido_id ?? "")).eq("rescisao_id", r.id).maybeSingle();
      if (!p) throw new Falha(404, "Pedido não encontrado.");
      await apagarPedido(p.id, p.fotos);
    }
    if (["pedir_orcamento", "apagar", "meus_orcamentos"].includes(String(b.acao))) {
      const [{ data: ps }, { data: os }] = await Promise.all([
        db.from("rv_orcamento_pedidos").select("id, texto, fotos, situacao, criado_em, apagar_em").eq("rescisao_id", r.id).order("criado_em", { ascending: false }),
        db.from("rv_pre_orcamentos").select("id, itens, total, obs, enviado_em").eq("rescisao_id", r.id).eq("situacao", "enviado").order("enviado_em", { ascending: false }),
      ]);
      return json({ ok: true, termo_versao: TERMO_VERSAO,
        pedidos: (ps ?? []).map((p) => ({ ...p, fotos: (p.fotos as unknown[]).length })), orcamentos: os ?? [] });
    }
    throw new Falha(400, "Ação desconhecida.");
  } catch (e) {
    if (e instanceof Falha) return json({ ok: false, motivo: e.message, ...e.extra }, e.st);
    console.error("devolucao", e);
    return json({ ok: false, motivo: "Não foi possível agora. Tente de novo." }, 500);
  }
});
