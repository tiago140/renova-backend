// API pública da Nova (copiloto de IA da Renova) — documentação: docs/API_NOVA.md e docs/openapi_nova.yaml.
//
// Base: https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/nova-api/v1
//   GET  /v1/saude          estado da API (sem chave; com chave, confere a chave)
//   GET  /v1/conhecimento   padrão Renova em JSON (termos, fichas, componentes, classificação, frases-modelo, reparos)
//   POST /v1/descrever      escreve a DESCRIÇÃO de um item a partir das fotos e campos
//   POST /v1/corrigir       revisa o texto do vistoriador no padrão Renova, sem inventar nem tirar fatos
//   POST /v1/comparar       compara saída × entrada e classifica cada divergência (Lei 8.245/91)
//   POST /v1/ler-laudo      transcreve um laudo em PDF (base64 ou URL) ou texto para JSON
//
// Autenticação: `Authorization: Bearer nova_...` (chave criada pelo gestor no painel, Ajustes → API da Nova).
// O banco guarda só o SHA-256 da chave (public.rv_api_chaves); aqui a chave é conferida por
// rv_api_autenticar (escopo, revogação, limite por dia e por minuto) e cada chamada autenticada é
// registrada em rv_api_uso — SÓ metadados (rota, status, tempo, tokens). Nas rotas de IA a conferência é
// rv_api_autenticar_v2, que conta e já RESERVA a chamada de forma atômica (várias chamadas ao mesmo tempo não passam
// do limite); no fim, rv_api_finalizar_uso grava o status real. Demais rotas: rv_api_registrar_uso, como antes.
// URL de foto/PDF: só https pública, e o nome é resolvido (Deno.resolveDns) — IP privado, loopback, link-local,
// CGNAT ou multicast é recusado antes de baixar.
// Textos, fotos e PDFs dos pedidos não são gravados nem logados.
// Custo: o núcleo escolhe o modelo da rota pela política da IA (rv_ajustes.ia_modo/ia_modelos/ia_orcamento, ver
// _compartilhado/custos.ts) e grava o custo de cada chamada em rv_ia_custos com origem "api" (só metadados).
// O limite por chave e por dia (rv_api_autenticar) continua igual.
//
// Núcleo da IA e conhecimento: o MESMO código de ../_compartilhado (prompts do padrão Renova, validação,
// chamada à IA) e o conhecimento.json não vão no pacote da função (juntos passam do tamanho que o deploy
// aceita de uma vez). tools/publicar_recursos_nova.py empacota nucleo.ts (esbuild) + conhecimento.json,
// grava os dois em public.rv_api_recursos (por SHA-256) e escreve os hashes em recursos.ts. Ao iniciar, a
// função lê os recursos com a chave de serviço, confere o SHA-256 e importa o núcleo. Hash diferente ou
// recurso ausente = 503 recursos_indisponiveis (nunca roda código que não seja o do repositório).
//
// Publicar com verificação de JWT DESLIGADA (a autenticação é a chave de API):
//   python3 tools/publicar_recursos_nova.py   (gera recursos.ts e o SQL; rode o SQL no banco)
//   supabase functions deploy nova-api --no-verify-jwt --project-ref xzpgufkdhtsyfiljvosi
// O conhecimento.json é gerado por tools/gerar_conhecimento_nova.py (rode os dois scripts quando o padrão mudar).

import { RECURSOS } from "./recursos.ts";

const VERSAO_API = "1.0.0";

const CORS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, x-client-info, apikey",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Expose-Headers": "x-requisicao-id, x-limite-dia, x-usados-hoje, retry-after, etag",
  "Access-Control-Max-Age": "86400",
};

/** Falha do núcleo (status + mensagem em pt-BR) e uso de tokens — mesmos formatos de ../_compartilhado/anthropic.ts. */
interface FalhaIa {
  falha: true;
  status: number;
  mensagem: string;
}
interface Uso {
  entrada: number;
  saida: number;
}

/** Núcleo carregado de public.rv_api_recursos (exports de nucleo.ts). Preenchido por carregarRecursos(). */
// deno-lint-ignore no-explicit-any
let N: any = null;
// deno-lint-ignore no-explicit-any
let PACOTE: Record<string, any> = {};
let SECOES: string[] = [];
let assinaturaConhecimento = "";

// Limites (documentados em docs/API_NOVA.md).
const maxFotoBytes = () => Math.floor((N.MAX_FOTO_B64 * 3) / 4); // ~1,1 MB por foto (1,5 MB em base64)
const maxPdfBytes = () => Math.floor((N.MAX_PDF_B64 * 3) / 4); // ~15 MB por PDF
const MAX_CORPO_ITEM = 16 * 1024 * 1024; // corpo JSON das rotas de item (8 fotos em base64 cabem com folga)
const MAX_CORPO_LAUDO = 24 * 1024 * 1024; // corpo JSON do ler-laudo (PDF em base64)
const TIMEOUT_FOTO_MS = 15_000;
const TIMEOUT_PDF_MS = 30_000;

