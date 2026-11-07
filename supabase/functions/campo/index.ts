// campo: página do celular do vistoriador (link com código, sem senha).
// Agenda do dia, "Cheguei" / "Terminei" com GPS, localização ao vivo enquanto o app está aberto.
// A equipe (Master, Administrativo, Operacional, Financeiro) gera o link e aprova check-ins longe do endereço.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

const URL_SB = Deno.env.get('SUPABASE_URL')!;
const db = createClient(URL_SB, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const H = { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const res = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: H });
const LIMITE_M = 300; // até 300 m do imóvel = comprovado
const hojeSP = (d = new Date()) => new Date(d.getTime() - 3 * 3600e3).toISOString().slice(0, 10);
const num = (v: unknown) => { const n = Number(v); return Number.isFinite(n) ? n : null; };
const distM = (a: number, b: number, c: number, d: number) => { const R = 6371000, r = Math.PI / 180, x = Math.sin((c - a) * r / 2) ** 2 + Math.cos(a * r) * Math.cos(c * r) * Math.sin((d - b) * r / 2) ** 2; return Math.round(2 * R * Math.asin(Math.sqrt(x))); };
const endereco = (imovel: string) => String(imovel || '').replace(/^\s*\d{3,6}\s*-\s*/, '').replace(/^(ID|KSI|COD:?|RE|AP|GA)\s*[\w\d]+\s*-?\s*/i, '').replace(/^[\d-]{5,}\s*-?\s*/, '').replace(/^\d{3,6}(\/\d)?\s*-\s*/, '').replace(/\b(APTO?|APARTAMENTO|BLOCO|BL|CASA|TORRE|KIT)\b.*$/i, '').trim();
const chaveImovel = (s: string) => String(s || '').toUpperCase().normalize('NFD').replace(/[̀-ͯ]/g, '').replace(/[^A-Z0-9]/g, '');

async function geocodificar(a: any) {
  if (a.geo_lat != null) return { lat: a.geo_lat, lng: a.geo_lng };
  // endereço já corrigido antes por um check-in aprovado: usa a posição certa, sem perguntar ao mapa
  const { data: fx } = await db.from('portal_geo_fix').select('lat,lng').eq('chave', chaveImovel(a.imovel)).maybeSingle();
  if (fx) { await db.from('portal_agenda').update({ geo_lat: fx.lat, geo_lng: fx.lng, geo_tentado: true }).eq('id', a.id); return fx; }
  if (a.geo_tentado) return null;
  const cidade = a.cidade || (a.grupo && !/ E /.test(a.grupo) ? a.grupo : '');
  const tentativas = [[endereco(a.imovel), a.bairro, cidade], [endereco(a.imovel), cidade], [endereco(a.imovel), a.bairro]].map(p => p.filter(Boolean).join(', ') + ', SP, Brasil');
  let achou: any = null;
  for (const q of tentativas) {
    try {
      const r = await fetch('https://nominatim.openstreetmap.org/search?format=json&limit=1&countrycodes=br&q=' + encodeURIComponent(q), { headers: { 'User-Agent': 'RenovaPortal/1.0 (financeiro@renovavistoria.com.br)', 'Accept-Language': 'pt-BR' } });
      const j = await r.json(); if (j?.[0]) { achou = { lat: Number(j[0].lat), lng: Number(j[0].lon) }; break; }
    } catch { /* tenta a próxima forma do endereço */ }
    await new Promise(ok => setTimeout(ok, 1100)); // regra do serviço gratuito: 1 consulta por segundo
  }
  await db.from('portal_agenda').update({ geo_lat: achou?.lat ?? null, geo_lng: achou?.lng ?? null, geo_tentado: true }).eq('id', a.id);
  return achou;
}

async function membroDoCodigo(t: string) {
  if (!t || String(t).length < 20) return null;
  const { data } = await db.from('portal_membros').select('email,nome,extras,ativo').eq('extras->>token_campo', String(t)).maybeSingle();
  return data && data.ativo !== false ? data : null;
}

