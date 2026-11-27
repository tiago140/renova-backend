// Portal Gestão Renova · função "fixin": pede à Fixin o orçamento do reparo de uma ocorrência (garantia Renova)
// e traz de volta o andamento e o valor. Só a equipe Renova usa. O token da integração fica em portal_segredos (só service role).
import { createClient } from "npm:@supabase/supabase-js@2";
import { mfaOk, MSG_MFA } from "../_compartilhado/mfa.ts";

const FIXIN = "https://nizpjlxgxrrmakoxdlkb.supabase.co/functions/v1/renova-garantia";
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: u } = await db.auth.getUser((req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, ""));
  const quem = (u?.user?.email || "").toLowerCase();
  const { data: eu } = quem ? await db.from("gestores").select("papel,nome").eq("email", quem).maybeSingle() : { data: null };
  if (!eu) return json({ message: "Só a equipe Renova." }, 403);
  if (!(await mfaOk(db, (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, ""), quem))) return json({ message: MSG_MFA }, 403);
  const { data: seg } = await db.from("portal_segredos").select("valor").eq("chave", "fixin_token").maybeSingle();
  const chamar = async (corpo: unknown) => {
    const r = await fetch(FIXIN, { method: "POST", headers: { "Content-Type": "application/json", "x-renova-token": seg?.valor || "" }, body: JSON.stringify(corpo) });
    const j = await r.json().catch(() => ({ ok: false, motivo: "resposta inválida da Fixin" }));
    if (!j.ok) throw new Error("Fixin: " + (j.motivo || r.status));
    return j;
  };
  let b: any = {}; try { b = await req.json(); } catch { /* vazio */ }
  try {
    if (b.acao === "pedir") {
      const { data: g } = await db.from("portal_garantias").select("*").eq("id", b.id).maybeSingle();
      if (!g) return json({ message: "Ocorrência não encontrada." }, 404);
      if (!g.imovel) return json({ message: "Preencha o endereço do imóvel na ocorrência antes de pedir o orçamento." }, 400);
      const fotos: string[] = [];
      if ((g.fotos || []).length) { const { data } = await db.storage.from("ocorrencias").createSignedUrls(g.fotos, 60 * 60 * 24 * 60); (data || []).forEach((x: any) => x.signedUrl && fotos.push(x.signedUrl)); }
      const j = await chamar({ acao: "criar", solicitante: (eu.nome || quem) + " (Renova)", ocorrencia: { id: g.id, imovel: g.imovel, descricao: g.descricao, relato: g.relato, imobiliaria: g.imobiliaria, laudo: g.laudo, orcamento_ref: g.orcamento, fotos } });
      const fixin = { ...j.orcamento, pedido_em: new Date().toISOString(), pedido_por: quem, consultado_em: new Date().toISOString() };
      await db.from("portal_garantias").update({ fixin }).eq("id", g.id);
      return json({ ok: true, fixin, ja_existia: !!j.ja_existia });
    }
    if (b.acao === "atualizar") {
      const { data: gs } = await db.from("portal_garantias").select("id,fixin,orcamento").not("fixin", "is", null);
      const abertas = (gs || []).filter((g: any) => g.fixin?.id && g.fixin.status !== "finalizado" && g.fixin.status !== "rejeitado");
      if (!abertas.length) return json({ ok: true, atualizadas: 0, lista: [] });
      const j = await chamar({ acao: "status", ids: abertas.map((g: any) => g.fixin.id) });
      const porId = new Map((j.orcamentos || []).map((o: any) => [o.id, o]));
      const lista = [];
      for (const g of abertas) {
        const o: any = porId.get(g.fixin.id); if (!o) continue;
        const fixin = { ...g.fixin, ...o, consultado_em: new Date().toISOString() };
        const upd: any = { fixin };
        if (o.total != null && (g.orcamento == null || g.fixin.total === g.orcamento)) upd.orcamento = o.total; // valor da Fixin vira o orçamento da ocorrência
        await db.from("portal_garantias").update(upd).eq("id", g.id);
        if (o.status !== g.fixin.status) await db.from("portal_notificacoes").insert({ para: "equipe", titulo: `Fixin ${o.numero}: ${o.status_txt}`, texto: o.total != null ? `Orçamento do reparo: R$ ${Number(o.total).toLocaleString("pt-BR", { minimumFractionDigits: 2 })}` : null, tab: "ocorrencias", ref: g.id });
        lista.push({ id: g.id, fixin, orcamento: upd.orcamento ?? g.orcamento });
      }
      return json({ ok: true, atualizadas: lista.length, lista });
    }
    return json({ message: "Ação desconhecida." }, 400);
  } catch (e) {
    return json({ message: String((e as any)?.message || e) }, 500);
  }
});
