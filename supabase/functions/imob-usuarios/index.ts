// Renova · função "imob-usuarios": o ADM de cada imobiliária cuida dos usuários DA PRÓPRIA imobiliária (Tiago, 25/11/2026).
// Pode criar, editar (nome, nível, foto) e gerar senha provisória. Excluir também pode, mas só depois de um aviso bem
// grande na tela e de marcar que tem permissão; toda exclusão fica registrada e a Renova é avisada (dá para devolver).
// Travas: só mexe em quem é da mesma imobiliária; nunca em conta que já existe no portal por outro caminho (equipe Renova,
// vistoriador ou outra imobiliária); a imobiliária nunca fica sem ADM; ninguém muda o próprio nível nem se exclui.
// Sem e-mail nem WhatsApp automáticos: a senha provisória aparece uma vez na tela para o ADM passar à pessoa, que cria
// a senha definitiva no primeiro acesso (trocar_senha).
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const NIVEIS = ["admin", "operacional", "financeiro"];
const BUCKET = "usuarios";
const MAX_USUARIOS = 40;
const MAX_FOTO = 400 * 1024; // a tela já reduz a foto para ~320 px

const ALF = "abcdefghjkmnpqrstuvwxyz23456789";
const senhaProvisoria = () => { const r = new Uint32Array(8); crypto.getRandomValues(r); return "rv-" + [...r].map((x) => ALF[x % ALF.length]).join(""); };
const limpo = (v: unknown, n: number) => String(v ?? "").replace(/\s+/g, " ").trim().slice(0, n);

