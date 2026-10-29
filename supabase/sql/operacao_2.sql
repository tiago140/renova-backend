-- Operação, parte 2: GPS ao vivo, ranking de qualidade, quadro de etapas, alertas, ranking das imobiliárias,
-- metas semanais e resumo diário. Aditivo (tabelas novas, funções novas, linhas novas em rv_ajustes, 1 job do pg_cron).
-- Permissões no fim (aplicadas à parte). Definições das métricas: painel/OPERACAO.md.

-- ===========================================================================
-- 0. Auxiliares
-- ===========================================================================
create or replace function public.rv_ajuste_json(p_chave text, p_padrao jsonb)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce((select a.valor from public.rv_ajustes a where a.chave = p_chave and a.valor is not null and a.valor <> 'null'::jsonb), p_padrao)
$$;

create or replace function public.rv_jsonb_seguro(t text)
returns jsonb language plpgsql immutable set search_path = '' as $$
begin
  return t::jsonb;
exception when others then
  return null;
end $$;

create or replace function public.rv_num(t text)
returns double precision language sql immutable set search_path = '' as $$
  select case when btrim(coalesce(t, '')) ~ '^-?[0-9]+(\.[0-9]+)?([eE]-?[0-9]+)?$' then btrim(t)::double precision end
$$;

-- nota 0–100 contra a mediana da equipe (50 = mediana). "menor é melhor" / "maior é melhor".
create or replace function public.rv_nota_menor(v numeric, m numeric)
returns numeric language sql immutable set search_path = '' as $$
  select case when v is null then null
              when m is null or m <= 0 then case when v <= 0 then 100 else greatest(0, 50 - 50 * v) end
              else least(100, greatest(0, 50 * (2 - v / m))) end
$$;
create or replace function public.rv_nota_maior(v numeric, m numeric)
returns numeric language sql immutable set search_path = '' as $$
  select case when v is null then null
              when m is null or m <= 0 then case when v > 0 then 100 else 50 end
              else least(100, greatest(0, 50 * v / m)) end
$$;
create or replace function public.rv_media_nn(variadic xs numeric[])
returns numeric language sql immutable set search_path = '' as $$
  select avg(x) from unnest(xs) x where x is not null
$$;

-- padrões (só cria a chave se ainda não existe)
insert into public.rv_ajustes (chave, valor) values
  ('ranking_pesos', '{"qualidade": 50, "pontualidade": 20, "velocidade": 15, "volume": 15}'::jsonb),
  ('ranking_min_vistorias', '3'::jsonb),
  ('alertas_limites', '{"atraso_min": 30, "sem_gps_min": 30, "fora_m": 300, "fotos_h": 2, "revisao_h": 24, "enviando_h": 2, "contestacao_dias": 3}'::jsonb),
  ('metas_semana', '{"padrao": {"vistorias": 20, "score_min": 50}, "por_vistoriador": {}}'::jsonb),
  ('resumo_diario', '{"ativo": true, "hora": "19:00"}'::jsonb)
on conflict (chave) do nothing;

-- ===========================================================================
-- 1. GPS ao vivo
-- ===========================================================================
create table if not exists public.rv_posicoes (
  id bigserial primary key,
  email text not null,
  lat double precision not null,
  lng double precision not null,
  acc double precision,
  bateria integer,
  velocidade double precision,
  em timestamptz not null default now(),        -- quando o GPS leu (o app pode mandar depois, da fila)
  recebido_em timestamptz not null default now(),
  agenda_id text,
  vistoria_id uuid,
  origem text not null default 'app'
);
create index if not exists rv_posicoes_email_em on public.rv_posicoes (email, em desc);
create index if not exists rv_posicoes_em on public.rv_posicoes (em desc);
alter table public.rv_posicoes enable row level security;
create policy rv_posicoes_gestor_le on public.rv_posicoes for select to authenticated using ((select public.app_eh_gestor()));