type Rota = "saude" | "conhecimento" | "descrever" | "corrigir" | "comparar" | "ler-laudo";
const METODO: Record<Rota, "GET" | "POST"> = {
  saude: "GET",
  conhecimento: "GET",
  descrever: "POST",
  corrigir: "POST",
  comparar: "POST",
  "ler-laudo": "POST",
};

// ------------------------------------------------------------------ respostas

class ErroApi extends Error {
  constructor(public status: number, public codigo: string, mensagem: string, public cabecalhos: Record<string, string> = {}) {
    super(mensagem);
  }
}

const CODIGO_POR_STATUS: Record<number, string> = {
  400: "pedido_invalido",
  413: "grande_demais",
  500: "erro_interno",
  502: "ia_falhou",
  503: "ia_ocupada",
  504: "tempo_esgotado",
};

const deFalha = (f: FalhaIa) => new ErroApi(f.status, CODIGO_POR_STATUS[f.status] ?? "erro_interno", f.mensagem);

function json(status: number, corpo: unknown, extra: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(corpo), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store", ...extra },
  });
}

function respostaErro(e: ErroApi, requisicaoId: string): Response {
  return json(e.status, { erro: { codigo: e.codigo, mensagem: e.message } }, { "x-requisicao-id": requisicaoId, ...e.cabecalhos });
}

// ------------------------------------------------------------------ banco (service role)

