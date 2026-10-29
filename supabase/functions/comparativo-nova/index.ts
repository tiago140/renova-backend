// Comparativo de Vistorias — IA pela Nova (núcleo da Renova). Substitui a função "claude" no Comparativo.
//
// Publicar com verificação de JWT LIGADA, junto com a pasta _compartilhado:
//   supabase functions deploy comparativo-nova --project-ref xzpgufkdhtsyfiljvosi
// Só a equipe do Comparativo (public.is_gestor()). A chave da IA fica só no servidor (secret ANTHROPIC_API_KEY ou o
// cofre do Supabase, por _compartilhado/anthropic.ts) — nada de chave no código.
// Modelo pela política da IA (rv_ia_politica, rota "comparar") e custo de cada chamada em rv_ia_custos
// (origem "painel", só metadados: tokens, tempo, modelo — nunca o texto).
//
// Rotas (POST, JSON):
//   {acao:"revisar", prompt}            → revisão dos apontamentos (mesmo pedido que o Comparativo já monta).
//       200 {ok, resultado:{itens:[{ref, veredito, analise, fundamentos}], parecerGeral}, text, modelo}
//   {acao:"resumo", comp_id, forcar?}    → resumo executivo da Nova sobre um comparativo (docs comparativos/<id>).
//       Guardado em cmp_nova com o hash do conteúdo: sem mudança no comparativo, devolve o guardado (cache: true).
//       200 {ok, resposta:{resumo, destaques[], atencao[], riscos_contestacao[], mensagem_imobiliaria, proximos_passos[]},
//            modelo, criado_em, cache}
// Erros: {erro: "mensagem em pt-BR", code?} — 400 dados, 401/403 acesso, 404 não encontrado, 5xx IA/servidor.

import { createClient } from "npm:@supabase/supabase-js@2";
import { chamarAnthropic, chaveIa, ehFalha, textoBruto } from "../_compartilhado/anthropic.ts";
import { modeloPara, politicaIa, registrarCusto, sha256Hex } from "../_compartilhado/custos.ts";

const CORS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, x-client-info, apikey",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) =>
  new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

const SYSTEM = [
  "Você é a Nova, a assistente de IA da Renova Vistorias (Ribeirão Preto/SP), perita em vistorias de imóveis",
  "residenciais no Brasil. Você compara a vistoria de ENTRADA com a de SAÍDA e analisa se cada cobrança feita ao",
  "locatário se sustenta pela Lei do Inquilinato (Lei 8.245/91) e pelo Código Civil.",
  "",
  "Regras que você sempre segue:",
  "- O locatário devolve o imóvel no estado em que recebeu, salvo as deteriorações do uso normal (art. 23, III; CC art. 569, IV).",
  "- Danos causados pelo locatário, seus dependentes ou visitantes são dele (art. 23, V).",
  "- Defeitos anteriores à locação são do locador (art. 22, IV). Infiltração, umidade e defeitos de construção ou",
  "  estrutura são do locador (art. 22, I) e nunca viram cobrança: são sempre 'verificar'.",
  "- O que o laudo de entrada omite não pode prejudicar o locatário.",
  "- Contestação: na de entrada, procede ou manutenção remove a cobrança do mesmo item; na de saída, procede remove,",
  "  não procede mantém, manutenção remove (é do locador).",
  "- Use somente os fatos que estão nos dados. Não invente medidas, valores, datas, nomes nem fotos.",
  "- Escreva em português do Brasil, claro e objetivo, no tom profissional da Renova (sem jargão desnecessário).",
  "- Nunca mencione dados pessoais (CPF, RG, telefone, e-mail) mesmo que apareçam nos dados.",
].join("\n");

const ESQ_REVISAR = {
  type: "object",
  additionalProperties: false,
  required: ["itens", "parecerGeral"],
  properties: {
    itens: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["ref", "veredito", "analise", "fundamentos"],
        properties: {
          ref: { type: "string" },
          veredito: { type: "string", enum: ["pertinente", "parcial", "indevida", "verificar"] },
          analise: { type: "string" },
          fundamentos: { type: "array", items: { type: "string" } },
        },
      },
    },
    parecerGeral: { type: "string" },
  },
};

const ESQ_RESUMO = {
  type: "object",
  additionalProperties: false,
  required: ["resumo", "destaques", "atencao", "riscos_contestacao", "mensagem_imobiliaria", "proximos_passos"],
  properties: {
    resumo: { type: "string" },
    destaques: { type: "array", items: { type: "string" } },
    atencao: { type: "array", items: { type: "string" } },
    riscos_contestacao: { type: "array", items: { type: "string" } },
    mensagem_imobiliaria: { type: "string" },
    proximos_passos: { type: "array", items: { type: "string" } },
  },
};

