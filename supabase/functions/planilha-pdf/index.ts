// planilha-pdf: lê o PDF do fechamento do vistoriador (ou da planilha impressa) com IA
// e devolve as linhas no mesmo formato da leitura de Excel, para o portal comparar.
import { createClient } from "npm:@supabase/supabase-js@2";
import { fetchIa } from "../_compartilhado/anthropic.ts"; // chave sem workspace: o servidor resolve sozinho (25/11/2026)
import { registrarChamada } from "../_compartilhado/custos.ts";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const URL_SB = Deno.env.get("SUPABASE_URL")!;
const db = createClient(URL_SB, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

async function chave() { const e = (Deno.env.get("CORRECA0_ANTHROPIC_API_KEY") || Deno.env.get("CORRECAO_ANTHROPIC_API_KEY") || Deno.env.get("ANTHROPIC_API_KEY")); if (e) return e; const { data } = await db.from("portal_segredos").select("valor").eq("chave", "anthropic_api_key").maybeSingle(); return data?.valor || null; }

const SYSTEM = `Você lê o PDF de um fechamento mensal de vistorias imobiliárias (lista de vistorias feitas por um vistoriador, com valores) e transcreve as linhas exatamente como estão. Não invente nada; o que não estiver no PDF fica null.
Responda SOMENTE com JSON: {"linhas":[{"empresa":"imobiliária/cliente ou null se não houver coluna","codigo":"ID/código do imóvel ou null","imovel":"endereço completo como está, com número e complemento (apto, bloco, sala, kitnet)","m2":"área/metragem como escrita ou null","valor":número ou null,"moveis":número ou null,"planejados":true|false|null,"mobilia":true|false|null,"frustrada":true|false|null,"tipo":"ENTRADA|SAIDA|REVISTORIA|CONSTATACAO|FRUSTRADA ou null","data":"AAAA-MM-DD ou null","vist":"nome do vistoriador ou null","marca":"verde|amarelo|vermelho|null (cor de destaque da linha, se houver)","obs":"observação do vistoriador sobre ESTA linha, se houver uma seção de observações que cite este imóvel; senão null"}],"extras":[{"desc":"PLACAS|S.REPAROS|COMBUSTIVEL|ADIANTAMENTO|VALE|BONUS|DESCONTO|GASOLINA","valor":número}],"total":número ou null}
Regras: valores em reais como número (1.234,50 → 1234.5). Datas no formato brasileiro dd/mm/aa ou dd/mm/aaaa → AAAA-MM-DD. "moveis" é o valor do adicional de mobília/móveis planejados, se houver coluna de valor; colunas Sim/Não vão em "planejados", "mobilia" e "frustrada". Visita frustrada = Sim → tipo FRUSTRADA. Uma linha por vistoria, mesmo que o endereço se repita (kitnets, bloco). Linhas de soma (TOTAL, subtotal) não são vistorias. Se houver legenda de cores, use-a para "marca". Lançamentos fora da lista (placas, reparos, combustível, adiantamento, vale, bônus, desconto) vão em "extras"; adiantamento, vale e desconto com valor negativo.`;

const SYS_CONC = `Você é o conferente de fechamento de uma empresa de vistorias imobiliárias. A lista A tem vistorias que o vistoriador cobrou na planilha dele e que a conferência automática NÃO achou no portal. A lista B tem vistorias do portal que PODEM ser as mesmas.
Case um item de A com um item de B SOMENTE quando for, com certeza, a MESMA vistoria (mesmo imóvel, mesmo dia). Regras obrigatórias:
- O número do imóvel na rua precisa ser o mesmo. Número diferente = imóvel diferente.
- A rua precisa ser a mesma (pode estar abreviada, sem acento, com erro de digitação ou com o nome do condomínio junto).
- Código de imóvel igual NÃO basta sozinho: imobiliárias diferentes usam os mesmos números de código. Exija rua e número compatíveis também.
- Se A informa imobiliária, B tem de ser da mesma imobiliária (aceite apelido, sigla, nome fantasia).
- A região/cidade de B tem de ser a região onde o vistoriador trabalha (informada). Vistoriador de uma cidade não faz vistoria em outra região distante.
- Apartamento, bloco, kitnet, sala diferentes = imóveis diferentes.
- Data igual ou com poucos dias de diferença.
- O tipo pode divergir (ele pode ter escrito revistoria e o portal entrada, ou frustrada): case mesmo assim e diga no motivo.
- Se B tem deste_vistoriador_e_mes=false, ele pode ser a mesma vistoria lançada com outro vistoriador ou em outro mês; só case se todas as regras acima baterem, e diga isso no motivo.
Na dúvida, NÃO case. É muito pior casar errado do que deixar sem par. Cada item de B só pode ser usado uma vez.
Responda SOMENTE com JSON: {"pares":[{"i":número do item A,"id":"id do item B","confianca":0 a 1,"motivo":"frase curta em português com a prova (rua, número, complemento, data; e se for outro vistoriador ou outro tipo)"}]}`;
async function conciliar(b: any) {
  const A = (Array.isArray(b.a) ? b.a : []).slice(0, 150), B = (Array.isArray(b.b) ? b.b : []).slice(0, 300);
  if (!A.length || !B.length) return { ok: true, pares: [] };
  const key = await chave(); if (!key) return { ok: false, motivo: "IA sem chave configurada." };
  const inicio = Date.now();
  const r = await fetchIa("https://api.anthropic.com/v1/messages", { method: "POST", headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" },
    body: JSON.stringify({ model: "claude-sonnet-5-5", max_tokens: 8000, system: SYS_CONC, messages: [{ role: "user", content: `Mês do fechamento: ${b.mes || "?"}\nRegião onde o vistoriador trabalha: ${b.regiao_vistoriador || "não informada"}\nLista A (planilha do vistoriador):\n${JSON.stringify(A)}\nLista B (portal):\n${JSON.stringify(B)}` }] }) });
  const j = await r.json().catch(() => ({})); if (!r.ok) return { ok: false, motivo: "IA: " + (j?.error?.message || r.status) };
  await registrarChamada("planilha_conciliar", j, inicio);
  const txt = (j.content || []).map((c: any) => c.text || "").join(""); const i = txt.indexOf("{"), f = txt.lastIndexOf("}");
  let out: any; try { out = JSON.parse(txt.slice(i, f + 1)); } catch { return { ok: false, motivo: "A IA não devolveu a conferência." }; }
  const ids = new Set(B.map((x: any) => String(x.id))), is = new Set(A.map((x: any) => Number(x.i)));
  const pares = (Array.isArray(out.pares) ? out.pares : []).filter((p: any) => ids.has(String(p.id)) && is.has(Number(p.i))).map((p: any) => ({ i: Number(p.i), id: String(p.id), confianca: Math.max(0, Math.min(1, Number(p.confianca) || 0)), motivo: String(p.motivo || "").slice(0, 200) }));
  return { ok: true, pares };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, motivo: "use POST" }, 405);
  try {
    const u = createClient(URL_SB, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") || "" } }, auth: { persistSession: false } });
    const { data: eu } = await u.auth.getUser(); const email = String(eu?.user?.email || "").toLowerCase();
    if (!email) return json({ ok: false, motivo: "Faça login." }, 401);
    const [{ data: m }, { data: g }] = await Promise.all([
      db.from("portal_membros").select("email").eq("email", email).maybeSingle(),
      db.from("gestores").select("email").eq("email", email).maybeSingle()]);
    if (!m && !g) return json({ ok: false, motivo: "Sem permissão." }, 403);
    if (!(await mfaOk(db, (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, ""), email))) return json({ ok: false, motivo: MSG_MFA }, 403);
    const b = await req.json().catch(() => ({}));
    if (b.acao === "conciliar") return json(await conciliar(b));
    const pdf = String(b.pdf || "");
    if (!pdf || pdf.length > 14_000_000) return json({ ok: false, motivo: "Envie um PDF de até 10 MB." }, 400);
    if (!atob(pdf.slice(0, 8)).startsWith("%PDF")) return json({ ok: false, motivo: "O arquivo não é um PDF." }, 400);
    const key = await chave(); if (!key) return json({ ok: false, motivo: "Leitura de PDF indisponível (IA sem chave)." }, 500);
    const inicio = Date.now();
    const r = await fetchIa("https://api.anthropic.com/v1/messages", { method: "POST", headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" },
      body: JSON.stringify({ model: "claude-sonnet-5-5", max_tokens: 16000, system: SYSTEM, messages: [{ role: "user", content: [
        { type: "document", source: { type: "base64", media_type: "application/pdf", data: pdf } },
        { type: "text", text: `Transcreva as vistorias deste PDF${b.mes ? ` (o fechamento é de ${b.mes})` : ""}.` }] }] }) });
    const j = await r.json().catch(() => ({})); if (!r.ok) return json({ ok: false, motivo: "IA: " + (j?.error?.message || r.status) }, 502);
    await registrarChamada("planilha_pdf", j, inicio);
    const txt = (j.content || []).map((c: any) => c.text || "").join(""); const i = txt.indexOf("{"), f = txt.lastIndexOf("}");
    let out: any; try { out = JSON.parse(txt.slice(i, f + 1)); } catch { return json({ ok: false, motivo: "Não consegui ler a tabela do PDF. Tente a planilha em Excel." }, 422); }
    const num = (v: any) => v == null || v === "" || !Number.isFinite(+v) ? null : Math.round(+v * 100) / 100;
    const bo = (v: any) => v === true || v === false ? v : null;
    const linhas = (Array.isArray(out.linhas) ? out.linhas : []).slice(0, 2000).map((l: any) => ({ empresa: String(l.empresa || "").trim(), codigo: String(l.codigo || "").trim(), imovel: String(l.imovel || "").trim(), m2: l.m2 == null ? "" : String(l.m2).trim(), valor: num(l.valor), moveis: num(l.moveis), planejados: bo(l.planejados), mobilia: bo(l.mobilia), tipo: l.frustrada === true ? "FRUSTRADA" : (l.tipo || ""), data: /^\d{4}-\d{2}-\d{2}$/.test(String(l.data || "")) ? l.data : "", vist: String(l.vist || "").trim(), marca: ["verde", "amarelo", "vermelho"].includes(l.marca) ? l.marca : null, obs: l.obs ? String(l.obs).slice(0, 300) : null })).filter((l: any) => l.imovel);
    const extras = (Array.isArray(out.extras) ? out.extras : []).map((x: any) => ({ desc: String(x.desc || "").toUpperCase().slice(0, 30), valor: num(x.valor) })).filter((x: any) => x.desc && x.valor);
    return json({ ok: true, linhas, extras, total: num(out.total) });
  } catch (e) { return json({ ok: false, motivo: String((e as any)?.message || e).slice(0, 300) }, 500); }
});
