// Inteligência de dados (Tiago, 27/11/2026). Lê as vistorias LIBERADAS e classifica os problemas de cada item
// (infiltração, elétrica, hidráulica, trincas, esquadrias, pintura, piso, pragas, outros + as categorias criadas depois)
// com gravidade (atenção | danificado) e o trecho do texto. "Sem vazamento", "em bom estado", "funcionando" NÃO contam.
// Grava pela rv_intel_gravar (backend/supabase/sql/inteligencia_dados.sql). Padrão novo que não cabe em categoria
// nenhuma volta como sugestão (quem tem acesso decide no painel se vira categoria).
//
// Quem chama:
//  - pg_cron a cada 2 min (rv_intel_disparar) com o x-ia-segredo, enquanto houver fila;
//  - o painel (botão "Ler agora"), só para quem tem acesso à Inteligência de dados (rv_pode_intel).
// Só texto (sem fotos), Haiku 5.5: custa centavos por vistoria; cada chamada vai para rv_ia_custos (rota "intel").
// Publicar com a verificação de JWT LIGADA (o cron manda a chave anon do Vault, como o painel-ia).

import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { chamarAnthropic, chaveIa, ehFalha } from "../_compartilhado/anthropic.ts";
import { HAIKU, modeloPara, politicaIa, registrarCusto, sha256Hex } from "../_compartilhado/custos.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-ia-segredo",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (c: unknown, s = 200) =>
  new Response(JSON.stringify(c), { status: s, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });

// deno-lint-ignore no-explicit-any
type Json = any;
interface Item { item_id: string; ambiente: string; item: string; texto: string }
interface Categoria { codigo: string; nome: string; descricao: string }

const TEMPO_MAX_MS = 110_000;   // o cron espera até 150 s; sobra para gravar
const POR_RODADA = 4;           // vistorias lidas em paralelo
const MAX_ITENS_POR_PEDIDO = 70;

function system(cats: Categoria[]): string {
  return `Você é a NOVA, a inteligência de dados da Renova Vistorias (vistorias de imóveis para locação no Brasil).
Recebe os itens do laudo de UMA vistoria (ambiente, item e o texto final do laudo) e aponta SÓ os PROBLEMAS REAIS.

Categorias (use o código):
${cats.map((c) => `- ${c.codigo}: ${c.nome} — ${c.descricao}`).join("\n")}

Regras:
1. O objetivo é mapear PROBLEMAS QUE PEDEM REPARO ou mostram uma patologia do imóvel, para guiar vistoriadores e
   imobiliárias. Conta como problema:
   - infiltração, umidade, mofo, bolor, goteira, mancha de água, bolhas/descascado POR umidade;
   - algo que NÃO FUNCIONA ou está QUEBRADO, FALTANDO, SOLTO, EMPERRADO, TRINCADO, RACHADO, com VAZAMENTO,
     ENTUPIDO, com CURTO, com FIAÇÃO EXPOSTA, SEM ESPELHO, com FERRUGEM AVANÇADA que compromete;
   - trinca/rachadura/fissura em parede, teto, piso, revestimento ou calçada;
   - pintura VELHA, DESCASCANDO, com FALHAS de cobertura, MANCHADA de forma relevante (precisa repintar);
   - piso/azulejo QUEBRADO, TRINCADO, SOLTO, OCO, faltando peça ou rejunte;
   - cupim, broca, sinais de pragas.
2. NÃO é problema (ignore SEMPRE): "em bom estado", "novo", "pintura nova", "funcionando", "sem vazamento", "sem
   trincas", "não foi possível testar", "sem energia/água para teste"; e o DESGASTE NORMAL DE USO: lascas, riscos,
   pequenos desgastes, desgaste climático, marcas de uso, sujeira, manchas de uso, pó, lixo, "detalhes", "pontos
   isolados" de desgaste. Móveis soltos e planejados (armário, gabinete, MDF) com lascas/desgaste também NÃO contam.
   Negação ("sem infiltração", "não apresenta trincas") nunca conta. Na dúvida, NÃO conte.
3. Classifique pelo QUE é o problema, não pelo cômodo: armário com lasca não é hidráulica; ralo com ferrugem forte é
   hidráulica; mancha escura de umidade no teto é infiltração; tomada sem funcionar é elétrica.
4. Um item pode ter mais de um problema (ex.: parede com infiltração E trinca): um registro por categoria.
5. gravidade: "danificado" quando quebrado, sem funcionar, sem condições de uso, com vazamento ativo, infiltração com
   mofo/estrago, rachadura, cupim; "atencao" para o resto (pintura velha, fissura pequena, peça solta, ferrugem).
6. trecho: a parte do texto que mostra o problema, curta (até 120 caracteres), copiada do texto.
7. Se o problema não couber em nenhuma categoria específica, use "outros" E proponha em "sugestoes" um nome curto de
   categoria nova (2 a 4 palavras, ex.: "Telhado e calhas", "Gás e aquecedor") com o trecho. Não sugira algo que já
   é uma categoria acima nem desgaste normal.
8. Use o item_id exatamente como veio. Nada de inventar: só o que está escrito.`;
}

