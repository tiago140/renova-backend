-- Painel › Vistorias ("guarda-chuva"): uma chamada com as linhas e as contas da tela.
-- Aditivo: índices novos, gatilho novo e rv_garantir_revisao passa a gerar o código RV quando falta.
-- Aplicado como migração "rv_vistorias_painel" (projeto xzpgufkdhtsyfiljvosi). Permissões no fim (rodadas à parte).

-- ---------------------------------------------------------------------------
-- Índices
-- ---------------------------------------------------------------------------
create index if not exists app_vistorias_agenda on public.app_vistorias (agenda_id) where agenda_id is not null;
create index if not exists rv_refazer_pendentes on public.rv_refazer (vistoria_id) where situacao = 'pendente';
create index if not exists rv_contestacoes_abertas on public.rv_contestacoes (vistoria_id)
  where situacao = 'aberta' and enviada_em is not null;

-- ---------------------------------------------------------------------------
-- Código RV: por que faltava e o que muda
--  * o código só nascia em portal_agenda quando o agendamento era criado pelo painel (origem_painel = 'rv');
--    agendamentos da agenda antiga do portal (143 de 144) ficavam sem código;
--  * vistorias abertas no app sem agendamento (agenda_id nulo) nunca recebiam código;
--  * rv_revisoes só copia o código da agenda, e nasce quando a vistoria é concluída no app.
-- Agora: (1) ao ligar uma vistoria do app a um agendamento sem código, o agendamento ganha um;
--        (2) ao concluir (rv_garantir_revisao), se ainda não há código, gera um para a vistoria.
-- ---------------------------------------------------------------------------
create or replace function public.rv_garantir_revisao(p_vistoria_id uuid)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v record;
  a record;
  v_imovel uuid;
  v_imob text;
  v_codigo text;
begin
  select x.id, x.agenda_id, x.snapshot, x.criado_em into v from public.app_vistorias x where x.id = p_vistoria_id;
  if not found then return; end if;
  if v.agenda_id is not null then
    select g.imovel_id, g.imob_id, g.empresa, g.codigo_rv, g.dia into a from public.portal_agenda g where g.id = v.agenda_id;
    if found then
      v_imovel := a.imovel_id;
      v_imob := coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa));
      v_codigo := a.codigo_rv;
      if v_codigo is null then
        update public.portal_agenda g set codigo_rv = coalesce(g.codigo_rv, public.rv_gerar_codigo_rv(g.dia))
         where g.id = v.agenda_id returning g.codigo_rv into v_codigo;
      end if;
    end if;
  end if;
  if v_imob is null and v_imovel is not null then
    select i.imob_id into v_imob from public.rv_imoveis i where i.id = v_imovel;
  end if;
  if v_imob is null then
    v_imob := public.rv_imob_por_nome(v.snapshot -> 'vistoria' ->> 'solicitante');
  end if;
  -- sem agendamento (ou agendamento sem código): a vistoria ganha o seu
  if v_codigo is null and not exists (select 1 from public.rv_revisoes r where r.vistoria_id = p_vistoria_id and r.codigo_rv is not null) then
    v_codigo := public.rv_gerar_codigo_rv(coalesce((public.rv_ts(v.snapshot -> 'vistoria' ->> 'inicio') at time zone 'America/Sao_Paulo')::date,
                                                   (v.criado_em at time zone 'America/Sao_Paulo')::date));
  end if;
  insert into public.rv_revisoes as r (vistoria_id, imovel_id, imob_id, codigo_rv)
  values (p_vistoria_id, v_imovel, v_imob, v_codigo)
  on conflict on constraint rv_revisoes_pkey do update
    set imovel_id = coalesce(r.imovel_id, excluded.imovel_id),
        imob_id = coalesce(r.imob_id, excluded.imob_id),
        codigo_rv = coalesce(r.codigo_rv, excluded.codigo_rv);
end $function$;

-- (1) vistoria do app ligada a agendamento sem código → o agendamento ganha código (a vistoria já mostra o RV em campo)
create or replace function public.rv_app_vistorias_codigo()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  begin
    update public.portal_agenda g set codigo_rv = public.rv_gerar_codigo_rv(g.dia)
     where g.id = new.agenda_id and g.codigo_rv is null;
  exception when others then
    raise warning 'rv_app_vistorias_codigo: %', sqlerrm;
  end;
  return null;
end $function$;