function fotoBytes(b64: unknown): Uint8Array | null {
  const s = String(b64 || "").replace(/^data:image\/jpeg;base64,/, "");
  if (!s || s.length > MAX_FOTO * 1.4) return null;
  let bin: string; try { bin = atob(s); } catch { return null; }
  const u = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i++) u[i] = bin.charCodeAt(i);
  if (u.length < 200 || u.length > MAX_FOTO || u[0] !== 0xff || u[1] !== 0xd8 || u[2] !== 0xff) return null; // só JPEG de verdade
  return u;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ message: "use POST" }, 405);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const tok = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(tok);
  const eu = u?.user; const quem = (eu?.email || "").toLowerCase();
  if (!eu || !quem) return json({ message: "Faça login." }, 401);
  const { data: meu } = await admin.from("portal_imob_acessos").select("user_id,imob_id,papel,financeiro,nome,foto_path").eq("user_id", eu.id).maybeSingle();
  if (!meu) return json({ message: "Este login não é de imobiliária." }, 403);
  let b: any = {}; try { b = await req.json(); } catch { /* vazio */ }

  const assinar = async (path: string | null) => { if (!path) return null; const { data } = await admin.storage.from(BUCKET).createSignedUrl(path, 3600); return data?.signedUrl || null; };

  // Quem está logado (qualquer nível): nome e foto, para a barra do topo.
  if (b.acao === "eu") return json({ ok: true, nome: meu.nome || null, papel: meu.papel, foto_url: await assinar(meu.foto_path) });

  if (meu.papel !== "admin") return json({ message: "Só o ADM da imobiliária cuida dos usuários." }, 403);
  // Níveis com caixa (Tiago, 30/11/2026): ADM = tudo menos o financeiro; "Financeiro" é uma marca à parte, que soma.
  // Só o ADM que TEM o financeiro dá ou tira o financeiro de alguém (senão ele se daria um acesso que não tem).
  const meuFin = meu.financeiro === true;
  const temFin = (x: any) => x?.papel === "financeiro" || x?.financeiro === true;
  const SEM_FIN = "Só um ADM com o Financeiro marcado, ou a Renova, dá ou tira o acesso ao financeiro.";
  const imobId: string = meu.imob_id;
  const registrar = (acao: string, alvo: any, dados: Record<string, unknown> = {}) =>
    admin.from("portal_imob_usuarios_log").insert({ imob_id: imobId, quem, acao, alvo_user: alvo?.user_id || null, alvo_email: alvo?.email || null, dados });
  const daCasa = async () => { const { data, error } = await admin.from("portal_imob_acessos").select("user_id,imob_id,papel,financeiro,nome,foto_path,criado_em").eq("imob_id", imobId); if (error) throw error; return data || []; };
  const alvoDe = async (id: unknown) => { const uid = String(id || ""); const todos = await daCasa(); const a = todos.find((x: any) => x.user_id === uid) || null; return { a, todos }; };
  const contaDe = async (uid: string) => { const { data } = await admin.auth.admin.getUserById(uid); return data?.user || null; };
  const acharPorEmail = async (email: string) => {
    for (let page = 1; page <= 25; page++) {
      const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 200 }); if (error) throw error;
      const c = data.users.find((y) => (y.email || "").toLowerCase() === email); if (c) return c;
      if (data.users.length < 200) break;
    }
    return null;
  };
  const gravarFoto = async (uid: string, b64: unknown) => {
    const bytes = fotoBytes(b64); if (!bytes) throw new Error("Foto inválida. Use uma imagem JPG de até 400 KB.");
    const path = `imob/${imobId}/${uid}-${Date.now().toString(36)}.jpg`;
    const { error } = await admin.storage.from(BUCKET).upload(path, bytes, { contentType: "image/jpeg", upsert: true }); if (error) throw error;
    return path;
  };

  try {
    if (b.acao === "listar") {
      const todos = await daCasa();
      const { data: im } = await admin.from("portal_imobiliarias").select("id,nome").eq("id", imobId).maybeSingle();
      const usuarios = await Promise.all(todos.map(async (a: any) => {
        const c = await contaDe(a.user_id);
        return { user_id: a.user_id, email: c?.email || null, nome: a.nome || c?.user_metadata?.nome_pessoa || null, papel: a.papel || "admin", financeiro: temFin(a), criado_em: a.criado_em,
          ultimo: c?.last_sign_in_at || null, trocar: !!c?.user_metadata?.trocar_senha, foto_url: await assinar(a.foto_path), eu: a.user_id === eu.id };
      }));
      usuarios.sort((x, y) => Number(y.eu) - Number(x.eu) || String(x.nome || x.email).localeCompare(String(y.nome || y.email)));
      return json({ ok: true, imob: im || { id: imobId, nome: "" }, usuarios, posso_financeiro: meuFin });
    }

    if (b.acao === "criar") {
      const email = limpo(b.email, 160).toLowerCase(), nome = limpo(b.nome, 80);
      const papel = NIVEIS.includes(b.papel) ? b.papel : "operacional";
      const financeiro = papel === "financeiro" || b.financeiro === true;
      if (financeiro && !meuFin) return json({ message: SEM_FIN }, 403);
      if (!nome) return json({ message: "Informe o nome da pessoa." }, 400);
      if (!EMAIL.test(email)) return json({ message: "E-mail inválido." }, 400);
      const todos = await daCasa();
      if (todos.length >= MAX_USUARIOS) return json({ message: `Limite de ${MAX_USUARIOS} usuários por imobiliária. Fale com a Renova.` }, 409);
      const senha = senhaProvisoria();
      let conta = await acharPorEmail(email);
      if (conta) {
        // Conta que já existe: só reaproveita se for alguém que esta mesma imobiliária tinha e excluiu. Qualquer outro caso
        // (equipe Renova, vistoriador, outra imobiliária, já é usuário daqui) é recusado: aqui nunca se troca a senha de terceiros.
        if (todos.some((x: any) => x.user_id === conta!.id)) return json({ message: "Esta pessoa já é usuária da sua imobiliária." }, 409);
        const [{ data: outra }, { data: gest }, { data: memb }, { data: foiDaqui }] = await Promise.all([
          admin.from("portal_imob_acessos").select("user_id").eq("user_id", conta.id).maybeSingle(),
          admin.from("gestores").select("email").eq("email", email).maybeSingle(),
          admin.from("portal_membros").select("email").eq("email", email).maybeSingle(),
          admin.from("portal_imob_usuarios_log").select("id").eq("imob_id", imobId).eq("alvo_user", conta.id).eq("acao", "excluir").limit(1)]);
        if (outra || gest || memb || !(foiDaqui || []).length) return json({ message: "Este e-mail já tem cadastro no portal. Use outro e-mail ou fale com a Renova." }, 409);
        const { error } = await admin.auth.admin.updateUserById(conta.id, { password: senha, email_confirm: true, user_metadata: { ...(conta.user_metadata || {}), tipo: "imobiliaria", nome_pessoa: nome, trocar_senha: true } });
        if (error) throw error;
      } else {
        const { data, error } = await admin.auth.admin.createUser({ email, password: senha, email_confirm: true, user_metadata: { tipo: "imobiliaria", nome_pessoa: nome, trocar_senha: true } });
        if (error) throw error; conta = data.user;
      }
      const { error: e2 } = await admin.from("portal_imob_acessos").insert({ user_id: conta!.id, imob_id: imobId, papel, financeiro, nome, criado_por: quem });
      if (e2) throw e2;
      let fotoErro: string | null = null;
      if (b.foto_b64) { try { const path = await gravarFoto(conta!.id, b.foto_b64); await admin.from("portal_imob_acessos").update({ foto_path: path }).eq("user_id", conta!.id); } catch (e) { fotoErro = String((e as any)?.message || e); } }
      await registrar("criar", { user_id: conta!.id, email }, { nome, papel, financeiro });
      return json({ ok: true, user_id: conta!.id, email, senha, foto_erro: fotoErro });
    }

    if (b.acao === "editar") {
      const { a, todos } = await alvoDe(b.user_id);
      if (!a) return json({ message: "Usuário não encontrado na sua imobiliária." }, 404);
      const muda: Record<string, unknown> = {};
      if (b.nome !== undefined) { const nome = limpo(b.nome, 80); if (!nome) return json({ message: "Informe o nome da pessoa." }, 400); muda.nome = nome; }
      if (b.papel !== undefined && b.papel !== (a.papel || "admin")) {
        if (!NIVEIS.includes(b.papel)) return json({ message: "Nível inválido." }, 400);
        if (a.user_id === eu.id) return json({ message: "Você não muda o seu próprio nível. Peça a outro ADM da imobiliária ou à Renova." }, 409);
        if ((a.papel || "admin") === "admin" && todos.filter((x: any) => (x.papel || "admin") === "admin").length <= 1) return json({ message: "A imobiliária precisa ter pelo menos um ADM." }, 409);
        if ((b.papel === "financeiro" || a.papel === "financeiro") && !meuFin) return json({ message: SEM_FIN }, 403);
        muda.papel = b.papel;
        if (b.papel === "financeiro") muda.financeiro = true;
        else if (a.papel === "financeiro" && b.financeiro === undefined) muda.financeiro = false;
      }
      if (b.financeiro !== undefined && (muda.papel ?? a.papel) !== "financeiro" && (b.financeiro === true) !== (a.financeiro === true)) {
        if (!meuFin) return json({ message: SEM_FIN }, 403);
        if (a.user_id === eu.id) return json({ message: "Você não muda o seu próprio acesso ao financeiro. Peça a outro ADM ou à Renova." }, 409);
        muda.financeiro = b.financeiro === true;
      }
      if (b.foto_b64) { const antiga = a.foto_path; muda.foto_path = await gravarFoto(a.user_id, b.foto_b64); if (antiga) await admin.storage.from(BUCKET).remove([antiga]).catch(() => {}); }
      if (!Object.keys(muda).length) return json({ ok: true });
      const { error } = await admin.from("portal_imob_acessos").update(muda).eq("user_id", a.user_id).eq("imob_id", imobId); if (error) throw error;
      const c = await contaDe(a.user_id);
      await registrar("editar", { user_id: a.user_id, email: c?.email }, { nome: muda.nome ?? undefined, papel: muda.papel ?? undefined, financeiro: muda.financeiro ?? undefined, papel_antes: muda.papel ? (a.papel || "admin") : undefined, foto: muda.foto_path ? true : undefined });
      return json({ ok: true });
    }

    if (b.acao === "senha") {
      const { a } = await alvoDe(b.user_id);
      if (!a) return json({ message: "Usuário não encontrado na sua imobiliária." }, 404);
      if (a.user_id === eu.id) return json({ message: "Para a sua própria senha, use \"Esqueci minha senha\" na tela de entrada." }, 409);
      const c = await contaDe(a.user_id); if (!c?.email) return json({ message: "Este usuário está sem login. Fale com a Renova." }, 409);
      const senha = senhaProvisoria();
      const { error } = await admin.auth.admin.updateUserById(c.id, { password: senha, user_metadata: { ...(c.user_metadata || {}), trocar_senha: true } }); if (error) throw error;
      await registrar("senha", { user_id: a.user_id, email: c.email });
      return json({ ok: true, email: c.email, nome: a.nome || null, senha });
    }

    if (b.acao === "excluir") {
      if (b.tenho_permissao !== true) return json({ message: "Confirme que você tem permissão para excluir este usuário." }, 400);
      const { a, todos } = await alvoDe(b.user_id);
      if (!a) return json({ message: "Usuário não encontrado na sua imobiliária." }, 404);
      if (a.user_id === eu.id) return json({ message: "Você não exclui o seu próprio acesso. Peça a outro ADM da imobiliária ou à Renova." }, 409);
      if ((a.papel || "admin") === "admin" && todos.filter((x: any) => (x.papel || "admin") === "admin").length <= 1) return json({ message: "A imobiliária precisa ter pelo menos um ADM." }, 409);
      const c = await contaDe(a.user_id);
      // o registro guarda o que é preciso para a Renova devolver o acesso (nível, nome e foto ficam guardados)
      await registrar("excluir", { user_id: a.user_id, email: c?.email }, { nome: a.nome, papel: a.papel || "admin", foto_path: a.foto_path, motivo: limpo(b.motivo, 300) || null });
      const { error } = await admin.from("portal_imob_acessos").delete().eq("user_id", a.user_id).eq("imob_id", imobId); if (error) throw error;
      const { data: im } = await admin.from("portal_imobiliarias").select("nome").eq("id", imobId).maybeSingle();
      await admin.from("portal_notificacoes").insert({ para: "equipe", titulo: "Imobiliária excluiu um usuário", texto: `${im?.nome || imobId} · ${a.nome || c?.email || "usuário"} (${c?.email || "sem e-mail"}) · excluído por ${quem}`, tab: "cadastros", ref: imobId });
      return json({ ok: true });
    }
    return json({ message: "Ação desconhecida." }, 400);
  } catch (e) {
    return json({ message: String((e as any)?.message || e) }, 500);
  }
});
