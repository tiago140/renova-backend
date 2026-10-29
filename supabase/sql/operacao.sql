-- Operação (painel Renova): controle geral do dia de campo e dos tempos.
-- Só leitura para o gestor (app_eh_gestor) + rv_app_checkin para o app do vistoriador.
-- Aditivo: só cria funções. As permissões (revoke/grant) ficam no fim, aplicadas à parte.
--
-- Fontes (ver painel/OPERACAO.md):
--   portal_agenda      agendamentos (dia, inicio, vist_email, geo_lat/geo_lng, codigo_rv, imovel_id)
--   app_vistorias      vistoria do app (status, snapshot.vistoria.inicio/fim/distancia_conclusao/metragem, ambientes, total_fotos)
--   portal_checkins    check-ins do Renova Campo / portal / app (tipo chegada|saida|posicao, lat, lng, acc, dist_m, status, bateria, teste)
--   rv_revisoes        situação da revisão (em_revisao → liberada → …), liberada_em
--   rv_imoveis         lat/lng do cadastro único do imóvel
--   portal_vistorias   base de faturamento (frustrada, nota_imob)

-- ---------------------------------------------------------------------------
-- 1. Base: uma linha por vistoria do período (agendamento e/ou vistoria do app)
-- ---------------------------------------------------------------------------
create or replace function public.rv_operacao_base(p_de date, p_ate date, p_regiao text default null)
returns table(
  agenda_id text, vistoria_id uuid, codigo_rv text, tipo text, dia date, inicio_txt text, previsto timestamptz,
  slot text, regiao text, empresa text, endereco text, bairro text, cidade text, vist_email text, vist_nome text,
  lat double precision, lng double precision, app_status text, inicio_real timestamptz, fim_real timestamptz,
  chegada_em timestamptz, saida_em timestamptz, duracao_min integer, dist_m integer, fora boolean,
  situacao text, liberada_em timestamptz, m2 numeric, ambientes integer, fotos integer,
  concluida boolean, em_andamento boolean, atrasada boolean)
