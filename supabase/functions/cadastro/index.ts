// Renova · função "cadastro": a equipe cadastra imobiliárias, vistoriadores e equipe, com login (e-mail + senha provisória).
// A pessoa troca a senha no primeiro acesso. Master faz tudo; Administrativo cadastra imobiliárias e vistoriadores; o Comercial só cadastra a imobiliária nova fechada no CRM.
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
// Link "Criar minha senha" do vistoriador aprovado pelo cadastro aberto (Tiago, 23/11/2026): o Master copia e manda
// (sem e-mail nem WhatsApp automáticos). O link entra no portal e obriga a criar a senha (trocar_senha); ela vale no app.
const PORTAL_URL = "https://portal.renovavistoria.com.br/";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ message: "use POST" }, 405);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const tok = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(tok);
  const quem = (u?.user?.email || "").toLowerCase();
  if (!quem) return json({ message: "Faça login." }, 401);
  const { data: eu } = await admin.from("gestores").select("papel,papeis").eq("email", quem).maybeSingle();
  if (!eu) return json({ message: "Só a equipe Renova pode cadastrar." }, 403);
  if (!(await mfaOk(admin, tok, quem))) return json({ message: MSG_MFA }, 403);
  const meus: string[] = [eu.papel, ...((eu as any).papeis || [])];
  const master = meus.includes("master");
  let b: any = {}; try { b = await req.json(); } catch { /* vazio */ }
  // Consulta de CNPJ na base pública da Receita, feita daqui do servidor (no navegador a consulta direta falhava com
  // "Failed to fetch"). Tenta três serviços públicos em sequência e devolve tudo no mesmo formato. Qualquer pessoa da
  // equipe Renova pode consultar; nada é gravado aqui.
  if (b.acao === "cnpj") {
    const d = String(b.cnpj || "").replace(/\D/g, "");
    if (d.length !== 14) return json({ message: "O CNPJ tem 14 números." }, 400);
    const pega = async (url: string) => {
      const ct = new AbortController(); const t = setTimeout(() => ct.abort(), 7000);
      try { const r = await fetch(url, { signal: ct.signal, headers: { Accept: "application/json", "User-Agent": "RenovaVistorias/1.0 (portal)" } }); return { st: r.status, j: await r.json().catch(() => null) }; }
      catch { return { st: 0, j: null }; } finally { clearTimeout(t); }
    };
    const tx = (v: unknown) => String(v ?? "").trim();
    let naoExiste = false;
    const fontes: [string, string, (j: any) => any][] = [
      ["BrasilAPI", `https://brasilapi.com.br/api/cnpj/v1/${d}`, (j) => j?.razao_social ? { razao: j.razao_social, fantasia: j.nome_fantasia, cep: j.cep, logradouro: [j.descricao_tipo_de_logradouro, j.logradouro].map(tx).filter(Boolean).join(" "), numero: j.numero, complemento: j.complemento, bairro: j.bairro, cidade: j.municipio, uf: j.uf, email: j.email, telefone: j.ddd_telefone_1, situacao: j.descricao_situacao_cadastral } : null],
      ["CNPJ.ws", `https://publica.cnpj.ws/cnpj/${d}`, (j) => { const e = j?.estabelecimento; return j?.razao_social && e ? { razao: j.razao_social, fantasia: e.nome_fantasia, cep: e.cep, logradouro: [e.tipo_logradouro, e.logradouro].map(tx).filter(Boolean).join(" "), numero: e.numero, complemento: e.complemento, bairro: e.bairro, cidade: e.cidade?.nome, uf: e.estado?.sigla, email: e.email, telefone: e.ddd1 && e.telefone1 ? `${e.ddd1}${e.telefone1}` : "", situacao: e.situacao_cadastral } : null; }],
      ["ReceitaWS", `https://receitaws.com.br/v1/cnpj/${d}`, (j) => j?.nome && j?.status !== "ERROR" ? { razao: j.nome, fantasia: j.fantasia, cep: j.cep, logradouro: j.logradouro, numero: j.numero, complemento: j.complemento, bairro: j.bairro, cidade: j.municipio, uf: j.uf, email: j.email, telefone: j.telefone, situacao: j.situacao } : null],
    ];
    for (const [nome, url, ler] of fontes) {
      const { st, j } = await pega(url);
      if (st === 404) { naoExiste = true; continue; }
      let o: any = null; try { o = ler(j); } catch { o = null; }
      if (o) { const limpo = Object.fromEntries(Object.entries(o).map(([k, v]) => [k, tx(v)])); return json({ ok: true, fonte: nome, dados: limpo }); }
    }
    return json({ message: naoExiste ? "CNPJ não encontrado na Receita. Confira os números." : "A consulta à Receita não respondeu agora. Tente de novo em um minuto ou preencha à mão." }, naoExiste ? 404 : 502);
  }
  // Master e Adm: tudo. Comercial: só cadastra a imobiliária nova que fechou no CRM (com o login dela).
  const podeComercial = meus.includes("comercial") && b.acao === "salvar_imob" && !b.id;
  // Master: tudo. Administrativo (e o antigo Adm): imobiliárias, vistoriadores e a equipe Renova, menos quem é Master
  // (só o Master cria, altera ou remove outro Master). Tiago, 19/11/2026.
  if (!meus.some((n) => ["master", "adm", "administrativo"].includes(n)) && !podeComercial) return json({ message: "Só o Master e o Administrativo podem mexer em cadastros e acessos." }, 403);
  const podeEquipe = meus.some((n) => ["master", "adm", "administrativo"].includes(n));
  if ((b.acao === "salvar_equipe" || b.acao === "remover_equipe") && !podeEquipe) return json({ message: "Só o Master e o Administrativo cadastram a equipe Renova." }, 403);
  const ehMasterAlvo = (g: any) => !!g && (g.papel === "master" || (g.papeis || []).includes("master"));
  const contas = async () => {
    const out: any[] = [];
    for (let page = 1; page <= 25; page++) {
      const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 200 });
      if (error) throw error;
      out.push(...data.users);
      if (data.users.length < 200) break;
    }
    return out;
  };
  const acharConta = async (email: string) => (await contas()).find((y) => (y.email || "").toLowerCase() === email) || null;
  // Link de uso único que entra no portal e cai direto em "Crie sua senha" (trocar_senha). Não manda e-mail.
  const linkCriarSenha = async (email: string): Promise<string> => {
    const conta = await acharConta(email);
    if (conta) await admin.auth.admin.updateUserById(conta.id, { user_metadata: { ...(conta.user_metadata || {}), trocar_senha: true } });
    const { data, error } = await admin.auth.admin.generateLink({ type: "recovery", email, options: { redirectTo: PORTAL_URL } });
    if (error) throw error;
    return data.properties.action_link;
  };
  // cria a conta (senha provisória, troca no 1º acesso) ou troca a senha de quem já tem
  const garantirLogin = async (email: string, senha: string, meta: Record<string, unknown>) => {
    let conta = await acharConta(email);
    if (!conta) {
      if (senha.length < 8) throw new Error("Defina uma senha provisória com pelo menos 8 caracteres.");
      const { data, error } = await admin.auth.admin.createUser({ email, password: senha, email_confirm: true, user_metadata: { ...meta, trocar_senha: true } });
      if (error) throw error; conta = data.user;
    } else if (senha) {
      if (senha.length < 8) throw new Error("A nova senha precisa ter pelo menos 8 caracteres.");
      const { error } = await admin.auth.admin.updateUserById(conta.id, { password: senha, email_confirm: true, user_metadata: { ...(conta.user_metadata || {}), ...meta, trocar_senha: true } });
      if (error) throw error;
    }
    return conta;
  };

  try {
    if (b.acao === "listar") {
      const [g, acs, cs] = await Promise.all([admin.from("gestores").select("email,nome,papel,papeis,criado_em").order("criado_em"), admin.from("portal_imob_acessos").select("user_id,imob_id,papel,financeiro"), contas()]);
      const porId = new Map(cs.map((c) => [c.id, c]));
      const login = (c: any) => c ? { email: c.email, ultimo: c.last_sign_in_at, criado: c.created_at, trocar: !!c.user_metadata?.trocar_senha, tipo: c.user_metadata?.tipo || null } : null;
      return json({
        master, eu: quem, equipe: podeEquipe ? (g.data || []) : [],
        logins: Object.fromEntries(cs.filter((c) => c.email).map((c) => [c.email!.toLowerCase(), login(c)])),
        imobAcessos: (acs.data || []).map((a: any) => ({ ...a, login: login(porId.get(a.user_id)) })),
      });
    }

    // planilha padrão: importa imobiliárias, vistoriadores (com dados de pagamento) e equipe de uma vez
    if (b.acao === "importar") {
      const fin = meus.some((n) => ["master", "adm", "financeiro"].includes(n));
      const t = (x: unknown, n = 200) => { const v = String(x ?? "").trim(); return v ? v.slice(0, n) : null; };
      const dig = (x: unknown) => String(x ?? "").replace(/\D/g, "");
      const out: any = { imobs: { novas: 0, alteradas: 0 }, vists: { novos: 0, alterados: 0 }, equipe: { novos: 0, alterados: 0 }, senhas: [] as any[], erros: [] as string[], avisos: [] as string[] };
      const slug = (n: string) => n.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 60) || "imob";
      for (const r of (Array.isArray(b.imobs) ? b.imobs : []).slice(0, 500)) {
        try {
          const nome = t(r.nome, 120); if (!nome) continue;
          let id = t(r.id, 80); const { data: atual } = id ? await admin.from("portal_imobiliarias").select("*").eq("id", id).maybeSingle() : { data: null };
          if (id && !atual) { out.erros.push(`Imobiliária com código ${id} não existe (apague o código para cadastrar como nova).`); continue; }
          if (!id) { id = slug(nome); const { data: ja } = await admin.from("portal_imobiliarias").select("id").eq("id", id).maybeSingle(); if (ja) id += "-" + Date.now().toString(36).slice(-3); }
          const cnpj = dig(r.cnpj); if (cnpj && cnpj.length !== 14 && cnpj.length !== 11) { out.erros.push(`${nome}: CNPJ/CPF inválido (${r.cnpj}).`); continue; }
          if (!atual) { // planilha: a mesma regra do cadastro manual (nome parecido só com CNPJ diferente)
            const { data: conf } = await admin.rpc("rv_imob_conferir_nova", { p_nome: nome, p_cnpj: cnpj && cnpj.length === 14 ? cnpj : "" });
            if (conf && conf.ok === false) { out.erros.push(`${nome}: ${conf.message}`); continue; }
          }
          const email_fin = t(r.email_fin, 120)?.toLowerCase() || null; if (email_fin && !EMAIL.test(email_fin)) { out.erros.push(`${nome}: e-mail do financeiro inválido.`); continue; }
          const extra = { ...(atual?.extra || {}), contato: t(r.contato) ?? atual?.extra?.contato ?? null, telefone: t(r.telefone, 40) ?? atual?.extra?.telefone ?? null, razao_social: t(r.razao_social) ?? atual?.extra?.razao_social ?? null };
          const end = { cep: dig(r.cep) || null, endereco: t(r.endereco), numero: t(r.numero, 20), complemento: t(r.complemento, 80), bairro: t(r.bairro, 80) };
          const mudouEnd = !!atual && ["cep", "endereco", "numero", "complemento", "bairro"].some((k) => String((end as any)[k] ?? "") !== String(atual[k] ?? ""));
          const su = t(r.sistema_url, 300); if (su && !/^https:\/\/(www\.)?renovavistoria\.com\.br\//i.test(su)) { out.erros.push(`${nome}: link do sistema inválido.`); continue; }
          const row: any = { id, nome, sistema_url: su ?? atual?.sistema_url ?? null, regiao: t(r.regiao, 40)?.toUpperCase() ?? atual?.regiao ?? null, cidade: t(r.cidade, 80) ?? atual?.cidade ?? null, extra, cnpj: cnpj || atual?.cnpj || null, email_fin: email_fin ?? atual?.email_fin ?? null, ...end, atualizado: new Date().toISOString() };
          if (mudouEnd || (!atual && end.cep)) row.endereco_em = new Date().toISOString();
          if (!atual) Object.assign(row, { aliases: [nome], moveis: 50, precos: { ENTRADA: { faixas: [{ ate: 100, valor: 110 }], ajusteAcima: 0, rotulo: "" }, SAIDA: { faixas: [{ ate: 150, valor: 120 }], ajusteAcima: 0, rotulo: "" }, REVISTORIA: { valor: 80 }, FRUSTRADA: { valor: 45 } } });
          const { error } = await admin.from("portal_imobiliarias").upsert(row, { onConflict: "id" }); if (error) throw error;
          if (atual) out.imobs.alteradas++; else out.imobs.novas++;
        } catch (e) { out.erros.push(`${r?.nome || "imobiliária"}: ${(e as any)?.message || e}`); }
      }
      let avisouFin = false;
      for (const r of (Array.isArray(b.vists) ? b.vists : []).slice(0, 500)) {
        try {
          const nome = t(r.nome, 120); if (!nome) continue;
          const antigo = t(r.email_antigo, 120)?.toLowerCase() || null; let email = t(r.email, 120)?.toLowerCase() || null;
          if (email && !EMAIL.test(email)) { out.erros.push(`${nome}: e-mail inválido.`); continue; }
          if (!email) email = antigo || nome.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, ".").replace(/^\.|\.$/g, "") + "@pendente.local";
          const { data: atual } = await admin.from("portal_membros").select("*").eq("email", antigo || email).maybeSingle();
          const apelidos = Array.isArray(r.apelidos) ? r.apelidos.map((x: string) => String(x).trim()).filter(Boolean).slice(0, 30) : (atual?.apelidos || []);
          const body = { email, nome, regiao: t(r.regiao, 40)?.toUpperCase() ?? atual?.regiao ?? null, apelidos, ativo: r.ativo !== false, papel: "vistoriador", extras: atual?.extras || {} };
          if (atual && atual.email !== email) {
            const { error } = await admin.from("portal_membros").update(body).eq("email", atual.email); if (error) throw error;
            for (const tb of ["portal_repasse", "portal_garantias", "portal_repasses_mes", "portal_envios"]) await admin.from(tb).update({ membro_email: email }).eq("membro_email", atual.email);
            await admin.from("portal_agenda").update({ vist_email: email }).eq("vist_email", atual.email);
            await admin.from("portal_membros_dados").update({ email }).eq("email", atual.email);
          } else { const { error } = await admin.from("portal_membros").upsert(body, { onConflict: "email" }); if (error) throw error; }
          const d = r.dados || {}; const temDados = Object.values(d).some((v) => String(v ?? "").trim());
          if (temDados) {
            if (!fin) { if (!avisouFin) out.avisos.push("Dados de pagamento (CPF, Pix, banco) só são gravados por quem tem acesso ao Financeiro."); avisouFin = true; }
            else {
              const cpf = dig(d.cpf); if (cpf && cpf.length !== 11) out.avisos.push(`${nome}: CPF com ${cpf.length} dígitos, confira.`);
              const dd: any = { email, nome_completo: t(d.nome_completo), cpf: cpf || null, telefone: dig(d.telefone) || null, placa: t(d.placa, 12)?.toUpperCase() || null, pix_tipo: t(d.pix_tipo, 20)?.toLowerCase() || null, pix_chave: t(d.pix_chave, 120), banco: t(d.banco, 80), agencia: t(d.agencia, 20), conta: t(d.conta, 30), tipo_conta: t(d.tipo_conta, 20)?.toLowerCase() || null, titular: t(d.titular), atualizado: new Date().toISOString(), atualizado_por: quem };
              const { error } = await admin.from("portal_membros_dados").upsert(dd, { onConflict: "email" }); if (error) throw error;
            }
          }
          if (atual) out.vists.alterados++; else out.vists.novos++;
        } catch (e) { out.erros.push(`${r?.nome || "vistoriador"}: ${(e as any)?.message || e}`); }
      }
      const eq = Array.isArray(b.equipe) ? b.equipe : [];
      if (eq.length && !master) out.avisos.push("A aba Equipe só é importada pelo Master.");
      else for (const r of eq.slice(0, 100)) {
        try {
          const email = t(r.email, 120)?.toLowerCase() || ""; if (!EMAIL.test(email)) { if (email) out.erros.push(`Equipe: e-mail inválido (${email}).`); continue; }
          const OK = ["master", "administrativo", "financeiro", "comercial", "operacional"];
          const niv = [...new Set((Array.isArray(r.niveis) ? r.niveis : []).map((x: string) => String(x).toLowerCase().trim()).filter((x: string) => OK.includes(x)))] as string[];
          if (!niv.length) { out.erros.push(`Equipe: ${email} sem nível marcado.`); continue; }
          const papel = niv.includes("master") ? "master" : niv[0]; const papeis = niv.filter((x) => x !== papel);
          if (email === quem && !niv.includes("master")) { out.erros.push("Você não pode tirar o seu próprio acesso de master."); continue; }
          const { data: atual } = await admin.from("gestores").select("email,nome,papel,papeis").eq("email", email).maybeSingle();
          const nome = t(r.nome, 120) || atual?.nome || email.split("@")[0];
          let senha = "";
          if (!atual && !(await acharConta(email))) { senha = "Renova" + Math.random().toString(36).slice(2, 8) + "!"; out.senhas.push({ nome, email, senha }); }
          if (!atual || senha) await garantirLogin(email, senha, { nome, tipo: "equipe" });
          const igual = atual && atual.nome === nome && atual.papel === papel && JSON.stringify([...(atual.papeis || [])].sort()) === JSON.stringify([...papeis].sort());
          if (igual) continue;
          const { error } = await admin.from("gestores").upsert({ email, nome, papel, papeis }, { onConflict: "email" }); if (error) throw error;
          if (atual) out.equipe.alterados++; else out.equipe.novos++;
        } catch (e) { out.erros.push(`Equipe ${r?.email || ""}: ${(e as any)?.message || e}`); }
      }
      return json({ ok: true, ...out });
    }

    if (b.acao === "salvar_equipe" || b.acao === "remover_equipe") {
      const email = String(b.email || "").trim().toLowerCase(); if (!EMAIL.test(email)) return json({ message: "E-mail inválido." }, 400);
      if (b.acao === "remover_equipe") {
        if (email === quem) return json({ message: "Você não pode remover a si mesmo." }, 400);
        const { data: alvo } = await admin.from("gestores").select("papel,papeis").eq("email", email).maybeSingle();
        if (ehMasterAlvo(alvo) && !master) return json({ message: "Só o Master pode remover outro Master." }, 403);
        const { error } = await admin.from("gestores").delete().eq("email", email); if (error) throw error;
        return json({ ok: true });
      }
      const OK = ["master", "administrativo", "financeiro", "comercial", "operacional"];
      const papel = OK.includes(b.papel) ? b.papel : "operacional";
      const papeis = [...new Set((Array.isArray(b.papeis) ? b.papeis : []).filter((x: string) => OK.includes(x) && x !== papel))] as string[];
      if (papeis.includes("master") && !master) return json({ message: "Só o Master pode dar acesso de Master." }, 403);
      if (papel === "master" && !master) return json({ message: "Só o Master pode criar outro Master." }, 403);
      const { data: atual } = await admin.from("gestores").select("papel,papeis").eq("email", email).maybeSingle();
      if (ehMasterAlvo(atual) && !master) return json({ message: "Só o Master pode alterar outro Master." }, 403);
      if (email === quem && master && papel !== "master" && !papeis.includes("master")) return json({ message: "Você não pode tirar o seu próprio acesso de master." }, 400);
      // o Administrativo não muda o próprio nível (não se promove nem se tira do cadastro por engano)
      if (email === quem && !master) return json({ message: "Você não pode alterar o seu próprio acesso. Peça ao Master." }, 403);
      const nome = String(b.nome || "").trim().slice(0, 120);
      await garantirLogin(email, String(b.senha || ""), { nome, tipo: "equipe" });
      const { error } = await admin.from("gestores").upsert({ email, nome, papel, papeis }, { onConflict: "email" }); if (error) throw error;
      return json({ ok: true });
    }

    // Pedido do link aberto de cadastro de vistoriador (Tiago, 23/11/2026): só o Master aprova. Grava os dados
    // (portal_membros + portal_membros_dados) e, se a pessoa ainda não tem login, cria com a senha provisória
    // padrão; no 1º acesso ao portal ela é obrigada a trocar (trocar_senha) e a nova senha vale no app.
    if (b.acao === "aprovar_pedido") {
      if (!master) return json({ message: "Só o Master aprova cadastros de vistoriador." }, 403);
      const { data: p, error: ep } = await admin.from("rv_cad_vist_pedidos").select("*").eq("id", String(b.id || "")).maybeSingle();
      if (ep) throw ep;
      if (!p) return json({ message: "Pedido não encontrado." }, 404);
      if (p.situacao !== "pendente") return json({ message: "Este pedido já foi decidido." }, 409);
      const d: any = p.dados || {};
      const s = (v: unknown) => String(v ?? "").trim();
      const email = s(p.email).toLowerCase();
      if (!EMAIL.test(email)) return json({ message: "E-mail do pedido inválido." }, 400);
      const regioes: string[] = (Array.isArray(d.regioes) ? d.regioes : []).map(s).filter(Boolean);
      const { data: atual } = await admin.from("portal_membros").select("email,nome,regiao,apelidos").eq("email", email).maybeSingle();
      if (!atual) {
        const { error } = await admin.from("portal_membros").insert({
          email, nome: s(d.apelido) || s(d.nome_completo), regiao: regioes[0] || null, regioes_extra: regioes.slice(1),
          apelidos: [], ativo: true, papel: "vistoriador", extras: {},
        });
        if (error) throw error;
      } else {
        const { error } = await admin.from("portal_membros").update({ ativo: true, ...(atual.regiao ? {} : { regiao: regioes[0] || null }) }).eq("email", email);
        if (error) throw error;
      }
      const titular = d.conta_de_outro ? `${s(d.titular_nome)} (${s(d.titular_cpf)})` : null;
      const { error: ed } = await admin.from("portal_membros_dados").upsert({
        email, nome_completo: s(d.nome_completo), cpf: s(d.cpf), telefone: s(d.whatsapp), placa: s(d.placa) || null,
        pix_tipo: s(d.pix_tipo), pix_chave: s(d.pix_chave), banco: s(d.banco), agencia: s(d.agencia), conta: s(d.conta),
        tipo_conta: s(d.tipo_conta), titular,
        extras: {
          apelido: s(d.apelido), rg: s(d.rg), cnh: s(d.cnh), nascimento: s(d.nascimento), cnpj_mei: s(d.cnpj_mei),
          endereco: { cep: s(d.cep), logradouro: s(d.logradouro), numero: s(d.numero), complemento: s(d.complemento), bairro: s(d.bairro), cidade: s(d.cidade), uf: s(d.uf) },
          regioes, veiculo: s(d.veiculo), celular: s(d.celular), aceite_lgpd_em: p.criado_em, pedido_id: p.id,
        },
        atualizado: new Date().toISOString(), atualizado_por: quem,
      }, { onConflict: "email" });
      if (ed) throw ed;
      let criouLogin = false;
      if (!(await acharConta(email))) {
        const aleatoria = crypto.randomUUID() + crypto.randomUUID(); // ninguém conhece; ele cria a dele pelo link
        const { error } = await admin.auth.admin.createUser({
          email, password: aleatoria, email_confirm: true,
          user_metadata: { nome: s(d.apelido) || s(d.nome_completo), tipo: "vistoriador", trocar_senha: true },
        });
        if (error) throw error;
        criouLogin = true;
      }
      const link = criouLogin ? await linkCriarSenha(email) : null;
      const { error: ea } = await admin.from("rv_cad_vist_pedidos").update({ situacao: "aprovado", decidido_por: quem, decidido_em: new Date().toISOString() }).eq("id", p.id);
      if (ea) throw ea;
      // "Juntar ao aprovar" (Tiago, 23/11/2026): o Master indicou que este vistoriador já existia com outro cadastro
      // (ex.: o das planilhas, sem e-mail real). Tudo do antigo passa para este, que fica como o único login.
      let juntou: unknown = null;
      const juntarCom = String(b.juntar_com || "").trim().toLowerCase();
      if (juntarCom && juntarCom !== email) {
        const { data: j, error: ej } = await admin.rpc("rv_juntar_vistoriador", { p_velho: juntarCom, p_novo: email });
        if (ej) return json({ ok: true, email, criou_login: criouLogin, link, aviso_juntar: `Aprovado, mas não deu para juntar: ${ej.message}` });
        juntou = j;
      }
      return json({ ok: true, email, criou_login: criouLogin, link, juntou });
    }

    // Novo link "Criar minha senha" (o anterior venceu ou a pessoa esqueceu a senha): só o Master.
    if (b.acao === "link_senha") {
      if (!master) return json({ message: "Só o Master gera o link de criar senha." }, 403);
      const email = String(b.email || "").trim().toLowerCase();
      if (!EMAIL.test(email)) return json({ message: "E-mail inválido." }, 400);
      const { data: m } = await admin.from("portal_membros").select("email").eq("email", email).maybeSingle();
      if (!m) return json({ message: "Não é vistoriador cadastrado." }, 404);
      if (!(await acharConta(email))) return json({ message: "Este vistoriador ainda não tem login. Aprove o cadastro dele primeiro." }, 409);
      return json({ ok: true, email, link: await linkCriarSenha(email) });
    }

    // Pedido do link aberto de cadastro de CLIENTE (imobiliária) — Tiago, 23/11/2026. Só o Master aprova.
    // Cria a imobiliária com os preços padrão (ou completa a que já tem o mesmo CNPJ, sem apagar nada que já existe)
    // e o login ADM do responsável com senha aleatória; devolve o link "Criar minha senha". Nada é enviado.
    if (b.acao === "aprovar_cliente") {
      if (!master) return json({ message: "Só o Master aprova cadastros de cliente." }, 403);
      const { data: p, error: ep } = await admin.from("rv_cad_cliente_pedidos").select("*").eq("id", String(b.id || "")).maybeSingle();
      if (ep) throw ep;
      if (!p) return json({ message: "Pedido não encontrado." }, 404);
      if (p.situacao !== "pendente") return json({ message: "Este pedido já foi decidido." }, 409);
      const d: any = p.dados || {};
      const s = (v: unknown) => String(v ?? "").trim();
      const so = (v: unknown) => s(v).replace(/\D/g, "");
      const email = s(p.email_admin).toLowerCase();
      if (!EMAIL.test(email)) return json({ message: "E-mail do responsável inválido." }, 400);
      const outra = await admin.from("portal_imob_acessos").select("imob_id").eq("user_id", (await acharConta(email))?.id || "00000000-0000-0000-0000-000000000000").maybeSingle();
      const nome = s(d.fantasia) || s(p.razao);
      const { data: todas } = await admin.from("portal_imobiliarias").select("*");
      let atual: any = (todas || []).find((i: any) => so(i.cnpj) === p.cnpj) || null;
      if (outra.data && (!atual || outra.data.imob_id !== atual.id)) return json({ message: `O e-mail ${email} já é login de outra imobiliária (${outra.data.imob_id}). Peça outro e-mail ao cliente ou ajuste o acesso antes.` }, 409);
      let id = atual?.id as string | undefined;
      if (!id) {
        id = nome.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 60) || "imob";
        if ((todas || []).some((i: any) => i.id === id)) id += "-" + Date.now().toString(36).slice(-3);
      }
      const vazio = (v: unknown) => v == null || s(v) === "";
      const pega = (campo: string, novo: unknown) => (atual && !vazio(atual[campo]) ? atual[campo] : (vazio(novo) ? null : novo));
      const logradouro = s(d.logradouro);
      const cadastroLink = {
        pedido_id: p.id, recebido_em: p.criado_em, aprovado_em: new Date().toISOString(), aprovado_por: quem,
        responsavel: { nome: s(d.resp_nome), cpf: s(d.resp_cpf), cargo: s(d.resp_cargo), email, whatsapp: s(d.resp_whats) },
        financeiro: { nome: s(d.fin_nome), email: s(d.fin_email).toLowerCase(), whatsapp: s(d.fin_whats), pagamento: s(d.pagamento) },
        operacional: { nome: s(d.op_nome), email: s(d.op_email).toLowerCase(), whatsapp: s(d.op_whats) },
        inscricao_municipal: s(d.im), site: s(d.site), creci: s(d.creci), volume_mes: s(d.volume), sistema: s(d.sistema),
        cidades: s(d.cidades), obs: s(d.obs), docs: p.docs, aceite_em: p.criado_em,
      };
      const ex = { ...(atual?.extra || {}) };
      if (vazio(ex.razao)) ex.razao = s(p.razao);
      if (vazio(ex.razao_social)) ex.razao_social = s(p.razao);
      if (vazio(ex.contato)) ex.contato = s(d.fin_nome) || s(d.resp_nome);
      if (vazio(ex.telefone)) { ex.telefone = so(d.fin_whats); ex.telefone_fonte = "cadastro_cliente"; }
      if (atual && vazio(atual.email_fin)) ex.email_fin_fonte = "cadastro_cliente";
      if (!atual) ex.email_fin_fonte = "cadastro_cliente";
      ex.cadastro_link = cadastroLink;
      // Quem recebe os e-mails (emails_por_setor.sql): o cadastro de cliente já separa financeiro e operacional.
      if (vazio(ex.avisos_fin) && s(d.fin_email)) ex.avisos_fin = s(d.fin_email).toLowerCase();
      if (vazio(ex.avisos_op) && s(d.op_email)) ex.avisos_op = s(d.op_email).toLowerCase();
      const row: any = {
        id, nome: atual?.nome || nome, regiao: pega("regiao", s(d.regiao)), cidade: pega("cidade", s(d.cidade).toUpperCase()),
        cnpj: pega("cnpj", p.cnpj), email_fin: pega("email_fin", s(d.fin_email).toLowerCase()),
        cep: pega("cep", so(d.cep)), endereco: pega("endereco", logradouro.toUpperCase()), numero: pega("numero", s(d.numero)),
        complemento: pega("complemento", s(d.complemento)), bairro: pega("bairro", s(d.bairro)),
        quer_nota: atual?.quer_nota ?? (d.nota === "sim" ? true : d.nota === "nao" ? false : null),
        extra: ex, atualizado: new Date().toISOString(),
      };
      if (!atual) Object.assign(row, { aliases: [...new Set([nome, s(p.razao)].filter(Boolean))], moveis: 50, modo_cobranca: "mensal", endereco_em: new Date().toISOString(),
        precos: { ENTRADA: { faixas: [{ ate: 100, valor: 110 }], ajusteAcima: 0, rotulo: "" }, SAIDA: { faixas: [{ ate: 150, valor: 120 }], ajusteAcima: 0, rotulo: "" }, REVISTORIA: { valor: 80 }, FRUSTRADA: { valor: 45 } } });
      const { error: ei } = await admin.from("portal_imobiliarias").upsert(row, { onConflict: "id" });
      if (ei) throw ei;
      let conta = await acharConta(email);
      let criouLogin = false;
      if (!conta) {
        const aleatoria = crypto.randomUUID() + crypto.randomUUID(); // ninguém conhece; ele cria a dele pelo link
        const { data, error } = await admin.auth.admin.createUser({ email, password: aleatoria, email_confirm: true, user_metadata: { nome: s(d.resp_nome), tipo: "imobiliaria", trocar_senha: true } });
        if (error) throw error;
        conta = data.user; criouLogin = true;
      }
      const { error: e2 } = await admin.from("portal_imob_acessos").upsert({ user_id: conta!.id, imob_id: id, papel: "admin" }, { onConflict: "user_id" });
      if (e2) throw e2;
      const link = criouLogin ? await linkCriarSenha(email) : null;
      const { error: ea } = await admin.from("rv_cad_cliente_pedidos").update({ situacao: "aprovado", decidido_por: quem, decidido_em: new Date().toISOString(), imob_id: id }).eq("id", p.id);
      if (ea) throw ea;
      return json({ ok: true, id, ja_existia: !!atual, email, criou_login: criouLogin, link });
    }

    // Senhas provisórias em lote (Tiago, 23/11/2026): para os vistoriadores que ainda não criaram a própria senha.
    // Uma senha DIFERENTE e aleatória por pessoa (nunca uma senha igual para todos), com troca obrigatória no 1º acesso
    // ao portal (trocar_senha). Devolve a lista para o Master mandar pelo WhatsApp; nada é enviado por e-mail.
    if (b.acao === "senhas_provisorias") {
      if (!master) return json({ message: "Só o Master gera senhas provisórias." }, 403);
      const emails: string[] = [...new Set((Array.isArray(b.emails) ? b.emails : []).map((x: unknown) => String(x || "").trim().toLowerCase()).filter((x: string) => EMAIL.test(x)))].slice(0, 100) as string[];
      if (!emails.length) return json({ message: "Escolha pelo menos um vistoriador." }, 400);
      const { data: membros } = await admin.from("portal_membros").select("email,nome,papel,ativo").in("email", emails);
      const ALF = "abcdefghjkmnpqrstuvwxyz23456789";
      const gerar = () => { const r = new Uint32Array(6); crypto.getRandomValues(r); return "rv-" + [...r].map((x) => ALF[x % ALF.length]).join(""); };
      const feitos: { email: string; nome: string; senha: string }[] = [];
      const pulados: { email: string; motivo: string }[] = [];
      for (const email of emails) {
        const m = (membros || []).find((x: any) => x.email === email);
        if (!m || m.papel === "gestor") { pulados.push({ email, motivo: "não é vistoriador" }); continue; }
        const conta = await acharConta(email);
        if (!conta) { pulados.push({ email, motivo: "ainda sem login (aprove o cadastro antes)" }); continue; }
        if (!conta.user_metadata?.trocar_senha && !b.forcar) { pulados.push({ email, motivo: "já criou a própria senha" }); continue; }
        const senha = gerar();
        const { error } = await admin.auth.admin.updateUserById(conta.id, { password: senha, user_metadata: { ...(conta.user_metadata || {}), trocar_senha: true } });
        if (error) { pulados.push({ email, motivo: error.message }); continue; }
        feitos.push({ email, nome: m.nome, senha });
      }
      return json({ ok: true, feitos, pulados });
    }

    // Abrir um documento enviado no cadastro de cliente (link de 10 minutos). Só o Master.
    if (b.acao === "doc_cliente") {
      if (!master) return json({ message: "Só o Master vê os documentos do cadastro." }, 403);
      const caminho = String(b.caminho || "");
      if (!/^pedidos\/[0-9a-f-]{36}\/[a-z_]+\.[a-z]{3,4}$/.test(caminho)) return json({ message: "Documento inválido." }, 400);
      const { data, error } = await admin.storage.from("cadastros").createSignedUrl(caminho, 600);
      if (error) throw error;
      return json({ ok: true, url: data.signedUrl });
    }

    // Link "Criar minha senha" para o login ADM de uma imobiliária. Só o Master.
    if (b.acao === "link_senha_imob") {
      if (!master) return json({ message: "Só o Master gera o link de criar senha." }, 403);
      const email = String(b.email || "").trim().toLowerCase();
      const conta = EMAIL.test(email) ? await acharConta(email) : null;
      if (!conta) return json({ message: "Este e-mail ainda não tem login." }, 404);
      const { data: ac } = await admin.from("portal_imob_acessos").select("imob_id").eq("user_id", conta.id).maybeSingle();
      if (!ac) return json({ message: "Este login não é de imobiliária." }, 409);
      return json({ ok: true, email, link: await linkCriarSenha(email) });
    }

    if (b.acao === "salvar_vistoriador") {
      const nome = String(b.nome || "").trim(); if (!nome) return json({ message: "Informe o nome." }, 400);
      const antigo = String(b.email_antigo || "").trim().toLowerCase();
      let email = String(b.email || "").trim().toLowerCase();
      if (email && !EMAIL.test(email)) return json({ message: "E-mail inválido." }, 400);
      if (!email) email = antigo && antigo.endsWith("@pendente.local") ? antigo : nome.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, ".").replace(/^\.|\.$/g, "") + "@pendente.local";
      const body = { email, nome, regiao: b.regiao || null, apelidos: Array.isArray(b.apelidos) ? b.apelidos : [], ativo: b.ativo !== false, papel: "vistoriador", extras: b.extras || {} };
      if (antigo && antigo !== email) {
        const { error } = await admin.from("portal_membros").update(body).eq("email", antigo); if (error) throw error;
        for (const t of ["portal_repasse", "portal_garantias", "portal_repasses_mes", "portal_envios"]) await admin.from(t).update({ membro_email: email }).eq("membro_email", antigo);
        await admin.from("portal_agenda").update({ vist_email: email }).eq("vist_email", antigo);
      } else {
        const { error } = await admin.from("portal_membros").upsert(body, { onConflict: "email" }); if (error) throw error;
      }
      if (b.senha && !email.endsWith("@pendente.local")) await garantirLogin(email, String(b.senha), { nome, tipo: "vistoriador" });
      return json({ ok: true, email });
    }

    if (b.acao === "salvar_imob") {
      const nome = String(b.nome || "").trim(); if (!nome) return json({ message: "Informe o nome da imobiliária." }, 400);
      let id = String(b.id || "").trim();
      const cnpj = String(b.cnpj ?? "").replace(/\D/g, "");
      if (!id) {
        // Nome parecido com uma imobiliária que já existe só entra com CNPJ diferente (Tiago, 30/11/2026): evita cadastro em dobro.
        const { data: conf, error: eConf } = await admin.rpc("rv_imob_conferir_nova", { p_nome: nome, p_cnpj: cnpj });
        if (eConf) throw eConf;
        if (conf && conf.ok === false) return json({ message: conf.message, parecidas: conf.parecidas ?? null }, 409);
        id = nome.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 60) || "imob";
        const { data: ja } = await admin.from("portal_imobiliarias").select("id").eq("id", id).maybeSingle(); if (ja) id += "-" + Date.now().toString(36).slice(-3);
      }
      const { data: atual } = await admin.from("portal_imobiliarias").select("*").eq("id", id).maybeSingle();
      const extra = { ...(atual?.extra || {}), contato: b.contato || atual?.extra?.contato || null, telefone: b.telefone ?? atual?.extra?.telefone ?? null };
      const row: any = { id, nome, regiao: b.regiao || null, cidade: b.cidade || null, extra, atualizado: new Date().toISOString() };
      if (b.sistema_url !== undefined) { const su = String(b.sistema_url || "").trim(); if (su && !/^https:\/\/(www\.)?renovavistoria\.com\.br\//i.test(su)) return json({ message: "O link do sistema precisa começar com https://www.renovavistoria.com.br/" }, 400); row.sistema_url = su || null; }
      if (cnpj) {
        if (cnpj.length !== 14) return json({ message: "CNPJ incompleto: confira os 14 números." }, 400);
        const { data: dono } = await admin.from("portal_imobiliarias").select("id, nome").eq("cnpj", cnpj).neq("id", id).limit(1).maybeSingle();
        if (dono) return json({ message: `Este CNPJ já é da imobiliária ${dono.nome}.` }, 409);
        row.cnpj = cnpj;
      }
      if (!atual) Object.assign(row, { aliases: [nome], moveis: 50, precos: { ENTRADA: { faixas: [{ ate: 100, valor: 110 }], ajusteAcima: 0, rotulo: "" }, SAIDA: { faixas: [{ ate: 150, valor: 120 }], ajusteAcima: 0, rotulo: "" }, REVISTORIA: { valor: 80 }, FRUSTRADA: { valor: 45 } } });
      if (!atual && b.precos && typeof b.precos === "object") row.precos = b.precos; // preços da proposta aceita no CRM
      if (!atual && b.moveis != null && !isNaN(+b.moveis)) row.moveis = +b.moveis;
      const { error } = await admin.from("portal_imobiliarias").upsert(row, { onConflict: "id" }); if (error) throw error;
      const email = String(b.email || "").trim().toLowerCase();
      if (email) {
        if (!EMAIL.test(email)) return json({ message: "E-mail de acesso inválido." }, 400);
        const conta = await garantirLogin(email, String(b.senha || ""), { nome, tipo: "imobiliaria" });
        const papel = b.papel === "operacional" || b.papel === "financeiro" ? b.papel : "admin"; // ADM, Operacional ou Financeiro
        // 30/11/2026: ADM = tudo menos o financeiro; "financeiro" é uma caixa à parte, que soma ao ADM ou ao Operacional.
        const financeiro = papel === "financeiro" || b.financeiro === true || b.financeiro === "on" || b.financeiro === "1";
        const { error: e2 } = await admin.from("portal_imob_acessos").upsert({ user_id: conta!.id, imob_id: id, papel, financeiro }, { onConflict: "user_id" }); if (e2) throw e2;
      }
      return json({ ok: true, id });
    }

    if (b.acao === "papel_imob") {
      const papel = b.papel === "operacional" || b.papel === "financeiro" ? b.papel : "admin"; // ADM, Operacional ou Financeiro
      const financeiro = papel === "financeiro" || b.financeiro === true;
      const { error } = await admin.from("portal_imob_acessos").update({ papel, financeiro }).eq("user_id", String(b.user_id || "")); if (error) throw error;
      return json({ ok: true });
    }
    if (b.acao === "remover_acesso_imob") {
      const { error } = await admin.from("portal_imob_acessos").delete().eq("user_id", String(b.user_id || "")); if (error) throw error;
      return json({ ok: true });
    }
    return json({ message: "Ação desconhecida." }, 400);
  } catch (e) {
    return json({ message: String((e as any)?.message || e) }, 500);
  }
});
