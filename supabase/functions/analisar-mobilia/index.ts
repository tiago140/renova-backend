// Conferência de móveis pela IA (Tiago, 12/12/2026): a IA olha as fotos de uma vistoria já ligada ao fechamento e diz
// se o imóvel está com móveis e/ou armários planejados. Grava em public.rv_ia_mobilia. NUNCA cobra sozinha: o fechamento
// só mostra o aviso e o financeiro confirma. Haiku, poucas fotos por vistoria, sem a transformação de imagem do Storage.
//
// Chamadas:
//  - cron (rv_ia_mobilia_disparar) com o x-ia-segredo: pega as pendentes (rv_ia_mobilia_pendentes);
//  - gestor logado no portal: { acao: "rodar", vistoria_ids: [...] } (refaz mesmo as já analisadas).

import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { chamarAnthropic, chaveIa, ehFalha, textoBruto } from "../_compartilhado/anthropic.ts";
import { HAIKU, politicaIa, registrarCusto, sha256Hex } from "../_compartilhado/custos.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-ia-segredo",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
// deno-lint-ignore no-explicit-any
type Json = any;
const json = (c: unknown, status = 200) => new Response(JSON.stringify(c), { status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });

const BUCKET = "vistorias";
const TEMPO_MAX_MS = 100_000;
const MAX_FOTOS = 8;           // por vistoria
const MAX_POR_AMBIENTE = 2;
const MAX_BYTES = 900_000;     // foto maior que isso cai para a miniatura
const AMBIENTES_UTEIS = /sala|dorm|quarto|su[ií]te|cozinha|jantar|estar|escrit|home|living|varanda|lavanderia|[áa]rea de servi|closet|hall|corredor/i;
const AMBIENTES_FORA = /fachada|medidor|garagem|chave|externa|quintal|jardim|telhado/i;

const SISTEMA = `Você é a Nova, assistente de vistoria de imóveis da Renova (Brasil). Olhe SÓ o que aparece nas fotos. Nunca presuma o que não se vê.
Tarefa: dizer se o imóvel foi vistoriado COM MÓVEIS e/ou COM ARMÁRIOS PLANEJADOS.
- tem_moveis: true se há mobília solta do imóvel nas fotos (camas, sofás, mesas, cadeiras, estantes, guarda-roupas ou armários soltos, rack, poltronas). Eletrodoméstico sozinho (geladeira, fogão) NÃO conta. Objeto pequeno, caixa de mudança ou lixo NÃO contam.
- tem_planejados: true se há armários planejados/embutidos feitos sob medida (cozinha, dormitórios, closet, banheiro, lavanderia). Prateleira simples ou gabinete de pia comum NÃO contam.
- ambientes_vistos: para cada ambiente nas fotos, o que você viu (listas curtas, em português).
- confianca: de 0 a 1. Abaixo de 0,6 se as fotos são poucas, escuras ou não mostram bem o ambiente.
- resumo: uma frase curta, no padrão da vistoria.`;

const ESQUEMA = {
  type: "object", additionalProperties: false,
  required: ["tem_moveis", "tem_planejados", "confianca", "ambientes_vistos", "resumo"],
  properties: {
    tem_moveis: { type: "boolean" },
    tem_planejados: { type: "boolean" },
    confianca: { type: "number" },
    resumo: { type: "string" },
    ambientes_vistos: {
      type: "array",
      items: {
        type: "object", additionalProperties: false, required: ["ambiente", "moveis", "planejados"],
        properties: { ambiente: { type: "string" }, moveis: { type: "array", items: { type: "string" } }, planejados: { type: "array", items: { type: "string" } } },
      },
    },
  },
};

function base64(buf: Uint8Array): string {
  let s = "";
  for (let i = 0; i < buf.length; i += 0x8000) s += String.fromCharCode(...buf.subarray(i, i + 0x8000));
  return btoa(s);
}
function tipoImagem(b: Uint8Array): string | null {
  if (b[0] === 0xff && b[1] === 0xd8) return "image/jpeg";
  if (b[0] === 0x89 && b[1] === 0x50) return "image/png";
  return null;
}
const sem = (c: string, suf: string) => c.replace(/\.[^./]+$/, "") + suf;