language sql stable security definer set search_path = ''
as $$
  with ag as (
    select a.id from public.portal_agenda a
     where a.dia between p_de and p_ate and (nullif(p_regiao, '') is null or a.grupo = p_regiao)
  ), u as (
    select ag.id as agenda_id,
           (select v.id from public.app_vistorias v where v.agenda_id = ag.id order by v.atualizado_em desc limit 1) as vistoria_id
      from ag
    union all
    select null::text, v.id from public.app_vistorias v
     where nullif(p_regiao, '') is null
       and (v.agenda_id is null or not exists (select 1 from public.portal_agenda x where x.id = v.agenda_id))
       and (coalesce(public.rv_ts(v.snapshot -> 'vistoria' ->> 'inicio'), public.rv_ts(v.snapshot -> 'vistoria' ->> 'agendada_para'), v.criado_em)
            at time zone 'America/Sao_Paulo')::date between p_de and p_ate
  ), l as (
    select u.agenda_id, u.vistoria_id, a.dia as a_dia, a.inicio as a_inicio, a.grupo, a.empresa, a.imovel, a.bairro, a.cidade,
           a.vist_email as a_vist, a.vist_nome as a_vist_nome, a.geo_lat, a.geo_lng, a.m2 as a_m2, a.tipo as a_tipo,
           a.codigo_rv as a_codigo, a.imovel_id as a_imovel,
           v.status as v_status, v.tipo as v_tipo, v.endereco as v_end, v.vistoriador_email as v_vist, v.total_fotos, v.criado_em as v_criado,
           v.snapshot -> 'vistoria' as s, jsonb_array_length(coalesce(v.snapshot -> 'ambientes', '[]'::jsonb)) as n_amb,
           r.situacao as r_sit, r.liberada_em as r_lib, r.codigo_rv as r_codigo, r.imovel_id as r_imovel,
           ck.chegada_em, ck.saida_em, ck.dist_ch, ck.dist_sa, ck.conferir
      from u
      left join public.portal_agenda a on a.id = u.agenda_id
      left join public.app_vistorias v on v.id = u.vistoria_id
      left join public.rv_revisoes r on r.vistoria_id = v.id
      left join lateral (
        select min(c.em) filter (where c.tipo = 'chegada') as chegada_em,
               max(c.em) filter (where c.tipo = 'saida') as saida_em,
               (array_agg(c.dist_m order by c.em) filter (where c.tipo = 'chegada' and c.dist_m is not null))[1] as dist_ch,
               (array_agg(c.dist_m order by c.em desc) filter (where c.tipo = 'saida' and c.dist_m is not null))[1] as dist_sa,
               coalesce(bool_or(c.status = 'conferir'), false) as conferir
          from public.portal_checkins c
         where u.agenda_id is not null and c.agenda_id = u.agenda_id and not coalesce(c.teste, false) and c.tipo <> 'posicao'
      ) ck on true
  ), m as (
    select l.*,
           coalesce(l.a_dia, (coalesce(public.rv_ts(l.s ->> 'inicio'), l.v_criado) at time zone 'America/Sao_Paulo')::date) as x_dia,
           case when l.agenda_id is not null then public.rv_inicio_ts(l.a_dia, l.a_inicio) else public.rv_ts(l.s ->> 'agendada_para') end as x_prev,
           public.rv_slot_de(l.a_inicio) as x_slot,
           coalesce(public.rv_ts(l.s ->> 'inicio'), l.chegada_em) as x_ini,
           coalesce(public.rv_ts(l.s ->> 'fim'), l.saida_em) as x_fim,
           case when (l.s ->> 'distancia_conclusao') ~ '^-?[0-9]+(\.[0-9]+)?$' then round((l.s ->> 'distancia_conclusao')::numeric)::integer end as x_dist_app,
           coalesce(l.v_status in ('finalizadaAguardandoEnvio', 'enviada'), false) or l.saida_em is not null as x_conc
      from l
  )
  select m.agenda_id, m.vistoria_id, coalesce(m.r_codigo, m.a_codigo),
         upper(coalesce(nullif(m.a_tipo, ''), public.app_sem_acento(m.v_tipo))),
         m.x_dia, m.a_inicio, m.x_prev, m.x_slot,
         m.grupo, m.empresa, coalesce(m.imovel, m.v_end), m.bairro, m.cidade,
         lower(coalesce(nullif(m.a_vist, ''), m.v_vist)),
         coalesce(pm.nome, nullif(m.a_vist_nome, ''), nullif(m.s ->> 'vistoriador', ''), lower(coalesce(nullif(m.a_vist, ''), m.v_vist))),
         coalesce(m.geo_lat, im.lat, case when (m.s ->> 'latitude') ~ '^-?[0-9.]+$' then (m.s ->> 'latitude')::double precision end),
         coalesce(m.geo_lng, im.lng, case when (m.s ->> 'longitude') ~ '^-?[0-9.]+$' then (m.s ->> 'longitude')::double precision end),
         m.v_status, m.x_ini, case when m.x_conc then m.x_fim end, m.chegada_em, m.saida_em,
         case when m.x_conc and m.x_fim > m.x_ini and m.x_fim - m.x_ini < interval '12 hours'
              then round(extract(epoch from (m.x_fim - m.x_ini)) / 60)::integer end,
         coalesce(m.dist_ch, m.x_dist_app, m.dist_sa),
         m.conferir or m.x_dist_app is not null or coalesce(m.dist_ch, m.dist_sa, 0) > 300,
         m.r_sit, m.r_lib,
         coalesce(m.a_m2, case when (m.s ->> 'metragem') ~ '^[0-9]+(\.[0-9]+)?$' then (m.s ->> 'metragem')::numeric end, im.m2),
         case when m.vistoria_id is not null then m.n_amb end, m.total_fotos,
         m.x_conc,
         not m.x_conc and (m.v_status = 'emAndamento' or m.chegada_em is not null),
         not m.x_conc and not (coalesce(m.v_status = 'emAndamento', false) or m.chegada_em is not null) and m.agenda_id is not null
           and (case m.x_slot when 'Manhã' then (m.x_dia + time '11:30') at time zone 'America/Sao_Paulo'
                              when 'Tarde' then (m.x_dia + time '16:00') at time zone 'America/Sao_Paulo'
                              else m.x_prev + interval '30 minutes' end) < now()
    from m
    left join public.rv_imoveis im on im.id = coalesce(m.r_imovel, m.a_imovel)
    left join lateral (select p.nome from public.portal_membros p
                        where lower(p.email) = lower(coalesce(nullif(m.a_vist, ''), m.v_vist)) limit 1) pm on true
   -- gestor logado, ou rotina interna do banco (pg_cron: sessão "postgres", sem JWT)
   where coalesce(public.app_eh_gestor(), false) or session_user::text in ('postgres', 'supabase_admin')
