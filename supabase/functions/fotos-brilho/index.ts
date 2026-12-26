// Renova · fotos-brilho (03/12/2026): mede o brilho das miniaturas pendentes em public.rv_fotos_brilho
// (média e percentil 95 da luminância, 0–255) para achar fotos pretas. Só processa as linhas pendentes
// (de uma fatia, para chamadas em paralelo não repetirem trabalho) e grava o resultado.
//
// Publicar com verificação de JWT DESLIGADA (como já está): a função confere quem chama.
//   supabase functions deploy fotos-brilho --no-verify-jwt --project-ref xzpgufkdhtsyfiljvosi
// Segurança (15/12/2026): só servidor. Aceita a chave de serviço no Authorization ou o x-ia-segredo (26/12/2026), o mesmo
// das outras rotinas: a tarefa do banco (rv_fotos_pretas_ciclo) não tem a chave de serviço e era recusada desde 15/12.
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import jpeg from "npm:jpeg-js@0.4.4";
import { sha256Hex } from "../_compartilhado/custos.ts";

const json = (corpo: unknown, status = 200) =>
  new Response(JSON.stringify(corpo), { status, headers: { "Content-Type": "application/json" } });

interface Pendente { foto_id: string; caminho_mini: string }

async function medir(db: SupabaseClient, p: Pendente) {
  let media: number | null = null, p95: number | null = null, erro: string | null = null;
  try {
    const dl = await db.storage.from("vistorias").download(p.caminho_mini);
    if (dl.error || !dl.data) throw new Error(dl.error?.message ?? "sem arquivo");
    const img = jpeg.decode(new Uint8Array(await dl.data.arrayBuffer()), { useTArray: true, maxMemoryUsageInMB: 64 });
    const hist = new Array(256).fill(0);
    let soma = 0, n = 0;
    for (let i = 0; i < img.data.length; i += 4) {
      const y = Math.round(0.299 * img.data[i] + 0.587 * img.data[i + 1] + 0.114 * img.data[i + 2]);
      hist[y]++; soma += y; n++;
    }
    media = n ? soma / n : null;
    let acc = 0; const alvo = n * 0.95;
    for (let v = 0; v < 256; v++) { acc += hist[v]; if (acc >= alvo) { p95 = v; break; } }
  } catch (e) { erro = String((e as Error)?.message ?? e).slice(0, 200); }
  await db.from("rv_fotos_brilho").update({ media, p95, erro, medido_em: new Date().toISOString() }).eq("foto_id", p.foto_id);
}

async function autorizado(req: Request, db: SupabaseClient, chave: string): Promise<boolean> {
  if ((req.headers.get("authorization") ?? "") === `Bearer ${chave}`) return true;
  const segredo = req.headers.get("x-ia-segredo");
  if (!segredo) return false;
  const { data } = await db.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: await sha256Hex(segredo) });
  return data === true;
}

Deno.serve(async (req) => {
  const chave = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const db = createClient(Deno.env.get("SUPABASE_URL")!, chave, { auth: { persistSession: false } });
  if (!(await autorizado(req, db, chave))) return json({ erro: "não autorizado" }, 401);
  let fatia = 0;
  try { fatia = Math.max(0, Math.min(15, Number((await req.json())?.fatia) || 0)); } catch { /* sem corpo */ }
  const { data: pend, error } = await db.from("rv_fotos_brilho").select("foto_id,caminho_mini").is("medido_em", null)
    .order("foto_id").limit(400);
  if (error) return json({ erro: error.message }, 500);
  // cada chamada fica com os ids cujo primeiro caractere hex cai na sua fatia (16 fatias)
  const meus = ((pend ?? []) as Pendente[])
    .filter((p) => fatia === 0 && !req.headers.get("x-fatiado") ? true : parseInt(p.foto_id[0], 16) === fatia).slice(0, 60);
  for (let i = 0; i < meus.length; i += 10) await Promise.all(meus.slice(i, i + 10).map((p) => medir(db, p)));
  return json({ feitos: meus.length });
});