// vistoriador logado no portal (mesmo login do portal): acha o cadastro pelo e-mail do login
async function membroDoLogin(req: Request) {
  const auth = req.headers.get('Authorization') || ''; if (!auth.startsWith('Bearer ')) return null;
  const user = createClient(URL_SB, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
  const { data } = await user.auth.getUser(); const email = String(data?.user?.email || '').toLowerCase(); if (!email) return null;
  const { data: m } = await db.from('portal_membros').select('email,nome,extras,ativo').eq('email', email).maybeSingle();
  return m && m.ativo !== false ? m : null;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: H });
  if (req.method !== 'POST') return res({ ok: false }, 405);
  let b: any = {}; try { b = await req.json(); } catch { return res({ ok: false, motivo: 'JSON inválido' }, 400); }
  try {
    // ---- ações da equipe ----
    if (b.acao === 'link' || b.acao === 'aprovar') {
      const user = createClient(URL_SB, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') || '' } }, auth: { persistSession: false } });
      const [{ data: adm }, { data: eu }] = await Promise.all([user.rpc('portal_nivel_em', { p: ['master', 'adm', 'administrativo', 'operacional', 'financeiro'] }), user.auth.getUser()]);
      if (!adm) return res({ ok: false, motivo: 'sem permissão' }, 403);
      if (b.acao === 'aprovar') {
        const { data: ck, error } = await db.from('portal_checkins').update({ status: 'aprovado', aprovado_por: eu?.user?.email || 'equipe', aprovado_em: new Date().toISOString() }).eq('id', Number(b.id)).select('agenda_id,lat,lng,acc,motivo').single();
        if (error) throw error;
        // "o endereço da agenda está errado" aprovado: guarda a posição do check-in como a certa para este imóvel
        let corrigido = false;
        if (ck?.agenda_id && /endere/i.test(String(ck.motivo || '')) && ck.lat != null && (ck.acc == null || ck.acc <= 100)) {
          const { data: ag } = await db.from('portal_agenda').select('imovel').eq('id', ck.agenda_id).maybeSingle();
          if (ag?.imovel) {
            await db.from('portal_geo_fix').upsert({ chave: chaveImovel(ag.imovel), lat: ck.lat, lng: ck.lng, fonte: 'check-in aprovado', em: new Date().toISOString() }, { onConflict: 'chave' });
            await db.from('portal_agenda').update({ geo_lat: ck.lat, geo_lng: ck.lng, geo_tentado: true }).eq('id', ck.agenda_id);
            corrigido = true;
          }
        }
        return res({ ok: true, corrigido });
      }
      const { data: m } = await db.from('portal_membros').select('email,nome,extras').eq('email', String(b.email)).maybeSingle();
      if (!m) return res({ ok: false, motivo: 'vistoriador não encontrado' }, 404);
      let tok = m.extras?.token_campo;
      if (!tok || b.novo) { tok = Array.from(crypto.getRandomValues(new Uint8Array(18))).map(x => x.toString(16).padStart(2, '0')).join(''); await db.from('portal_membros').update({ extras: { ...(m.extras || {}), token_campo: tok } }).eq('email', m.email); }
      return res({ ok: true, token: tok, nome: m.nome });
    }

    // ---- celular do vistoriador (código do link) ----
    const m = b.t ? await membroDoCodigo(b.t) : await membroDoLogin(req);
    if (!m) return res({ ok: false, motivo: b.t ? 'Link inválido ou desativado. Peça um novo link para a Renova.' : 'Seu login não está ligado a um cadastro de vistoriador. Fale com a Renova.' }, 401);
    const ex = m.extras || {};
    if (b.acao === 'cadastro') {
      const nome = String(b.nome_completo || '').trim(), tel = String(b.telefone || '').replace(/\D/g, ''), placa = String(b.placa || '').toUpperCase().replace(/[^A-Z0-9]/g, '');
      if (nome.length < 5 || tel.length < 10 || !b.aceite) return res({ ok: false, motivo: 'Preencha nome completo, celular com DDD e aceite o termo.' }, 400);
      await db.from('portal_membros').update({ extras: { ...ex, nome_completo: nome, telefone: tel, placa, loc_aceite_em: new Date().toISOString() } }).eq('email', m.email);
      return res({ ok: true });
    }
    if (b.acao === 'abrir') {
      const hoje = hojeSP(), amanha = hojeSP(new Date(Date.now() + 864e5));
      const [{ data: ag }, { data: cks }] = await Promise.all([
        db.from('portal_agenda').select('id,dia,inicio,empresa,imovel,tipo,bairro,cidade,obs,m2,mobiliado,geo_lat,geo_lng').eq('vist_email', m.email).in('dia', [hoje, amanha]).order('inicio'),
        db.from('portal_checkins').select('id,agenda_id,tipo,dist_m,status,em,motivo').eq('membro_email', m.email).gte('em', hoje + 'T03:00:00Z').neq('tipo', 'posicao').order('em')]);
      return res({ ok: true, nome: m.nome, cadastro: { nome_completo: ex.nome_completo || '', telefone: ex.telefone || '', placa: ex.placa || '', aceite: !!ex.loc_aceite_em }, hoje, agenda: ag || [], checkins: cks || [] });
    }
    if (b.acao === 'geo') { // localiza no mapa os imóveis do dia (até 4 por vez; o serviço gratuito pede calma)
      const hoje = hojeSP(), amanha = hojeSP(new Date(Date.now() + 864e5));
      const { data: ag } = await db.from('portal_agenda').select('*').eq('vist_email', m.email).in('dia', [hoje, amanha]).eq('geo_tentado', false).limit(4);
      const out: any[] = []; for (const a of ag || []) { const g = await geocodificar(a); if (g) out.push({ id: a.id, lat: g.lat, lng: g.lng }); }
      return res({ ok: true, geo: out, faltam: Math.max(0, (ag || []).length - out.length) });
    }
    if (!ex.loc_aceite_em) return res({ ok: false, motivo: 'Complete o cadastro e aceite o termo primeiro.' }, 400);
    const lat = num(b.lat), lng = num(b.lng);
    if (lat === null || lng === null || Math.abs(lat) > 90 || Math.abs(lng) > 180) return res({ ok: false, motivo: 'Localização inválida' }, 400);
    if (b.acao === 'posicao') {
      const { data: ult } = await db.from('portal_checkins').select('em').eq('membro_email', m.email).eq('tipo', 'posicao').order('em', { ascending: false }).limit(1).maybeSingle();
      if (ult && Date.now() - new Date(ult.em).getTime() < 50e3) return res({ ok: true, ignorado: true });
      await db.from('portal_checkins').insert({ membro_email: m.email, tipo: 'posicao', lat, lng, acc: num(b.acc), bateria: num(b.bateria), teste: !!b.teste });
      return res({ ok: true });
    }
    if (b.acao === 'marcar') {
      const tipo = b.tipo === 'saida' ? 'saida' : 'chegada';
      const { data: a } = await db.from('portal_agenda').select('*').eq('id', String(b.agenda_id)).eq('vist_email', m.email).maybeSingle();
      if (!a) return res({ ok: false, motivo: 'Vistoria não encontrada na sua agenda.' }, 404);
      const g = await geocodificar(a);
      const d = g ? distM(lat, lng, g.lat, g.lng) : null;
      const longe = d !== null && d > LIMITE_M + Math.min(Number(b.acc) || 0, 200);
      if (longe && !String(b.motivo || '').trim() && !b.confirmar) return res({ ok: true, precisa_motivo: true, dist_m: d });
      const status = d === null ? 'sem_endereco' : longe ? 'conferir' : 'ok';
      const { data: ck, error } = await db.from('portal_checkins').insert({ membro_email: m.email, agenda_id: a.id, tipo, lat, lng, acc: num(b.acc), dist_m: d, status, motivo: String(b.motivo || '').trim() || null, obs: String(b.obs || '').trim().slice(0, 500) || null, bateria: num(b.bateria), teste: !!b.teste }).select('id,agenda_id,tipo,dist_m,status,em,motivo').single();
      if (error) throw error;
      if (status === 'conferir') await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Check-in longe do imóvel · ${m.nome}`, p_texto: `${a.empresa} · ${d} m do endereço${b.motivo ? ' · ' + String(b.motivo).slice(0, 120) : ''}`, p_tab: 'localizacao', p_ref: m.email });
      return res({ ok: true, checkin: ck });
    }
    return res({ ok: false, motivo: 'ação desconhecida' }, 400);
  } catch (e) {
    return res({ ok: false, motivo: String((e as any)?.message || e).slice(0, 300) }, 500);
  }
});