async function baixar(admin: SupabaseClient, caminho: string): Promise<{ data: string; tipo: string } | null> {
  const tentar = async (p: string, max: number) => {
    const { data, error } = await admin.storage.from(BUCKET).download(p);
    if (error || !data) return null;
    const b = new Uint8Array(await data.arrayBuffer());
    const t = tipoImagem(b);
    return t && b.length <= max ? { data: base64(b), tipo: t } : null;
  };
  return (await tentar(sem(caminho, ".ia.jpg"), 1_500_000)) ?? (await tentar(caminho, MAX_BYTES)) ?? (await tentar(sem(caminho, ".mini.jpg"), 400_000));
}

/** Escolhe até MAX_FOTOS fotos de ambientes de moradia, no máximo 2 por ambiente, as mais nítidas. */
function escolherFotos(snap: Json): { caminho: string; ambiente: string; id: string }[] {
  const fotos: Json[] = Array.isArray(snap?.fotos) ? snap.fotos : [];
  const por = new Map<string, Json[]>();
  for (const f of fotos) {
    if (Number(f?.oculta ?? 0) === 1 || (f?.midia && f.midia !== "foto") || !f?.storage_path) continue;
    const amb = String(f.ambiente ?? "");
    if (AMBIENTES_FORA.test(amb) || !AMBIENTES_UTEIS.test(amb)) continue;
    (por.get(amb) ?? por.set(amb, []).get(amb)!).push(f);
  }
  const escolhidas: { caminho: string; ambiente: string; id: string }[] = [];
  const filas = [...por.entries()].map(([amb, l]) => [amb, l.sort((a, b) => Number(b.nitidez ?? 0) - Number(a.nitidez ?? 0)).slice(0, MAX_POR_AMBIENTE)] as const);
  for (let r = 0; r < MAX_POR_AMBIENTE && escolhidas.length < MAX_FOTOS; r++) {
    for (const [amb, l] of filas) {
      if (l[r] && escolhidas.length < MAX_FOTOS) escolhidas.push({ caminho: l[r].storage_path, ambiente: amb, id: String(l[r].id) });
    }
  }
  return escolhidas;
}

