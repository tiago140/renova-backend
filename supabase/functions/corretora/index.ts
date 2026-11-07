// corretora: painel e API das corretoras de seguro (ex.: Chave Garantida) para receber os sinistros das imobiliárias.
// Dois jeitos de entrar:
//  1) Painel: link do contato (corretora?t=...) + confirmação do e-mail cadastrado pela imobiliária → vê só os sinistros enviados a ele.
//  2) API: cabeçalho "x-api-key" com a chave gerada pela Renova → vê todos os sinistros enviados à corretora.
// Cada acesso fica registrado na linha do tempo do sinistro (interno), para a Renova e a imobiliária saberem quem viu o quê.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-api-key", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b, null, 1), { status: s, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const err = (m: string, st = 400, extra: Record<string, unknown> = {}) => Object.assign(new Error(m), { st, extra });
const STATUS = ["enviado", "em_analise", "pendente_docs", "aprovado", "negado", "pago", "cancelado"];
const ST_LB: Record<string, string> = { rascunho: "Rascunho", enviado: "Recebido", em_analise: "Em análise", pendente_docs: "Faltam documentos", aprovado: "Aprovado", negado: "Negado", pago: "Indenização paga", cancelado: "Cancelado" };
const CAT_LB: Record<string, string> = { debito: "Comprovante de débito",  contrato: "Contrato de locação", vist_entrada: "Vistoria de entrada", vist_saida: "Vistoria de saída", constatacao: "Constatação", contestacao: "Contestação", comprovante: "Comprovante", apolice: "Apólice", orcamento: "Orçamento", comparativo: "Comparativo entrada × saída", termo: "Termo de entrega das chaves", outro: "Outro" };

async function hashHex(t: string) { const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t)); return [...new Uint8Array(h)].map(x => x.toString(16).padStart(2, "0")).join(""); }

// quem está pedindo: contato (painel) ou corretora (API)
async function quem(req: Request, b: any) {
  const key = req.headers.get("x-api-key") || "";
  if (key) {
    const { data: k } = await db.from("portal_corretora_chaves").select("corretora_id").eq("api_hash", await hashHex(key.trim())).maybeSingle();
    if (!k) throw err("Chave da API inválida.", 401);
    const { data: c } = await db.from("portal_corretoras").select("id,nome,ativo").eq("id", k.corretora_id).maybeSingle();
    if (!c?.ativo) throw err("Corretora inativa.", 403);
    return { modo: "api", corretora: c, contato: null as any, nome: c.nome + " (API)" };
  }
  const t = String(b.t || "").trim(); if (!/^[0-9a-f]{32,64}$/.test(t)) throw err("Link inválido.", 404);
  const { data: ct } = await db.from("portal_imob_corretoras").select("*").eq("tok", t).maybeSingle();
  if (!ct || !ct.ativo) throw err("Link inválido ou desativado pela imobiliária.", 404);
  if (ct.bloqueado_ate && new Date(ct.bloqueado_ate).getTime() > Date.now()) throw err("Muitas tentativas. Tente de novo em alguns minutos.", 429);
  if (ct.email) {
    if (String(b.email || "").trim().toLowerCase() !== String(ct.email).trim().toLowerCase()) {
      const n = (ct.tentativas || 0) + 1;
      await db.from("portal_imob_corretoras").update({ tentativas: n >= 5 ? 0 : n, bloqueado_ate: n >= 5 ? new Date(Date.now() + 15 * 60e3).toISOString() : null }).eq("id", ct.id);
      throw err(b.email ? "E-mail não confere com o cadastro." : "Confirme o seu e-mail para entrar.", 401, { pede_email: true });
    }
    if (ct.tentativas) await db.from("portal_imob_corretoras").update({ tentativas: 0, bloqueado_ate: null }).eq("id", ct.id);
  }
  const { data: c } = await db.from("portal_corretoras").select("id,nome,ativo").eq("id", ct.corretora_id).maybeSingle();
  return { modo: "painel", corretora: c, contato: ct, nome: ct.contato_nome };
}

