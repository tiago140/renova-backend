// Importar vistoria feita na Facilita Vistoria (Tiago, 21/12/2026: "Transforme em botão").
// O painel manda o JSON exportado da Facilita e a vistoria de destino; a função converte para o snapshot da Renova,
// baixa as fotos da Facilita para o bucket `vistorias` em lotes e, com todas no servidor, grava a vistoria.
//
// Publicar com verificação de JWT LIGADA (padrão):
//   supabase functions deploy importar-vistoria-facilita --project-ref xzpgufkdhtsyfiljvosi
// Banco: supabase/sql/importar_facilita.sql (tabelas rv_importacoes e rv_importacao_fotos e as funções rv_importacao_*).
//
// Quem pode: só gestor. A função recebe o JWT de quem está logado e pergunta ao banco, com esse JWT, app_eh_gestor()
// (gestor ou master, com a segunda etapa de login em dia). A chave de serviço só é usada aqui dentro, para o Storage
// e para gravar; nunca vai na resposta.
//
// Pedido (POST, JSON):
//   {acao: "conferir",  vistoria_id, facilita}  → só converte e diz o que achou. Não grava nada.
//   {acao: "iniciar",   vistoria_id, facilita}  → abre a importação e monta a fila das fotos. Repetir é seguro.
//   {acao: "continuar", vistoria_id, tentar_de_novo?} → baixa um lote (até ~40 s) e devolve o andamento; quando
//        todas as fotos estão no servidor, grava a vistoria e devolve a conferência lida de volta do banco.
// Resposta: {ok: true, ...} ou {erro: "mensagem em pt-BR"} com status 4xx/5xx.
//
// Regras:
//   - só importa em vistoria VAZIA (0 ambientes, 0 itens, 0 fotos). Com conteúdo, recusa. Nunca sobrescreve nem apaga;
//   - as fotos só são baixadas de https://inspection-photos.facilitavistoria.com.br/ (sem seguir redirecionamento),
//     só JPEG, com teto de tamanho por foto e de quantidade por importação;
//   - as descrições entram idênticas às da origem; nenhum texto é reescrito;
//   - não libera a vistoria, não gera PDF e não cria link: ela fica em revisão, como a que chega do app. A função
//     não manda aviso nenhum; os gatilhos que o banco já tem para toda vistoria que chega (revisão criada, aviso
//     "Vistoria enviada" à equipe, evento `vistoria.finalizada` ao parceiro integrado) disparam do mesmo jeito;
//   - miniatura (`{foto}.mini.jpg`) não é gerada: a página web da vistoria e a revisão do painel já mostram a própria
//     foto quando a miniatura não existe (painel-src: LaudoWeb.tsx e Revisao.tsx, urlMini), e as fotos da Facilita
//     são leves (perto de 100 KB).

import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { type Conversao, converter, ErroConversao, LIMITES, recusaDaUrl, recusaDoArquivo } from "./conversor.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const BUCKET = "vistorias";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
/** Tempo de trabalho por chamada de "continuar" (a tela chama de novo até acabar). */
const TEMPO_POR_CHAMADA_MS = 40_000;
const FOTOS_AO_MESMO_TEMPO = 6;
const TENTATIVAS_POR_FOTO = 3;
const ESPERA_POR_FOTO_MS = 25_000;

// deno-lint-ignore no-explicit-any
type Json = any;

class ErroHttp extends Error {
  constructor(public status: number, mensagem: string) {
    super(mensagem);
  }
}

function responder(status: number, corpo: unknown): Response {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });
}

async function sha256(b: Uint8Array): Promise<string> {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", b as BufferSource));
  return Array.from(d, (x) => x.toString(16).padStart(2, "0")).join("");
}

/** Mensagem do banco sem o prefixo técnico. */
function mensagemDoBanco(e: Json): string {
  return String(e?.message ?? e ?? "erro no banco").replace(/^.*?ERROR:\s*/, "").slice(0, 400);
}

