// Renova · Comparativo de Vistorias (site antigo): recebe o pedido de IA do navegador (texto + imagens) e chama a API da
// Anthropic com a chave guardada no servidor. O Comparativo do portal usa a função comparativo-nova; esta ficou sem uso
// registrado desde 18/10/2026.
// 26/12/2026: retirada a chave reserva que estava escrita no código. A chave vem só dos segredos ou do cofre (chaveIa).
// Opcionais: MODELO_PADRAO, MODELO_RAPIDO, MODELO_COMPLEXO e IA_LIMITE_DIARIO (chamadas por conta por dia, padrão 600).
import { createClient } from "npm:@supabase/supabase-js@2";
import { chaveIa, URL_API } from "../_compartilhado/anthropic.ts";
import { HAIKU, SONNET } from "../_compartilhado/custos.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const MODELOS: Record<string, string> = {
  default: Deno.env.get("MODELO_PADRAO") || SONNET,
  quick: Deno.env.get("MODELO_RAPIDO") || HAIKU,
  complex: Deno.env.get("MODELO_COMPLEXO") || Deno.env.get("MODELO_PADRAO") || SONNET,
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ code: "invalid_request", message: "use POST" }, 405);

  // conta logada (o Supabase já valida o token; aqui pegamos quem é)
  const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const admin = createClient(url, service);
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(token);
  if (!u?.user) return json({ code: "not_granted", message: "faça login" }, 401);

  const chave = await chaveIa();
  if (!chave) return json({ code: "sampling_disabled", message: "chave da IA não configurada" }, 503);

  const limite = Number(Deno.env.get("IA_LIMITE_DIARIO") || 600);
  const { data: usadas } = await admin.rpc("ia_registrar", { p_conta: u.user.id });
  if (typeof usadas === "number" && usadas > limite) return json({ code: "rate_limited", message: "limite diário de IA atingido" }, 429);

  // deno-lint-ignore no-explicit-any
  let b: any;
  try { b = await req.json(); } catch { return json({ code: "invalid_request", message: "corpo inválido" }, 400); }
  const tier = ["default", "quick", "complex"].includes(b.modelTier) ? b.modelTier : "default";
  const imagens: { media_type: string; data: string }[] = Array.isArray(b.imagens) ? b.imagens.slice(0, 8) : [];

  // entrada: texto único ou lista de turnos
  let turnos: { role: "user" | "assistant"; content: string }[] =
    typeof b.input === "string" ? [{ role: "user", content: b.input }] : Array.isArray(b.input) ? b.input : [];
  turnos = turnos.filter((t) => t && (t.role === "user" || t.role === "assistant") && String(t.content || "").trim());
  if (!turnos.length || turnos[turnos.length - 1].role !== "user") return json({ code: "invalid_request", message: "entrada vazia" }, 400);
  if (JSON.stringify(turnos).length > 70000) return json({ code: "prompt_too_large", message: "texto grande demais" }, 413);

  const messages = turnos.map((t, i) => {
    if (i !== turnos.length - 1) return { role: t.role, content: t.content };
    // deno-lint-ignore no-explicit-any
    const partes: any[] = imagens.map((im) => ({ type: "image", source: { type: "base64", media_type: im.media_type, data: im.data } }));
    partes.push({ type: "text", text: t.content + (b.json ? "\n\nResponda somente com o JSON pedido, sem texto antes ou depois." : "") });
    return { role: "user", content: partes };
  });

  const r = await fetch(URL_API, {
    method: "POST",
    headers: { "x-api-key": chave, "anthropic-version": "2023-06-01", "content-type": "application/json" },
    body: JSON.stringify({ model: MODELOS[tier], max_tokens: 4096, messages }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) {
    const code = r.status === 429 || r.status === 529 ? "rate_limited" : r.status === 400 ? "invalid_request" : r.status === 401 || r.status === 403 ? "sampling_disabled" : "upstream_error";
    return json({ code, message: j?.error?.message || "erro na API da Anthropic" }, r.status === 429 || r.status === 529 ? 429 : 502);
  }
  // deno-lint-ignore no-explicit-any
  const text = (j.content || []).filter((c: any) => c.type === "text").map((c: any) => c.text).join("");
  if (!text.trim()) return json({ code: "empty_completion", message: "resposta vazia" }, 502);
  return json({ text, truncated: j.stop_reason === "max_tokens", modelTierApplied: tier });
});