$$;

-- ---------------------------------------------------------------------------
-- 2. Resumo (KPIs, tempos por tipo, por vistoriador)
-- ---------------------------------------------------------------------------
create or replace function public.rv_operacao_resumo(p_de date, p_ate date, p_regiao text default null)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  r jsonb;
begin
  perform public.rv_exigir_gestor();
  if p_de is null or p_ate is null or p_ate < p_de or p_ate - p_de > 92 then
    raise exception 'Período inválido (até 92 dias).' using errcode = '22023';
  end if;

  with b as (select * from public.rv_operacao_base(p_de, p_ate, p_regiao)),
  h as (select * from public.rv_operacao_base(v_hoje, v_hoje, p_regiao)),
  fr as (
    select pv.vist, pv.frustrada, pv.nota_imob from public.portal_vistorias pv
      left join public.portal_imobiliarias i on i.id = pv.imob_id
     where coalesce(pv.ativo, true) and pv.inicio ~ '^\d{4}-\d{2}-\d{2}'
       and left(pv.inicio, 10)::date between p_de and p_ate
       and (nullif(p_regiao, '') is null or i.regiao = p_regiao)
  ),
  pv as (
    select coalesce(b.vist_email, '') as email, min(b.vist_nome) as nome,
           count(*) filter (where b.agenda_id is not null) as agendadas,
           count(*) filter (where b.concluida) as concluidas,
           count(*) filter (where b.em_andamento) as em_andamento,
           count(*) filter (where b.atrasada and b.dia >= v_hoje) as atrasadas,
           count(*) filter (where b.atrasada and b.dia < v_hoje) as sem_registro,
           round(avg(b.duracao_min))::integer as tempo_medio_min,
           count(*) filter (where b.concluida and (b.dist_m is not null or b.fora)) as com_local,
           count(*) filter (where b.concluida and b.fora) as fora,
           round(avg(extract(epoch from (b.inicio_real - b.previsto)) / 60) filter (where b.inicio_real is not null and b.previsto is not null and b.agenda_id is not null))::integer as atraso_medio_min
      from b group by 1
  )
  select jsonb_build_object(
    'de', p_de, 'ate', p_ate, 'regiao', nullif(p_regiao, ''), 'gerado_em', now(),
    'agendadas', (select count(*) from b where b.agenda_id is not null),
    'em_andamento', (select count(*) from b where b.em_andamento),
    'concluidas', (select count(*) from b where b.concluida),
    'atrasadas', (select count(*) from b where b.atrasada and b.dia >= v_hoje),
    'sem_registro', (select count(*) from b where b.atrasada and b.dia < v_hoje),
    'sem_vistoriador', (select count(*) from b where b.agenda_id is not null and b.vist_email is null),
    'frustradas', (select count(*) from fr where fr.frustrada),
    'em_revisao', (select count(*) from public.rv_revisoes rv left join public.portal_imobiliarias i on i.id = rv.imob_id
                    where rv.situacao = 'em_revisao' and (nullif(p_regiao, '') is null or i.regiao = p_regiao)),
    'liberadas', (select count(*) from public.rv_revisoes rv left join public.portal_imobiliarias i on i.id = rv.imob_id
                   where rv.liberada_em is not null and rv.situacao in ('liberada', 'em_contestacao', 'encerrada')
                     and (rv.liberada_em at time zone 'America/Sao_Paulo')::date between p_de and p_ate
                     and (nullif(p_regiao, '') is null or i.regiao = p_regiao)),
    'tempo_medio_min', (select round(avg(b.duracao_min))::integer from b),
    'agendamento_liberacao_h', (select round((avg(extract(epoch from (b.liberada_em - b.previsto))) / 3600)::numeric, 1)
                                  from b where b.liberada_em is not null and b.previsto is not null and b.liberada_em > b.previsto),
    'hoje', (select jsonb_build_object(
               'dia', v_hoje,
               'agendadas', count(*) filter (where h.agenda_id is not null),
               'em_andamento', count(*) filter (where h.em_andamento),
               'concluidas', count(*) filter (where h.concluida),
               'atrasadas', count(*) filter (where h.atrasada)) from h),
    'por_tipo', coalesce((select jsonb_agg(jsonb_build_object('tipo', t.tipo, 'qtd', t.qtd, 'tempo_medio_min', t.med) order by t.qtd desc)
                            from (select b.tipo, count(*) filter (where b.concluida) as qtd, round(avg(b.duracao_min))::integer as med
                                    from b group by b.tipo) t), '[]'::jsonb),
    'por_vistoriador', coalesce((select jsonb_agg(jsonb_build_object(
          'email', nullif(pv.email, ''), 'nome', coalesce(pv.nome, 'Sem vistoriador'), 'agendadas', pv.agendadas,
          'concluidas', pv.concluidas, 'em_andamento', pv.em_andamento, 'atrasadas', pv.atrasadas, 'sem_registro', pv.sem_registro,
          'tempo_medio_min', pv.tempo_medio_min, 'atraso_medio_min', pv.atraso_medio_min,
          'com_local', pv.com_local, 'fora', pv.fora,
          'pct_fora', case when pv.com_local > 0 then round(100.0 * pv.fora / pv.com_local) end,
          'nota', (select round(avg(fr.nota_imob)::numeric, 1) from fr
                    where fr.nota_imob is not null and pv.nome is not null
                      and public.app_sem_acento(fr.vist) like public.app_sem_acento(pv.nome) || '%'),
          'frustradas', (select count(*) from fr
                    where fr.frustrada and pv.nome is not null
                      and public.app_sem_acento(fr.vist) like public.app_sem_acento(pv.nome) || '%'))
        order by pv.concluidas desc, pv.agendadas desc, pv.nome) from pv), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- ---------------------------------------------------------------------------
-- 3. Mapa do dia: paradas de cada vistoriador em ordem + última posição conhecida
-- ---------------------------------------------------------------------------
create or replace function public.rv_operacao_mapa(p_dia date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_ini timestamptz := (p_dia + time '00:00') at time zone 'America/Sao_Paulo';
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  r jsonb;
begin
  perform public.rv_exigir_gestor();
  if p_dia is null then raise exception 'Informe o dia.' using errcode = '22023'; end if;

  with b as (select * from public.rv_operacao_base(p_dia, p_dia, null)),
  ck as ( -- GPS do dia: check-ins (Renova Campo/portal/app) + posições do app (rv_posicoes, ver operacao_2.sql)
    select g.email, g.tipo, g.lat, g.lng, g.acc, g.bateria, g.em, g.agenda_id, g.fonte as status
      from public.rv_pontos_gps(v_ini, v_ini + interval '1 day', null) g
  ),
  vs as (
    select distinct coalesce(b.vist_email, '') as email from b
    union select ck.email from ck
  )
  select coalesce(jsonb_agg(x.obj order by x.sem, x.nome), '[]'::jsonb) into r
    from (
      select vs.email = '' as sem,
             coalesce((select min(b.vist_nome) from b where coalesce(b.vist_email, '') = vs.email),
                      (select p.nome from public.portal_membros p where lower(p.email) = vs.email limit 1), vs.email) as nome,
             jsonb_build_object(
               'email', nullif(vs.email, ''),
               'nome', case when vs.email = '' then 'Sem vistoriador'
                            else coalesce((select min(b.vist_nome) from b where b.vist_email = vs.email),
                                          (select p.nome from public.portal_membros p where lower(p.email) = vs.email limit 1), vs.email) end,
               'paradas', coalesce((
                  select jsonb_agg(jsonb_build_object(
                           'ordem', s.ordem, 'agenda_id', s.agenda_id, 'vistoria_id', s.vistoria_id, 'codigo_rv', s.codigo_rv,
                           'tipo', s.tipo, 'inicio', s.inicio_txt, 'previsto', s.previsto, 'empresa', s.empresa,
                           'endereco', s.endereco, 'bairro', s.bairro, 'cidade', s.cidade, 'lat', s.lat, 'lng', s.lng,
                           'status', case when s.concluida then 'concluida' when s.em_andamento then 'em_andamento'
                                          when s.atrasada and s.dia >= v_hoje then 'atrasada'
                                          when s.atrasada then 'sem_registro' else 'agendada' end,
                           'inicio_real', s.inicio_real, 'fim_real', s.fim_real, 'chegada_em', s.chegada_em, 'saida_em', s.saida_em,
                           'duracao_min', s.duracao_min, 'dist_m', s.dist_m, 'fora', s.fora, 'situacao', s.situacao)
                         order by s.ordem)
                    from (select b.*, row_number() over (order by b.previsto nulls last, b.inicio_txt, b.endereco) as ordem
                            from b where coalesce(b.vist_email, '') = vs.email) s), '[]'::jsonb),
               'ultima', (select jsonb_build_object('lat', c.lat, 'lng', c.lng, 'acc', c.acc, 'em', c.em, 'bateria', c.bateria,
                                                    'tipo', c.tipo, 'status', c.status)
                            from ck c where c.email = vs.email order by c.em desc limit 1),
               'rastro', coalesce((select jsonb_agg(jsonb_build_array(t.lat, t.lng, t.em) order by t.em)
                                     from (select c.lat, c.lng, c.em from ck c where c.email = vs.email order by c.em desc limit 300) t), '[]'::jsonb)
             ) as obj
        from vs
    ) x;
  return jsonb_build_object('dia', p_dia, 'gerado_em', now(), 'vistoriadores', r);
end $$;

-- ---------------------------------------------------------------------------
-- 4. Tempos por vistoria
-- ---------------------------------------------------------------------------
create or replace function public.rv_operacao_tempos(p_de date, p_ate date, p_regiao text default null)
returns table(
  agenda_id text, vistoria_id uuid, codigo_rv text, tipo text, dia date, vistoriador text, vistoriador_email text,
  empresa text, endereco text, regiao text, agendada timestamptz, inicio timestamptz, fim timestamptz,
  duracao_min integer, atraso_min integer, distancia_m integer, fora boolean, m2 numeric, ambientes integer, fotos integer,
  status text, situacao text, liberada_em timestamptz)
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform public.rv_exigir_gestor();
  if p_de is null or p_ate is null or p_ate < p_de or p_ate - p_de > 92 then
    raise exception 'Período inválido (até 92 dias).' using errcode = '22023';
  end if;
  return query
  select b.agenda_id, b.vistoria_id, b.codigo_rv, b.tipo, b.dia, b.vist_nome, b.vist_email, b.empresa, b.endereco, b.regiao,
         b.previsto, b.inicio_real, b.fim_real, b.duracao_min,
         case when b.agenda_id is not null and b.inicio_real is not null and b.previsto is not null
              then round(extract(epoch from (b.inicio_real - b.previsto)) / 60)::integer end,
         b.dist_m, b.fora, b.m2, b.ambientes, b.fotos,
         case when b.concluida then 'concluida' when b.em_andamento then 'em_andamento'
              when b.atrasada and b.dia >= (now() at time zone 'America/Sao_Paulo')::date then 'atrasada'
              when b.atrasada then 'sem_registro' else 'agendada' end,
         b.situacao, b.liberada_em
    from public.rv_operacao_base(p_de, p_ate, p_regiao) b
   order by b.dia desc, b.previsto desc nulls last;
end $$;

-- ---------------------------------------------------------------------------
-- 5. App do vistoriador: check-in de início/fim (mesmo formato do Renova Campo)
-- ---------------------------------------------------------------------------
create or replace function public.rv_app_checkin(
  p_agenda_id text, p_tipo text, p_lat double precision, p_lng double precision,
  p_acc double precision default null, p_bateria integer default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_email text := public.app_meu_email();
  v_tipo text;
  a record;
  g_lat double precision; g_lng double precision;
  v_dist integer; v_status text; v_nome text;
  c record;
begin
  if v_email = '' then raise exception 'Entre de novo no app.' using errcode = '42501'; end if;
  v_tipo := case lower(btrim(coalesce(p_tipo, ''))) when 'inicio' then 'chegada' when 'chegada' then 'chegada'
                                                     when 'fim' then 'saida' when 'saida' then 'saida' end;
  if v_tipo is null then raise exception 'Tipo inválido (inicio ou fim).' using errcode = '22023'; end if;
  if p_lat is null or p_lng is null or abs(p_lat) > 90 or abs(p_lng) > 180 then
    raise exception 'Localização inválida.' using errcode = '22023';
  end if;

  select * into a from public.portal_agenda where id = p_agenda_id;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if lower(coalesce(a.vist_email, '')) <> v_email then
    raise exception 'Esta vistoria não está na sua agenda.' using errcode = '42501';
  end if;

  -- um registro de cada tipo por agendamento (abrir a vistoria de novo não duplica)
  select ck.id, ck.agenda_id, ck.tipo, ck.dist_m, ck.status, ck.em into c from public.portal_checkins ck
   where ck.agenda_id = a.id and lower(ck.membro_email) = v_email and ck.tipo = v_tipo and not coalesce(ck.teste, false)
   order by ck.em limit 1;
  if found then
    return jsonb_build_object('id', c.id, 'agenda_id', c.agenda_id, 'tipo', c.tipo, 'dist_m', c.dist_m, 'status', c.status, 'em', c.em, 'duplicado', true);
  end if;

  -- posição do imóvel: agenda → cadastro do imóvel → correção aprovada (portal_geo_fix)
  g_lat := a.geo_lat; g_lng := a.geo_lng;
  if g_lat is null and a.imovel_id is not null then
    select i.lat, i.lng into g_lat, g_lng from public.rv_imoveis i where i.id = a.imovel_id;
  end if;
  if g_lat is null then
    select f.lat, f.lng into g_lat, g_lng from public.portal_geo_fix f
     where f.chave = regexp_replace(upper(public.app_sem_acento(a.imovel)), '[^A-Z0-9]', '', 'g');
  end if;

  if g_lat is not null and g_lng is not null then
    v_dist := round(2 * 6371000 * asin(sqrt(
                power(sin(radians(g_lat - p_lat) / 2), 2) +
                cos(radians(p_lat)) * cos(radians(g_lat)) * power(sin(radians(g_lng - p_lng) / 2), 2))))::integer;
  end if;
  v_status := case when v_dist is null then 'sem_endereco'
                   when v_dist > 300 + least(coalesce(p_acc, 0), 200) then 'conferir' else 'ok' end;

  insert into public.portal_checkins (membro_email, agenda_id, tipo, lat, lng, acc, dist_m, status, motivo, obs, bateria, teste)
  values (v_email, a.id, v_tipo, p_lat, p_lng, p_acc, v_dist, v_status,
          case when v_status = 'conferir' then 'App: longe do imóvel' end,
          'Registrado pelo app Renova Vistoria (' || case v_tipo when 'chegada' then 'início' else 'conclusão' end || ' da vistoria)',
          case when p_bateria between 0 and 100 then p_bateria end, false)
  returning id, agenda_id, tipo, dist_m, status, em into c;

  if v_status = 'conferir' then
    begin
      select p.nome into v_nome from public.portal_membros p where lower(p.email) = v_email limit 1;
      perform public.portal_notificar('equipe', 'Check-in longe do imóvel · ' || coalesce(v_nome, v_email),
                                      coalesce(a.empresa, '') || ' · ' || v_dist || ' m do endereço (app)', 'localizacao', v_email);
    exception when others then null; -- aviso é opcional
    end;
  end if;

  return jsonb_build_object('id', c.id, 'agenda_id', c.agenda_id, 'tipo', c.tipo, 'dist_m', c.dist_m, 'status', c.status, 'em', c.em, 'duplicado', false);
end $$;

-- ---------------------------------------------------------------------------
-- 6. Permissões (aplicadas à parte, via execute_sql)
-- ---------------------------------------------------------------------------
-- revoke all on function public.rv_operacao_base(date, date, text) from public, anon, authenticated;
-- revoke all on function public.rv_operacao_resumo(date, date, text) from public, anon;
-- revoke all on function public.rv_operacao_mapa(date) from public, anon;
-- revoke all on function public.rv_operacao_tempos(date, date, text) from public, anon;
-- revoke all on function public.rv_app_checkin(text, text, double precision, double precision, double precision, integer) from public, anon;
-- grant execute on function public.rv_operacao_resumo(date, date, text) to authenticated;
-- grant execute on function public.rv_operacao_mapa(date) to authenticated;
-- grant execute on function public.rv_operacao_tempos(date, date, text) to authenticated;
-- grant execute on function public.rv_app_checkin(text, text, double precision, double precision, double precision, integer) to authenticated;