/** Só gestor: o banco responde com o JWT de quem chamou. Devolve o e-mail e o cliente com esse JWT. */
async function exigirGestor(req: Request, url: string, anon: string, admin: SupabaseClient): Promise<{ email: string; usuario: SupabaseClient }> {
  const auth = req.headers.get("Authorization") ?? "";
  const jwt = auth.replace(/^Bearer\s+/i, "").trim();
  if (!jwt) throw new ErroHttp(401, "Entre no painel para importar.");
  const { data: u, error } = await admin.auth.getUser(jwt);
  if (error || !u?.user?.email) throw new ErroHttp(401, "Sessão inválida ou expirada. Entre de novo.");
  const usuario = createClient(url, anon, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: gestor, error: eg } = await usuario.rpc("app_eh_gestor");
  if (eg) throw new ErroHttp(500, "Não foi possível conferir o acesso. Tente de novo.");
  if (gestor !== true) throw new ErroHttp(403, "A importação é só da equipe Renova.");
  return { email: u.user.email.toLowerCase(), usuario };
}

/** Baixa uma foto da Facilita com todos os cuidados: endereço conferido, sem redirecionar, só JPEG, com teto. */
async function baixar(url: string): Promise<Uint8Array> {
  const recusa = recusaDaUrl(url);
  if (recusa) throw new Error(recusa);
  const r = await fetch(url, { redirect: "manual", signal: AbortSignal.timeout(ESPERA_POR_FOTO_MS) });
  if (r.status >= 300 && r.status < 400) {
    await r.body?.cancel();
    throw new Error("a origem tentou redirecionar para outro endereço");
  }
  if (!r.ok) {
    await r.body?.cancel();
    throw new Error(`a origem respondeu ${r.status}`);
  }
  const declarado = Number(r.headers.get("content-length") ?? "0");
  if (declarado > LIMITES.bytesPorFoto) {
    await r.body?.cancel();
    throw new Error("foto maior que o limite");
  }
  // lê aos poucos para não passar do teto mesmo se a origem não disser o tamanho
  const pedacos: Uint8Array[] = [];
  let total = 0;
  const leitor = r.body?.getReader();
  if (!leitor) throw new Error("a origem não mandou o arquivo");
  for (;;) {
    const { done, value } = await leitor.read();
    if (done) break;
    total += value.length;
    if (total > LIMITES.bytesPorFoto) {
      await leitor.cancel();
      throw new Error("foto maior que o limite");
    }
    pedacos.push(value);
  }
  const bytes = new Uint8Array(total);
  let p = 0;
  for (const x of pedacos) {
    bytes.set(x, p);
    p += x.length;
  }
  const ruim = recusaDoArquivo(r.headers.get("content-type"), bytes);
  if (ruim) throw new Error(ruim);
  return bytes;
}

/** Grava no bucket sem nunca sobrescrever: se o arquivo já existe, só aceita se for exatamente o mesmo. */
async function gravar(admin: SupabaseClient, destino: string, bytes: Uint8Array, hash: string): Promise<void> {
  const { error } = await admin.storage.from(BUCKET).upload(destino, bytes, { contentType: "image/jpeg", upsert: false });
  if (!error) return;
  const jaExiste = /exists|duplicate|409/i.test(`${(error as Json).statusCode ?? ""} ${(error as Json).error ?? ""} ${error.message}`);
  if (!jaExiste) throw new Error(`o servidor não gravou a foto (${String(error.message).slice(0, 120)})`);
  const { data, error: e2 } = await admin.storage.from(BUCKET).download(destino);
  if (e2 || !data) throw new Error("a foto já existe no servidor e não foi possível conferir");
  const igual = (await sha256(new Uint8Array(await data.arrayBuffer()))) === hash;
  if (!igual) throw new Error("já existe outra foto no mesmo caminho; não foi sobrescrita");
}

