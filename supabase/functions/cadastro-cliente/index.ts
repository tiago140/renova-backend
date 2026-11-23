// Renova · função "cadastro-cliente" (PÚBLICA, sem JWT): o link aberto de cadastro de novas imobiliárias
// (portal.renovavistoria.com.br/cadastro-cliente). Tiago, 23/11/2026. Banco: backend/supabase/sql/cadastro_cliente.sql.
//   {acao:"cnpj", cnpj}                     → dados públicos da Receita (BrasilAPI → CNPJ.ws → ReceitaWS)
//   {acao:"upload", sessao, tipo, ext}      → URL assinada para subir um documento no bucket privado "cadastros"
//   {acao:"enviar", sessao, dados}          → valida e grava o PEDIDO (rv_cad_cliente_pedidos); o Master aprova no portal
// Limites por IP (rv_publico_bater): cnpj 30/h, upload 30/h, enviar 5/h; e 100 pedidos por dia no total.
// Publicar SEM verificação de JWT (está na lista SEM_JWT do workflow nova-servidor).
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const BUCKET = "cadastros";
const DOCS = ["cartao_cnpj", "contrato_social", "doc_responsavel"] as const;
const EXTS: Record<string, string> = { pdf: "application/pdf", jpg: "image/jpeg", jpeg: "image/jpeg", png: "image/png", webp: "image/webp", heic: "image/heic", heif: "image/heif" };
const REGIOES = ["SOROCABA / CAPIVARI", "PIRACICABA", "LIMEIRA", "PAULÍNIA / CAMPINAS"];
const tx = (v: unknown, max = 300) => String(v ?? "").trim().slice(0, max);
const so = (v: unknown) => String(v ?? "").replace(/\D/g, "");