async function sinistrosDe(q: any, id?: string) {
  let s = db.from("portal_sinistros").select("*").neq("status", "rascunho").eq("corretora_id", q.corretora.id).order("criado_em", { ascending: false });
  if (q.contato) s = s.eq("contato_id", q.contato.id);
  if (id) s = s.eq("id", id);
  const { data } = await s.limit(500); return data || [];
}
async function acesso(sid: string, q: any, o_que: string) {
  const desde = new Date(Date.now() - 3 * 3600e3).toISOString();
  const { count } = await db.from("portal_sinistro_eventos").select("id", { count: "exact", head: true }).eq("sinistro_id", sid).eq("tipo", "acesso").eq("autor_nome", q.nome).gte("criado_em", desde);
  if (!count) await db.from("portal_sinistro_eventos").insert({ sinistro_id: sid, tipo: "acesso", autor_tipo: "corretora", autor_nome: q.nome, texto: `${o_que} (${q.modo === "api" ? "pela API" : "pelo painel, e-mail confirmado"})`, interno: true });
}
const masc = (cpf: string) => { const d = String(cpf || "").replace(/\D/g, ""); return d.length === 11 ? `${d.slice(0, 3)}.${d.slice(3, 6)}.${d.slice(6, 9)}-${d.slice(9)}` : d.length === 14 ? d : ""; };