do $$
begin
  if not exists (select 1 from pg_trigger where tgname = 'rv_app_vistorias_codigo' and tgrelid = 'public.app_vistorias'::regclass) then
    create trigger rv_app_vistorias_codigo after insert or update of agenda_id on public.app_vistorias
      for each row when (new.agenda_id is not null) execute function public.rv_app_vistorias_codigo();
  end if;
end $$;

-- acerto dos agendamentos que já têm vistoria do app e estão sem código
update public.portal_agenda g set codigo_rv = public.rv_gerar_codigo_rv(g.dia)
 where g.codigo_rv is null and exists (select 1 from public.app_vistorias x where x.agenda_id = g.id);

-- ---------------------------------------------------------------------------
-- rv_vistorias_painel(p_de, p_ate, p_filtros) → jsonb (só gestor)
--  p_filtros: { tipo, vistoriador (e-mail), imob ('-' = sem), cidade ('-' = sem), regiao ('-' = sem), busca,
--               etapa, alerta ('aguardando_24h' | 'prontas' | 'parada_app'), limite }
--  Etapas: agendada · campo · recebida · revisao · ajustes · liberada · contestacao
--  Devolve: periodo, linhas (filtradas por tudo), total_linhas, etapas (sem o filtro de etapa), anterior (período
--  anterior de mesmo tamanho), alertas (abertas em qualquer data), grupos {imob, cidade, regiao} (sem os filtros
--  de imobiliária/cidade/região, para o pivô mostrar todos e destacar o escolhido), serie (por dia).
-- ---------------------------------------------------------------------------
create or replace function public.rv_vistorias_painel(p_de date default null, p_ate date default null, p_filtros jsonb default '{}'::jsonb)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to ''
as $function$
declare
  f jsonb := coalesce(p_filtros, '{}'::jsonb);
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_de date := coalesce(p_de, (now() at time zone 'America/Sao_Paulo')::date - 29);
  v_ate date := coalesce(p_ate, (now() at time zone 'America/Sao_Paulo')::date);
  v_pde date;
  v_pate date;
  v_tipo text := nullif(upper(public.app_sem_acento(btrim(f ->> 'tipo'))), '');
  v_vist text := nullif(lower(btrim(f ->> 'vistoriador')), '');
  v_imob text := nullif(btrim(f ->> 'imob'), '');
  v_cidade text := nullif(upper(public.app_sem_acento(btrim(f ->> 'cidade'))), '');
  v_regiao text := nullif(btrim(f ->> 'regiao'), '');
  v_busca text := nullif(public.app_sem_acento(btrim(f ->> 'busca')), '');
  v_etapa text := nullif(btrim(f ->> 'etapa'), '');
  v_alerta text := nullif(btrim(f ->> 'alerta'), '');
  v_limite integer := greatest(1, least(coalesce(nullif(f ->> 'limite', '')::integer, 300), 1000));
  r jsonb;