function cnpjValido(c: string): boolean {
  if (c.length !== 14 || /^(\d)\1{13}$/.test(c)) return false;
  const calc = (n: number) => { let s = 0, p = n - 7; for (let i = 0; i < n; i++) { s += +c[i] * p--; if (p < 2) p = 9; } const r = s % 11; return r < 2 ? 0 : 11 - r; };
  return calc(12) === +c[12] && calc(13) === +c[13];
}
function cpfValido(c: string): boolean {
  if (c.length !== 11 || /^(\d)\1{10}$/.test(c)) return false;
  for (let t = 9; t < 11; t++) { let s = 0; for (let i = 0; i < t; i++) s += +c[i] * (t + 1 - i); if (((s * 10) % 11) % 10 !== +c[t]) return false; }
  return true;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ message: "use POST" }, 405);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const ip = (req.headers.get("x-forwarded-for") || "sem-ip").split(",")[0].trim().slice(0, 60);
  const bater = async (chave: string, max: number, hora = true) => {
    const { data, error } = await admin.rpc("rv_publico_bater", { p_chave: chave, p_max: max, p_hora: hora });
    return error ? true : data === true; // banco fora: não trava o cliente
  };
  let b: any = {}; try { b = await req.json(); } catch { /* vazio */ }

  try {
    if (b.acao === "cnpj") {
      const d = so(b.cnpj);
      if (!cnpjValido(d)) return json({ message: "CNPJ inválido. Confira os 14 números." }, 400);
      if (!(await bater(`cadcli:cnpj:${ip}`, 30))) return json({ message: "Muitas consultas seguidas. Espere alguns minutos." }, 429);
      const pega = async (url: string) => {
        const ct = new AbortController(); const t = setTimeout(() => ct.abort(), 7000);
        try { const r = await fetch(url, { signal: ct.signal, headers: { Accept: "application/json", "User-Agent": "RenovaVistorias/1.0 (cadastro)" } }); return { st: r.status, j: await r.json().catch(() => null) }; }
        catch { return { st: 0, j: null }; } finally { clearTimeout(t); }
      };
      const fontes: [string, (j: any) => any][] = [
        [`https://brasilapi.com.br/api/cnpj/v1/${d}`, (j) => j?.razao_social ? { razao: j.razao_social, fantasia: j.nome_fantasia, cep: j.cep, logradouro: [j.descricao_tipo_de_logradouro, j.logradouro].map((x) => tx(x)).filter(Boolean).join(" "), numero: j.numero, complemento: j.complemento, bairro: j.bairro, cidade: j.municipio, uf: j.uf, situacao: j.descricao_situacao_cadastral } : null],
        [`https://publica.cnpj.ws/cnpj/${d}`, (j) => { const e = j?.estabelecimento; return j?.razao_social && e ? { razao: j.razao_social, fantasia: e.nome_fantasia, cep: e.cep, logradouro: [e.tipo_logradouro, e.logradouro].map((x: unknown) => tx(x)).filter(Boolean).join(" "), numero: e.numero, complemento: e.complemento, bairro: e.bairro, cidade: e.cidade?.nome, uf: e.estado?.sigla, situacao: e.situacao_cadastral } : null; }],
        [`https://receitaws.com.br/v1/cnpj/${d}`, (j) => j?.nome && j?.status !== "ERROR" ? { razao: j.nome, fantasia: j.fantasia, cep: j.cep, logradouro: j.logradouro, numero: j.numero, complemento: j.complemento, bairro: j.bairro, cidade: j.municipio, uf: j.uf, situacao: j.situacao } : null],
      ];
      let naoExiste = false;
      for (const [url, ler] of fontes) {
        const { st, j } = await pega(url);
        if (st === 404) { naoExiste = true; continue; }
        let o: any = null; try { o = ler(j); } catch { o = null; }
        if (o) return json({ ok: true, dados: Object.fromEntries(Object.entries(o).map(([k, v]) => [k, tx(v)])) });
      }
      return json({ message: naoExiste ? "Não achamos este CNPJ na Receita. Confira os números." : "A consulta à Receita não respondeu agora. Preencha à mão." }, naoExiste ? 404 : 502);
    }

    if (b.acao === "upload") {
      const sessao = tx(b.sessao, 40), tipo = tx(b.tipo, 30), ext = tx(b.ext, 5).toLowerCase();
      if (!UUID.test(sessao) || !(DOCS as readonly string[]).includes(tipo) || !EXTS[ext]) return json({ message: "Arquivo não aceito. Use PDF, JPG ou PNG." }, 400);
      const { data: ja } = await admin.from("rv_cad_cliente_pedidos").select("situacao").eq("id", sessao).maybeSingle();
      if (ja && ja.situacao !== "pendente") return json({ message: "Este cadastro já foi analisado." }, 409);
      if (!(await bater(`cadcli:up:${ip}`, 30))) return json({ message: "Muitos envios seguidos. Espere alguns minutos." }, 429);
      const caminho = `pedidos/${sessao}/${tipo}.${ext}`;
      // Troca de arquivo do mesmo tipo: apaga os outros formatos deste tipo.
      const { data: lista } = await admin.storage.from(BUCKET).list(`pedidos/${sessao}`);
      const velhos = (lista ?? []).filter((o) => o.name.startsWith(tipo + ".") && o.name !== `${tipo}.${ext}`).map((o) => `pedidos/${sessao}/${o.name}`);
      if (velhos.length) await admin.storage.from(BUCKET).remove(velhos);
      const { data: u, error } = await admin.storage.from(BUCKET).createSignedUploadUrl(caminho, { upsert: true });
      if (error || !u) { console.error("cadastro-cliente upload", error); return json({ message: "Não foi possível preparar o envio do arquivo." }, 500); }
      return json({ ok: true, caminho, token: u.token, url: u.signedUrl, tipo_conteudo: EXTS[ext] });
    }

    if (b.acao === "enviar") {
      const sessao = tx(b.sessao, 40);
      if (!UUID.test(sessao)) return json({ message: "Recarregue a página e tente de novo." }, 400);
      const d: any = b.dados && typeof b.dados === "object" ? b.dados : {};
      if (JSON.stringify(d).length > 20000) return json({ message: "Dados grandes demais." }, 400);
      const cnpj = so(d.cnpj);
      const obrig: [string, string][] = [["razao", "razão social"], ["fantasia", "nome da imobiliária"], ["cep", "CEP"], ["logradouro", "rua"], ["numero", "número"],
        ["bairro", "bairro"], ["cidade", "cidade"], ["uf", "UF"], ["resp_nome", "nome do responsável"], ["resp_cpf", "CPF do responsável"],
        ["resp_email", "e-mail do responsável"], ["resp_whats", "WhatsApp do responsável"], ["fin_nome", "nome do financeiro"],
        ["fin_email", "e-mail do financeiro"], ["fin_whats", "WhatsApp do financeiro"], ["regiao", "região"], ["nota", "nota fiscal"]];
      const faltam = obrig.filter(([k]) => !tx(d[k])).map(([, r]) => r);
      if (faltam.length) return json({ message: `Falta preencher: ${faltam.join(", ")}.` }, 400);
      if (!cnpjValido(cnpj)) return json({ message: "CNPJ inválido." }, 400);
      if (!cpfValido(so(d.resp_cpf))) return json({ message: "CPF do responsável inválido." }, 400);
      for (const k of ["resp_email", "fin_email", ...(tx(d.op_email) ? ["op_email"] : [])]) if (!EMAIL.test(tx(d[k]).toLowerCase())) return json({ message: "Confira os e-mails informados." }, 400);
      if (!REGIOES.includes(tx(d.regiao))) return json({ message: "Escolha a região." }, 400);
      if (d.aceite !== true) return json({ message: "Marque o aceite dos termos." }, 400);
      const { data: lista } = await admin.storage.from(BUCKET).list(`pedidos/${sessao}`);
      const docs: Record<string, string> = {};
      for (const o of lista ?? []) { const t = o.name.split(".")[0]; if ((DOCS as readonly string[]).includes(t)) docs[t] = `pedidos/${sessao}/${o.name}`; }
      if (!docs.cartao_cnpj) return json({ message: "Envie o cartão CNPJ." }, 400);
      const { data: ja } = await admin.from("rv_cad_cliente_pedidos").select("situacao").eq("id", sessao).maybeSingle();
      if (ja && ja.situacao !== "pendente") return json({ message: "Este cadastro já foi analisado." }, 409);
      if (!ja) {
        if (!(await bater(`cadcli:env:${ip}`, 5))) return json({ message: "Muitos envios seguidos. Espere uma hora." }, 429);
        if (!(await bater("cadcli:dia", 100, false))) return json({ message: "Muitos cadastros hoje. Tente amanhã ou fale com a Renova." }, 429);
      }
      const limpo = Object.fromEntries(Object.entries(d).map(([k, v]) => [k, typeof v === "boolean" ? v : tx(v, 600)]));
      const { error } = await admin.from("rv_cad_cliente_pedidos").upsert({
        id: sessao, cnpj, razao: tx(d.razao), nome: tx(d.fantasia), email_admin: tx(d.resp_email).toLowerCase(),
        dados: limpo, docs, situacao: "pendente", criado_em: new Date().toISOString(), origem: { ip },
      }, { onConflict: "id" });
      if (error) throw error;
      return json({ ok: true });
    }
    return json({ message: "Ação desconhecida." }, 400);
  } catch (e) {
    console.error("cadastro-cliente", e);
    return json({ message: "Não foi possível concluir agora. Tente de novo em alguns minutos." }, 500);
  }
});
