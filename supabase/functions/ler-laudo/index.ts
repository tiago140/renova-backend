// Leitor de laudos: recebe o PDF (ou o texto extraído) de QUALQUER laudo de
// vistoria (Renova, Guess, outras empresas) e devolve tudo estruturado em JSON:
// cabeçalho, ambientes e itens (texto fiel), medidores, chaves e considerações.
// Serve para a vistoria de SAÍDA puxar a ENTRADA feita por outra empresa.
//
// Publicar com verificação de JWT LIGADA (padrão):
//   supabase functions deploy ler-laudo --project-ref xzpgufkdhtsyfiljvosi
//
// Pedido (POST, JSON): {pdfBase64?: string, texto?: string, nomeArquivo?: string}
//   — um dos dois: pdfBase64 (PDF inteiro, até ~20 MB em base64) ou texto.
// Resposta 200: {id: string|null, salvo: boolean, laudo: {...}, modelo}
//   — id/salvo: com o JWT de um usuário logado, a leitura é gravada em
//     public.app_laudos_lidos (RLS: cada um insere/lê as suas; gestor lê todas).
//     Com a chave anon, só devolve a leitura. O PDF nunca é guardado.
// Erro: {"erro": "mensagem em pt-BR"} com status 4xx/5xx. 422 com codigo "laudo_terceiros": PDF fora do layout padrão da
//   Renova, com a montagem por IA desligada (rv_ajustes.laudo_terceiros_ia).
//
// Quem pode: vistoriador ou gestor da Renova logado (app_pode_baixar() com o JWT de quem chamou — conta de
// imobiliária recebe 403). Teto diário por pessoa: rv_ia_contar_uso_rota(email, 'ler_laudo', 40) (muda em
// rv_ajustes.ia_limite_dia_ler_laudo); acima dele 429. Se o banco não responder, deixa passar (o orçamento geral
// da IA continua valendo).
//
// Chama a Messages API da Anthropic direto com fetch (sem SDK), como descrever-item. Modelo: rota ler_laudo de
// rv_ajustes.ia_modelos (Sonnet no econômico); custo gravado em rv_ia_custos (origem "app").
//
// O núcleo (prompt, esquema, validação, chamada à IA, normalização) fica em
// ../_compartilhado/laudo.ts, o mesmo da API pública nova-api (que não grava nada).
// Publicar junto com a pasta _compartilhado.

import { chaveIa, ehFalha } from "../_compartilhado/anthropic.ts";
import { executarLeitura, type Laudo, validarEntradaLaudo } from "../_compartilhado/laudo.ts";
import { lerPdfPadrao, montaTerceirosComIa } from "../_compartilhado/leitor_pdf.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function responder(status: number, corpo: unknown): Response {
  return new Response(JSON.stringify(corpo), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" },
  });
}
const erro = (status: number, mensagem: string) => responder(status, { erro: mensagem });

/** Token do usuário logado (role "authenticated"), ou null se veio a chave anon.
 * A assinatura já foi conferida pelo gateway (verify_jwt), aqui só se lê o papel. */
function tokenDeUsuario(req: Request): string | null {
  const auth = req.headers.get("authorization") ?? "";
  const token = auth.replace(/^Bearer\s+/i, "").trim();
  const partes = token.split(".");
  if (partes.length !== 3) return null;
  try {
    const b64 = partes[1].replace(/-/g, "+").replace(/_/g, "/");
    const carga = JSON.parse(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)));
    return carga?.role === "authenticated" && typeof carga.sub === "string" ? token : null;
  } catch {
    return null;
  }
}

/** Grava a leitura com o JWT do usuário (RLS decide). Devolve o id ou null. */
async function salvar(token: string, nomeArquivo: string, laudo: Laudo): Promise<string | null> {
  const url = Deno.env.get("SUPABASE_URL");
  const anon = Deno.env.get("SUPABASE_ANON_KEY");
  if (!url || !anon) return null;
  try {
    const r = await fetch(`${url}/rest/v1/app_laudos_lidos?select=id`, {
      method: "POST",
      headers: {
        apikey: anon,
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
        Prefer: "return=representation",
      },
      body: JSON.stringify({
        nome_arquivo: nomeArquivo,
        tipo: laudo.tipo,
        endereco: laudo.endereco,
        codigo_imovel: laudo.codigoImovel,
        data_laudo: laudo.data,
        dados: laudo,
        confianca: laudo.confianca,
      }),
    });
    if (!r.ok) {
      console.error("ler-laudo: falha ao gravar", r.status, (await r.text().catch(() => "")).slice(0, 300));
      return null;
    }
    const v = await r.json();
    return Array.isArray(v) && typeof v[0]?.id === "string" ? v[0].id : null;
  } catch (e) {
    console.error("ler-laudo: falha ao gravar", e);
    return null;
  }
}

