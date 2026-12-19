// Peças comuns da NOVA: acesso ao banco com o token da própria pessoa (as regras do banco decidem o que ela vê e grava)
// e gravação das anotações da NOVA com a chave de serviço (só as tabelas rv_nova_*).

export const URL_BANCO = Deno.env.get("SUPABASE_URL") ?? "";
export const SERVICO = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
export const cab = () => ({ apikey: SERVICO, Authorization: `Bearer ${SERVICO}`, "Content-Type": "application/json" });
const pub = () => Deno.env.get("SUPABASE_ANON_KEY") ?? SERVICO;

export const semAcento = (t: string) => t.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().trim();
export const ehUuid = (v: unknown) => typeof v === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v);
/** Texto para usar dentro de filtro do PostgREST (tira o que quebraria o filtro). */
export const termo = (t: string) => encodeURIComponent("*" + String(t).replace(/[*%(),"\\]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80).split(" ").join("*") + "*");

/** Consulta de leitura com o token da PRÓPRIA pessoa. */
export async function consultar(token: string, caminho: string): Promise<unknown[]> {
  const r = await fetch(`${URL_BANCO}/rest/v1/${caminho}`, { signal: AbortSignal.timeout(6000), headers: { apikey: pub(), Authorization: `Bearer ${token}` } });
  if (!r.ok) return [];
  const j = await r.json();
  return Array.isArray(j) ? j : [];
}

/** Chama uma função do banco com o token da pessoa. Devolve o resultado ou a mensagem de recusa do próprio banco. */
export async function chamarRpc(token: string, nome: string, args: Record<string, unknown>, ms = 15000): Promise<{ ok: boolean; dado: unknown; msg: string }> {
  try {
    const r = await fetch(`${URL_BANCO}/rest/v1/rpc/${nome}`, { method: "POST", signal: AbortSignal.timeout(ms), headers: { apikey: pub(), Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: JSON.stringify(args) });
    const j = await r.json().catch(() => null);
    return { ok: r.ok, dado: j, msg: r.ok ? "" : String((j as { message?: string } | null)?.message ?? "O sistema não aceitou.") };
  } catch {
    return { ok: false, dado: null, msg: "O sistema demorou para responder. Confira na tela se a alteração entrou antes de tentar de novo." };
  }
}

/** Grava uma linha nas tabelas rv_nova_* (chave de serviço). */
export async function gravar(tabela: string, linha: Record<string, unknown>): Promise<boolean> {
  try {
    const r = await fetch(`${URL_BANCO}/rest/v1/${tabela}`, { method: "POST", signal: AbortSignal.timeout(4000), headers: { ...cab(), Prefer: "return=minimal" }, body: JSON.stringify(linha) });
    return r.ok;
  } catch {
    return false;
  }
}

/** Tira o que não pode ficar guardado: sequências longas de dígitos (CPF, telefone, CNPJ) e e-mails. */
export const semDadoPessoal = (t: string) => t.replace(/[\w.+-]+@[\w-]+\.[\w.]+/g, "[e-mail]").replace(/\d[\d .\/-]{7,}\d/g, "[número]").replace(/\s+/g, " ").trim();

export interface Quem { email: string; equipe: boolean; nome: string; tela: string }
export interface Proposta {
  texto: string; // o que a IA lê (nunca o usuário diretamente)
  confirmar?: Record<string, unknown>; // vira o botão Confirmar na tela
  abrir?: { rotulo: string; caminho: string }[];
}