-- App: grava um lote de posições (fila offline). p_pontos = [{lat, lng, acc?, bateria?, velocidade?, em?, agenda_id?, vistoria_id?}]
create or replace function public.rv_app_posicoes(p_pontos jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_email text := public.app_meu_email();
  p jsonb; v_lat double precision; v_lng double precision; v_em timestamptz; n_ok integer := 0; n_ign integer := 0;
begin
  if v_email = '' then raise exception 'Entre de novo no app.' using errcode = '42501'; end if;
  if not exists (select 1 from public.portal_membros m where lower(m.email) = v_email and coalesce(m.ativo, true))
     and not exists (select 1 from public.portal_agenda a where lower(a.vist_email) = v_email and a.dia >= current_date - 1) then
    raise exception 'Só vistoriadores enviam posição.' using errcode = '42501';
  end if;
  if p_pontos is null or jsonb_typeof(p_pontos) <> 'array' or jsonb_array_length(p_pontos) > 500 then
    raise exception 'Lote inválido (até 500 posições).' using errcode = '22023';
  end if;
  for p in select x from jsonb_array_elements(p_pontos) x order by x ->> 'em' loop
    v_lat := public.rv_num(p ->> 'lat'); v_lng := public.rv_num(p ->> 'lng');
    v_em := coalesce(public.rv_ts(p ->> 'em'), now());
    if v_lat is null or v_lng is null or abs(v_lat) > 90 or abs(v_lng) > 180 or (v_lat = 0 and v_lng = 0)
       or v_em > now() + interval '5 minutes' or v_em < now() - interval '48 hours' then
      n_ign := n_ign + 1; continue;
    end if;
    -- uma posição por minuto por pessoa (reenvio da fila não duplica)
    if exists (select 1 from public.rv_posicoes r where r.email = v_email and r.em between v_em - interval '50 seconds' and v_em + interval '50 seconds') then
      n_ign := n_ign + 1; continue;
    end if;
    insert into public.rv_posicoes (email, lat, lng, acc, bateria, velocidade, em, agenda_id, vistoria_id)
    values (v_email, v_lat, v_lng, public.rv_num(p ->> 'acc'),
            case when public.rv_num(p ->> 'bateria') between 0 and 100 then public.rv_num(p ->> 'bateria')::integer end,
            public.rv_num(p ->> 'velocidade'), v_em, nullif(p ->> 'agenda_id', ''),
            case when (p ->> 'vistoria_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (p ->> 'vistoria_id')::uuid end);
    n_ok := n_ok + 1;
  end loop;
  return jsonb_build_object('ok', true, 'gravadas', n_ok, 'ignoradas', n_ign);
end $$;

create or replace function public.rv_app_posicao(
  p_lat double precision, p_lng double precision, p_acc double precision default null, p_bateria integer default null,
  p_velocidade double precision default null, p_agenda_id text default null, p_vistoria_id uuid default null)
returns jsonb language sql volatile security definer set search_path = '' as $$
  select public.rv_app_posicoes(jsonb_build_array(jsonb_build_object(
    'lat', p_lat, 'lng', p_lng, 'acc', p_acc, 'bateria', p_bateria, 'velocidade', p_velocidade,
    'agenda_id', p_agenda_id, 'vistoria_id', p_vistoria_id, 'em', now())))
$$;

-- pontos de GPS (app + Renova Campo/portal) num formato só
create or replace function public.rv_pontos_gps(p_ini timestamptz, p_fim timestamptz, p_email text default null)
returns table(email text, lat double precision, lng double precision, acc double precision, bateria integer,
              velocidade double precision, em timestamptz, fonte text, tipo text, agenda_id text)
language sql stable security definer set search_path = '' as $$
  select lower(r.email), r.lat, r.lng, r.acc, r.bateria, r.velocidade, r.em, 'app', 'posicao', r.agenda_id
    from public.rv_posicoes r
   where r.em >= p_ini and r.em < p_fim and (p_email is null or lower(r.email) = lower(p_email))
  union all
  select lower(c.membro_email), c.lat, c.lng, c.acc, c.bateria, null, c.em, 'campo', c.tipo, c.agenda_id
    from public.portal_checkins c
   where c.em >= p_ini and c.em < p_fim and c.lat is not null and not coalesce(c.teste, false)
     and (p_email is null or lower(c.membro_email) = lower(p_email))
$$;

create or replace function public.rv_posicoes_agora()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.rv_exigir_gestor();
  select coalesce(jsonb_agg(jsonb_build_object(
           'email', u.email, 'nome', coalesce(pm.nome, u.email), 'lat', u.lat, 'lng', u.lng, 'acc', u.acc, 'bateria', u.bateria,
           'velocidade', u.velocidade, 'em', u.em, 'fonte', u.fonte, 'tipo', u.tipo, 'agenda_id', u.agenda_id,
           'idade_min', floor(extract(epoch from (now() - u.em)) / 60)::integer) order by u.em desc), '[]'::jsonb)
    into r
    from (select distinct on (g.email) g.* from public.rv_pontos_gps(now() - interval '12 hours', now() + interval '5 minutes') g
           order by g.email, g.em desc) u
    left join lateral (select p.nome from public.portal_membros p where lower(p.email) = u.email limit 1) pm on true;
  return r;
end $$;

create or replace function public.rv_trilha(p_email text, p_dia date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_ini timestamptz := (p_dia + time '00:00') at time zone 'America/Sao_Paulo'; r jsonb;
begin
  perform public.rv_exigir_gestor();
  select coalesce(jsonb_agg(jsonb_build_object('lat', g.lat, 'lng', g.lng, 'em', g.em, 'acc', g.acc, 'fonte', g.fonte, 'tipo', g.tipo,
                                               'bateria', g.bateria) order by g.em), '[]'::jsonb)
    into r
    from (select * from public.rv_pontos_gps(v_ini, v_ini + interval '1 day', p_email) x order by x.em limit 3000) g;
  return jsonb_build_object('email', lower(p_email), 'dia', p_dia, 'pontos', r);
end $$;

-- ===========================================================================
-- 2. Ranking de qualidade dos vistoriadores
-- ===========================================================================
-- Interna (sem checagem; não exposta): uma linha jsonb por vistoriador com métricas, notas e score.
create or replace function public.rv_ranking_calc(p_de date, p_ate date, p_tipo text, p_regiao text, p_imob_id text, p_min integer)
returns jsonb language sql stable security definer set search_path = '' as $$
  with b as (
    select b.*, v.snapshot, r.revisor_email, r.situacao as r_sit
      from public.rv_operacao_base(p_de, p_ate, p_regiao) b
      join public.app_vistorias v on v.id = b.vistoria_id
      left join public.rv_revisoes r on r.vistoria_id = b.vistoria_id
      left join public.portal_agenda a on a.id = b.agenda_id
     where b.concluida and b.vist_email is not null
       and (nullif(p_tipo, '') is null or b.tipo = upper(p_tipo))
       and (nullif(p_imob_id, '') is null or coalesce(r.imob_id, a.imob_id) = p_imob_id)
  ),
  pv as (
    select b.vist_email as email, b.vist_nome as nome, b.vistoria_id, b.tipo, b.duracao_min, b.fora, b.m2, b.ambientes,
           jsonb_array_length(coalesce(b.snapshot -> 'itens', '[]'::jsonb)) as n_itens,
           jsonb_array_length(coalesce(b.snapshot -> 'fotos', '[]'::jsonb)) as n_fotos,
           (select count(*) from jsonb_array_elements(coalesce(b.snapshot -> 'itens', '[]'::jsonb)) i
             where not exists (select 1 from jsonb_array_elements(coalesce(b.snapshot -> 'fotos', '[]'::jsonb)) f where f ->> 'item_id' = i ->> 'id')) as sem_foto,
           ach.alta, ach.media, ach.baixa, cor.escrita, cor.fato,
           (select count(*) from public.rv_refazer x where x.vistoria_id = b.vistoria_id and x.situacao <> 'cancelado') as refazer,
           (select count(*) from jsonb_array_elements(coalesce(b.snapshot -> 'itens', '[]'::jsonb)) i,
                   jsonb_array_elements(coalesce((case jsonb_typeof(i -> 'copiloto') when 'string' then public.rv_jsonb_seguro(i ->> 'copiloto')
                                                       when 'object' then i -> 'copiloto' end) -> 'pendencias', '[]'::jsonb)) pe
             where jsonb_typeof(pe) = 'object' and pe ->> 'decisao' = 'ignorada' and pe ->> 'certeza' in ('alta', 'media')) as cop_ign,
           (select count(*) from public.rv_apontamentos ap join public.rv_contestacoes c on c.id = ap.contestacao_id
             where c.vistoria_id = b.vistoria_id and ap.substituido_em is null and ap.resposta_situacao in ('corrigido', 'revistoria')) as contest,
           b.r_sit in ('liberada', 'em_contestacao', 'encerrada') as liberada,
           coalesce(b.revisor_email = 'IA' and b.r_sit in ('liberada', 'em_contestacao', 'encerrada')
             and not exists (select 1 from public.rv_refazer x where x.vistoria_id = b.vistoria_id)
             and not exists (select 1 from public.rv_correcoes c where c.vistoria_id = b.vistoria_id and c.origem = 'manual'), false) as nova_1a,
           case when b.agenda_id is null or b.inicio_real is null then null
                when b.slot = 'Manhã' then greatest(0, extract(epoch from (b.inicio_real - ((b.dia + time '11:30') at time zone 'America/Sao_Paulo'))) / 60)
                when b.slot = 'Tarde' then greatest(0, extract(epoch from (b.inicio_real - ((b.dia + time '16:00') at time zone 'America/Sao_Paulo'))) / 60)
                else extract(epoch from (b.inicio_real - b.previsto)) / 60 end as atraso,
           (select extract(epoch from (max(f.confirmada_em) - b.fim_real)) / 60 from public.app_fotos f
             where f.vistoria_id = b.vistoria_id and f.confirmada) as envio_min
      from b
      left join lateral (select count(*) filter (where x.gravidade = 'alta') as alta, count(*) filter (where x.gravidade = 'media') as media,
                                count(*) filter (where x.gravidade = 'baixa') as baixa
                           from public.rv_ia_achados x
                          where x.vistoria_id = b.vistoria_id and x.substituido_em is null and x.origem in ('ia', 'regra')) ach on true
      left join lateral (select count(*) filter (where x.tipo = 'escrita') as escrita, count(*) filter (where x.tipo = 'fato') as fato
                           from public.rv_correcoes x
                          where x.vistoria_id = b.vistoria_id and x.origem = 'ia' and x.situacao in ('aplicada', 'aceita')) cor on true
  ),
  ag as (
    select pv.email, min(pv.nome) as nome, count(*)::numeric as n,
           sum(pv.alta) as achados_alta, sum(pv.media) as achados_media, sum(pv.baixa) as achados_baixa,
           avg(pv.alta * 3 + pv.media * 2 + pv.baixa) as achados_pond,
           sum(pv.escrita) as correcoes_escrita, sum(pv.fato) as correcoes_fato, avg(pv.escrita + pv.fato) as correcoes,
           avg(pv.refazer) as refazer, sum(pv.refazer) as refazer_total, avg(pv.cop_ign) as copiloto_ign, sum(pv.cop_ign) as copiloto_total,
           avg(pv.contest) as contest, sum(pv.contest) as contest_total,
           100.0 * count(*) filter (where pv.nova_1a) / nullif(count(*) filter (where pv.liberada), 0) as pct_nova,
           avg(pv.n_fotos::numeric / nullif(pv.n_itens, 0)) as fotos_item,
           100.0 * sum(pv.sem_foto) / nullif(sum(pv.n_itens), 0) as pct_sem_foto,
           avg(pv.duracao_min) as dur, avg(pv.duracao_min * 10.0 / nullif(pv.m2, 0)) as min_10m2,
           avg(pv.duracao_min::numeric / nullif(pv.ambientes, 0)) as min_amb, avg(pv.duracao_min::numeric / nullif(pv.n_itens, 0)) as min_item,
           100.0 * count(*) filter (where pv.atraso <= 15) / nullif(count(pv.atraso), 0) as pct_pontual,
           count(*) filter (where pv.atraso > 15) as atrasos, avg(pv.atraso) filter (where pv.atraso > 15) as atraso_medio,
           avg(pv.envio_min) filter (where pv.envio_min >= 0) as envio_min,
           100.0 * count(*) filter (where pv.fora) / count(*) as pct_fora,
           (select jsonb_object_agg(t.tipo, t.m) from (select p2.tipo, round(avg(p2.duracao_min)) as m from pv p2 where p2.email = pv.email group by p2.tipo) t) as dur_tipo
      from pv group by pv.email
  ),
  fr as (
    select pv2.vist, pv2.frustrada from public.portal_vistorias pv2
     where coalesce(pv2.ativo, true) and pv2.inicio ~ '^\d{4}-\d{2}-\d{2}' and left(pv2.inicio, 10)::date between p_de and p_ate
  ),
  ok as (select * from ag where ag.n >= greatest(coalesce(p_min, 3), 1)),
  md as (
    select percentile_cont(0.5) within group (order by ok.achados_pond)::numeric as achados_pond,
           percentile_cont(0.5) within group (order by ok.correcoes)::numeric as correcoes,
           percentile_cont(0.5) within group (order by ok.refazer)::numeric as refazer,
           percentile_cont(0.5) within group (order by ok.copiloto_ign)::numeric as copiloto_ign,
           percentile_cont(0.5) within group (order by ok.contest)::numeric as contest,
           percentile_cont(0.5) within group (order by ok.pct_nova)::numeric as pct_nova,
           percentile_cont(0.5) within group (order by ok.pct_sem_foto)::numeric as pct_sem_foto,
           percentile_cont(0.5) within group (order by ok.pct_pontual)::numeric as pct_pontual,
           percentile_cont(0.5) within group (order by ok.pct_fora)::numeric as pct_fora,
           percentile_cont(0.5) within group (order by ok.min_amb)::numeric as min_amb,
           percentile_cont(0.5) within group (order by ok.min_10m2)::numeric as min_10m2,
           percentile_cont(0.5) within group (order by ok.envio_min)::numeric as envio_min,
           percentile_cont(0.5) within group (order by ok.n)::numeric as n
      from ok
  ),
  pesos as (select public.rv_ajuste_json('ranking_pesos', '{"qualidade": 50, "pontualidade": 20, "velocidade": 15, "volume": 15}'::jsonb) as p),
  notas as (
    select ag.*, ag.n >= greatest(coalesce(p_min, 3), 1) as conta,
           public.rv_media_nn(public.rv_nota_menor(ag.achados_pond, md.achados_pond), public.rv_nota_menor(ag.correcoes, md.correcoes),
                              public.rv_nota_menor(ag.refazer, md.refazer), public.rv_nota_menor(ag.copiloto_ign, md.copiloto_ign),
                              public.rv_nota_menor(ag.contest, md.contest), public.rv_nota_maior(ag.pct_nova, md.pct_nova),
                              public.rv_nota_menor(ag.pct_sem_foto, md.pct_sem_foto)) as s_qualidade,
           public.rv_media_nn(public.rv_nota_maior(ag.pct_pontual, md.pct_pontual), public.rv_nota_menor(ag.pct_fora, md.pct_fora)) as s_pontualidade,
           public.rv_media_nn(public.rv_nota_menor(ag.min_amb, md.min_amb), public.rv_nota_menor(ag.min_10m2, md.min_10m2),
                              public.rv_nota_menor(ag.envio_min, md.envio_min)) as s_velocidade,
           public.rv_nota_maior(ag.n, md.n) as s_volume
      from ag cross join md
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'email', x.email, 'nome', x.nome, 'vistorias', x.n, 'poucos_dados', not x.conta,
      'score', case when x.conta then round(x.score) end,
      'notas', jsonb_build_object('qualidade', round(x.s_qualidade), 'pontualidade', round(x.s_pontualidade),
                                  'velocidade', round(x.s_velocidade), 'volume', round(x.s_volume)),
      'qualidade', jsonb_build_object('achados_alta', x.achados_alta, 'achados_media', x.achados_media, 'achados_baixa', x.achados_baixa,
                     'achados_por_vistoria', round(x.achados_pond, 2), 'correcoes_escrita', x.correcoes_escrita, 'correcoes_fato', x.correcoes_fato,
                     'correcoes_por_vistoria', round(x.correcoes, 2), 'refazer', x.refazer_total, 'refazer_por_vistoria', round(x.refazer, 2),
                     'copiloto_ignorados', x.copiloto_total, 'copiloto_por_vistoria', round(x.copiloto_ign, 2),
                     'contestacoes_procedentes', x.contest_total, 'pct_liberada_nova', round(x.pct_nova),
                     'fotos_por_item', round(x.fotos_item, 1), 'pct_itens_sem_foto', round(x.pct_sem_foto)),
      'tempo', jsonb_build_object('duracao_media_min', round(x.dur), 'por_tipo', coalesce(x.dur_tipo, '{}'::jsonb),
                     'min_por_10m2', round(x.min_10m2, 1), 'min_por_ambiente', round(x.min_amb, 1), 'min_por_item', round(x.min_item, 2),
                     'pct_pontual', round(x.pct_pontual), 'atrasos', x.atrasos, 'atraso_medio_min', round(x.atraso_medio),
                     'conclusao_envio_min', round(x.envio_min), 'pct_fora', round(x.pct_fora)),
      'volume', jsonb_build_object('concluidas', x.n,
                     'frustradas', (select count(*) from fr where fr.frustrada and public.app_sem_acento(fr.vist) like public.app_sem_acento(x.nome) || '%'))
    ) order by x.conta desc, x.score desc nulls last, x.n desc), '[]'::jsonb)
  from (
    select n.*, (select coalesce(
              (coalesce((p.p ->> 'qualidade')::numeric, 0) * coalesce(n.s_qualidade, 50) + coalesce((p.p ->> 'pontualidade')::numeric, 0) * coalesce(n.s_pontualidade, 50)
             + coalesce((p.p ->> 'velocidade')::numeric, 0) * coalesce(n.s_velocidade, 50) + coalesce((p.p ->> 'volume')::numeric, 0) * coalesce(n.s_volume, 50))
              / nullif(coalesce((p.p ->> 'qualidade')::numeric, 0) + coalesce((p.p ->> 'pontualidade')::numeric, 0)
                     + coalesce((p.p ->> 'velocidade')::numeric, 0) + coalesce((p.p ->> 'volume')::numeric, 0), 0), null)
                 from pesos p) as score
      from notas n
  ) x
$$;

create or replace function public.rv_ranking_vistoriadores(p_de date, p_ate date, p_tipo text default null, p_regiao text default null, p_imob_id text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_min integer := coalesce(public.rv_num(public.rv_ajuste_json('ranking_min_vistorias', '3'::jsonb) #>> '{}')::integer, 3);
  v_lista jsonb; v_sem jsonb := '[]'::jsonb; w date; s jsonb;
begin
  perform public.rv_exigir_gestor();
  if p_de is null or p_ate is null or p_ate < p_de or p_ate - p_de > 92 then
    raise exception 'Período inválido (até 92 dias).' using errcode = '22023';
  end if;
  v_lista := public.rv_ranking_calc(p_de, p_ate, p_tipo, p_regiao, p_imob_id, v_min);
  -- score por semana (para a minigráfico): mínimo de 1 vistoria na semana
  w := date_trunc('week', p_de)::date;
  while w <= p_ate loop
    s := public.rv_ranking_calc(greatest(w, p_de), least(w + 6, p_ate), p_tipo, p_regiao, p_imob_id, 1);
    v_sem := v_sem || jsonb_build_array(jsonb_build_object('semana', w,
               'scores', coalesce((select jsonb_object_agg(e ->> 'email', e -> 'score') from jsonb_array_elements(s) e), '{}'::jsonb)));
    w := w + 7;
  end loop;
  return jsonb_build_object(
    'de', p_de, 'ate', p_ate, 'tipo', nullif(p_tipo, ''), 'regiao', nullif(p_regiao, ''), 'imob_id', nullif(p_imob_id, ''),
    'pesos', public.rv_ajuste_json('ranking_pesos', '{"qualidade": 50, "pontualidade": 20, "velocidade": 15, "volume": 15}'::jsonb),
    'min_vistorias', v_min,
    'vistoriadores', (select coalesce(jsonb_agg(e || jsonb_build_object('semanas',
                         (select coalesce(jsonb_agg(jsonb_build_object('semana', sm ->> 'semana', 'score', sm -> 'scores' -> (e ->> 'email'))
                                                    order by sm ->> 'semana'), '[]'::jsonb)
                            from jsonb_array_elements(v_sem) sm))), '[]'::jsonb)
                       from jsonb_array_elements(v_lista) e));
end $$;

create or replace function public.rv_ranking_vistoriador_detalhe(p_email text, p_de date, p_ate date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_sem jsonb := '[]'::jsonb; w date; s jsonb; r jsonb;
begin
  perform public.rv_exigir_gestor();
  if p_de is null or p_ate is null or p_ate < p_de or p_ate - p_de > 184 then
    raise exception 'Período inválido (até 184 dias).' using errcode = '22023';
  end if;
  w := date_trunc('week', p_de)::date;
  while w <= p_ate loop
    s := public.rv_ranking_calc(greatest(w, p_de), least(w + 6, p_ate), null, null, null, 1);
    v_sem := v_sem || jsonb_build_array(jsonb_build_object('semana', w,
               'metricas', (select e from jsonb_array_elements(s) e where e ->> 'email' = v_email limit 1)));
    w := w + 7;
  end loop;

  with vs as (
    select v.id, v.snapshot, b.codigo_rv, b.dia, b.tipo, b.endereco, b.duracao_min, b.fora, b.dist_m, b.situacao
      from public.rv_operacao_base(p_de, p_ate, null) b join public.app_vistorias v on v.id = b.vistoria_id
     where b.vist_email = v_email and b.concluida
  ),
  nomes as (
    select vs.id as vistoria_id, i ->> 'id' as item_id, i ->> 'nome' as item,
           (select a ->> 'nome' from jsonb_array_elements(coalesce(vs.snapshot -> 'ambientes', '[]'::jsonb)) a where a ->> 'id' = i ->> 'ambiente_id' limit 1) as ambiente
      from vs, jsonb_array_elements(coalesce(vs.snapshot -> 'itens', '[]'::jsonb)) i
  ),
  probl as (
    select coalesce(n.ambiente, '—') as ambiente, coalesce(n.item, 'Geral') as item, 'achado'::text as fonte, x.gravidade
      from public.rv_ia_achados x join vs on vs.id = x.vistoria_id
      left join nomes n on n.vistoria_id = x.vistoria_id and n.item_id = x.item_id
     where x.substituido_em is null and x.origem in ('ia', 'regra')
    union all
    select coalesce(x.ambiente, '—'), coalesce(x.item, '—'), 'correcao', null
      from public.rv_correcoes x join vs on vs.id = x.vistoria_id where x.origem = 'ia' and x.situacao in ('aplicada', 'aceita')
    union all
    select coalesce(n.ambiente, '—'), coalesce(n.item, 'Ambiente inteiro'), 'refazer', null
      from public.rv_refazer x join vs on vs.id = x.vistoria_id
      left join nomes n on n.vistoria_id = x.vistoria_id and n.item_id = x.item_id
     where x.situacao <> 'cancelado'
  )
  select jsonb_build_object(
    'email', v_email, 'de', p_de, 'ate', p_ate,
    'nome', (select p.nome from public.portal_membros p where lower(p.email) = v_email limit 1),
    'semanas', v_sem,
    'piores', coalesce((select jsonb_agg(t order by t.total desc) from (
        select probl.ambiente, probl.item, count(*) as total,
               count(*) filter (where probl.fonte = 'achado' and probl.gravidade in ('alta', 'media')) as achados_graves,
               count(*) filter (where probl.fonte = 'achado') as achados, count(*) filter (where probl.fonte = 'correcao') as correcoes,
               count(*) filter (where probl.fonte = 'refazer') as refazer
          from probl group by 1, 2 order by count(*) desc limit 12) t), '[]'::jsonb),
    'piores_ambientes', coalesce((select jsonb_agg(t order by t.total desc) from (
        select probl.ambiente, count(*) as total from probl group by 1 order by 2 desc limit 8) t), '[]'::jsonb),
    'recentes', coalesce((select jsonb_agg(t order by t.dia desc) from (
        select vs.id as vistoria_id, vs.codigo_rv, vs.dia, vs.tipo, vs.endereco, vs.duracao_min, vs.fora, vs.dist_m, vs.situacao,
               (select count(*) from public.rv_ia_achados x where x.vistoria_id = vs.id and x.substituido_em is null and x.origem in ('ia', 'regra')) as achados,
               (select count(*) from public.rv_correcoes x where x.vistoria_id = vs.id and x.origem = 'ia' and x.situacao in ('aplicada', 'aceita')) as correcoes,
               (select count(*) from public.rv_refazer x where x.vistoria_id = vs.id and x.situacao <> 'cancelado') as refazer
          from vs order by vs.dia desc limit 20) t), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- ===========================================================================
-- 3. Quadro de etapas (kanban)
-- ===========================================================================
create or replace function public.rv_operacao_quadro()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  lim jsonb := public.rv_ajuste_json('alertas_limites', '{}'::jsonb);
  v_rev numeric := coalesce(public.rv_num(lim ->> 'revisao_h'), 24);
  v_env numeric := coalesce(public.rv_num(lim ->> 'enviando_h'), 2);
  r jsonb;
begin
  perform public.rv_exigir_gestor();
  with b as (select * from public.rv_operacao_base(v_hoje - 30, v_hoje + 2, null)),
  x as (
    select b.*, v.total_fotos, v.fotos_confirmadas, v.status as v_status, rv.atualizado_em as r_atual, rv.imob_id,
           coalesce(i.nome, b.empresa) as imobiliaria,
           (select min(f.em) from public.rv_refazer f where f.vistoria_id = b.vistoria_id and f.situacao = 'pendente') as refazer_em,
           (select min(c.enviada_em) from public.rv_contestacoes c where c.vistoria_id = b.vistoria_id and c.situacao = 'aberta' and c.enviada_em is not null) as contest_em
      from b
      left join public.app_vistorias v on v.id = b.vistoria_id
      left join public.rv_revisoes rv on rv.vistoria_id = b.vistoria_id
      left join public.portal_imobiliarias i on i.id = rv.imob_id
  ),
  e as (
    select x.*,
      case
        when x.vistoria_id is null or x.v_status = 'agendada' then case when x.dia >= v_hoje then 'agendada' end
        when x.v_status = 'emAndamento' then 'no_app'
        when x.situacao is null or coalesce(x.fotos_confirmadas, 0) < coalesce(x.total_fotos, 0) then 'enviando'
        when x.refazer_em is not null then 'refazer'
        when x.situacao = 'em_revisao' then 'em_revisao'
        when x.situacao = 'em_contestacao' or x.contest_em is not null then 'contestacao'
        when x.situacao = 'liberada' then case when x.liberada_em > now() - interval '7 days' then 'liberada' end
        when x.situacao = 'encerrada' then case when x.liberada_em > now() - interval '7 days' then 'encerrada' end
      end as etapa
      from x
  ),
  c as (
    select e.*,
      case e.etapa
        when 'agendada' then case when e.previsto < now() then e.previsto end
        when 'no_app' then e.inicio_real
        when 'enviando' then e.fim_real
        when 'refazer' then e.refazer_em
        when 'em_revisao' then coalesce(e.fim_real, e.r_atual)
        when 'contestacao' then e.contest_em
        else e.liberada_em end as desde
      from e where e.etapa is not null
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'etapa', c.etapa, 'agenda_id', c.agenda_id, 'vistoria_id', c.vistoria_id, 'codigo_rv', c.codigo_rv, 'tipo', c.tipo, 'dia', c.dia,
      'previsto', c.previsto, 'endereco', c.endereco, 'bairro', c.bairro, 'vistoriador', c.vist_nome, 'imobiliaria', c.imobiliaria,
      'desde', c.desde, 'horas', round((extract(epoch from (now() - c.desde)) / 3600)::numeric, 1),
      'fotos', c.total_fotos, 'fotos_confirmadas', c.fotos_confirmadas,
      'alerta', case c.etapa
                  when 'agendada' then c.atrasada
                  when 'enviando' then c.desde < now() - make_interval(secs => (v_env * 3600)::double precision)
                  when 'em_revisao' then c.desde < now() - make_interval(secs => (v_rev * 3600)::double precision)
                  when 'refazer' then c.desde < now() - interval '24 hours'
                  else false end)
    order by c.etapa, c.desde nulls last, c.previsto), '[]'::jsonb)
    into r from c;
  return jsonb_build_object('gerado_em', now(), 'limites', jsonb_build_object('revisao_h', v_rev, 'enviando_h', v_env), 'cartoes', r);
end $$;

-- ===========================================================================
-- 4. Alertas
-- ===========================================================================
create table if not exists public.rv_alertas_vistos (
  chave text not null,
  email text not null,
  visto_em timestamptz not null default now(),
  primary key (chave, email)
);
alter table public.rv_alertas_vistos enable row level security;
create policy rv_alertas_vistos_dono on public.rv_alertas_vistos for select to authenticated
  using ((select public.app_eh_gestor()) and email = (select public.app_meu_email()));

-- Interna: alertas ativos (sem o "visto"). Usada por rv_alertas e pelo resumo diário.
create or replace function public.rv_alertas_calc()
returns table(chave text, tipo text, gravidade text, titulo text, texto text, link text, em timestamptz)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  lim jsonb := public.rv_ajuste_json('alertas_limites', '{}'::jsonb);
  v_atraso numeric := coalesce(public.rv_num(lim ->> 'atraso_min'), 30);
  v_gps numeric := coalesce(public.rv_num(lim ->> 'sem_gps_min'), 30);
  v_fora numeric := coalesce(public.rv_num(lim ->> 'fora_m'), 300);
  v_fotos numeric := coalesce(public.rv_num(lim ->> 'fotos_h'), 2);
  v_rev numeric := coalesce(public.rv_num(lim ->> 'revisao_h'), 24);
  v_cont numeric := coalesce(public.rv_num(lim ->> 'contestacao_dias'), 3);
  v_limite integer := coalesce(public.rv_ajuste_int('limite_por_horario'), 5);
begin
  return query
  with hoje as (select * from public.rv_operacao_base(v_hoje - 1, v_hoje, null))
  -- 1. atrasada: passou do horário (+ tolerância) sem início
  select 'atrasada:' || h.agenda_id, 'atrasada'::text, 'alta'::text,
         'Vistoria atrasada · ' || coalesce(h.vist_nome, 'sem vistoriador'),
         to_char(h.previsto at time zone 'America/Sao_Paulo', 'HH24:MI') || ' · ' || coalesce(h.empresa, '') || ' · ' || coalesce(h.endereco, ''),
         '/agenda/' || h.agenda_id, h.previsto
    from hoje h
   where h.dia = v_hoje and h.agenda_id is not null and not h.concluida and not h.em_andamento
     and h.previsto + make_interval(mins => v_atraso::integer) < now()
     and (h.slot is null or h.slot not in ('Manhã', 'Tarde') or h.atrasada)
  union all
  -- 2. sem GPS: em expediente (vistoria em andamento, ou entre a 1ª chegada e a última saída) e sem posição há muito tempo
  select 'sem_gps:' || j.email || ':' || v_hoje, 'sem_gps', 'media',
         'Sem GPS há ' || coalesce(floor(extract(epoch from (now() - j.ult)) / 60)::text || ' min', 'o dia todo') || ' · ' || coalesce(j.nome, j.email),
         'Em expediente (vistoria em andamento ou entre vistorias) e sem posição recente.',
         '/operacao', coalesce(j.ult, now())
    from (
      select h.vist_email as email, min(h.vist_nome) as nome,
             (select max(g.em) from public.rv_pontos_gps(now() - interval '12 hours', now() + interval '5 minutes', h.vist_email) g) as ult
        from hoje h
       where h.dia = v_hoje and h.vist_email is not null
       group by h.vist_email
      having bool_or(h.em_andamento) or (bool_or(h.inicio_real is not null) and bool_or(not h.concluida and not h.em_andamento and h.previsto < now() + interval '2 hours'))
    ) j
   where j.ult is null or j.ult < now() - make_interval(mins => v_gps::integer)
  union all
  -- 3. concluída fora do endereço
  select 'fora:' || coalesce(h.vistoria_id::text, h.agenda_id), 'fora', 'media',
         'Concluída fora do endereço · ' || coalesce(h.vist_nome, ''),
         coalesce(h.codigo_rv || ' · ', '') || coalesce(h.endereco, '') || coalesce(' · ' || h.dist_m || ' m do imóvel', ''),
         case when h.vistoria_id is not null then '/vistorias/' || h.vistoria_id else '/operacao' end, coalesce(h.fim_real, h.previsto)
    from hoje h where h.concluida and h.fora and coalesce(h.dist_m, v_fora + 1) > v_fora
  union all
  -- 4. fotos não enviadas
  select 'fotos:' || v.id, 'fotos', 'alta',
         'Fotos não enviadas · ' || coalesce(pm.nome, v.vistoriador_email),
         (v.total_fotos - v.fotos_confirmadas) || ' de ' || v.total_fotos || ' fotos faltando, ' ||
           floor(extract(epoch from (now() - public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim'))) / 3600) || ' h depois de concluir · ' || coalesce(v.endereco, ''),
         '/vistorias/' || v.id, public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim')
    from public.app_vistorias v
    left join lateral (select p.nome from public.portal_membros p where lower(p.email) = lower(v.vistoriador_email) limit 1) pm on true
   where v.status in ('finalizadaAguardandoEnvio', 'enviada') and coalesce(v.fotos_confirmadas, 0) < coalesce(v.total_fotos, 0)
     and public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim') < now() - make_interval(secs => (v_fotos * 3600)::double precision)
     and public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim') > now() - interval '14 days'
  union all
  -- 5. revisão parada
  select 'revisao:' || r.vistoria_id, 'revisao', 'media',
         'Revisão parada há ' || floor(extract(epoch from (now() - r.atualizado_em)) / 3600) || ' h',
         coalesce(r.codigo_rv || ' · ', '') || coalesce(v.endereco, ''), '/vistorias/' || r.vistoria_id, r.atualizado_em
    from public.rv_revisoes r join public.app_vistorias v on v.id = r.vistoria_id
   where r.situacao = 'em_revisao' and r.atualizado_em < now() - make_interval(secs => (v_rev * 3600)::double precision)
  union all
  -- 6. contestação aberta há muitos dias
  select 'contestacao:' || c.id, 'contestacao', 'alta',
         'Contestação aberta há ' || floor(extract(epoch from (now() - c.enviada_em)) / 86400) || ' dias',
         coalesce(c.nome, '') || ' · ' || coalesce(r.codigo_rv, ''), '/contestacoes/' || c.id, c.enviada_em
    from public.rv_contestacoes c left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
   where c.situacao = 'aberta' and c.enviada_em is not null and c.enviada_em < now() - make_interval(days => v_cont::integer)
  union all
  -- 7. horário lotado (hoje e próximos 2 dias)
  select 'lotado:' || a.dia || ':' || coalesce(a.grupo, '') || ':' || public.rv_slot_de(a.inicio), 'lotado', 'baixa',
         'Horário lotado · ' || to_char(a.dia, 'DD/MM') || ' ' || public.rv_slot_de(a.inicio),
         count(*) || ' vistorias na região ' || coalesce(a.grupo, '—') || ' (limite ' || v_limite || ')',
         '/agenda?d=' || a.dia || '&v=dia', min(public.rv_inicio_ts(a.dia, a.inicio))
    from public.portal_agenda a
   where a.dia between v_hoje and v_hoje + 2 and public.rv_slot_de(a.inicio) ~ '^\d{2}:\d{2}$'
   group by a.dia, a.grupo, public.rv_slot_de(a.inicio)
  having count(*) >= v_limite
  union all
  -- 8. frustrada (últimos 2 dias)
  select 'frustrada:' || pv.uid, 'frustrada', 'baixa', 'Vistoria frustrada · ' || coalesce(pv.vist, ''),
         coalesce(pv.empresa, '') || ' · ' || coalesce(pv.imovel, ''), '/operacao', public.rv_ts(pv.inicio)
    from public.portal_vistorias pv
   where pv.frustrada and coalesce(pv.ativo, true) and pv.inicio ~ '^\d{4}-\d{2}-\d{2}' and left(pv.inicio, 10)::date >= v_hoje - 1;
end $$;

create or replace function public.rv_alertas()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb; v_email text := public.app_meu_email();
begin
  perform public.rv_exigir_gestor();
  select coalesce(jsonb_agg(jsonb_build_object('chave', a.chave, 'tipo', a.tipo, 'gravidade', a.gravidade, 'titulo', a.titulo, 'texto', a.texto,
           'link', a.link, 'em', a.em, 'visto', coalesce(vv.visto_em > 'epoch'::timestamptz, false), 'visto_em', nullif(vv.visto_em, 'epoch'::timestamptz))
         order by coalesce(vv.visto_em > 'epoch'::timestamptz, false), case a.gravidade when 'alta' then 0 when 'media' then 1 else 2 end, a.em desc nulls last), '[]'::jsonb)
    into r
    from public.rv_alertas_calc() a
    left join public.rv_alertas_vistos vv on vv.chave = a.chave and vv.email = v_email;
  return r;
end $$;

create or replace function public.rv_alerta_visto(p_chave text, p_visto boolean default true)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare v_email text := public.app_meu_email();
begin
  perform public.rv_exigir_gestor();
  if nullif(btrim(coalesce(p_chave, '')), '') is null then raise exception 'Alerta inválido.' using errcode = '22023'; end if;
  if coalesce(p_visto, true) then
    insert into public.rv_alertas_vistos (chave, email) values (p_chave, v_email) on conflict (chave, email) do update set visto_em = now();
  else
    -- "desmarcar" não apaga: só some da lista de vistos quando o alerta muda de chave. Mantemos a linha e voltamos a mostrar.
    update public.rv_alertas_vistos set visto_em = 'epoch'::timestamptz where chave = p_chave and email = v_email;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- ===========================================================================
-- 5. Ranking das imobiliárias
-- ===========================================================================
create or replace function public.rv_ranking_imobiliarias(p_de date, p_ate date, p_regiao text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.rv_exigir_gestor();
  if p_de is null or p_ate is null or p_ate < p_de or p_ate - p_de > 184 then
    raise exception 'Período inválido (até 184 dias).' using errcode = '22023';
  end if;
  with ag as (
    select a.id, coalesce(a.imob_id, (select i.id from public.portal_imobiliarias i
                                       where public.app_sem_acento(i.nome) = public.app_sem_acento(a.empresa)
                                          or public.app_sem_acento(a.empresa) = any (select public.app_sem_acento(x) from unnest(coalesce(i.aliases, '{}'::text[])) x)
                                       limit 1)) as imob_id,
           a.tipo, public.rv_inicio_ts(a.dia, a.inicio) as previsto
      from public.portal_agenda a
     where a.dia between p_de and p_ate and (nullif(p_regiao, '') is null or a.grupo = p_regiao)
  ),
  vs as (
    select r.vistoria_id, r.imob_id, r.liberada_em, r.situacao, v.tipo, v.snapshot, ag.previsto
      from public.rv_revisoes r join public.app_vistorias v on v.id = r.vistoria_id
      left join ag on ag.id = v.agenda_id
     where r.imob_id is not null
       and (coalesce(public.rv_ts(v.snapshot -> 'vistoria' ->> 'inicio'), v.criado_em) at time zone 'America/Sao_Paulo')::date between p_de and p_ate
  ),
  fr as (
    select pv.imob_id, count(*) as total, count(*) filter (where pv.frustrada) as frustradas
      from public.portal_vistorias pv
     where coalesce(pv.ativo, true) and pv.inicio ~ '^\d{4}-\d{2}-\d{2}' and left(pv.inicio, 10)::date between p_de and p_ate
     group by pv.imob_id
  ),
  ids as (select imob_id from ag where imob_id is not null union select imob_id from vs union select imob_id from fr where imob_id is not null)
  select coalesce(jsonb_agg(t order by t.agendadas desc, t.nome), '[]'::jsonb) into r from (
    select i.id as imob_id, i.nome, i.cidade, i.regiao,
           (select count(*) from ag where ag.imob_id = i.id) as agendadas,
           (select count(*) from vs where vs.imob_id = i.id) as vistorias_app,
           coalesce(fr.total, 0) as faturadas, coalesce(fr.frustradas, 0) as frustradas,
           round(100.0 * coalesce(fr.frustradas, 0) / nullif(fr.total, 0), 1) as pct_frustradas,
           (select round((avg(extract(epoch from (vs.liberada_em - vs.previsto))) / 3600)::numeric, 1) from vs
             where vs.imob_id = i.id and vs.liberada_em is not null and vs.previsto is not null and vs.liberada_em > vs.previsto) as agendamento_liberacao_h,
           (select count(*) from vs where vs.imob_id = i.id and vs.situacao in ('liberada', 'em_contestacao', 'encerrada')) as liberadas,
           (select round(100.0 * count(*) filter (where exists (select 1 from public.rv_contestacoes c where c.vistoria_id = vs.vistoria_id and c.enviada_em is not null))
                         / nullif(count(*), 0), 1)
              from vs where vs.imob_id = i.id and vs.situacao in ('liberada', 'em_contestacao', 'encerrada')) as pct_contestadas,
           (select round(100.0 * count(*) filter (where ap.resposta_situacao in ('corrigido', 'revistoria')) / nullif(count(*) filter (where ap.resposta_situacao is not null), 0), 1)
              from public.rv_apontamentos ap join public.rv_contestacoes c on c.id = ap.contestacao_id join vs on vs.vistoria_id = c.vistoria_id
             where vs.imob_id = i.id and ap.substituido_em is null) as pct_procedentes,
           (select round(100.0 * count(*) filter (where exists (select 1 from jsonb_array_elements(coalesce(vs.snapshot -> 'itens', '[]'::jsonb)) it
                                                                 where nullif(btrim(coalesce(it ->> 'reparo', '')), '') is not null))
                         / nullif(count(*), 0), 1)
              from vs where vs.imob_id = i.id and vs.tipo = 'saida') as pct_saidas_reparo
      from ids join public.portal_imobiliarias i on i.id = ids.imob_id
      left join fr on fr.imob_id = i.id
  ) t;
  return jsonb_build_object('de', p_de, 'ate', p_ate, 'regiao', nullif(p_regiao, ''), 'imobiliarias', r);
end $$;

-- ===========================================================================
-- 6. Metas semanais
-- ===========================================================================
create or replace function public.rv_metas_semana(p_semana date default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_ini date := date_trunc('week', coalesce(p_semana, (now() at time zone 'America/Sao_Paulo')::date))::date;
  m jsonb := public.rv_ajuste_json('metas_semana', '{"padrao": {"vistorias": 20, "score_min": 50}, "por_vistoriador": {}}'::jsonb);
  rk jsonb; r jsonb;
begin
  perform public.rv_exigir_gestor();
  rk := public.rv_ranking_calc(v_ini, v_ini + 6, null, null, null, 1);
  with vs as (
    select distinct lower(p.email) as email, p.nome from public.portal_membros p
     where coalesce(p.ativo, true) and (p.papel is null or p.papel ilike '%vist%')
       and exists (select 1 from public.portal_agenda a where lower(a.vist_email) = lower(p.email) and a.dia >= v_ini - 60)
    union
    select lower(k), coalesce((select p.nome from public.portal_membros p where lower(p.email) = lower(k) limit 1), k)
      from jsonb_object_keys(coalesce(m -> 'por_vistoriador', '{}'::jsonb)) k
  ),
  b as (select * from public.rv_operacao_base(v_ini, v_ini + 6, null))
  select coalesce(jsonb_agg(jsonb_build_object(
           'email', vs.email, 'nome', vs.nome,
           'meta_vistorias', coalesce(public.rv_num(m -> 'por_vistoriador' -> vs.email ->> 'vistorias'), public.rv_num(m -> 'padrao' ->> 'vistorias'), 20),
           'meta_score', coalesce(public.rv_num(m -> 'por_vistoriador' -> vs.email ->> 'score_min'), public.rv_num(m -> 'padrao' ->> 'score_min'), 50),
           'personalizada', (m -> 'por_vistoriador') ? vs.email,
           'feitas', (select count(*) from b where b.vist_email = vs.email and b.concluida),
           'agendadas', (select count(*) from b where b.vist_email = vs.email and b.agenda_id is not null),
           'score', (select (e -> 'score') from jsonb_array_elements(rk) e where e ->> 'email' = vs.email limit 1))
         order by vs.nome), '[]'::jsonb) into r
    from vs;
  return jsonb_build_object('semana', v_ini, 'padrao', m -> 'padrao', 'vistoriadores', r);
end $$;

create or replace function public.rv_salvar_meta(p_email text, p_vistorias integer, p_score_min integer)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare m jsonb; v_email text := lower(btrim(coalesce(p_email, '')));
begin
  perform public.rv_exigir_gestor();
  if p_vistorias is not null and (p_vistorias < 0 or p_vistorias > 200) then raise exception 'Meta de vistorias entre 0 e 200.' using errcode = '22023'; end if;
  if p_score_min is not null and (p_score_min < 0 or p_score_min > 100) then raise exception 'Score mínimo entre 0 e 100.' using errcode = '22023'; end if;
  m := public.rv_ajuste_json('metas_semana', '{"padrao": {"vistorias": 20, "score_min": 50}, "por_vistoriador": {}}'::jsonb);
  if v_email in ('', 'padrao') then
    m := jsonb_set(m, '{padrao}', jsonb_strip_nulls(jsonb_build_object('vistorias', coalesce(p_vistorias, (m -> 'padrao' ->> 'vistorias')::integer),
                                                                      'score_min', coalesce(p_score_min, (m -> 'padrao' ->> 'score_min')::integer))));
  elsif p_vistorias is null and p_score_min is null then
    m := jsonb_set(m, '{por_vistoriador}', coalesce(m -> 'por_vistoriador', '{}'::jsonb) - v_email); -- volta para o padrão
  else
    m := jsonb_set(m, array['por_vistoriador', v_email], jsonb_strip_nulls(jsonb_build_object('vistorias', p_vistorias, 'score_min', p_score_min)), true);
  end if;
  insert into public.rv_ajustes (chave, valor, atualizado_em, atualizado_por) values ('metas_semana', m, now(), public.app_meu_email())
  on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  return m;
end $$;

-- ===========================================================================
-- 7. Resumo diário (e e-mail para os gestores às 19h)
-- ===========================================================================
-- Interna: monta o resumo do dia (números, atrasos, alertas, melhores e piores dos últimos 30 dias) e o texto do e-mail.
create or replace function public.rv_resumo_diario_calc(p_dia date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  n jsonb; v_at jsonb; al jsonb; rk jsonb; top jsonb; fim jsonb; txt text; url text;
begin
  url := coalesce(public.rv_ajuste_json('painel_url', '"https://portal.renovavistoria.com.br/painel"'::jsonb) #>> '{}', '') || '/operacao';
  with b as (select * from public.rv_operacao_base(p_dia, p_dia, null))
  select jsonb_build_object(
           'agendadas', count(*) filter (where b.agenda_id is not null), 'concluidas', count(*) filter (where b.concluida),
           'em_andamento', count(*) filter (where b.em_andamento), 'sem_registro', count(*) filter (where b.atrasada),
           'fora', count(*) filter (where b.concluida and b.fora), 'tempo_medio_min', round(avg(b.duracao_min)),
           'atraso_medio_min', round(avg(extract(epoch from (b.inicio_real - b.previsto)) / 60) filter (where b.inicio_real is not null and b.slot ~ '^\d{2}:\d{2}$'))),
         coalesce(jsonb_agg(jsonb_build_object('vistoriador', b.vist_nome, 'previsto', to_char(b.previsto at time zone 'America/Sao_Paulo', 'HH24:MI'),
                    'inicio', to_char(b.inicio_real at time zone 'America/Sao_Paulo', 'HH24:MI'),
                    'atraso_min', round(extract(epoch from (b.inicio_real - b.previsto)) / 60), 'endereco', b.endereco))
                  filter (where b.inicio_real is not null and b.slot ~ '^\d{2}:\d{2}$' and b.inicio_real > b.previsto + interval '30 minutes'), '[]'::jsonb)
    into n, v_at from b;
  select coalesce(jsonb_object_agg(t.tipo, t.q), '{}'::jsonb) into al from (select a.tipo, count(*) as q from public.rv_alertas_calc() a group by a.tipo) t;
  rk := public.rv_ranking_calc(p_dia - 29, p_dia, null, null, null,
                               coalesce(public.rv_num(public.rv_ajuste_json('ranking_min_vistorias', '3'::jsonb) #>> '{}')::integer, 3));
  select coalesce(jsonb_agg(jsonb_build_object('nome', e ->> 'nome', 'score', e -> 'score', 'vistorias', e -> 'vistorias')), '[]'::jsonb) into top
    from (select e from jsonb_array_elements(rk) e where e -> 'score' <> 'null'::jsonb order by (e ->> 'score')::numeric desc limit 3) x(e);
  select coalesce(jsonb_agg(jsonb_build_object('nome', e ->> 'nome', 'score', e -> 'score', 'vistorias', e -> 'vistorias')), '[]'::jsonb) into fim
    from (select e from jsonb_array_elements(rk) e where e -> 'score' <> 'null'::jsonb
                   and not exists (select 1 from jsonb_array_elements(top) t where t ->> 'nome' = e ->> 'nome')
                 order by (e ->> 'score')::numeric asc limit 3) x(e);

  txt := 'Resumo da operação · ' || to_char(p_dia, 'DD/MM/YYYY') || E'\n\n'
      || 'Agendadas: ' || (n ->> 'agendadas') || ' · Concluídas: ' || (n ->> 'concluidas') || ' · Em andamento: ' || (n ->> 'em_andamento')
      || ' · Sem registro de campo: ' || (n ->> 'sem_registro') || E'\n'
      || 'Tempo médio em campo: ' || coalesce((n ->> 'tempo_medio_min') || ' min', '—')
      || ' · Atraso médio para começar: ' || coalesce((n ->> 'atraso_medio_min') || ' min', '—')
      || ' · Concluídas fora do endereço: ' || (n ->> 'fora') || E'\n\n'
      || 'Atrasos de mais de 30 min (' || jsonb_array_length(v_at) || E'):\n'
      || coalesce((select string_agg('- ' || (x ->> 'vistoriador') || ': agendada ' || (x ->> 'previsto') || ', começou ' || (x ->> 'inicio')
                                     || ' (+' || (x ->> 'atraso_min') || ' min) · ' || coalesce(x ->> 'endereco', ''), E'\n')
                     from jsonb_array_elements(v_at) x), '- nenhum') || E'\n\n'
      || 'Alertas ativos: ' || coalesce((select string_agg(k || ' ' || v, ' · ') from jsonb_each_text(al) t(k, v)), 'nenhum') || E'\n\n'
      || 'Ranking (30 dias) · melhores: ' || coalesce((select string_agg((x ->> 'nome') || ' ' || (x ->> 'score'), ', ') from jsonb_array_elements(top) x), '—') || E'\n'
      || 'Precisam de atenção: ' || coalesce((select string_agg((x ->> 'nome') || ' ' || (x ->> 'score'), ', ') from jsonb_array_elements(fim) x), '—') || E'\n\n'
      || 'Ver no painel: ' || url;
  return jsonb_build_object('dia', p_dia, 'numeros', n, 'atrasos', v_at, 'alertas', al, 'melhores', top, 'atencao', fim,
                            'assunto', 'Resumo da operação · ' || to_char(p_dia, 'DD/MM'), 'texto', txt);
end $$;

create or replace function public.rv_resumo_diario(p_dia date default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return public.rv_resumo_diario_calc(coalesce(p_dia, (now() at time zone 'America/Sao_Paulo')::date));
end $$;

-- Interna: põe o resumo na fila de e-mails do portal (portal_emails) para cada gestor (tabela gestores), uma vez por dia.
create or replace function public.rv_resumo_diario_enfileirar(p_dia date, p_forcar boolean default false)
returns integer language plpgsql volatile security definer set search_path = '' as $$
declare r jsonb; n integer := 0; g record;
begin
  if not coalesce((public.rv_ajuste_json('resumo_diario', '{"ativo": true}'::jsonb) ->> 'ativo')::boolean, true) and not p_forcar then return 0; end if;
  r := public.rv_resumo_diario_calc(p_dia);
  for g in select distinct lower(btrim(x.email)) as email from public.gestores x
            where x.email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' and x.email !~* '@(pendente|exemplo|example)\.' and x.email !~* '\.local$' loop
    if p_forcar or not exists (select 1 from public.portal_emails e where e.para = g.email and e.origem = 'operacao:resumo:' || p_dia) then
      insert into public.portal_emails (para, assunto, texto, tab, ref, origem)
      values (g.email, r ->> 'assunto', r ->> 'texto', 'operacao', p_dia::text, 'operacao:resumo:' || p_dia);
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

-- Botão "Enviar resumo agora" (gestor): só para os gestores.
create or replace function public.rv_enviar_resumo_diario(p_dia date default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare n integer;
begin
  perform public.rv_exigir_gestor();
  n := public.rv_resumo_diario_enfileirar(coalesce(p_dia, (now() at time zone 'America/Sao_Paulo')::date), true);
  return jsonb_build_object('ok', true, 'enfileirados', n);
end $$;

-- ===========================================================================
-- 8. Permissões (APLICADAS à parte via execute_sql em 26/10/2026) e agendamento (pg_cron, aplicado)
-- ===========================================================================
-- revoke all on table public.rv_posicoes from anon; revoke insert, update, delete, truncate on public.rv_posicoes from authenticated;
-- revoke all on table public.rv_alertas_vistos from anon; revoke insert, update, delete, truncate on public.rv_alertas_vistos from authenticated;
-- revoke all on function <internas> from public, anon, authenticated:
--   rv_ranking_calc, rv_alertas_calc, rv_resumo_diario_calc, rv_resumo_diario_enfileirar, rv_pontos_gps, rv_ajuste_json
-- revoke all on function <públicas> from public, anon; grant execute ... to authenticated:
--   rv_app_posicoes, rv_app_posicao, rv_posicoes_agora, rv_trilha, rv_ranking_vistoriadores, rv_ranking_vistoriador_detalhe,
--   rv_operacao_quadro, rv_alertas, rv_alerta_visto, rv_ranking_imobiliarias, rv_metas_semana, rv_salvar_meta,
--   rv_resumo_diario, rv_enviar_resumo_diario
-- select cron.schedule('renova-operacao-resumo', '0 22 * * *', $$select public.rv_resumo_diario_enfileirar((now() at time zone 'America/Sao_Paulo')::date)$$);
--   (22:00 UTC = 19:00 em Brasília)