async function montar(ss: any[], completo: boolean) {
  if (!ss.length) return [];
  const rids = [...new Set(ss.map(s => s.rescisao_id))], imids = [...new Set(ss.map(s => s.imob_id))];
  const [{ data: rs }, { data: ims }] = await Promise.all([
    db.from("portal_rescisoes").select("*").in("id", rids),
    db.from("portal_imobiliarias").select("id,nome,cnpj,cidade,endereco,numero,complemento,bairro,cep").in("id", imids)]);
  const R = new Map((rs || []).map((r: any) => [r.id, r])), I = new Map((ims || []).map((i: any) => [i.id, i]));
  const out: any[] = [];
  for (const s of ss) {
    const r: any = R.get(s.rescisao_id) || {}, im: any = I.get(s.imob_id) || {};
    const base: any = {
      id: s.id, numero: s.numero, status: s.status, status_txt: ST_LB[s.status] || s.status, enviado_em: s.enviado_em, atualizado: s.atualizado,
      apolice: s.apolice, protocolo: s.protocolo, valor_pedido: s.valor_pedido, valor_aprovado: s.valor_aprovado,
      imobiliaria: { nome: im.nome, cnpj: im.cnpj, endereco: [im.endereco, im.numero, im.complemento, im.bairro, im.cidade, im.cep].filter(Boolean).join(", ") || null },
      imovel: { endereco: r.imovel, cidade: r.cidade, contrato: r.contrato },
      risco: s.risco ? { nivel: s.risco.risco, score: s.risco.score, resumo: s.risco.resumo } : null,
      documentos_qtd: (s.docs || []).length,
    };
    if (completo) {
      const [{ data: docs }, { data: evs }] = await Promise.all([
        db.from("portal_resc_docs").select("id,categoria,item,nome,path,tipo,bytes,criado_em").in("id", (s.docs || []).length ? s.docs : ["00000000-0000-0000-0000-000000000000"]),
        db.from("portal_sinistro_eventos").select("tipo,autor_tipo,autor_nome,texto,anexos,criado_em").eq("sinistro_id", s.id).eq("interno", false).order("criado_em")]);
      const paths = [...(docs || []).map((d: any) => d.path), ...(r.contas || []).map((c: any) => c.comprovante?.path).filter(Boolean), ...(evs || []).flatMap((e: any) => (e.anexos || []).map((a: any) => a.path))].filter(Boolean);
      const urls: Record<string, string> = {}; if (paths.length) { const { data } = await db.storage.from("rescisoes").createSignedUrls(paths, 6 * 3600); (data || []).forEach((x: any) => { if (x.signedUrl) urls[x.path] = x.signedUrl; }); }
      let zip: string | null = null; if (s.zip_path) { const { data: z } = await db.storage.from("rescisoes").createSignedUrl(s.zip_path, 6 * 3600, { download: `sinistro-${s.numero}.zip` }); zip = z?.signedUrl || null; }
      const debs = (s.debitos || []) as any[];
      Object.assign(base, {
        // dados das partes: necessários para a regulação e a cobrança do sinistro (contrato garantido pela corretora)
        inquilino: { nome: r.inq_nome, cpf: r.pii_mask?.inq_cpf || "" }, // LGPD: contato do inquilino só com a imobiliária
        proprietario: { nome: r.loc_nome, cpf_cnpj: r.pii_mask?.loc_cpf || "" },
        prazos: { aviso_previo: r.data_aviso, prazo_dias: r.prazo_dias, data_limite_entrega: r.data_limite, desocupacao: r.data_desocupacao, vistoria_saida: r.vistoria_em, laudo_liberado: r.laudo_liberado_em },
        contas: (r.contas || []).map((c: any) => ({ conta: c.nome, status: c.status, inquilino_informou: c.informado || null })),
        calculo: r.calculo?.publicado ? { itens: r.calculo.itens || [], obs: r.calculo.obs || null } : null,
        observacao_imobiliaria: s.obs,
        analise_risco: s.risco || null,
        zip_url: zip, zip_bytes: s.zip_bytes || null, zip_em: s.zip_em || null,
        debitos: debs.map((d: any, i: number) => ({ n: i + 1, descricao: d.desc, vencimento: d.venc, valor: d.valor, comprovantes: (docs || []).filter((x: any) => x.categoria === "debito" && x.item === d.id).map((x: any) => ({ nome: x.nome, url: urls[x.path] || null })) })),
        comprovantes_contas: (r.contas || []).map((c: any) => ({ conta: c.nome, status: c.status, arquivos: [...(c.comprovante?.path ? [{ nome: c.comprovante.nome || "comprovante (inquilino)", url: urls[c.comprovante.path] || null }] : []), ...(docs || []).filter((x: any) => x.categoria === "comprovante" && x.item === c.id).map((x: any) => ({ nome: x.nome, url: urls[x.path] || null }))] })),
        documentos: (docs || []).filter((d: any) => !["debito", "comprovante"].includes(d.categoria)).map((d: any) => ({ id: d.id, categoria: d.categoria, categoria_txt: CAT_LB[d.categoria] || d.categoria, nome: d.nome, tipo: d.tipo, bytes: d.bytes, url: urls[d.path] || null })),
        mensagens: (evs || []).map((e: any) => ({ ...e, anexos: (e.anexos || []).map((a: any) => ({ nome: a.nome, url: urls[a.path] || null })) })),
      });
    }
    out.push(base);
  }
  return out;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  let b: any = {};
  if (req.method === "GET") { const u = new URL(req.url); b = Object.fromEntries(u.searchParams.entries()); }
  else { try { b = await req.json(); } catch { return json({ ok: false, motivo: "pedido inválido" }, 400); } }
  try {
    const q = await quem(req, b);
    const acao = String(b.acao || "listar");
    if (acao === "listar" || acao === "abrir") {
      const ss = await sinistrosDe(q);
      const lista = await montar(ss, false);
      const tot = (k: string) => ss.filter(s => s.status === k).length;
      const visao = { total: ss.length, por_status: Object.fromEntries(Object.keys(ST_LB).filter(k => k !== "rascunho").map(k => [k, tot(k)])),
        valor_pedido: ss.reduce((t, s) => t + (+s.valor_pedido || 0), 0), valor_aprovado: ss.reduce((t, s) => t + (+s.valor_aprovado || 0), 0),
        por_imobiliaria: Object.values(lista.reduce((m: any, s: any) => { const k = s.imobiliaria.nome || "—"; m[k] = m[k] || { imobiliaria: k, cnpj: s.imobiliaria.cnpj, sinistros: 0, valor_pedido: 0 }; m[k].sinistros++; m[k].valor_pedido += +s.valor_pedido || 0; return m; }, {})),
        risco_alto: lista.filter((s: any) => s.risco?.nivel === "alto").length };
      return json({ ok: true, corretora: q.corretora.nome, contato: q.contato ? { nome: q.contato.contato_nome } : null, visao_geral: visao, sinistros: lista });
    }
    if (acao === "detalhe") {
      const ss = await sinistrosDe(q, String(b.id || "")); if (!ss.length) throw err("Sinistro não encontrado.", 404);
      await acesso(ss[0].id, q, "Abriu o sinistro e os documentos");
      return json({ ok: true, sinistro: (await montar(ss, true))[0] });
    }
    if (acao === "atualizar") { // status, valor aprovado, protocolo e/ou mensagem à imobiliária
      const ss = await sinistrosDe(q, String(b.id || "")); if (!ss.length) throw err("Sinistro não encontrado.", 404); const s = ss[0];
      const up: any = { atualizado: new Date().toISOString() }; const partes: string[] = [];
      if (b.status != null) { if (!STATUS.includes(b.status)) throw err("Situação inválida. Use: " + STATUS.join(", ")); up.status = b.status; partes.push("Situação: " + ST_LB[b.status]); }
      if (b.valor_aprovado != null && b.valor_aprovado !== "") { const v = Number(String(b.valor_aprovado).replace(",", ".")); if (!Number.isFinite(v)) throw err("Valor aprovado inválido."); up.valor_aprovado = v; partes.push("Valor aprovado: R$ " + v.toFixed(2).replace(".", ",")); }
      if (b.protocolo != null) { up.protocolo = String(b.protocolo).slice(0, 80) || null; if (up.protocolo) partes.push("Protocolo: " + up.protocolo); }
      const texto = String(b.texto || "").slice(0, 4000).trim();
      const anexos = (Array.isArray(b.anexos) ? b.anexos : []).filter((a: any) => String(a?.path || "").startsWith(`${s.rescisao_id}/corretora/`)).slice(0, 10).map((a: any) => ({ path: a.path, nome: String(a.nome || "").slice(0, 120), tipo: String(a.tipo || "").slice(0, 60) }));
      if (!partes.length && !texto && !anexos.length) throw err("Nada para atualizar.");
      await db.from("portal_sinistros").update(up).eq("id", s.id);
      await db.from("portal_sinistro_eventos").insert({ sinistro_id: s.id, tipo: partes.length ? "status" : "mensagem", autor_tipo: "corretora", autor_nome: q.nome, texto: [partes.join(" · "), texto].filter(Boolean).join("\n"), anexos });
      await db.rpc("portal_notificar", { p_para: "imob:" + s.imob_id, p_titulo: `Sinistro nº ${s.numero}: ${partes.length ? partes[0] : "nova mensagem da corretora"}`, p_texto: texto.slice(0, 140) || q.corretora.nome, p_tab: "rescisoes", p_ref: s.rescisao_id });
      await db.rpc("portal_notificar", { p_para: "equipe", p_titulo: `Sinistro nº ${s.numero} atualizado pela corretora`, p_texto: partes.join(" · ") || texto.slice(0, 140), p_tab: "rescisoes", p_ref: s.rescisao_id });
      return json({ ok: true, sinistro: (await montar([{ ...s, ...up }], true))[0] });
    }
    if (acao === "upload") { // anexo da corretora (carta, parecer, comprovante de pagamento)
      const ss = await sinistrosDe(q, String(b.id || "")); if (!ss.length) throw err("Sinistro não encontrado.", 404);
      if (!/^(image\/|application\/pdf)/.test(String(b.tipo || ""))) throw err("Envie PDF ou imagem.");
      const path = `${ss[0].rescisao_id}/corretora/${crypto.randomUUID()}-${String(b.nome || "arquivo").normalize("NFD").replace(/[^\w.\-]+/g, "_").slice(-80)}`;
      const { data, error } = await db.storage.from("rescisoes").createSignedUploadUrl(path); if (error) throw error;
      return json({ ok: true, path, token: data.token });
    }
    if (acao === "avaliar") {
      const ss = await sinistrosDe(q, String(b.id || "")); if (!ss.length) throw err("Sinistro não encontrado.", 404);
      const notas = (Array.isArray(b.notas) ? b.notas : []).filter((n: any) => ["renova", "imobiliaria"].includes(n.para) && +n.nota >= 0 && +n.nota <= 10);
      if (!notas.length) throw err("Dê uma nota de 0 a 10.");
      await db.from("portal_avaliacoes").upsert(notas.map((n: any) => ({ rescisao_id: ss[0].rescisao_id, de_tipo: "corretora", de_nome: q.nome, para_tipo: n.para, nota: Math.round(+n.nota), comentario: String(n.comentario || "").slice(0, 1000) || null, criado_em: new Date().toISOString() })), { onConflict: "rescisao_id,de_tipo,para_tipo" });
      return json({ ok: true });
    }
    throw err("Ação desconhecida. Use: listar, detalhe, atualizar, upload, avaliar.");
  } catch (e) {
    return json({ ok: false, motivo: String((e as any)?.message || e).slice(0, 300), ...((e as any)?.extra || {}) }, (e as any)?.st || 500);
  }
});