begin
  perform public.rv_exigir_gestor();
  if v_ate < v_de or v_ate - v_de > 400 then
    raise exception 'Período inválido (máximo de 400 dias).' using errcode = '22023';
  end if;
  v_pate := v_de - 1;
  v_pde := v_de - (v_ate - v_de + 1);

  with vist as (
    select v.id, v.agenda_id, v.tipo, v.status, v.endereco, v.vistoriador_email, v.total_fotos, v.fotos_confirmadas,
           v.criado_em, v.atualizado_em, v.snapshot,
           r.situacao, r.revisor_email, r.liberada_em, r.ia_em, r.imob_id as r_imob, r.imovel_id as r_imovel,
           r.codigo_rv as r_cod, r.atualizado_em as r_atu,
           ag.codigo_rv as ag_cod, ag.cidade as ag_cidade, ag.grupo as ag_grupo, ag.imob_id as ag_imob, ag.empresa as ag_empresa,
           ag.geo_lat, ag.geo_lng, ag.imovel_id as ag_imovel,
           coalesce(public.rv_ts(v.snapshot -> 'vistoria' ->> 'inicio'), public.rv_ts(v.snapshot -> 'vistoria' ->> 'agendada_para'),
                    v.criado_em) as data
      from public.app_vistorias v
      left join public.rv_revisoes r on r.vistoria_id = v.id
      left join public.portal_agenda ag on ag.id = v.agenda_id
  ),
  bv as (
    select 'vistoria'::text as origem, x.id::text as chave, x.id as vistoria_id, x.agenda_id,
           coalesce(x.r_cod, x.ag_cod) as codigo_rv,
           upper(public.app_sem_acento(x.tipo)) as tipo,
           x.endereco,
           nullif(upper(public.app_sem_acento(btrim(coalesce(im.cidade, x.ag_cidade)))), '') as cidade,
           coalesce(x.ag_grupo, imb.regiao) as regiao,
           imb.id as imob_id, imb.nome as imobiliaria,
           coalesce(m.nome, nullif(x.snapshot -> 'vistoria' ->> 'vistoriador', ''), x.vistoriador_email) as vistoriador,
           lower(x.vistoriador_email) as vistoriador_email,
           x.data,
           case when x.situacao = 'em_contestacao' or ct.n > 0 then 'contestacao'
                when x.situacao in ('liberada', 'encerrada') then 'liberada'
                when rf.n > 0 then 'ajustes'
                when x.status not in ('finalizadaAguardandoEnvio', 'enviada') then 'campo'
                when x.ia_em is not null or x.revisor_email is not null then 'revisao'
                else 'recebida' end as etapa,
           x.situacao, x.status,
           case when x.situacao = 'em_contestacao' or ct.n > 0 then coalesce(ct.desde, x.r_atu)
                when x.situacao in ('liberada', 'encerrada') then coalesce(x.liberada_em, x.r_atu)
                when rf.n > 0 then rf.desde
                when x.status not in ('finalizadaAguardandoEnvio', 'enviada') then x.criado_em
                when x.ia_em is not null or x.revisor_email is not null then coalesce(x.ia_em, x.r_atu)
                else coalesce(x.r_atu, x.atualizado_em) end as desde,
           x.atualizado_em as mexida_em,
           x.total_fotos, x.fotos_confirmadas, x.ia_em, x.revisor_email, x.liberada_em,
           coalesce(ac.n, 0) as achados_abertos, coalesce(rf.n, 0) as refazer_pendentes, coalesce(ct.n, 0) as contestacoes_abertas,
           coalesce(im.lat, x.geo_lat) as lat, coalesce(im.lng, x.geo_lng) as lng
      from vist x
      left join public.rv_imoveis im on im.id = coalesce(x.r_imovel, x.ag_imovel)
      left join lateral (select coalesce(x.r_imob, x.ag_imob, im.imob_id, public.rv_imob_por_nome(x.ag_empresa),
                                         public.rv_imob_por_nome(x.snapshot -> 'vistoria' ->> 'solicitante')) as id) ii on true
      left join public.portal_imobiliarias imb on imb.id = ii.id
      left join lateral (select pm.nome from public.portal_membros pm where lower(pm.email) = lower(x.vistoriador_email) limit 1) m on true
      left join lateral (select count(*)::integer as n, min(c.enviada_em) as desde from public.rv_contestacoes c
                          where c.vistoria_id = x.id and c.situacao = 'aberta' and c.enviada_em is not null) ct on true
      left join lateral (select count(*)::integer as n, min(q.em) as desde from public.rv_refazer q
                          where q.vistoria_id = x.id and q.situacao = 'pendente') rf on true
      left join lateral (select count(*)::integer as n from public.rv_ia_achados a
                          where a.vistoria_id = x.id and a.substituido_em is null and a.situacao = 'aberto') ac on true
     where (x.data at time zone 'America/Sao_Paulo')::date >= v_pde
        or coalesce(x.situacao, '') not in ('liberada', 'encerrada')
  ),
  ba as (
    select 'agenda'::text, a.id, null::uuid, a.id, a.codigo_rv,
           upper(public.app_sem_acento(a.tipo)),
           coalesce(nullif(btrim(a.imovel), ''), a.bairro),
           nullif(upper(public.app_sem_acento(btrim(coalesce(im.cidade, a.cidade)))), ''),
           coalesce(a.grupo, imb.regiao),
           imb.id, imb.nome,
           coalesce(nullif(a.vist_nome, ''), m.nome, a.vist_email),
           lower(a.vist_email),
           ((a.dia + coalesce(substring(a.inicio from '(\d{2}:\d{2})')::time,
                              case when public.app_sem_acento(a.inicio) like 'tarde%' then time '13:00' else time '09:00' end))
             at time zone 'America/Sao_Paulo'),
           'agendada'::text, null::text, null::text,
           a.criado_em, a.atualizado,
           0, 0, null::timestamptz, null::text, null::timestamptz, 0, 0, 0,
           coalesce(im.lat, a.geo_lat), coalesce(im.lng, a.geo_lng)
      from public.portal_agenda a
      left join public.rv_imoveis im on im.id = a.imovel_id
      left join lateral (select coalesce(a.imob_id, im.imob_id, public.rv_imob_por_nome(a.empresa)) as id) ii on true
      left join public.portal_imobiliarias imb on imb.id = ii.id
      left join lateral (select pm.nome from public.portal_membros pm where lower(pm.email) = lower(a.vist_email) limit 1) m on true
     where a.dia between v_pde and v_ate
       and not exists (select 1 from public.app_vistorias x where x.agenda_id = a.id)
  ),
  base as (
    select b.*, (b.data at time zone 'America/Sao_Paulo')::date as dia,
           case b.etapa
             when 'campo' then b.mexida_em < now() - interval '2 days'
             when 'recebida' then b.desde < now() - interval '24 hours'
             when 'revisao' then b.desde < now() - interval '48 hours'
             when 'ajustes' then b.desde < now() - interval '48 hours'
             else false end as atrasada,
           -- dia já passou e nenhuma vistoria do app ligada (igual a rv_visao_geral.sem_registro): feita fora do app ou não aconteceu
           (b.etapa = 'agendada' and (b.data at time zone 'America/Sao_Paulo')::date < v_hoje) as sem_registro,
           case when b.etapa = 'recebida' and b.desde < now() - interval '24 hours' then 'aguardando_24h'
                when b.etapa = 'revisao' and b.ia_em is not null and b.achados_abertos = 0 and b.refazer_pendentes = 0
                     and b.fotos_confirmadas >= b.total_fotos then 'prontas'
                when b.etapa = 'campo' and b.mexida_em < now() - interval '2 days' then 'parada_app'
           end as alerta
      from (select * from bv union all select * from ba) b
  ),
  f0 as (  -- tipo, vistoriador e busca (vale para tudo)
    select * from base b
     where (v_tipo is null or b.tipo = v_tipo)
       and (v_vist is null or b.vistoriador_email = v_vist)
       and (v_busca is null or public.app_sem_acento(concat_ws(' ', b.codigo_rv, b.chave, b.endereco, b.cidade, b.imobiliaria, b.vistoriador))
                               like '%' || v_busca || '%')
  ),
  fg as (  -- + imobiliária, cidade e região
    select * from f0 b
     where (v_imob is null or (v_imob = '-' and b.imob_id is null) or b.imob_id = v_imob)
       and (v_cidade is null or (v_cidade = '-' and b.cidade is null) or b.cidade = v_cidade)
       and (v_regiao is null or (v_regiao = '-' and b.regiao is null) or b.regiao = v_regiao)
  ),
  cur as (select * from fg where dia between v_de and v_ate),
  ant as (select * from fg where dia between v_pde and v_pate),
  sel as (
    select * from fg b
     where case when v_alerta is not null then b.alerta = v_alerta
                else b.dia between v_de and v_ate and (v_etapa is null or b.etapa = v_etapa) end
  ),
  gr as (
    select d.g_dim, d.g_chave, d.g_nome, c.*
      from f0 c
     cross join lateral (values ('imob', coalesce(c.imob_id, '-'), coalesce(c.imobiliaria, 'Sem imobiliária')),
                                ('cidade', coalesce(c.cidade, '-'), coalesce(c.cidade, 'Sem cidade')),
                                ('regiao', coalesce(c.regiao, '-'), coalesce(c.regiao, 'Sem região'))) d(g_dim, g_chave, g_nome)
     where c.dia between v_de and v_ate
  ),
  gagg as (
    select g.dim, jsonb_agg(jsonb_build_object(
             'chave', g.chave, 'nome', g.nome, 'total', g.total, 'atrasadas', g.atrasadas, 'tempo_medio_h', g.tempo_medio_h,
             'lat', g.lat, 'lng', g.lng, 'etapas', g.etapas, 'tipos', g.tipos) order by g.total desc, g.nome) as itens
      from (select g_dim as dim, g_chave as chave, min(g_nome) as nome, count(*)::integer as total,
                   count(*) filter (where atrasada)::integer as atrasadas,
                   round((avg(extract(epoch from (liberada_em - data)) / 3600.0)
                          filter (where liberada_em is not null and liberada_em > data))::numeric, 1) as tempo_medio_h,
                   avg(lat) as lat, avg(lng) as lng,
                   jsonb_build_object(
                     'agendada', count(*) filter (where etapa = 'agendada'), 'campo', count(*) filter (where etapa = 'campo'),
                     'recebida', count(*) filter (where etapa = 'recebida'), 'revisao', count(*) filter (where etapa = 'revisao'),
                     'ajustes', count(*) filter (where etapa = 'ajustes'), 'liberada', count(*) filter (where etapa = 'liberada'),
                     'contestacao', count(*) filter (where etapa = 'contestacao')) as etapas,
                   jsonb_build_object(
                     'ENTRADA', count(*) filter (where tipo = 'ENTRADA'), 'CONSTATACAO', count(*) filter (where tipo = 'CONSTATACAO'),
                     'SAIDA', count(*) filter (where tipo = 'SAIDA'), 'REVISTORIA', count(*) filter (where tipo = 'REVISTORIA'),
                     'OUTRO', count(*) filter (where tipo not in ('ENTRADA', 'CONSTATACAO', 'SAIDA', 'REVISTORIA'))) as tipos
              from gr group by g_dim, g_chave) g
     group by g.dim
  )
  select jsonb_build_object(
    'periodo', jsonb_build_object('de', v_de, 'ate', v_ate, 'anterior_de', v_pde, 'anterior_ate', v_pate),
    'gerado_em', now(),
    'linhas', coalesce((select jsonb_agg(to_jsonb(l) order by l.data desc nulls last)
                          from (select s.origem, s.chave, s.vistoria_id, s.agenda_id, s.codigo_rv, s.tipo, s.endereco, s.cidade,
                                       s.regiao, s.imob_id, s.imobiliaria, s.vistoriador, s.vistoriador_email, s.data, s.etapa, s.desde,
                                       s.mexida_em, s.situacao, s.total_fotos, s.fotos_confirmadas, s.ia_em, s.revisor_email,
                                       s.liberada_em, s.achados_abertos, s.refazer_pendentes, s.contestacoes_abertas, s.atrasada,
                                       s.sem_registro, s.alerta, s.lat, s.lng
                                  from sel s order by s.data desc nulls last limit v_limite) l), '[]'::jsonb),
    'total_linhas', (select count(*) from sel),
    'etapas', (select jsonb_build_object(
                 'agendada', count(*) filter (where etapa = 'agendada'), 'campo', count(*) filter (where etapa = 'campo'),
                 'recebida', count(*) filter (where etapa = 'recebida'), 'revisao', count(*) filter (where etapa = 'revisao'),
                 'ajustes', count(*) filter (where etapa = 'ajustes'), 'liberada', count(*) filter (where etapa = 'liberada'),
                 'contestacao', count(*) filter (where etapa = 'contestacao')) from cur),
    'anterior', (select jsonb_build_object(
                 'agendada', count(*) filter (where etapa = 'agendada'), 'campo', count(*) filter (where etapa = 'campo'),
                 'recebida', count(*) filter (where etapa = 'recebida'), 'revisao', count(*) filter (where etapa = 'revisao'),
                 'ajustes', count(*) filter (where etapa = 'ajustes'), 'liberada', count(*) filter (where etapa = 'liberada'),
                 'contestacao', count(*) filter (where etapa = 'contestacao')) from ant),
    'atrasadas', (select count(*) filter (where atrasada) from cur),
    'sem_registro', (select count(*) filter (where sem_registro) from cur),
    'tempo_medio_h', (select round((avg(extract(epoch from (liberada_em - data)) / 3600.0)
                                    filter (where liberada_em is not null and liberada_em > data))::numeric, 1) from cur),
    'alertas', (select jsonb_build_object(
                  'aguardando_24h', count(*) filter (where alerta = 'aguardando_24h'),
                  'prontas', count(*) filter (where alerta = 'prontas'),
                  'parada_app', count(*) filter (where alerta = 'parada_app')) from fg),
    'grupos', jsonb_build_object(
                'imob', coalesce((select itens from gagg where dim = 'imob'), '[]'::jsonb),
                'cidade', coalesce((select itens from gagg where dim = 'cidade'), '[]'::jsonb),
                'regiao', coalesce((select itens from gagg where dim = 'regiao'), '[]'::jsonb)),
    'serie', coalesce((select jsonb_agg(jsonb_build_object('dia', d.dia, 'n', d.n) order by d.dia)
                         from (select dia, count(*)::integer as n from cur group by dia) d), '[]'::jsonb)
  ) into r;
  return r;
end $function$;

-- Permissões (rodadas à parte, depois da migração):
-- revoke execute on function public.rv_vistorias_painel(date, date, jsonb) from public, anon;
-- grant execute on function public.rv_vistorias_painel(date, date, jsonb) to authenticated;
-- revoke execute on function public.rv_app_vistorias_codigo() from public, anon, authenticated;
