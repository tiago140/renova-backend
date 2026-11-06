// Cliente da API de um parceiro (contrato padrão: docs/openapi_parceiros.yaml). Um conjunto de segredos por
// parceiro, nas variáveis da função (nunca no código). Para o parceiro "guess":
//   PARCEIRO_GUESS_API_URL        ex.: https://api.guesstecnologia.com.br/renova/
//   PARCEIRO_GUESS_TOKEN_URL      OAuth 2.0 client credentials (deixe vazio se for chave fixa)
//   PARCEIRO_GUESS_CLIENT_ID / PARCEIRO_GUESS_CLIENT_SECRET
//   PARCEIRO_GUESS_API_KEY        (alternativa ao OAuth: chave fixa enviada como Bearer)
//   PARCEIRO_GUESS_WEBHOOK_SEGREDO (confere a assinatura dos avisos que o parceiro manda para a Renova)
// Token com cache, novas tentativas em 429/5xx e tempo-limite por chamada.
import type { FotosExt, LaudoExt, ListaExt } from "./tipos.ts";

export const varDe = (parceiro: string, nome: string) => Deno.env.get(`PARCEIRO_${parceiro.toUpperCase()}_${nome}`) ?? "";

/** O parceiro tem o mínimo configurado para a Renova chamar a API dele? */
export const configurado = (p: string) => !!varDe(p, "API_URL") && (!!varDe(p, "API_KEY") || (!!varDe(p, "TOKEN_URL") && !!varDe(p, "CLIENT_ID")));

const tokens = new Map<string, { valor: string; expira: number }>();

async function token(p: string): Promise<string> {
  const chave = varDe(p, "API_KEY");
  if (chave && !varDe(p, "TOKEN_URL")) return chave;
  const c = tokens.get(p);
  if (c && c.expira > Date.now() + 60_000) return c.valor;
  const r = await fetch(varDe(p, "TOKEN_URL"), {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "client_credentials", client_id: varDe(p, "CLIENT_ID"), client_secret: varDe(p, "CLIENT_SECRET") }),
    signal: AbortSignal.timeout(20_000),
  });
  if (!r.ok) throw new Error(`${p}_token_${r.status}`);
  const j = await r.json() as { access_token: string; expires_in?: number };
  tokens.set(p, { valor: j.access_token, expira: Date.now() + (j.expires_in ?? 3600) * 1000 });
  return j.access_token;
}

const espera = (ms: number) => new Promise((ok) => setTimeout(ok, ms));

/** GET na API do parceiro com até 4 tentativas (429 respeita Retry-After; 5xx espera 2, 4, 8 s). */
export async function obter<T>(p: string, caminho: string, consulta: Record<string, string | undefined> = {}): Promise<T> {
  const url = new URL(caminho.replace(/^\//, ""), varDe(p, "API_URL").replace(/\/?$/, "/"));
  if (url.protocol !== "https:") throw new Error(`${p}: API_URL precisa ser https`);
  for (const [k, v] of Object.entries(consulta)) if (v !== undefined && v !== "") url.searchParams.set(k, v);
  let ultimo = "";
  for (let tentativa = 0; tentativa < 4; tentativa++) {
    const r = await fetch(url, {
      headers: { Authorization: `Bearer ${await token(p)}`, Accept: "application/json", "User-Agent": "RenovaVistorias-Integracao/1.0" },
      signal: AbortSignal.timeout(30_000),
    });
    if (r.ok) return await r.json() as T;
    ultimo = `${r.status} ${(await r.text()).slice(0, 300)}`;
    if (r.status === 401) tokens.delete(p); // token vencido: pega outro
    if (r.status === 429) {
      await espera(Math.min(60, Number(r.headers.get("Retry-After") ?? "5")) * 1000);
      continue;
    }
    if (r.status >= 500 || r.status === 401) {
      await espera(2000 * 2 ** tentativa);
      continue;
    }
    break; // 4xx de regra: não adianta repetir
  }
  throw new Error(`${p} ${caminho}: ${ultimo}`);
}

export const listarVistorias = (p: string, filtros: Record<string, string | undefined>) =>
  obter<ListaExt>(p, "v1/vistorias", { limite: "200", ...filtros });
export const lerLaudo = (p: string, id: string) => obter<LaudoExt>(p, `v1/vistorias/${encodeURIComponent(id)}`);
export const lerFotos = (p: string, id: string) => obter<FotosExt>(p, `v1/vistorias/${encodeURIComponent(id)}/fotos`);

/** Baixa a original pelo link assinado (sem o token: o link já autoriza). Só https. */
export async function baixarOriginal(url: string): Promise<Uint8Array<ArrayBuffer>> {
  if (!/^https:\/\//i.test(url)) throw new Error("foto_url_nao_https");
  for (let tentativa = 0; tentativa < 3; tentativa++) {
    const r = await fetch(url, { signal: AbortSignal.timeout(60_000) });
    if (r.ok) return new Uint8Array(await r.arrayBuffer());
    if (r.status < 500 && r.status !== 429) throw new Error(`foto_${r.status}`);
    await espera(2000 * 2 ** tentativa);
  }
  throw new Error("foto_indisponivel");
}
