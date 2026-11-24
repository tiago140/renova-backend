// agenda-drive: a AGENDA SEMANAL (planilha do Drive) manda no portal nos dias que ela tem.
// O script do Drive chama a cada minuto quando a planilha muda, com o token da integração.
// Inclui as vistorias novas da planilha, altera as que mudaram e tira do portal as que saíram da planilha.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const H = { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const res = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: H });
const chave = (s: string) => String(s || '').toUpperCase().normalize('NFD').replace(/[̀-ͯ]/g, '').replace(/[^A-Z0-9]/g, '');
const sem = (s: string) => String(s || '').toUpperCase().normalize('NFD').replace(/[̀-ͯ]/g, '').trim();
const tipoDe = (t: string) => { const x = sem(t); return x.startsWith('SA') ? 'SAIDA' : x.startsWith('ENT') ? 'ENTRADA' : x.startsWith('CONST') ? 'CONSTATACAO' : x.startsWith('REV') ? 'REVISTORIA' : (x || 'ENTRADA'); };
const vazio = (v: unknown) => v === null || v === undefined || String(v).trim() === '';

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: H });
  if (req.method !== 'POST') return res({ ok: false }, 405);
  let b: any = {}; try { b = await req.json(); } catch { return res({ ok: false, motivo: 'JSON inválido' }, 400); }
  try {
    const { data: integ } = await db.from('portal_integracao').select('token').limit(1).maybeSingle();
    if (!integ?.token || b.token !== integ.token) return res({ ok: false }, 401);
    const desde = /^\d{4}-\d{2}-\d{2}$/.test(String(b.desde)) ? String(b.desde) : '0000-00-00';
    const itens = (Array.isArray(b.itens) ? b.itens : []).filter((x: any) => !vazio(x.imovel) && /^\d{4}-\d{2}-\d{2}$/.test(String(x.dia)) && /^\d{2}:\d{2}$/.test(String(x.hora)) && String(x.dia) >= desde);
    const dias = [...new Set(itens.map((x: any) => x.dia))] as string[];
    if (!dias.length) return res({ ok: true, novas: 0, alteradas: 0, tiradas: 0 });

    // vistoriador pelo nome escrito na planilha: só nome ou apelido EXATO do cadastro; nome sem cadastro fica como está escrito (vist_nome)
    const { data: ms } = await db.from('portal_membros').select('email,nome,apelidos,ativo');
    const ativos = (ms || []).filter((m: any) => m.ativo !== false);
    const semCad = new Set<string>();
    const membro = (nome: string) => {
      const n = sem(nome); if (!n) return null;
      const exato = ativos.find((m: any) => sem(m.nome) === n || (m.apelidos || []).some((a: string) => sem(a) === n));
      if (exato) return exato.email;
      semCad.add(String(nome).trim()); return null;
    };

    const { data: po0 } = await db.from('portal_agenda').select('*').in('dia', dias);
    const po = (po0 || []).filter((o: any) => !String(o.id).startsWith('treino-')); // vistorias de treino do app: fora da planilha
    const rnPor = (lista: any[], kf: (x: any) => string, hf: (x: any) => string) => { const g: Record<string, any[]> = {}; lista.forEach(x => (g[kf(x)] = g[kf(x)] || []).push(x)); const out = new Map<string, any>(); Object.entries(g).forEach(([k, xs]) => xs.sort((a, c) => hf(a).localeCompare(hf(c))).forEach((x, i) => out.set(k + '#' + i, x))); return out; };
    const P = rnPor(itens, (x: any) => x.dia + '|' + chave(x.imovel), (x: any) => x.hora);
    const O = rnPor(po || [], (x: any) => x.dia + '|' + chave(x.imovel), (x: any) => String(x.inicio || ''));

    let novas = 0, alteradas = 0; const usados = new Set<string>(), inserir: any[] = [];
    for (const [k, p] of P) {
      const inicio = p.dia + 'T' + p.hora, vist = vazio(p.vist) ? null : membro(p.vist);
      const o = O.get(k);
      const campos: any = { inicio, tipo: tipoDe(p.tipo) };
      if (!vazio(p.empresa)) campos.empresa = String(p.empresa).trim();
      if (!vazio(p.obs)) campos.obs = String(p.obs).trim();
      if (!vazio(p.bairro)) campos.bairro = String(p.bairro).trim();
      if (!vazio(p.grupo)) campos.grupo = String(p.grupo).trim();
      if (!vazio(p.m2) && Number(p.m2) > 0) campos.m2 = Number(p.m2);
      if (p.mobiliado) campos.mobiliado = true;
      // a planilha manda no vistoriador: vazio na planilha = sem vistoriador; nome sem cadastro fica escrito como na planilha
      campos.vist_email = vist; campos.vist_nome = vist || vazio(p.vist) ? null : String(p.vist).trim();
      if (o) {
        usados.add(o.id);
        const muda = Object.keys(campos).some(c => String(o[c] ?? '') !== String(campos[c] ?? ''));
        if (muda) { const { error } = await db.from('portal_agenda').update({ ...campos, atualizado: new Date().toISOString() }).eq('id', o.id); if (error) throw error; alteradas++; }
      } else {
        const h = Array.from(new Uint8Array(await crypto.subtle.digest('SHA-1', new TextEncoder().encode(k + '|' + inicio)))).map(x => x.toString(16).padStart(2, '0')).join('').slice(0, 24);
        inserir.push({ id: 'pl-' + h, dia: p.dia, grupo: campos.grupo || 'PIRACICABA', empresa: campos.empresa || '', imovel: String(p.imovel).trim(), mobiliado: !!p.mobiliado, criado_em: new Date().toISOString(), atualizado: new Date().toISOString(), ...campos });
      }
    }
    if (inserir.length) { const { error } = await db.from('portal_agenda').upsert(inserir, { onConflict: 'id', ignoreDuplicates: true }); if (error) throw error; novas = inserir.length; }
    const tirar = (po || []).filter((o: any) => !usados.has(o.id) && !String(o.id).startsWith('treino-')).map((o: any) => o.id); // treino do app nunca sai (23/11/2026)
    if (tirar.length) { const { error } = await db.from('portal_agenda').delete().in('id', tirar); if (error) throw error; }
    const r = { ok: true, dias, novas, alteradas, tiradas: tirar.length, nomes_sem_cadastro: [...semCad] };
    if (novas || alteradas || tirar.length) await db.from('portal_sync_log').insert({ origem: 'drive', destino: 'portal', assunto: 'agenda da planilha', detalhe: r, ok: true });
    return res(r);
  } catch (e) {
    const m = String((e as any)?.message || e).slice(0, 300);
    await db.from('portal_sync_log').insert({ origem: 'drive', destino: 'portal', assunto: 'erro agenda da planilha', detalhe: { erro: m }, ok: false });
    return res({ ok: false, motivo: m }, 500);
  }
});