const ESQUEMA = {
  type: "object",
  additionalProperties: false,
  required: ["problemas", "sugestoes"],
  properties: {
    problemas: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["item_id", "categoria", "gravidade", "trecho"],
        properties: {
          item_id: { type: "string" },
          categoria: { type: "string" },
          gravidade: { type: "string", enum: ["atencao", "danificado"] },
          trecho: { type: "string" },
        },
      },
    },
    sugestoes: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["nome", "trecho"],
        properties: { nome: { type: "string" }, trecho: { type: "string" } },
      },
    },
  },
};

function textoDaResposta(d: Json): Json | null {
  const t = (d?.content ?? []).find((c: Json) => c?.type === "text")?.text;
  if (typeof t !== "string") return null;
  try { return JSON.parse(t); } catch { return null; }
}

async function classificar(chave: string, modelo: string, cats: Categoria[], v: Json) {
  const itens: Item[] = (v.itens ?? []).filter((i: Item) => (i.texto ?? "").trim().length >= 4);
  const codigos = new Set(cats.map((c) => c.codigo));
  const porId = new Map(itens.map((i) => [i.item_id, i]));
  const problemas: Json[] = [];
  const sugestoes: Json[] = [];
  let erro = "";
  for (let k = 0; k < itens.length; k += MAX_ITENS_POR_PEDIDO) {
    const parte = itens.slice(k, k + MAX_ITENS_POR_PEDIDO);
    const t0 = Date.now();
    const d = await chamarAnthropic(chave, {
      modelo,
      pensamento: "desligado",
      system: system(cats),
      esquema: ESQUEMA,
      esforco: "low",
      conteudo: [{
        type: "text",
        text: `Vistoria de ${String(v.tipo || "").toLowerCase() || "imóvel"}. Itens (JSON):\n` +
          JSON.stringify(parte.map((i) => ({ item_id: i.item_id, ambiente: i.ambiente, item: i.item, texto: i.texto.slice(0, 1500) }))),
      }],
      timeoutMs: 60_000,
      maxTokens: 6000,
      msgTempo: "A IA demorou demais.",
      recusados: [400],
      msgRecusado: "A IA recusou o pedido.",
    });
    if (ehFalha(d)) { erro = (d as Json).mensagem ?? "falha da IA"; continue; }
    await registrarCusto({ origem: "painel", rota: "intel", modelo, modo: "economico", dados: d, vistoriaId: v.vistoria_id, ms: Date.now() - t0 });
    const r = textoDaResposta(d);
    if (!r) { erro = "resposta ilegível"; continue; }
    for (const p of r.problemas ?? []) {
      const it = porId.get(String(p.item_id));
      if (!it) continue;
      problemas.push({
        item_id: it.item_id, ambiente: it.ambiente, item: it.item,
        categoria: codigos.has(p.categoria) ? p.categoria : "outros",
        gravidade: p.gravidade === "danificado" ? "danificado" : "atencao",
        trecho: String(p.trecho ?? "").slice(0, 300),
      });
    }
    for (const s of r.sugestoes ?? []) if (s?.nome) sugestoes.push({ nome: String(s.nome).slice(0, 60), trecho: String(s.trecho ?? "").slice(0, 200) });
  }
  // sem repetir a mesma categoria no mesmo item
  const vistos = new Set<string>();
  const unicos = problemas.filter((p) => { const k = `${p.item_id}|${p.categoria}`; if (vistos.has(k)) return false; vistos.add(k); return true; });
  return { vistoria_id: v.vistoria_id, modelo, itens_lidos: itens.length, problemas: unicos, sugestoes, erro };
}

