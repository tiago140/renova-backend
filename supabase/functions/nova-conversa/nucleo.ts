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

/** Insere uma linha com o token da PRÓPRIA pessoa (o mesmo insert que a tela faz; as regras do banco decidem). */
export async function inserir(token: string, tabela: string, linha: Record<string, unknown>, campos = ""): Promise<{ ok: boolean; dado: unknown; msg: string }> {
  try {
    const r = await fetch(`${URL_BANCO}/rest/v1/${tabela}${campos ? `?select=${campos}` : ""}`, { method: "POST", signal: AbortSignal.timeout(10000), headers: { apikey: pub(), Authorization: `Bearer ${token}`, "Content-Type": "application/json", Prefer: campos ? "return=representation" : "return=minimal" }, body: JSON.stringify(linha) });
    const j = campos ? await r.json().catch(() => null) : null;
    if (!r.ok) { const e = campos ? j : await r.json().catch(() => null); return { ok: false, dado: null, msg: String((e as { message?: string } | null)?.message ?? "O sistema não aceitou.") }; }
    return { ok: true, dado: Array.isArray(j) ? j[0] : j, msg: "" };
  } catch {
    return { ok: false, dado: null, msg: "O sistema demorou para responder. Confira na tela antes de tentar de novo." };
  }
}