async function contar(admin: SupabaseClient, importacao: string): Promise<{ total: number; prontas: number; com_erro: number }> {
  const c = async (situacao?: string) => {
    let q = admin.from("rv_importacao_fotos").select("foto_id", { count: "exact", head: true }).eq("importacao_id", importacao);
    if (situacao) q = q.eq("situacao", situacao);
    const { count, error } = await q;
    if (error) throw new ErroHttp(500, mensagemDoBanco(error));
    return count ?? 0;
  };
  const [total, prontas, com_erro] = await Promise.all([c(), c("pronto"), c("erro")]);
  return { total, prontas, com_erro };
}

async function lerPedido(req: Request): Promise<Json> {
  const declarado = Number(req.headers.get("content-length") ?? "0");
  if (declarado > LIMITES.bytesDoJson) throw new ErroHttp(413, "Arquivo grande demais para ser o JSON de uma vistoria.");
  const bruto = await req.text();
  if (bruto.length > LIMITES.bytesDoJson) throw new ErroHttp(413, "Arquivo grande demais para ser o JSON de uma vistoria.");
  try {
    return JSON.parse(bruto);
  } catch {
    throw new ErroHttp(400, "Pedido inválido.");
  }
}

async function converterPedido(corpo: Json, vistoriaId: string): Promise<Conversao> {
  try {
    return await converter(corpo?.facilita, vistoriaId);
  } catch (e) {
    if (e instanceof ErroConversao) throw new ErroHttp(422, e.message);
    throw e;
  }
}