async function rpc(nome: string, args: Record<string, unknown>): Promise<unknown> {
  const url = Deno.env.get("SUPABASE_URL");
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !servico) throw new ErroApi(500, "erro_interno", "Servidor sem configuração do banco.");
  const r = await fetch(`${url}/rest/v1/rpc/${nome}`, {
    method: "POST",
    headers: { apikey: servico, Authorization: `Bearer ${servico}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  if (!r.ok) {
    console.error("nova-api: rpc", nome, r.status, (await r.text().catch(() => "")).slice(0, 300));
    throw new ErroApi(500, "erro_interno", "Falha ao consultar o servidor. Tente de novo.");
  }
  const t = await r.text();
  return t ? JSON.parse(t) : null; // função void: corpo vazio
}

async function sha256Hex(texto: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(texto));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

interface Chave {
  id: string;
  /** Reserva da chamada em rv_api_uso (rotas de IA); finalizada no fim com o status real. */
  usoId: number | null;
  nome: string;
  limiteDia: number;
  usadosHoje: number;
  escopos: string[];
}

/** Segundos até a meia-noite de Brasília (UTC−3, sem horário de verão desde 2019). */
function segundosAteMeiaNoiteBrasilia(): number {
  const agora = Date.now();
  const brt = new Date(agora - 3 * 3600_000);
  const meiaNoite = Date.UTC(brt.getUTCFullYear(), brt.getUTCMonth(), brt.getUTCDate() + 1) + 3 * 3600_000;
  return Math.max(1, Math.ceil((meiaNoite - agora) / 1000));
}

/** Confere a chave do cabeçalho. escopo null = só confere se a chave vale (rota /v1/saude). */
async function autenticar(req: Request, escopo: Rota | null): Promise<{ chave: Chave } | { erro: ErroApi; chaveId?: string }> {
  const auth = req.headers.get("authorization") ?? "";
  const m = auth.match(/^Bearer\s+(\S+)\s*$/i);
  if (!m) {
    return { erro: new ErroApi(401, "chave_ausente", "Envie a chave da API no cabeçalho Authorization: Bearer nova_...", { "WWW-Authenticate": 'Bearer realm="nova-api"' }) };
  }
  const token = m[1];
  if (!/^nova_[A-Za-z0-9_-]{40}$/.test(token)) {
    return { erro: new ErroApi(401, "chave_invalida", "Chave da API inválida.", { "WWW-Authenticate": 'Bearer realm="nova-api", error="invalid_token"' }) };
  }
  const r = (await rpc("rv_api_autenticar_v2", { p_hash: await sha256Hex(token), p_escopo: escopo })) as Record<string, unknown>;
  const chaveId = typeof r?.chave_id === "string" ? r.chave_id : undefined;
  if (r?.ok === true && chaveId) {
    return {
      chave: {
        id: chaveId,
        usoId: Number.isInteger(Number(r.uso_id)) && r.uso_id !== null ? Number(r.uso_id) : null,
        nome: String(r.nome ?? ""),
        limiteDia: Number(r.limite_dia) || 0,
        usadosHoje: Number(r.usados_hoje) || 0,
        escopos: Array.isArray(r.escopos) ? r.escopos.map(String) : [],
      },
    };
  }
  switch (r?.codigo) {
    case "chave_revogada":
      return { chaveId, erro: new ErroApi(401, "chave_revogada", "Esta chave foi revogada. Peça uma nova ao gestor da Renova.", { "WWW-Authenticate": 'Bearer realm="nova-api", error="invalid_token"' }) };
    case "escopo_negado":
      return { chaveId, erro: new ErroApi(403, "escopo_negado", `Esta chave não tem permissão para /v1/${escopo}.`) };
    case "limite_diario":
      return {
        chaveId,
        erro: new ErroApi(429, "limite_diario", `Limite diário da chave atingido (${r.limite_dia} chamadas de IA por dia). Ele renova à meia-noite (horário de Brasília).`, {
          "Retry-After": String(segundosAteMeiaNoiteBrasilia()),
        }),
      };
    case "limite_minuto":
      return { chaveId, erro: new ErroApi(429, "limite_minuto", `Muitas chamadas seguidas (máx. ${r.por_minuto} por minuto). Aguarde um pouco.`, { "Retry-After": "60" }) };
    default:
      return { erro: new ErroApi(401, "chave_invalida", "Chave da API inválida.", { "WWW-Authenticate": 'Bearer realm="nova-api", error="invalid_token"' }) };
  }
}

async function registrarUso(chaveId: string, rota: string, status: number, ms: number, uso?: Uso, usoId?: number | null) {
  try {
    if (usoId != null) {
      await rpc("rv_api_finalizar_uso", {
        p_uso_id: usoId, p_status: status, p_ms: Math.round(ms),
        p_tokens_entrada: uso ? uso.entrada : null, p_tokens_saida: uso ? uso.saida : null,
      });
      return;
    }
    await rpc("rv_api_registrar_uso", {
      p_chave_id: chaveId,
      p_rota: rota,
      p_status: status,
      p_ms: Math.round(ms),
      p_tokens_entrada: uso ? uso.entrada : null,
      p_tokens_saida: uso ? uso.saida : null,
    });
  } catch (e) {
    console.error("nova-api: falha ao registrar uso", e instanceof Error ? e.message : e);
  }
}

// ------------------------------------------------------------------ corpo, fotos e URLs

async function lerCorpo(req: Request, max: number): Promise<Record<string, unknown>> {
  const tipo = (req.headers.get("content-type") ?? "").toLowerCase();
  if (!tipo.includes("application/json")) {
    throw new ErroApi(400, "json_invalido", "Envie o corpo em JSON (Content-Type: application/json).");
  }
  const declarado = Number(req.headers.get("content-length") ?? "0");
  if (declarado > max) throw new ErroApi(413, "grande_demais", `Corpo grande demais (máx. ${Math.round(max / 1048576)} MB).`);
  if (!req.body) throw new ErroApi(400, "json_invalido", "Corpo vazio.");
  const leitor = req.body.getReader();
  const partes: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await leitor.read();
    if (done) break;
    total += value.length;
    if (total > max) {
      await leitor.cancel().catch(() => {});
      throw new ErroApi(413, "grande_demais", `Corpo grande demais (máx. ${Math.round(max / 1048576)} MB).`);
    }
    partes.push(value);
  }
  const bytes = new Uint8Array(total);
  let p = 0;
  for (const parte of partes) {
    bytes.set(parte, p);
    p += parte.length;
  }
  let v: unknown;
  try {
    v = JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    throw new ErroApi(400, "json_invalido", "O corpo não é um JSON válido.");
  }
  if (!v || typeof v !== "object" || Array.isArray(v)) throw new ErroApi(400, "json_invalido", "O corpo deve ser um objeto JSON.");
  return v as Record<string, unknown>;
}

function paraBase64(bytes: Uint8Array): string {
  let s = "";
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

/** IPv4 de rede privada, loopback, link-local, CGNAT, "esta rede", multicast/reservado. */
function ipv4Proibido(ip: string): boolean {
  const m = ip.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (!m) return true;
  const [a, b] = [Number(m[1]), Number(m[2])];
  return a === 0 || a === 10 || a === 127 || a >= 224 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127) || (a === 192 && b === 0) || (a === 198 && (b === 18 || b === 19));
}

/** IPv6 loopback, não especificado, ULA (fc00::/7), link-local (fe80::/10), multicast ou IPv4 mapeado proibido. */
function ipv6Proibido(ip: string): boolean {
  const h = ip.toLowerCase().replace(/^\[|\]$/g, "");
  if (h === "::1" || h === "::") return true;
  const mapeado = h.match(/^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/);
  if (mapeado) return ipv4Proibido(mapeado[1]);
  return /^(fc|fd|fe[89ab]|ff)/.test(h);
}

/** O nome resolve só para endereços públicos? (Deno.resolveDns; sem resolução = recusa.) */
async function resolveParaPublico(host: string): Promise<boolean> {
  // deno-lint-ignore no-explicit-any
  const resolver = (Deno as any).resolveDns as ((h: string, t: "A" | "AAAA") => Promise<string[]>) | undefined;
  if (typeof resolver !== "function") {
    console.error("nova-api: Deno.resolveDns indisponível; só a checagem do nome vale");
    return true;
  }
  const falhas: string[] = [];
  const consulta = (t: "A" | "AAAA") => resolver(host, t).catch((e: unknown) => {
    falhas.push(e instanceof Error ? e.name : String(e));
    return [] as string[];
  });
  const [v4, v6] = await Promise.all([consulta("A"), consulta("AAAA")]);
  if (!v4.length && !v6.length) {
    // Nome inexistente → recusa. O ambiente não deixa resolver (permissão/sem suporte) → não bloqueia por isso.
    if (falhas.length === 2 && falhas.every((n) => /Permission|NotSupported|NotCapable/i.test(n))) {
      console.error("nova-api: resolveDns sem permissão no ambiente; só a checagem do nome vale", falhas.join(","));
      return true;
    }
    return false;
  }
  return !v4.some(ipv4Proibido) && !v6.some(ipv6Proibido);
}

/** urlSegura + o nome precisa resolver para IP público (evita SSRF por DNS apontando para a rede interna). */
async function urlSeguraResolvida(texto: string): Promise<URL | null> {
  const u = urlSegura(texto);
  if (!u) return null;
  return (await resolveParaPublico(u.hostname)) ? u : null;
}

/** Só URL https pública (sem IP privado, localhost, usuário/senha ou porta fora da 443). */
function urlSegura(texto: string): URL | null {
  let u: URL;
  try {
    u = new URL(texto);
  } catch {
    return null;
  }
  if (u.protocol !== "https:" || u.username || u.password || (u.port && u.port !== "443")) return null;
  const h = u.hostname.toLowerCase();
  if (!h.includes(".") || h.includes(":") || h.startsWith("[")) return null; // sem IPv6 literal nem nome interno
  if (/(^|\.)(localhost|local|internal|intranet|lan|home|corp)$/.test(h)) return null;
  const ip = h.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (ip) {
    const [a, b] = [Number(ip[1]), Number(ip[2])];
    if (a === 0 || a === 10 || a === 127 || a >= 224 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
        (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127)) return null;
  }
  return u;
}

/** Baixa um arquivo de URL https pública com limite de tamanho e tempo (segue até 3 redirecionamentos seguros). */
async function baixar(texto: string, maxBytes: number, timeoutMs: number, rotulo: string): Promise<Uint8Array> {
  let url = await urlSeguraResolvida(texto);
  if (!url) throw new ErroApi(400, "url_invalida", `${rotulo}: use uma URL https pública.`);
  const controle = new AbortController();
  const relogio = setTimeout(() => controle.abort(), timeoutMs);
  try {
    for (let salto = 0; salto <= 3; salto++) {
      let r: Response;
      try {
        r = await fetch(url, { redirect: "manual", signal: controle.signal, headers: { "User-Agent": "Renova-Nova-API/1" } });
      } catch {
        throw new ErroApi(400, "url_inacessivel", `${rotulo}: não foi possível baixar a URL (tempo esgotado ou servidor fora do ar).`);
      }
      if (r.status >= 300 && r.status < 400 && r.headers.get("location")) {
        await r.body?.cancel().catch(() => {});
        const prox = await urlSeguraResolvida(new URL(r.headers.get("location")!, url).toString());
        if (!prox) throw new ErroApi(400, "url_invalida", `${rotulo}: a URL redireciona para um endereço não permitido.`);
        url = prox;
        continue;
      }
      if (!r.ok || !r.body) {
        await r.body?.cancel().catch(() => {});
        throw new ErroApi(400, "url_inacessivel", `${rotulo}: a URL respondeu ${r.status}.`);
      }
      if (Number(r.headers.get("content-length") ?? "0") > maxBytes) {
        await r.body.cancel().catch(() => {});
        throw new ErroApi(413, "grande_demais", `${rotulo}: arquivo grande demais (máx. ${(maxBytes / 1048576).toFixed(1).replace(".", ",")} MB).`);
      }
      const leitor = r.body.getReader();
      const partes: Uint8Array[] = [];
      let total = 0;
      for (;;) {
        const { done, value } = await leitor.read();
        if (done) break;
        total += value.length;
        if (total > maxBytes) {
          await leitor.cancel().catch(() => {});
          throw new ErroApi(413, "grande_demais", `${rotulo}: arquivo grande demais (máx. ${(maxBytes / 1048576).toFixed(1).replace(".", ",")} MB).`);
        }
        partes.push(value);
      }
      const bytes = new Uint8Array(total);
      let p = 0;
      for (const parte of partes) {
        bytes.set(parte, p);
        p += parte.length;
      }
      return bytes;
    }
    throw new ErroApi(400, "url_inacessivel", `${rotulo}: redirecionamentos demais.`);
  } catch (e) {
    if (e instanceof ErroApi) throw e;
    throw new ErroApi(400, "url_inacessivel", `${rotulo}: não foi possível baixar a URL.`);
  } finally {
    clearTimeout(relogio);
  }
}

const ehJpeg = (b: Uint8Array) => b.length > 3 && b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff;

/** Fotos no formato público: "base64" | "https://..." | {base64?, url?, legenda?}. Devolve base64 JPEG + legendas. */
async function lerFotos(v: unknown, max: number, rotulo: string): Promise<{ fotos: string[]; legendas: string[] }> {
  if (v === undefined || v === null) return { fotos: [], legendas: [] };
  if (!Array.isArray(v)) throw new ErroApi(400, "pedido_invalido", `"${rotulo}" deve ser uma lista.`);
  if (v.length > max) throw new ErroApi(400, "pedido_invalido", `Envie no máximo ${max} fotos em "${rotulo}".`);
  const tarefas = v.map(async (f, i): Promise<{ b64: string; legenda: string }> => {
    const nome = `${rotulo}[${i}]`;
    let base64 = "";
    let url = "";
    let legenda = "";
    if (typeof f === "string") {
      if (/^https?:\/\//i.test(f.trim())) url = f.trim();
      else base64 = f;
    } else if (f && typeof f === "object" && !Array.isArray(f)) {
      const o = f as Record<string, unknown>;
      if (typeof o.base64 === "string") base64 = o.base64;
      if (typeof o.url === "string") url = o.url.trim();
      if (typeof o.legenda === "string") legenda = o.legenda.trim().slice(0, N.MAX_LEGENDA);
    }
    if (!!base64 === !!url) throw new ErroApi(400, "foto_invalida", `${nome}: envie "base64" ou "url" (um dos dois).`);
    if (url) {
      const bytes = await baixar(url, maxFotoBytes(), TIMEOUT_FOTO_MS, nome);
      if (!ehJpeg(bytes)) throw new ErroApi(400, "foto_invalida", `${nome}: a URL não devolveu uma foto JPEG.`);
      return { b64: paraBase64(bytes), legenda };
    }
    const limpa = base64.replace(/^data:[^,]*,/, "").replace(/\s+/g, "");
    if (limpa.length > N.MAX_FOTO_B64) throw new ErroApi(413, "grande_demais", `${nome}: foto grande demais (máx. 1,5 MB em base64, ~1,1 MB de JPEG). Reduza para ~1600 px.`);
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(limpa)) throw new ErroApi(400, "foto_invalida", `${nome}: não está em base64 válido.`);
    if (!limpa.startsWith("/9j/")) throw new ErroApi(400, "foto_invalida", `${nome}: envie a foto em JPEG.`);
    return { b64: limpa, legenda };
  });
  const r = await Promise.all(tarefas);
  return { fotos: r.map((x) => x.b64), legendas: r.map((x) => x.legenda) };
}

/** Confere tipo e tamanho dos campos de texto públicos (mensagens com o nome público do campo). */
function textos(o: Record<string, unknown>, campos: Record<string, number>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [campo, max] of Object.entries(campos)) {
    const v = o[campo];
    if (v === undefined || v === null) {
      out[campo] = "";
      continue;
    }
    if (typeof v !== "string") throw new ErroApi(400, "pedido_invalido", `O campo "${campo}" deve ser texto.`);
    if (v.length > max) throw new ErroApi(400, "pedido_invalido", `O campo "${campo}" passou de ${max} caracteres.`);
    out[campo] = v;
  }
  return out;
}

// ------------------------------------------------------------------ rotas de IA

interface ResultadoRota {
  corpo: Record<string, unknown>;
  uso?: Uso;
  modelo?: string;
}

async function precisaChaveIa(): Promise<string> {
  const chave = await N.chaveIa();
  if (!chave) throw new ErroApi(500, "ia_nao_configurada", "O serviço de IA não está configurado no servidor. Avise a Renova.");
  return chave;
}

async function rotaItem(modo: "descrever" | "corrigir", o: Record<string, unknown>): Promise<ResultadoRota> {
  const t = textos(o, { texto: N.MAX_TEXTO, ambiente: 2000, item: 2000, material: 2000, pintura: 2000, cor: 2000, estado: 2000, fichaId: 80, tipoVistoria: 40 });
  if (modo === "corrigir" && !t.texto.trim()) throw new ErroApi(400, "pedido_invalido", 'Envie o "texto" a corrigir.');
  if (modo === "descrever" && (!t.ambiente.trim() || !t.item.trim())) {
    throw new ErroApi(400, "pedido_invalido", 'Informe "ambiente" e "item".');
  }
  const { fotos, legendas } = await lerFotos(o.fotos, N.MAX_FOTOS, "fotos");
  const interno: Record<string, unknown> = {
    modo,
    tipoVistoria: t.tipoVistoria || undefined,
    ambiente: t.ambiente,
    item: t.item,
    material: t.material,
    pintura: t.pintura,
    cor: t.cor,
    estado: t.estado,
    textoAtual: t.texto,
    fichaId: t.fichaId,
    quantidade: o.quantidade,
    ficha: o.ficha,
    camposEsperados: o.camposEsperados,
    fotos,
    legendas,
  };
  const pedido = N.validar(interno);
  if (typeof pedido === "string") throw new ErroApi(400, "pedido_invalido", pedido);
  const r = await N.executarItem(await precisaChaveIa(), pedido, { origem: "api" });
  if (N.ehFalha(r)) throw deFalha(r);
  const c = r.corpo;
  return {
    corpo: {
      tipoVistoria: c.tipoVistoria,
      texto: c.texto,
      alteracoes: c.alteracoes,
      avisos: c.avisos,
      defeitos: c.defeitos,
      contagem: c.contagem,
      citados: c.citados,
    },
    uso: r.uso,
    modelo: String(c.modelo ?? N.MODELO),
  };
}

async function rotaComparar(o: Record<string, unknown>): Promise<ResultadoRota> {
  const t = textos(o, { ambiente: 2000, item: 2000 });
  const lado = (nome: "entrada" | "saida") => {
    const v = o[nome];
    if (v === undefined || v === null) return {} as Record<string, unknown>;
    if (typeof v !== "object" || Array.isArray(v)) throw new ErroApi(400, "pedido_invalido", `"${nome}" deve ser um objeto {texto, fotos}.`);
    return v as Record<string, unknown>;
  };
  const entrada = lado("entrada");
  const saida = lado("saida");
  const te = textos(entrada, { texto: N.MAX_TEXTO });
  const ts = textos(saida, { texto: N.MAX_TEXTO, situacao: 40 });
  const [fe, fs] = await Promise.all([
    lerFotos(entrada.fotos, N.MAX_FOTOS_COMPARAR, "entrada.fotos"),
    lerFotos(saida.fotos, N.MAX_FOTOS_COMPARAR, "saida.fotos"),
  ]);
  const pc = N.validarComparar({
    modo: "comparar",
    ambiente: t.ambiente,
    item: t.item,
    textoEntrada: te.texto,
    textoSaida: ts.texto,
    situacao: ts.situacao,
    fotosEntrada: fe.fotos,
    fotosSaida: fs.fotos,
    legendasEntrada: fe.legendas,
    legendasSaida: fs.legendas,
  });
  if (typeof pc === "string") {
    throw new ErroApi(400, "pedido_invalido", pc.replace('Situação deve ser "igual", "alterado" ou vazia.', 'saida.situacao deve ser "sem_alteracao", "com_alteracao" ou vazia.'));
  }
  const r = await N.executarComparar(await precisaChaveIa(), pc, { origem: "api" });
  if (N.ehFalha(r)) throw deFalha(r);
  return {
    corpo: { texto: r.corpo.texto, pendencias: r.corpo.pendencias, avisos: r.corpo.avisos },
    uso: r.uso,
    modelo: String(r.corpo.modelo ?? N.MODELO),
  };
}

async function rotaLerLaudo(o: Record<string, unknown>): Promise<ResultadoRota> {
  const t = textos(o, { pdfUrl: 2000, nomeArquivo: 300 });
  const fontes = [typeof o.pdfBase64 === "string" && o.pdfBase64 !== "", !!t.pdfUrl, typeof o.texto === "string" && o.texto.trim() !== ""]
    .filter(Boolean).length;
  if (fontes === 0) throw new ErroApi(400, "pedido_invalido", 'Envie o laudo em "pdfBase64", "pdfUrl" ou "texto".');
  if (fontes > 1) throw new ErroApi(400, "pedido_invalido", 'Envie só um de "pdfBase64", "pdfUrl" ou "texto".');
  let pdfBase64 = typeof o.pdfBase64 === "string" ? o.pdfBase64 : "";
  if (t.pdfUrl) {
    const bytes = await baixar(t.pdfUrl, maxPdfBytes(), TIMEOUT_PDF_MS, "pdfUrl");
    if (!(bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 && bytes[3] === 0x46)) {
      throw new ErroApi(400, "pdf_invalido", "pdfUrl: o arquivo baixado não é um PDF.");
    }
    pdfBase64 = paraBase64(bytes);
  }
  const entrada = N.validarEntradaLaudo({ pdfBase64, texto: o.texto, nomeArquivo: t.nomeArquivo });
  if (N.ehFalha(entrada)) {
    const codigo = entrada.status === 413 ? "grande_demais" : /PDF/.test(entrada.mensagem) ? "pdf_invalido" : "pedido_invalido";
    throw new ErroApi(entrada.status, codigo, entrada.mensagem.replace(" (pdfBase64) ou o texto", ' ("pdfBase64", "pdfUrl" ou "texto")'));
  }
  const r = await N.executarLeitura(await precisaChaveIa(), entrada, { origem: "api" });
  if (N.ehFalha(r)) throw deFalha(r);
  return { corpo: { laudo: r.laudo }, uso: r.uso, modelo: r.modelo };
}

// ------------------------------------------------------------------ conhecimento

/** Lê um recurso (todas as partes) com a chave de serviço e confere o SHA-256 de recursos.ts. */
async function lerRecurso(r: { nome: string; sha256: string }): Promise<string> {
  const url = Deno.env.get("SUPABASE_URL");
  const servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !servico) throw new Error("sem SUPABASE_URL/SERVICE_ROLE_KEY");
  const resp = await fetch(
    `${url}/rest/v1/rv_api_recursos?select=parte,conteudo&nome=eq.${encodeURIComponent(r.nome)}&sha256=eq.${r.sha256}&order=parte.asc`,
    { headers: { apikey: servico, Authorization: `Bearer ${servico}`, Accept: "application/json" } },
  );
  if (!resp.ok) throw new Error(`rv_api_recursos ${resp.status}`);
  const linhas = (await resp.json()) as { parte: number; conteudo: string }[];
  const texto = linhas.map((l) => l.conteudo).join("");
  const h = await sha256Hex(texto);
  if (h !== r.sha256) throw new Error(`${r.nome}: SHA-256 não confere (${linhas.length} partes)`);
  return texto;
}

let carregando: Promise<void> | null = null;

/** Carrega núcleo e conhecimento uma vez por instância (tenta de novo se falhar). */
function carregarRecursos(): Promise<void> {
  if (!carregando) {
    carregando = (async () => {
      const [js, json] = await Promise.all([lerRecurso(RECURSOS.nucleo), lerRecurso(RECURSOS.conhecimento)]);
      const modulo = await import(`data:application/javascript;base64,${paraBase64(new TextEncoder().encode(js))}`);
      const pacote = JSON.parse(json);
      PACOTE = pacote;
      SECOES = Object.keys(pacote).filter((k) => !["versao", "atualizado", "fonte", "observacao"].includes(k));
      // Assinatura do pacote publicado (confere com o conhecimento.json do repositório; vai em GET /v1/saude).
      assinaturaConhecimento = await modulo.sha256Curto(JSON.stringify(pacote));
      N = modulo;
    })().catch((e) => {
      carregando = null;
      console.error("nova-api: recursos", e instanceof Error ? e.message : e);
      throw new ErroApi(503, "recursos_indisponiveis", "A API está sendo atualizada. Tente de novo em instantes.", { "Retry-After": "30" });
    });
  }
  return carregando;
}

function rotaConhecimento(req: Request, url: URL, requisicaoId: string): Response {
  const etag = `"${PACOTE.versao}"`;
  const pedidas = (url.searchParams.get("secao") ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  const invalidas = pedidas.filter((s) => !SECOES.includes(s));
  if (invalidas.length) {
    throw new ErroApi(400, "pedido_invalido", `Seção desconhecida: ${invalidas.join(", ")}. Use: ${SECOES.join(", ")}.`);
  }
  const cab = { "x-requisicao-id": requisicaoId, ETag: etag, "Cache-Control": "private, max-age=3600" };
  // O gateway pode comprimir e marcar a ETag como fraca (W/"..."): compara sem o W/.
  const enviada = (req.headers.get("if-none-match") ?? "").split(",").map((x) => x.trim().replace(/^W\//, ""));
  if (enviada.includes(etag) && !pedidas.length) {
    return new Response(null, { status: 304, headers: { ...CORS, ...cab } });
  }
  const corpo: Record<string, unknown> = { versao: PACOTE.versao, atualizado: PACOTE.atualizado, fonte: PACOTE.fonte, observacao: PACOTE.observacao };
  for (const s of pedidas.length ? pedidas : SECOES) corpo[s] = PACOTE[s];
  return json(200, corpo, cab);
}

// ------------------------------------------------------------------ servidor

function rotaDe(caminho: string): Rota | null | "raiz" {
  const m = caminho.match(/^(?:\/functions\/v1)?(?:\/nova-api)?(\/v1)?(?:\/([a-z-]+))?\/?$/);
  if (!m) return null;
  if (!m[2]) return "raiz";
  if (!m[1]) return null;
  return (Object.hasOwn(METODO, m[2]) ? m[2] : null) as Rota | null;
}

Deno.serve(async (req) => {
  const requisicaoId = crypto.randomUUID();
  const inicio = performance.now();
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });

  const url = new URL(req.url);
  const rota = rotaDe(url.pathname);
  if (rota === "raiz" || rota === null) {
    const e = new ErroApi(404, "rota_inexistente", "Rota inexistente. Veja a documentação: rotas em /v1 (ex.: GET /v1/saude).");
    return respostaErro(e, requisicaoId);
  }
  if (req.method !== METODO[rota] && !(req.method === "HEAD" && METODO[rota] === "GET")) {
    const e = new ErroApi(405, "metodo_nao_permitido", `Use ${METODO[rota]} em /v1/${rota}.`, { Allow: `${METODO[rota]}, OPTIONS` });
    return respostaErro(e, requisicaoId);
  }

  let chaveId: string | undefined;
  let usoId: number | null = null;
  let status = 500;
  let uso: Uso | undefined;
  try {
    await carregarRecursos();
    // /v1/saude: sem chave responde o estado; com chave, confere a chave também.
    if (rota === "saude") {
      const corpo: Record<string, unknown> = {
        status: "ok",
        versaoApi: VERSAO_API,
        versaoConhecimento: PACOTE.versao,
        versaoPadrao: `${await N.assinaturaVistoria}.${await N.assinaturaLaudo}.${assinaturaConhecimento}`,
        ia: (await N.chaveIa()) ? "configurada" : "indisponivel",
        hora: new Date().toISOString(),
      };
      if (req.headers.get("authorization")) {
        const a = await autenticar(req, null);
        if ("erro" in a) {
          chaveId = a.chaveId;
          throw a.erro;
        }
        chaveId = a.chave.id;
        corpo.chave = { nome: a.chave.nome, escopos: a.chave.escopos, limiteDia: a.chave.limiteDia };
      }
      status = 200;
      return json(200, corpo, { "x-requisicao-id": requisicaoId });
    }

    const a = await autenticar(req, rota);
    if ("erro" in a) {
      chaveId = a.chaveId;
      throw a.erro;
    }
    chaveId = a.chave.id;
    usoId = a.chave.usoId;

    if (rota === "conhecimento") {
      const r = rotaConhecimento(req, url, requisicaoId);
      status = r.status;
      return r;
    }

    const corpo = await lerCorpo(req, rota === "ler-laudo" ? MAX_CORPO_LAUDO : MAX_CORPO_ITEM);
    const r = rota === "comparar"
      ? await rotaComparar(corpo)
      : rota === "ler-laudo"
      ? await rotaLerLaudo(corpo)
      : await rotaItem(rota, corpo);
    uso = r.uso;
    status = 200;
    const ms = Math.round(performance.now() - inicio);
    return json(200, {
      ...r.corpo,
      meta: {
        requisicaoId,
        rota,
        versaoApi: VERSAO_API,
        modelo: r.modelo ?? N.MODELO,
        ms,
        tokens: uso ? { entrada: uso.entrada, saida: uso.saida } : null,
      },
    }, {
      "x-requisicao-id": requisicaoId,
      "x-limite-dia": String(a.chave.limiteDia),
      "x-usados-hoje": String(a.chave.usadosHoje + 1),
    });
  } catch (e) {
    const erro = e instanceof ErroApi ? e : new ErroApi(500, "erro_interno", "Erro inesperado no servidor. Tente de novo.");
    if (!(e instanceof ErroApi)) console.error("nova-api: erro inesperado", rota, e instanceof Error ? e.message : String(e));
    status = erro.status;
    return respostaErro(erro, requisicaoId);
  } finally {
    // Só metadados: rota, status, tempo e tokens. Nunca o conteúdo.
    if (chaveId) await registrarUso(chaveId, rota, status, performance.now() - inicio, uso, usoId);
  }
});
