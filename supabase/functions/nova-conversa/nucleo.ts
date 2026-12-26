// Peças comuns da NOVA: acesso ao banco com o token da própria pessoa (as regras do banco decidem o que ela vê e grava)
// e gravação das anotações da NOVA com a chave de serviço (só as tabelas rv_nova_*).

export const URL_BANCO = Deno.env.get("SUPABASE_URL") ?? "";
export const SERVICO = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
export const cab = () => ({ apikey: SERVICO, Authorization: `Bearer ${SERVICO}`, "Content-Type": "application/json" });
export { semAcento, termo, garantiaCodigo, horarioAgendamento } from "./normalizar.ts";
import { caminhosPorIds, codigosDoTexto, combina, horaDe, palavrasBusca, termo as termoBusca } from "./normalizar.ts";
const pub = () => Deno.env.get("SUPABASE_ANON_KEY") ?? SERVICO;

export const ehUuid = (v: unknown) => typeof v === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v);

/** Falhas de consulta por pessoa (token) desde a última vez que foram zeradas: a consulta que falha devolve lista vazia,
 *  e isso NÃO pode virar "não encontrei". Quem monta a resposta confere com falhasDe() e avisa que faltou parte. */
const FALHAS = new Map<string, number>();
export const falhasDe = (token: string) => FALHAS.get(token) ?? 0;
export const zerarFalhas = (token: string) => { FALHAS.delete(token); };

/** Consulta de leitura com o token da PRÓPRIA pessoa. Se o banco demorar ou responder com erro, tenta de novo uma vez;
 *  se falhar de novo, devolve lista vazia e conta a falha (falhasDe). */
export async function consultar(token: string, caminho: string): Promise<unknown[]> {
  for (let tentativa = 0; tentativa < 2; tentativa++) {
    try {
      const r = await fetch(`${URL_BANCO}/rest/v1/${caminho}`, { signal: AbortSignal.timeout(tentativa ? 8000 : 6000), headers: { apikey: pub(), Authorization: `Bearer ${token}` } });
      if (r.ok) { const j = await r.json(); return Array.isArray(j) ? j : []; }
      // 4xx (filtro inválido, sem permissão) não melhora repetindo
      if (r.status < 500) { await r.body?.cancel().catch(() => {}); break; }
      await r.body?.cancel().catch(() => {});
    } catch { /* tempo ou rede: tenta de novo */ }
  }
  FALHAS.set(token, falhasDe(token) + 1);
  return [];
}

/** Chama uma função do banco com o token da pessoa. Devolve o resultado ou a mensagem de recusa do próprio banco.
 *  `codigo` é o código do erro do banco (PGRST202 / 42883 = a função ainda não existe no banco). */