async function continuar(admin: SupabaseClient, imp: Json, tentarDeNovo: boolean): Promise<Json> {
  if (imp.situacao === "concluida") return { ok: true, situacao: "concluida", conferencia: imp.conferencia, resumo: imp.resumo };
  if (tentarDeNovo) {
    const { error } = await admin.from("rv_importacao_fotos").update({ situacao: "pendente", tentativas: 0, erro: null })
      .eq("importacao_id", imp.id).eq("situacao", "erro");
    if (error) throw new ErroHttp(500, mensagemDoBanco(error));
  }
  const limite = Date.now() + TEMPO_POR_CHAMADA_MS;
  let acabouAFila = false;
  while (Date.now() < limite && !acabouAFila) {
    const { data: lote, error } = await admin.rpc("rv_importacao_pegar_lote", { p_importacao: imp.id, p_quantidade: FOTOS_AO_MESMO_TEMPO });
    if (error) throw new ErroHttp(500, mensagemDoBanco(error));
    if (!lote?.length) {
      acabouAFila = true;
      break;
    }
    await Promise.all((lote as Json[]).map(async (f) => {
      const onde = admin.from("rv_importacao_fotos");
      try {
        // a foto só é gravada na pasta desta vistoria
        if (!String(f.destino).startsWith(`${imp.vistoria_id}/`)) throw new Error("caminho de destino fora da vistoria");
        const bytes = await baixar(f.url);
        const hash = await sha256(bytes);
        await gravar(admin, f.destino, bytes, hash);
        const { error: e } = await onde.update({ situacao: "pronto", bytes: bytes.length, sha256: hash, erro: null, em: new Date().toISOString() })
          .eq("importacao_id", imp.id).eq("foto_id", f.foto_id);
        if (e) throw new Error(mensagemDoBanco(e));
      } catch (x) {
        const fim = Number(f.tentativas) >= TENTATIVAS_POR_FOTO;
        await onde.update({ situacao: fim ? "erro" : "pendente", erro: String((x as Error)?.message ?? x).slice(0, 300), em: new Date().toISOString() })
          .eq("importacao_id", imp.id).eq("foto_id", f.foto_id);
      }
    }));
  }
  const n = await contar(admin, imp.id);
  if (n.prontas === n.total) {
    const { data: conferencia, error } = await admin.rpc("rv_importacao_finalizar", { p_importacao: imp.id });
    if (error) throw new ErroHttp(409, mensagemDoBanco(error));
    return { ok: true, situacao: "concluida", ...n, conferencia, resumo: imp.resumo };
  }
  // parada: não sobrou foto na fila e alguma falhou de vez. A vistoria NÃO é gravada sem todas as fotos.
  const parada = n.com_erro > 0 && n.prontas + n.com_erro === n.total;
  let erros: Json[] = [];
  if (n.com_erro) {
    const { data } = await admin.from("rv_importacao_fotos").select("ambiente,item,erro").eq("importacao_id", imp.id).eq("situacao", "erro").limit(20);
    erros = (data ?? []).map((e: Json) => ({ foto: `${e.ambiente} / ${e.item}`, erro: e.erro }));
  }
  return { ok: true, situacao: parada ? "parada" : "baixando", ...n, erros };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return responder(405, { erro: "Use POST." });
  const url = Deno.env.get("SUPABASE_URL"), servico = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"), anon = Deno.env.get("SUPABASE_ANON_KEY");
  if (!url || !servico || !anon) return responder(500, { erro: "Servidor sem configuração." });
  const admin = createClient(url, servico, { auth: { persistSession: false, autoRefreshToken: false } });
  try {
    const { email } = await exigirGestor(req, url, anon, admin);
    const corpo = await lerPedido(req);
    const acao = String(corpo?.acao ?? "");
    const vistoriaId = String(corpo?.vistoria_id ?? "").toLowerCase();
    if (!UUID.test(vistoriaId)) throw new ErroHttp(400, "Informe a vistoria de destino.");

    if (acao === "conferir" || acao === "iniciar") {
      const conv = await converterPedido(corpo, vistoriaId);
      const { data: recusa, error: er } = await admin.rpc("rv_importacao_recusa", { p_vistoria: vistoriaId });
      if (er) throw new ErroHttp(500, mensagemDoBanco(er));
      const { data: aberta } = await admin.from("rv_importacoes").select("id,situacao,id_origem")
        .eq("vistoria_id", vistoriaId).neq("situacao", "cancelada").maybeSingle();
      if (acao === "conferir") {
        const retomar = !!aberta && aberta.situacao === "baixando" && aberta.id_origem === conv.id_origem;
        return responder(200, {
          ok: true, pode: (!recusa && !aberta) || retomar, retomar,
          motivo: retomar ? null : aberta ? (aberta.situacao === "concluida" ? "Esta vistoria já recebeu uma importação." : "Já existe uma importação em andamento nesta vistoria, de outra vistoria da Facilita.") : recusa ?? null,
          resumo: conv.resumo,
        });
      }
      if (!conv.fotos.length && conv.resumo.fotos_na_origem > 0) {
        throw new ErroHttp(422, "Nenhuma foto da origem pôde ser ligada a um item. Nada foi importado.");
      }
      const { data: id, error } = await admin.rpc("rv_importacao_criar", {
        p_vistoria: vistoriaId,
        p_id_origem: conv.id_origem,
        p_por: email,
        p_dados: { inicio: conv.inicio, fim: conv.fim, ambientes: conv.ambientes, itens: conv.itens, medidores: conv.medidores },
        p_resumo: conv.resumo,
        p_fotos: conv.fotos,
      });
      if (error) throw new ErroHttp(409, mensagemDoBanco(error));
      const n = await contar(admin, id as string);
      return responder(200, { ok: true, situacao: "baixando", importacao_id: id, ...n, resumo: conv.resumo });
    }

    if (acao === "continuar") {
      const { data: imp, error } = await admin.from("rv_importacoes").select("id,vistoria_id,situacao,resumo,conferencia")
        .eq("vistoria_id", vistoriaId).neq("situacao", "cancelada").maybeSingle();
      if (error) throw new ErroHttp(500, mensagemDoBanco(error));
      if (!imp) throw new ErroHttp(404, "Esta vistoria não tem importação aberta.");
      return responder(200, await continuar(admin, imp, corpo?.tentar_de_novo === true));
    }

    throw new ErroHttp(400, "Ação desconhecida.");
  } catch (e) {
    if (e instanceof ErroHttp) return responder(e.status, { erro: e.message });
    console.error("importar-vistoria-facilita:", String((e as Error)?.message ?? e).slice(0, 300));
    return responder(500, { erro: "A importação falhou. Tente de novo." });
  }
});