async function rodar(admin: SupabaseClient) {
  const chave = await chaveIa();
  if (!chave) return { erro: "Sem chave da IA no servidor." };
  const pol = await politicaIa();
  const modelo = pol.modo_efetivo === "minimo" ? HAIKU : modeloPara(pol, "intel");
  const { data: cats, error: ec } = await admin.rpc("rv_intel_categorias_ativas");
  if (ec) throw new Error(ec.message);
  const inicio = Date.now();
  let lidas = 0, problemas = 0;
  const falhas: string[] = [];
  while (Date.now() - inicio < TEMPO_MAX_MS) {
    const { data: fila, error } = await admin.rpc("rv_intel_pendentes", { p_limite: POR_RODADA });
    if (error) throw new Error(error.message);
    if (!Array.isArray(fila) || !fila.length) break;
    const res = await Promise.all(fila.map((v: Json) => classificar(chave, modelo, cats as Categoria[], v).catch((e) => ({
      vistoria_id: v.vistoria_id, modelo, itens_lidos: 0, problemas: [], sugestoes: [], erro: e instanceof Error ? e.message : String(e),
    }))));
    for (const r of res) {
      // falhou em tudo: não grava (volta na próxima rodada); com parte lida, grava o que deu e o erro
      if (r.erro && !r.problemas.length && r.itens_lidos > 0) { falhas.push(`${r.vistoria_id}: ${r.erro}`); continue; }
      const { error: eg } = await admin.rpc("rv_intel_gravar", { p: r });
      if (eg) { falhas.push(`${r.vistoria_id}: ${eg.message}`); continue; }
      lidas++; problemas += r.problemas.length;
    }
    if (falhas.length >= 6) break;   // IA fora do ar: tenta de novo no próximo cron
  }
  if (falhas.length) console.error("intel-dados falhas:", falhas.slice(0, 6).join(" | "));
  return { lidas, problemas, falhas: falhas.length, modelo };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ erro: "Use POST." }, 405);
  const url = Deno.env.get("SUPABASE_URL");
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const anon = Deno.env.get("SUPABASE_ANON_KEY");
  if (!url || !servico || !anon) return json({ erro: "Servidor sem configuração." }, 500);
  const admin = createClient(url, servico, { auth: { persistSession: false, autoRefreshToken: false } });
  try {
    const segredo = req.headers.get("x-ia-segredo");
    if (segredo) {
      const { data: ok } = await admin.rpc("rv_segredo_servico_confere", { p_nome: "ia", p_hash_sha256: await sha256Hex(segredo) });
      if (ok !== true) return json({ erro: "Segredo inválido." }, 403);
    } else {
      const auth = req.headers.get("Authorization") ?? "";
      if (!/^Bearer\s+\S+/i.test(auth)) return json({ erro: "Entre no painel." }, 401);
      const usuario = createClient(url, anon, { auth: { persistSession: false, autoRefreshToken: false }, global: { headers: { Authorization: auth } } });
      const { data: pode } = await usuario.rpc("rv_pode_intel");
      if (pode !== true) return json({ erro: "A Inteligência de dados é só para quem tem acesso, com o código do celular." }, 403);
    }
    const b = await req.json().catch(() => ({}));
    if ((b?.acao ?? "rodar") !== "rodar") return json({ erro: "Ação desconhecida." }, 400);
    return json({ ok: true, ...(await rodar(admin)) });
  } catch (e) {
    console.error("intel-dados", e);
    return json({ erro: e instanceof Error ? e.message : "Erro inesperado." }, 500);
  }
});
