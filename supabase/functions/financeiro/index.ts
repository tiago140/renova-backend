// financeiro: IA da Gestão financeira (só o Master). Lê notas fiscais recebidas (PDF/XML) e analisa o DRE.
import { createClient } from "npm:@supabase/supabase-js@2";
import { fetchIa } from "../_compartilhado/anthropic.ts"; // chave sem workspace: o servidor resolve sozinho (25/11/2026)
import { registrarChamada } from "../_compartilhado/custos.ts";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const URL_SB = Deno.env.get("SUPABASE_URL")!;
const db = createClient(URL_SB, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

async function chave() { const e = (Deno.env.get("CORRECA0_ANTHROPIC_API_KEY") || Deno.env.get("CORRECAO_ANTHROPIC_API_KEY") || Deno.env.get("ANTHROPIC_API_KEY")); if (e) return e; const { data } = await db.from("portal_segredos").select("valor").eq("chave", "anthropic_api_key").maybeSingle(); return data?.valor || null; }
async function claude(system: string, content: unknown, max = 2000) {
  const key = await chave(); if (!key) throw new Error("IA sem chave configurada.");
  const inicio = Date.now();
  const r = await fetchIa("https://api.anthropic.com/v1/messages", { method: "POST", headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" }, body: JSON.stringify({ model: "claude-sonnet-5-5", max_tokens: max, system, messages: [{ role: "user", content }] }) });
  const j = await r.json().catch(() => ({})); if (!r.ok) throw new Error("IA: " + (j?.error?.message || r.status));
  await registrarChamada("financeiro", j, inicio);
  return (j.content || []).map((c: any) => c.text || "").join("");
}
function b64(buf: ArrayBuffer) { let s = ""; const u = new Uint8Array(buf); for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode(...u.subarray(i, i + 0x8000)); return btoa(s); }

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, motivo: "use POST" }, 405);
  let b: any = {}; try { b = await req.json(); } catch { return json({ ok: false, motivo: "pedido inválido" }, 400); }
  try {
    const u = createClient(URL_SB, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") || "" } }, auth: { persistSession: false } });
    const { data: master } = await u.rpc("portal_nivel_em", { p: ["master"] });
    if (!master) return json({ ok: false, motivo: "Só o Master." }, 403);

    if (b.acao === "ler_nf") {
      const path = String(b.path || ""); if (!/^nfs\//.test(path)) return json({ ok: false, motivo: "arquivo inválido" }, 400);
      const { data: arq, error } = await db.storage.from("financeiro").download(path); if (error || !arq) throw new Error("Não achei o arquivo.");
      const buf = await arq.arrayBuffer(); if (buf.byteLength > 15 * 1024 * 1024) throw new Error("Arquivo grande demais.");
      const xml = /\.xml$/i.test(path) || /xml/.test(arq.type);
      const planos = (b.planos || []).map((p: any) => `${p.id} = ${p.nome}`).join("\n");
      const vists = (b.vistoriadores || []).map((v: any) => `${v.email} = ${v.nome}`).join("\n");
      const system = `Você lê notas fiscais brasileiras (NFS-e, NF-e, cupom) recebidas pela Renova Vistorias (CNPJ 31.821.337/0001-93), que é a TOMADORA. Extraia os dados do EMITENTE (prestador/fornecedor), não da Renova.
Escolha a conta do plano mais adequada entre:
${planos}
Se o emitente for um destes vistoriadores (pessoa ou MEI dele), marque origem "vistoriador" e informe o email:
${vists}
Responda SOMENTE com JSON: {"emitente":"razão social ou nome","cnpj":"só números","numero":"número da nota","emissao":"AAAA-MM-DD","valor":0.00,"descricao":"serviço/produto em poucas palavras","plano":"id da conta","origem":"compra|vistoriador","membro_email":"email ou null","vencimento":"AAAA-MM-DD ou null"}`;
      const content = xml ? [{ type: "text", text: "Nota fiscal (XML):\n" + new TextDecoder().decode(buf).slice(0, 60000) }]
        : [{ type: "document", source: { type: "base64", media_type: "application/pdf", data: b64(buf) } }, { type: "text", text: "Leia esta nota fiscal." }];
      const txt = await claude(system, content, 800);
      const i = txt.indexOf("{"), f = txt.lastIndexOf("}"); const nota = JSON.parse(txt.slice(i, f + 1));
      if (nota.valor != null) nota.valor = Number(String(nota.valor).replace(",", ".")) || null;
      return json({ ok: true, nota });
    }
    if (b.acao === "analisar_dre") {
      const system = `Você é o controller financeiro da Renova Vistorias (Sorocaba/SP, Simples Nacional), que faz vistorias para imobiliárias e paga vistoriadores por repasse.
Analise o DRE do ano em português do Brasil, direto e prático, para o dono. Use os números recebidos, sem inventar. Estrutura (texto simples, sem markdown pesado, use quebras de linha e hífens):
1) Resumo do ano em 3 linhas (receita, margem, lucro).
2) O que mudou mês a mês (melhor e pior mês e por quê, pelos números).
3) Onde está o dinheiro saindo (maiores contas e perdas) e qual centro de custo dá mais e menos resultado.
4) 3 a 5 ações concretas para aumentar o lucro.
Se faltarem dados (por exemplo salários zerados ou contas sem lançamento), diga o que precisa ser lançado para o DRE ficar confiável.`;
      const txt = await claude(system, JSON.stringify({ ano: b.ano, por_mes: b.resumo, por_conta: b.porPlano, resultado_por_centro: b.porCentro, configuracao: b.cfg }), 1800);
      return json({ ok: true, texto: txt.trim() });
    }
    return json({ ok: false, motivo: "ação desconhecida" }, 400);
  } catch (e) {
    return json({ ok: false, motivo: String((e as any)?.message || e).slice(0, 300) }, 500);
  }
});