const corta = (v: unknown, n: number) => {
  const s = typeof v === "string" ? v.trim() : v == null ? "" : String(v);
  return s.length > n ? s.slice(0, n) + "…" : s;
};
const num = (v: unknown) => {
  const n = typeof v === "number" ? v : parseFloat(String(v ?? "").replace(/\./g, "").replace(",", "."));
  return Number.isFinite(n) ? n : null;
};

/** O que a Nova lê de um comparativo: só o necessário, sem endereço nem dados pessoais. */
// deno-lint-ignore no-explicit-any
function digest(c: any) {
  // deno-lint-ignore no-explicit-any
  const parte = (p: any) => ({
    texto: corta(p?.txt ?? p?.saida, 260),
    veredito: p?.veredito || "sem",
    analise: corta(p?.analise, 260),
    cobrado: num(p?.valorCobrado),
    reconhecido: num(p?.valorReconhecido),
    contestacao: p?.cont ? { tipo: p.cont.tipo || "", decisao: p.cont.decisao || "" } : undefined,
  });
  // deno-lint-ignore no-explicit-any
  const ambientes = (Array.isArray(c?.ambientes) ? c.ambientes : []).map((a: any) => ({
    ambiente: a?.extra ? "Apontamentos sem correspondência na entrada" : corta(a?.nome, 80),
    itens: (Array.isArray(a?.itens) ? a.itens : [])
      // deno-lint-ignore no-explicit-any
      .filter((it: any) => it?.saida)
      // deno-lint-ignore no-explicit-any
      .map((it: any) => ({
        item: corta(it?.nome, 80),
        entrada: corta(it?.entrada, 260) || "(não consta na entrada)",
        apontamentos: Array.isArray(it?.partes) && it.partes.length ? it.partes.map(parte) : [parte(it)],
      })),
  })).filter((a: { itens: unknown[] }) => a.itens.length);
  // deno-lint-ignore no-explicit-any
  const rec = (Array.isArray(c?.reclamacao?.itens) ? c.reclamacao.itens : []).map((r: any) => ({
    item: corta(r?.item ?? r?.nome, 80),
    decisao: r?.decisao || "",
    texto: corta(r?.texto ?? r?.reclamacao, 260),
  }));
  return {
    numero: c?.numero ?? "",
    modo: c?.modo || "comparativo",
    imovel_codigo: c?.imovel?.codigo ?? "",
    imobiliaria: c?.imovel?.imobiliaria || c?.imobiliariaEnvio || "",
    entrada_data: c?.entrada?.data ?? "",
    saida_data: c?.saida?.data ?? "",
    parecer_geral_atual: corta(c?.parecerGeral, 1500),
    ambientes,
    reclamacao: rec,
  };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ erro: "Use POST." }, 405);

  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const anon = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const auth = req.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ")) return json({ erro: "Entre no portal para usar a Nova.", code: "not_granted" }, 401);

  const doUsuario = createClient(url, anon, { global: { headers: { Authorization: auth } } });
  const { data: ehGestor, error: eG } = await doUsuario.rpc("is_gestor");
  if (eG || ehGestor !== true) {
    return json({ erro: "Só a equipe Renova usa a Nova no Comparativo.", code: "not_granted" }, 403);
  }
  const { data: u } = await doUsuario.auth.getUser();
  const email = u?.user?.email ?? null;

  // deno-lint-ignore no-explicit-any
  let corpo: any;
  try {
    corpo = await req.json();
  } catch {
    return json({ erro: "Pedido inválido (JSON)." }, 400);
  }
  const acao = String(corpo?.acao ?? "");
  if (acao !== "revisar" && acao !== "resumo") return json({ erro: "Ação desconhecida." }, 400);

  const chave = await chaveIa();
  if (!chave) return json({ erro: "A IA não está configurada no servidor.", code: "upstream_error" }, 503);
  const politica = await politicaIa();
  const modelo = modeloPara(politica, "comparar");

  if (acao === "revisar") {
    const prompt = typeof corpo?.prompt === "string" ? corpo.prompt : "";
    if (!prompt.trim()) return json({ erro: "Nada para revisar." }, 400);
    if (prompt.length > 400_000) return json({ erro: "Comparativo grande demais para revisar de uma vez.", code: "prompt_too_large" }, 413);
    const t0 = Date.now();
    const r = await chamarAnthropic(chave, {
      modelo,
      system: SYSTEM,
      esquema: ESQ_REVISAR,
      esforco: "medium",
      conteudo: [{ type: "text", text: prompt }],
      timeoutMs: 140_000,
      maxTokens: 32_000,
      msgTempo: "A Nova demorou demais para revisar. Tente de novo.",
      recusados: [400, 413],
      msgRecusado: "A Nova não conseguiu revisar este pedido (grande demais ou inválido).",
    });
    if (ehFalha(r)) return json({ erro: r.mensagem, code: r.status === 503 ? "rate_limited" : "upstream_error" }, r.status);
    await registrarCusto({ origem: "painel", rota: "comparar", modelo, modo: politica.modo_efetivo, dados: r, ms: Date.now() - t0 });
    const texto = textoBruto(r);
    // deno-lint-ignore no-explicit-any
    let resultado: any;
    try {
      resultado = JSON.parse(texto);
    } catch {
      return json({ erro: "A resposta da Nova veio ilegível. Tente de novo.", code: "invalid_json" }, 502);
    }
    return json({ ok: true, resultado, text: JSON.stringify(resultado), modelo: r?.model || modelo, truncated: false });
  }

  // resumo
  const id = String(corpo?.comp_id ?? "");
  if (!/^[A-Za-z0-9_-]{4,80}$/.test(id)) return json({ erro: "Comparativo inválido." }, 400);
  const adm = createClient(url, servico);
  const { data: doc, error: eD } = await adm.from("docs").select("data").eq("path", "comparativos/" + id).maybeSingle();
  if (eD) return json({ erro: "Não foi possível ler o comparativo." }, 500);
  if (!doc?.data) return json({ erro: "Comparativo não encontrado." }, 404);

  const d = digest(doc.data);
  if (!d.ambientes.length) return json({ erro: "Este comparativo ainda não tem apontamentos da saída para a Nova analisar." }, 400);
  let entrada = JSON.stringify(d);
  if (entrada.length > 120_000) entrada = entrada.slice(0, 120_000);
  const hash = await sha256Hex(entrada);

  if (corpo?.forcar !== true) {
    const { data: c } = await adm.from("cmp_nova").select("hash,resposta,modelo,criado_em").eq("comp_id", id).maybeSingle();
    if (c && c.hash === hash) return json({ ok: true, cache: true, resposta: c.resposta, modelo: c.modelo, criado_em: c.criado_em });
  }

  const pedido = [
    "Faça o resumo executivo deste comparativo para a equipe da Renova.",
    "- resumo: 2 a 4 frases com o resultado geral (quanto se sustenta, o que é indevido, o que precisa verificar).",
    "- destaques: até 5 pontos objetivos (o que mais pesa no resultado).",
    "- atencao: até 5 pontos que a equipe deve conferir antes de emitir o parecer (itens 'verificar', análises fracas,",
    "  cobranças sem valor, apontamentos sem correspondência na entrada, contestação sem decisão).",
    "- riscos_contestacao: até 4 cobranças com maior chance de serem contestadas e por quê.",
    "- mensagem_imobiliaria: mensagem curta e cordial (até 6 linhas) para a imobiliária explicar o resultado ao",
    "  locador e ao locatário, sem dados pessoais e sem prometer o que o parecer não diz.",
    "- proximos_passos: até 4 ações práticas para fechar o caso.",
    "Se algum campo não tiver conteúdo, devolva lista vazia (ou texto curto dizendo que não há).",
    "",
    "Comparativo (JSON):",
    entrada,
  ].join("\n");
  const t0 = Date.now();
  const r = await chamarAnthropic(chave, {
    modelo,
    system: SYSTEM,
    esquema: ESQ_RESUMO,
    esforco: "medium",
    conteudo: [{ type: "text", text: pedido }],
    timeoutMs: 120_000,
    maxTokens: 8_000,
    msgTempo: "A Nova demorou demais para resumir. Tente de novo.",
    recusados: [400, 413],
    msgRecusado: "A Nova não conseguiu resumir este comparativo.",
  });
  if (ehFalha(r)) return json({ erro: r.mensagem }, r.status);
  await registrarCusto({ origem: "painel", rota: "comparar", modelo, modo: politica.modo_efetivo, dados: r, ms: Date.now() - t0 });
  // deno-lint-ignore no-explicit-any
  let resposta: any;
  try {
    resposta = JSON.parse(textoBruto(r));
  } catch {
    return json({ erro: "A resposta da Nova veio ilegível. Tente de novo." }, 502);
  }
  const criado_em = new Date().toISOString();
  const usado = r?.model || modelo;
  const { error: eG2 } = await adm.from("cmp_nova").upsert({ comp_id: id, hash, resposta, modelo: usado, criado_em, criado_por: email }, { onConflict: "comp_id" });
  if (eG2) console.error("cmp_nova", eG2.message);
  return json({ ok: true, cache: false, resposta, modelo: usado, criado_em });
});
