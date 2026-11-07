// sync-drive: ponte Drive ↔ Portal. O Apps Script manda cada planilha (como está) e recebe de volta o que foi lançado no portal.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { createHash } from 'node:crypto';
import { transformar, transformarVist } from './parse.js';

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const md5 = (s: string) => createHash('md5').update(s, 'utf8').digest('hex');
const H = { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, apikey, content-type' };
const res = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: H });

async function log(assunto: string, detalhe: unknown, ok: boolean) {
  await db.from('portal_sync_log').insert({ origem: 'drive', destino: 'portal', assunto, detalhe, ok });
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: H });
  if (req.method !== 'POST') return res({ ok: false, motivo: 'use POST' }, 405);
  let body: any;
  try { body = await req.json(); } catch { return res({ ok: false, motivo: 'JSON inválido' }, 400); }
  const { data: integ } = await db.from('portal_integracao').select('token').limit(1).maybeSingle();
  if (!integ?.token || body.token !== integ.token) return res({ ok: false, motivo: 'token inválido' }, 401);

  try {
    if (body.acao === 'imob') {
      const arq = body.arquivo;
      // imobiliária nova: a planilha é reconhecida pelo arquivo ligado no cadastro do portal (sem mexer no código)
      const { data: cad } = arq?.fid ? await db.from('portal_imobiliarias').select('id').eq('arquivo_id', arq.fid).limit(1).maybeSingle() : { data: null };
      const o = transformar(arq, md5, cad?.id || null);
      if (!o) return res({ ok: false, fora: true, motivo: 'planilha fora do mapa de imobiliárias' });
      const novas = o.imob.nova ? [[o.imob.id, o.imob.nome, o.imob.regiao, o.imob.fid]] : [];
      let r = await db.rpc('portal_ingerir_lotes', { p: { lotes: o.lotes, novas } }); if (r.error) throw r.error;
      let linhas = 0;
      for (let i = 0; i < o.grupos.length; i += 4) {
        r = await db.rpc('portal_ingerir_pack', { p: o.grupos.slice(i, i + 4) }); if (r.error) throw r.error;
        linhas += (r.data as any)?.linhas || 0;
      }
      const rec: Record<string, unknown> = {};
      for (const l of o.lotes) {
        const uids = o.grupos.filter((g: any) => g.m === l.mes).flatMap((g: any) => g.r.map((x: any) => x[0]));
        r = await db.rpc('portal_reconciliar', { p_imob: l.imob, p_mes: l.mes, p_uids: uids, p_sem: l.sem }); if (r.error) throw r.error;
        rec[l.mes] = r.data;
      }
      const pend = await db.rpc('portal_pendencias_drive', { p_imob: o.imob.id });
      await db.from('portal_sync').upsert({ id: 'drive:' + o.imob.id, em: new Date().toISOString(), info: { arquivo: arq.arquivo, lotes: o.lotes.length, linhas } });
      const det = { arquivo: arq.arquivo, imob: o.imob.id, lotes: o.lotes.map((l: any) => ({ mes: l.mes, total: l.tot, confere: l.conf, sem_valores: l.sem })), linhas, ignoradas: o.ignoradas, reconciliacao: rec };
      await log('fechamento ' + o.imob.id, det, true);
      return res({ ok: true, imob: o.imob.id, lotes: o.lotes.length, linhas, pendencias: pend.data || [] });
    }
    if (body.acao === 'vist') {
      const { data: membros } = await db.from('portal_membros').select('email,nome,apelidos');
      const envs = transformarVist(body.arquivo, membros || []);
      if (!envs) return res({ ok: false, fora: true, motivo: 'vistoriador não identificado pelo nome do arquivo' });
      const r = await db.rpc('portal_ingerir_envios', { p: envs }); if (r.error) throw r.error;
      await log('demonstrativo ' + (envs[0]?.email || body.arquivo?.arquivo), { arquivo: body.arquivo?.arquivo, meses: envs.map((e: any) => e.mes) }, true);
      return res({ ok: true, envios: envs.length });
    }
    if (body.acao === 'fila') {
      // fechamentos que a Renova gravou no portal (ou o envio automático diário) e ainda não foram para a planilha do Drive
      const limite = new Date(Date.now() - 15 * 60e3).toISOString();
      // Fechamento assumido pelo portal (planilha importada lá, Tiago 04/11/2026): vai sozinho para o Drive, substituindo
      // a aba do mês. Espera 2 min depois da importação (as linhas terminam de gravar) e só uma vez por importação.
      {
        const antes2 = new Date(Date.now() - 2 * 60e3).toISOString();
        const { data: assumidos } = await db.from('portal_lotes').select('mes,imob_id,fonte_portal_em,fonte_portal_por').not('fonte_portal_em', 'is', null).lt('fonte_portal_em', antes2).gt('fonte_portal_em', new Date(Date.now() - 3 * 864e5).toISOString());
        for (const l of assumidos || []) {
          const { data: ja } = await db.from('portal_drive_fila').select('id').eq('mes', l.mes).eq('imob_id', l.imob_id).gte('criado_em', l.fonte_portal_em).limit(1);
          if (!ja?.length) await db.from('portal_drive_fila').insert({ mes: l.mes, imob_id: l.imob_id, criado_por: l.fonte_portal_por || 'portal', auto: true });
        }
      }
      const { data: fila } = await db.from('portal_drive_fila').select('*').or(`status.eq.pendente,and(status.eq.gravando,pego_em.lt.${limite})`).order('id').limit(5);
      const jobs = [];
      for (const f of fila || []) {
        const [{ data: lote }, { data: rows }] = await Promise.all([
          db.from('portal_lotes').select('*').eq('mes', f.mes).eq('imob_id', f.imob_id).maybeSingle(),
          db.rpc('portal_drive_linhas', { p_mes: f.mes, p_imob: f.imob_id })]); // valor: digitado no portal, senão o da planilha, senão o da tabela de preços
        let fid = lote?.arquivo_id || (rows || []).find((r: any) => r.arquivo_id)?.arquivo_id;
        if (!fid) { const { data: outro } = await db.from('portal_lotes').select('arquivo_id').eq('imob_id', f.imob_id).not('arquivo_id', 'is', null).order('mes', { ascending: false }).limit(1).maybeSingle(); fid = outro?.arquivo_id; } // mês novo: mesma planilha dos outros meses
        if (!fid) { const { data: im } = await db.from('portal_imobiliarias').select('arquivo_id').eq('id', f.imob_id).maybeSingle(); fid = im?.arquivo_id; } // imobiliária nova: a planilha ligada no cadastro
        if (!fid) { await db.from('portal_drive_fila').update({ status: 'erro', feito_em: new Date().toISOString(), resultado: { motivo: 'imobiliária sem planilha no Drive' } }).eq('id', f.id); continue; }
        const abas = lote?.abas?.length ? lote.abas : [...new Set((rows || []).map((r: any) => r.aba).filter(Boolean))];
        await db.from('portal_drive_fila').update({ status: 'gravando', pego_em: new Date().toISOString() }).eq('id', f.id);
        jobs.push({ id: f.id, mes: f.mes, imob: f.imob_id, fid, abas, total: lote?.total ?? null, substituir: !!lote?.fonte_portal_em, // portal manda: a aba fica igual ao portal
          linhas: (rows || []).filter((r: any) => r.cobrar).map((r: any) => ({ aba: r.aba || abas[abas.length - 1], imovel: r.imovel, data: r.inicio, tipo: r.frustrada ? 'SAIDA' : r.tipo, empresa: r.empresa, vist: r.vist,
            m2: r.m2_txt && isNaN(Number(String(r.m2_txt).replace(',', '.'))) ? r.m2_txt : r.m2, valor: r.valor_ef, moveis: r.moveis_ef, nova: r.origem !== 'planilha' })) });
      }
      return res({ ok: true, jobs });
    }
    if (body.acao === 'gravado') {
      const r = body.resultado || {};
      await db.from('portal_drive_fila').update({ status: r.ok ? 'ok' : 'erro', feito_em: new Date().toISOString(), resultado: r }).eq('id', body.id);
      const { data: f } = await db.from('portal_drive_fila').select('mes,imob_id').eq('id', body.id).maybeSingle();
      await log((r.ok ? 'drive gravado ' : 'erro ao gravar drive ') + (f?.imob_id || ''), { fila: body.id, ...r }, !!r.ok);
      if (!r.ok && f) await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: 'Não consegui gravar o fechamento no Drive', p_texto: `${f.imob_id} · ${f.mes}: ${r.motivo || 'erro'}`, p_tab: 'fechamentos', p_ref: f.mes + '|' + f.imob_id });
      return res({ ok: true });
    }
    if (body.acao === 'escrito') {
      await log('drive atualizado', body.detalhe || {}, true);
      return res({ ok: true });
    }
    return res({ ok: false, motivo: 'ação desconhecida' }, 400);
  } catch (e) {
    const m = String((e as any)?.message || e).slice(0, 500);
    await log('erro ' + (body.acao || ''), { arquivo: body.arquivo?.arquivo, erro: m }, false);
    return res({ ok: false, motivo: m }, 500);
  }
});