export async function chamarRpc(token: string, nome: string, args: Record<string, unknown>, ms = 15000): Promise<{ ok: boolean; dado: unknown; msg: string; codigo?: string }> {
  try {
    const r = await fetch(`${URL_BANCO}/rest/v1/rpc/${nome}`, { method: "POST", signal: AbortSignal.timeout(ms), headers: { apikey: pub(), Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: JSON.stringify(args) });
    const j = await r.json().catch(() => null);
    return { ok: r.ok, dado: j, msg: r.ok ? "" : String((j as { message?: string } | null)?.message ?? "O sistema não aceitou."), codigo: r.ok ? undefined : String((j as { code?: string } | null)?.code ?? "") };
  } catch {
    return { ok: false, dado: null, msg: "O sistema demorou para responder. Confira na tela se a alteração entrou antes de tentar de novo." };
  }
}

/** A função ainda não existe no banco (o SQL dela não foi aplicado): a NOVA avisa em uma frase, em vez de falhar calada. */
export const rpcSemFuncao = (r: { ok: boolean; msg: string; codigo?: string }) =>
  !r.ok && (r.codigo === "PGRST202" || r.codigo === "42883" || /could not find the function|does not exist|não existe a função/i.test(r.msg));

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

/** Grava uma linha nas tabelas rv_nova_* (chave de serviço). Duas tentativas: um registro não pode sumir em silêncio. */
export async function gravar(tabela: string, linha: Record<string, unknown>): Promise<boolean> {
  for (let tentativa = 0; tentativa < 2; tentativa++) {
    try {
      const r = await fetch(`${URL_BANCO}/rest/v1/${tabela}`, { method: "POST", signal: AbortSignal.timeout(tentativa ? 8000 : 5000), headers: { ...cab(), Prefer: "return=minimal" }, body: JSON.stringify(linha) });
      if (r.ok) { await r.body?.cancel().catch(() => {}); return true; }
      await r.body?.cancel().catch(() => {});
      if (r.status < 500 && r.status !== 408) return false; // recusa do banco não melhora repetindo
    } catch { /* tempo ou rede: tenta de novo */ }
  }
  return false;
}

/** E7 (21/12/2026): antes a ação era registrada SÓ depois da RPC, com 4 s e sem aviso de falha — ação feita no banco e
 *  nenhum registro. Agora o registro nasce ANTES da chamada, como "iniciada", e é fechado depois com o resultado.
 *  Devolve o id da linha (ou "" se nem o registro inicial entrou; nesse caso quem chama grava a linha completa no fim). */
export async function abrirRegistro(linha: Record<string, unknown>): Promise<string> {
  for (let tentativa = 0; tentativa < 2; tentativa++) {
    try {
      const r = await fetch(`${URL_BANCO}/rest/v1/rv_nova_acoes?select=id`, { method: "POST", signal: AbortSignal.timeout(tentativa ? 8000 : 5000), headers: { ...cab(), Prefer: "return=representation" }, body: JSON.stringify({ ...linha, resultado: "iniciada" }) });
      if (r.ok) { const j = await r.json().catch(() => null); const id = Array.isArray(j) ? j[0]?.id : (j as { id?: string } | null)?.id; if (id) return String(id); return ""; }
      await r.body?.cancel().catch(() => {});
      // colunas de auditoria ainda não aplicadas no banco: grava sem elas, para nenhuma ação ficar sem registro
      if (r.status === 400 && ("antes" in linha || "modo" in linha)) return await abrirRegistro(semColunasNovas(linha));
      if (r.status < 500 && r.status !== 408) return "";
    } catch { /* tempo ou rede: tenta de novo */ }
  }
  return "";
}

/** Tira as colunas que só existem depois do SQL de auditoria (supabase/sql/nova_acoes_auditoria.sql). */
export const semColunasNovas = (linha: Record<string, unknown>): Record<string, unknown> => {
  const { antes: _a, modo: _m, desfeito_em: _d, ...resto } = linha;
  return resto;
};

/** Grava em rv_nova_acoes tolerando as colunas novas ainda não aplicadas (tenta com elas, depois sem). */
export async function gravarAcao(linha: Record<string, unknown>): Promise<boolean> {
  if (await gravar("rv_nova_acoes", linha)) return true;
  const sem = semColunasNovas(linha);
  return Object.keys(sem).length < Object.keys(linha).length ? await gravar("rv_nova_acoes", sem) : false;
}

/** Fecha o registro aberto por abrirRegistro (resultado, detalhe, estado anterior, modo, desfeito_em). */
export async function fecharRegistro(id: string, campos: Record<string, unknown>): Promise<boolean> {
  if (!id) return false;
  for (let tentativa = 0; tentativa < 2; tentativa++) {
    try {
      const r = await fetch(`${URL_BANCO}/rest/v1/rv_nova_acoes?id=eq.${encodeURIComponent(id)}`, { method: "PATCH", signal: AbortSignal.timeout(tentativa ? 8000 : 5000), headers: { ...cab(), Prefer: "return=minimal" }, body: JSON.stringify(campos) });
      if (r.ok) { await r.body?.cancel().catch(() => {}); return true; }
      await r.body?.cancel().catch(() => {});
      // coluna que ainda não existe no banco (o SQL de auditoria não foi aplicado): tenta de novo sem as colunas novas
      if (r.status === 400 && ("antes" in campos || "modo" in campos)) {
        const { antes: _a, modo: _m, desfeito_em: _d, ...resto } = campos as Record<string, unknown>;
        if (Object.keys(resto).length) return await fecharRegistro(id, resto);
        return false;
      }
      if (r.status < 500 && r.status !== 408) return false;
    } catch { /* tempo ou rede: tenta de novo */ }
  }
  return false;
}

/** Tira o que não pode ficar guardado: sequências longas de dígitos (CPF, telefone, CNPJ) e e-mails. */
export const semDadoPessoal = (t: string) => t.replace(/[\w.+-]+@[\w-]+\.[\w.]+/g, "[e-mail]").replace(/\d[\d .\/-]{7,}\d/g, "[número]").replace(/\s+/g, " ").trim();

export type Perfil = "equipe" | "imobiliaria" | "vistoriador" | "outro";
export interface Quem { email: string; equipe: boolean; nome: string; tela: string; perfil?: Perfil }
export interface Proposta {
  texto: string; // o que a IA lê (nunca o usuário diretamente)
  confirmar?: Record<string, unknown>; // vira o botão Confirmar na tela
  abrir?: { rotulo: string; caminho: string }[];
  arquivos?: { rotulo: string; url: string }[]; // PDF e outros arquivos com link temporário
}

/** Se o texto tiver um código de vistoria (REVIST-2026-00489, ou "revist 489", "código 489"), devolve os ids das
 *  vistorias com esse código (pela revisão e pelo agendamento), com o login da pessoa. Sem código no texto: null (a busca
 *  segue pelo endereço). */
export async function vistoriasPorCodigo(token: string, texto: string): Promise<string[] | null> {
  const cods = codigosDoTexto(texto);
  if (!cods.length) return null;
  const lista = cods.map((c) => `"${encodeURIComponent(c)}"`).join(",");
  const ids = new Set<string>();
  for (const r of (await consultar(token, `rv_revisoes?select=vistoria_id&codigo_rv=in.(${lista})&limit=5`)) as { vistoria_id: string }[]) ids.add(r.vistoria_id);
  const ag = (await consultar(token, `portal_agenda?select=id&codigo_rv=in.(${lista})&limit=5`)) as { id: string }[];
  if (ag.length) for (const v of (await consultar(token, `app_vistorias?select=id&agenda_id=in.(${ag.map((a) => `"${encodeURIComponent(a.id)}"`).join(",")})&limit=10`)) as { id: string }[]) ids.add(v.id);
  return [...ids];
}

/** Agendamentos com o código (para quem não vê a vistoria ainda, como a imobiliária antes da liberação). */
export async function agendamentosPorCodigo(token: string, texto: string): Promise<Record<string, unknown>[] | null> {
  const cods = codigosDoTexto(texto);
  if (!cods.length) return null;
  return (await consultar(token, `portal_agenda?select=id,dia,inicio,tipo,imovel,cidade,empresa,vist_nome,codigo_rv&codigo_rv=in.(${cods.map((c) => `"${encodeURIComponent(c)}"`).join(",")})&limit=5`)) as Record<string, unknown>[];
}

export { horaDe };

/** Vistorias pelo endereço: primeiro o filtro do banco; se não achar (acento, vírgula, ordem das palavras), confere sem
 *  acento nas mais recentes que a pessoa pode ver. */
export async function vistoriasPorEndereco(token: string, texto: string, select: string, limite = 8): Promise<Record<string, unknown>[]> {
  const l = (await consultar(token, `app_vistorias?select=${select}&endereco=ilike.${termoBusca(texto)}&order=atualizado_em.desc&limit=${limite}`)) as Record<string, unknown>[];
  if (l.length) return l;
  const ps = palavrasBusca(texto);
  if (!ps.length) return [];
  const todas = (await consultar(token, `app_vistorias?select=${select.includes("endereco") ? select : select + ",endereco"}&order=atualizado_em.desc&limit=800`)) as Record<string, unknown>[];
  return todas.filter((v) => combina(ps, String(v.endereco ?? ""))).slice(0, limite);
}

/** Consulta por lista de ids em lotes de 100 (lista longa estoura o endereço ou o tempo). Um lote que falhar não derruba
 *  os outros: `falhou` avisa que a resposta pode estar incompleta. */
export async function consultarPorIds(token: string, tabela: string, select: string, campo: string, ids: string[], extra = "", aspas = true): Promise<{ linhas: Record<string, unknown>[]; falhou: boolean }> {
  const linhas: Record<string, unknown>[] = [];
  const antes = falhasDe(token);
  for (const caminho of caminhosPorIds(tabela, select, campo, ids, extra, aspas)) linhas.push(...((await consultar(token, caminho)) as Record<string, unknown>[]));
  return { linhas, falhou: falhasDe(token) > antes };
}

/** CEP e bairro pelo serviço público ViaCEP: com CEP, devolve rua, bairro, cidade e UF; sem CEP, procura pela rua na cidade.
 *  Só preenche o que faltar; qualquer falha devolve vazio (a NOVA então pergunta). */
export async function completarEndereco(im: { cep?: string; logradouro?: string; bairro?: string; cidade?: string; uf?: string }): Promise<{ cep?: string; bairro?: string; logradouro?: string; cidade?: string; uf?: string }> {
  const ok = (r: Response) => r.ok ? r.json().catch(() => null) : null;
  try {
    const cep = String(im.cep ?? "").replace(/\D/g, "");
    if (cep.length === 8) {
      const j = await ok(await fetch(`https://viacep.com.br/ws/${cep}/json/`, { signal: AbortSignal.timeout(4000) }));
      if (j && !j.erro) return { cep, bairro: j.bairro || undefined, logradouro: j.logradouro || undefined, cidade: j.localidade || undefined, uf: j.uf || undefined };
      return {};
    }
    const rua = String(im.logradouro ?? "").replace(/[^\p{L}\p{N} ]/gu, " ").trim(), cidade = String(im.cidade ?? "").trim(), uf = String(im.uf ?? "SP").trim().slice(0, 2);
    if (rua.length < 3 || cidade.length < 3) return {};
    const l = await ok(await fetch(`https://viacep.com.br/ws/${encodeURIComponent(uf)}/${encodeURIComponent(cidade)}/${encodeURIComponent(rua)}/json/`, { signal: AbortSignal.timeout(4000) }));
    if (!Array.isArray(l) || !l.length) return {};
    // vários CEPs na mesma rua (trechos): só usa se todos forem do mesmo bairro; o CEP só se houver um único
    const bairros = [...new Set(l.map((x: { bairro?: string }) => x.bairro).filter(Boolean))];
    return { cep: l.length === 1 ? String(l[0].cep).replace(/\D/g, "") : undefined, bairro: bairros.length === 1 ? String(bairros[0]) : undefined };
  } catch {
    return {};
  }
}