// IA só para quem entrou no app (vistoriador ou gestor). O gateway do Supabase
// já confere a assinatura do token (verify_jwt); aqui só olhamos o papel.
// Para desligar temporariamente: secret IA_EXIGIR_LOGIN=0.
const EXIGIR_LOGIN = (Deno.env.get("IA_EXIGIR_LOGIN") ?? "1") !== "0";

const LIMITE_PADRAO_DIA = 40;

/** Vistoriador/gestor da Renova (app_pode_baixar com o JWT de quem chamou) e dentro do teto do dia. */
async function conferirUso(req: Request): Promise<Response | null> {
  const url = Deno.env.get("SUPABASE_URL");
  const anon = Deno.env.get("SUPABASE_ANON_KEY");
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const token = tokenDeUsuario(req);
  if (!url || !anon || !servico || !token) return null;
  try {
    const r = await fetch(`${url}/rest/v1/rpc/app_pode_baixar`, {
      method: "POST",
      signal: AbortSignal.timeout(3000),
      headers: { apikey: anon, Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      body: "{}",
    });
    if (r.ok && (await r.json()) === false) {
      return erro(403, "A leitura de laudos é só para a equipe e os vistoriadores da Renova.");
    }
  } catch {
    // banco fora: segue (o orçamento geral continua valendo)
  }
  const email = String(dadosDoToken(token)?.email ?? "").trim().toLowerCase();
  if (!email) return null;
  try {
    const r = await fetch(`${url}/rest/v1/rpc/rv_ia_contar_uso_rota`, {
      method: "POST",
      signal: AbortSignal.timeout(3000),
      headers: { apikey: servico, Authorization: `Bearer ${servico}`, "Content-Type": "application/json" },
      body: JSON.stringify({ p_email: email, p_rota: "ler_laudo", p_padrao: LIMITE_PADRAO_DIA }),
    });
    if (!r.ok) return null;
    const j = await r.json();
    if (j?.ok === false) {
      return erro(429, `Limite diário de leitura de laudos atingido para este usuário (${j?.limite ?? LIMITE_PADRAO_DIA}). ` +
        "Tente amanhã ou peça ao escritório para aumentar o limite.");
    }
  } catch {
    // idem
  }
  return null;
}

function dadosDoToken(token: string): Record<string, unknown> | null {
  const partes = token.split(".");
  if (partes.length !== 3) return null;
  try {
    const b64 = partes[1].replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)));
  } catch {
    return null;
  }
}

function usuarioLogado(req: Request): boolean {
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  const partes = token.split(".");
  if (partes.length !== 3) return false;
  try {
    const b64 = partes[1].replace(/-/g, "+").replace(/_/g, "/");
    const dados = JSON.parse(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)));
    return dados?.role === "authenticated";
  } catch {
    return false;
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return erro(405, "Use POST.");
  if (EXIGIR_LOGIN && !usuarioLogado(req)) {
    return erro(401, "Entre com seu usuário no app para usar a IA (Perfil → Entrar).");
  }
  if (EXIGIR_LOGIN) {
    const barrado = await conferirUso(req);
    if (barrado) return barrado;
  }

  let corpo: Record<string, unknown>;
  try {
    const c = await req.json();
    if (!c || typeof c !== "object" || Array.isArray(c)) return erro(400, "Corpo da requisição inválido.");
    corpo = c;
  } catch {
    return erro(400, "Corpo da requisição não é um JSON válido (ou o arquivo é grande demais).");
  }

  const entrada = validarEntradaLaudo(corpo);
  if (ehFalha(entrada)) return erro(entrada.status, entrada.mensagem);

  // Laudo no layout padrão da Renova (qualquer imobiliária na capa): leitor fixo, sem IA e sem custo.
  const padrao = entrada.pdf ? await lerPdfPadrao(Uint8Array.from(atob(entrada.pdf), (c) => c.charCodeAt(0))) : null;
  let r: { laudo: Laudo; modelo: string };
  if (padrao?.ok) r = { laudo: padrao.laudo, modelo: "leitor-padrao" };
  else {
    if (padrao && !padrao.reconhecido && !(await montaTerceirosComIa())) {
      return responder(422, { codigo: "laudo_terceiros", erro: "Este PDF é de terceiros: a montagem automática está desligada. Abra o PDF para consultar e monte os ambientes no app." });
    }
    if (padrao) console.log("ler-laudo: leitura por IA:", padrao.motivo);
    const chave = await chaveIa();
    if (!chave) return erro(500, "Servidor sem a chave da IA. Cadastre ANTHROPIC_API_KEY nos Secrets ou no Vault do Supabase.");
    const lida = await executarLeitura(chave, entrada);
    if (ehFalha(lida)) return erro(lida.status, lida.mensagem);
    r = lida;
  }

  const token = tokenDeUsuario(req);
  const id = token ? await salvar(token, entrada.nomeArquivo, r.laudo) : null;

  return responder(200, {
    id,
    salvo: id !== null,
    laudo: r.laudo,
    modelo: r.modelo,
  });
});