async function analisar(admin: SupabaseClient, chave: string, modelo: string, vistoriaId: string): Promise<{ ok: boolean; motivo?: string }> {
  const { data: v, error } = await admin.from("app_vistorias").select("id, snapshot").eq("id", vistoriaId).maybeSingle();
  if (error || !v) return { ok: false, motivo: "vistoria não encontrada" };
  const fotos = escolherFotos(v.snapshot);
  if (!fotos.length) return { ok: false, motivo: "sem fotos de ambientes de moradia" };
  const conteudo: unknown[] = [];
  const usadas: string[] = [];
  for (const f of fotos) {
    const img = await baixar(admin, f.caminho);
    if (!img) continue;
    conteudo.push({ type: "text", text: `Foto de: ${f.ambiente}` });
    conteudo.push({ type: "image", source: { type: "base64", media_type: img.tipo, data: img.data } });
    usadas.push(f.id);
  }
  if (usadas.length < 2) return { ok: false, motivo: "fotos indisponíveis no armazenamento" };
  conteudo.push({ type: "text", text: "Responda no formato pedido." });
  const t0 = Date.now();
  const dados = await chamarAnthropic(chave, {
    modelo, pensamento: "desligado", system: SISTEMA, esquema: ESQUEMA, esforco: "low", conteudo,
    timeoutMs: 45_000, maxTokens: 900,
    msgTempo: "A IA demorou demais.", recusados: [400, 413], msgRecusado: "A IA recusou as fotos.",
  });
  if (ehFalha(dados)) return { ok: false, motivo: dados.mensagem };
  let j: Json = null;
  try { j = JSON.parse(textoBruto(dados)); } catch { /* resposta ilegível */ }
  if (!j || typeof j.tem_moveis !== "boolean" || typeof j.tem_planejados !== "boolean") return { ok: false, motivo: "resposta da IA ilegível" };
  await registrarCusto({ origem: "painel", rota: "painel_foto", modelo, modo: "economico", dados, vistoriaId, ms: Date.now() - t0 });
  const conf = Math.max(0, Math.min(1, Number(j.confianca) || 0));
  const { error: eg } = await admin.from("rv_ia_mobilia").upsert({
    vistoria_id: vistoriaId,
    tem_moveis: j.tem_moveis, tem_planejados: j.tem_planejados, confianca: conf,
    chave: (await sha256Hex(usadas.join(","))).slice(0, 16),
    modelo: typeof dados?.model === "string" ? dados.model : modelo,
    evidencia: { ambientes_vistos: Array.isArray(j.ambientes_vistos) ? j.ambientes_vistos : [], resumo: String(j.resumo ?? "").slice(0, 300), fotos_analisadas: usadas },
    atualizado_em: new Date().toISOString(),
  }, { onConflict: "vistoria_id" });
  return eg ? { ok: false, motivo: eg.message } : { ok: true };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ erro: "Use POST." }, 405);
  const url = Deno.env.get("SUPABASE_URL"), servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"), anon = Deno.env.get("SUPABASE_ANON_KEY");
  if (!url || !servico || !anon) return json({ erro: "Servidor sem configuração." }, 500);
  const admin = createClient(url, servico, { auth: { persistSession: false, autoRefreshToken: false } });
  try {
    const segredo = req.headers.get("x-ia-segredo");
    let porGestor = false;
    if (segredo) {
      const { data: ok } = await admin.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: await sha256Hex(segredo) });
      if (ok !== true) return json({ erro: "Segredo inválido." }, 403);
    } else {
      const auth = req.headers.get("Authorization") ?? "";
      if (!/^Bearer\s+\S+/i.test(auth)) return json({ erro: "Entre no painel." }, 401);
      const usuario = createClient(url, anon, { auth: { persistSession: false, autoRefreshToken: false }, global: { headers: { Authorization: auth } } });
      const { data: pode } = await usuario.rpc("app_eh_gestor");
      if (pode !== true) return json({ erro: "A conferência de móveis é só da equipe Renova." }, 403);
      porGestor = true;
    }
    const chave = await chaveIa();
    if (!chave) return json({ erro: "Sem chave da IA no servidor." }, 500);
    const pol = await politicaIa();
    if (pol.bloqueado || (!porGestor && pol.automatico_pausado)) return json({ ok: true, analisadas: 0, pausado: pol.motivo ?? "orçamento da IA" });
    const b = await req.json().catch(() => ({}));
    let ids: string[] = [];
    if (porGestor) {
      ids = (Array.isArray(b?.vistoria_ids) ? b.vistoria_ids : []).filter((x: unknown) => typeof x === "string").slice(0, 10);
    } else if (Array.isArray(b?.vistoria_ids) && b.vistoria_ids.length) {
      ids = b.vistoria_ids.filter((x: unknown) => typeof x === "string").slice(0, 10);
    } else {
      const { data } = await admin.rpc("rv_ia_mobilia_pendentes", { p_limite: Math.min(Number(b?.limite) || 6, 12) });
      ids = (data ?? []).map((r: Json) => r.vistoria_id);
    }
    const modelo = HAIKU;
    const inicio = Date.now();
    const resultado: Json[] = [];
    for (const id of ids) {
      if (Date.now() - inicio > TEMPO_MAX_MS) break;
      const r = await analisar(admin, chave, modelo, id).catch((e) => ({ ok: false, motivo: e instanceof Error ? e.message : String(e) }));
      resultado.push({ vistoria_id: id, ...r });
    }
    return json({ ok: true, analisadas: resultado.filter((r) => r.ok).length, resultado });
  } catch (e) {
    console.error("analisar-mobilia", e);
    return json({ erro: e instanceof Error ? e.message : "Erro inesperado." }, 500);
  }
});