/** Chama outra Edge Function do sistema com o token da pessoa (o mesmo caminho que a tela usa, ex.: devolucao). */
export async function chamarFuncao(token: string, nome: string, corpo: Record<string, unknown>, ms = 30000): Promise<{ ok: boolean; dado: Record<string, unknown> | null; msg: string }> {
  try {
    const r = await fetch(`${URL_BANCO}/functions/v1/${nome}`, { method: "POST", signal: AbortSignal.timeout(ms), headers: { apikey: pub(), Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: JSON.stringify(corpo) });
    const j = (await r.json().catch(() => null)) as Record<string, unknown> | null;
    const ok = r.ok && j?.ok !== false;
    return { ok, dado: j, msg: ok ? "" : String(j?.motivo ?? j?.erro ?? "O sistema não aceitou.") };
  } catch {
    return { ok: false, dado: null, msg: "O sistema demorou para responder. Confira na tela antes de tentar de novo." };
  }
}

/** Link temporário de um arquivo do depósito, pedido com o token da pessoa (o banco decide se ela pode ver). */
export async function urlAssinada(token: string, bucket: string, caminho: string, segundos: number): Promise<string | null> {
  try {
    const r = await fetch(`${URL_BANCO}/storage/v1/object/sign/${bucket}/${caminho.split("/").map(encodeURIComponent).join("/")}`, { method: "POST", signal: AbortSignal.timeout(6000), headers: { apikey: pub(), Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: JSON.stringify({ expiresIn: segundos }) });
    if (!r.ok) return null;
    const j = (await r.json().catch(() => null)) as { signedURL?: string } | null;
    return j?.signedURL ? `${URL_BANCO}/storage/v1${j.signedURL}` : null;
  } catch {
    return null;
  }
}

/** CPF com dígitos verificadores (o mesmo teste da tela). */
export function cpfValido(v: string): boolean {
  const c = String(v ?? "").replace(/\D/g, "");
  if (c.length !== 11 || /^(\d)\1{10}$/.test(c)) return false;
  const dv = (n: number) => { let s = 0; for (let i = 0; i < n; i++) s += Number(c[i]) * (n + 1 - i); const r = (s * 10) % 11; return r === 10 ? 0 : r; };
  return dv(9) === Number(c[9]) && dv(10) === Number(c[10]);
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
  arquivos?: { rotulo: string; url: string }[]; // PDF e outros arquivos com link temporário
}

/** Garantia locatícia no código que o banco aceita (rv_garantia_codigo). "" = não informada; null = não reconhecida. */
export function garantiaCodigo(t: unknown): string | null {
  const v = semAcento(String(t ?? ""));
  if (!v) return "";
  const CODIGOS = ["fianca", "caucao", "fiador", "titulo", "credaluga", "loft", "credpago", "garantidora", "sem"];
  if (CODIGOS.includes(v)) return v;
  if (/^sem\b|nenhuma|sem garantia/.test(v)) return "sem";
  if (/credaluga/.test(v)) return "credaluga";
  if (/credpago/.test(v)) return "credpago";
  if (/\bloft\b/.test(v)) return "loft";
  if (/fiador/.test(v)) return "fiador";
  if (/titulo|capitaliza/.test(v)) return "titulo";
  if (/caucao|deposito/.test(v)) return "caucao";
  if (/fianca|seguro/.test(v)) return "fianca";
  if (/garantidora/.test(v)) return "garantidora";
  return null;
}

/** Horário no formato que o banco aceita (rv_inicio_agendamento): acompanhada (e toda SAÍDA) = HH:MM; não acompanhada =
 *  período "manha" ou "tarde". Entende "manhã", "de manhã", "tarde", "9h", "14:30" (antes do meio-dia = manhã). */
export function horarioAgendamento(tipo: string, acompanhadaPedida: unknown, horaPedida: unknown): { hora?: string; acompanhada: boolean; rotulo?: string; erro?: string } {
  const acompanhada = String(tipo).toUpperCase() === "SAIDA" || acompanhadaPedida === true || /^(sim|true|acompanhada)$/i.test(String(acompanhadaPedida ?? ""));
  const h = semAcento(String(horaPedida ?? ""));
  const m = h.match(/^(\d{1,2})(?::|h)?(\d{2})?\s*h?$/);
  const hhmm = m ? `${m[1].padStart(2, "0")}:${m[2] ?? "00"}` : "";
  if (acompanhada) {
    if (!hhmm || Number(hhmm.slice(0, 2)) > 23) return { acompanhada, erro: `${String(tipo).toUpperCase() === "SAIDA" ? "Vistoria de saída é sempre acompanhada" : "Vistoria acompanhada"}: falta o horário exato (HH:MM, de 15 em 15 minutos, das 08:00 às 16:00).` };
    return { acompanhada, hora: hhmm, rotulo: `às ${hhmm}` };
  }
  if (/manh/.test(h)) return { acompanhada, hora: "manha", rotulo: "no período da manhã" };
  if (/tard/.test(h)) return { acompanhada, hora: "tarde", rotulo: "no período da tarde" };
  if (hhmm) return Number(hhmm.slice(0, 2)) < 12 ? { acompanhada, hora: "manha", rotulo: "no período da manhã" } : { acompanhada, hora: "tarde", rotulo: "no período da tarde" };
  return { acompanhada, erro: "Vistoria não acompanhada é por período: falta dizer se é de manhã (9:00 às 11:30) ou à tarde (13:00 às 16:00)." };
}

/** Se o texto tiver um código de vistoria (REVIST-2026-00489, ENT-..., RV-...), devolve os ids das vistorias com esse código
 *  (pela revisão e pelo agendamento), com o login da pessoa. Sem código no texto: null (a busca segue pelo endereço). */
export async function vistoriasPorCodigo(token: string, texto: string): Promise<string[] | null> {
  const m = String(texto ?? "").toUpperCase().match(/\b[A-Z]{2,8}-\d{4}-\d{3,6}\b/);
  if (!m) return null;
  const cod = encodeURIComponent(m[0]);
  const ids = new Set<string>();
  for (const r of (await consultar(token, `rv_revisoes?select=vistoria_id&codigo_rv=eq.${cod}&limit=5`)) as { vistoria_id: string }[]) ids.add(r.vistoria_id);
  const ag = (await consultar(token, `portal_agenda?select=id&codigo_rv=eq.${cod}&limit=5`)) as { id: string }[];
  if (ag.length) for (const v of (await consultar(token, `app_vistorias?select=id&agenda_id=in.(${ag.map((a) => `"${a.id}"`).join(",")})&limit=10`)) as { id: string }[]) ids.add(v.id);
  return [...ids];
}

/** Consulta por lista de ids em lotes de 100 (lista longa estoura o endereço ou o tempo). Um lote que falhar não derruba
 *  os outros: `falhou` avisa que a resposta pode estar incompleta. */
export async function consultarPorIds(token: string, tabela: string, select: string, campo: string, ids: string[], extra = "", aspas = true): Promise<{ linhas: Record<string, unknown>[]; falhou: boolean }> {
  const linhas: Record<string, unknown>[] = [];
  let falhou = false;
  const unicos = [...new Set(ids.filter(Boolean))];
  for (let i = 0; i < unicos.length; i += 100) {
    const lista = unicos.slice(i, i + 100).map((x) => aspas ? `"${x}"` : x).join(",");
    try {
      linhas.push(...((await consultar(token, `${tabela}?select=${select}&${campo}=in.(${lista})${extra ? "&" + extra : ""}&limit=1000`)) as Record<string, unknown>[]));
    } catch {
      falhou = true;
    }
  }
  return { linhas, falhou };
}
