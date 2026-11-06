-- Código do cliente (código interno da imobiliária, ex.: CA0028) — Tiago 06/11/2026. Pode rodar mais de uma vez.
-- * portal_agenda.codigo_cliente: preenchido no agendamento (painel) ou depois, pelo lápis na lista de vistorias.
-- * Sem ele, vale o "Código na imobiliária" do cadastro do imóvel (rv_imoveis.codigo_imobiliaria) e, por último, o
--   código que já vem escrito no endereço dos agendamentos do arquivo (CA2692, AP5551, ID 798191, COD 1166…).
-- * A lista "Todas as vistorias" mostra esse código no lugar do #PMW48NFL; o LAUDO (PDF e web) mostra o código do
--   cliente no lugar do REVIST-… (mesmo lugar e mesmo padrão: embaixo de "VISTORIA DE ENTRADA", no cartão e no rodapé).
-- * Mudou o código de um laudo já liberado: o PDF é refeito (rv_laudo_pedir).

alter table public.portal_agenda add column if not exists codigo_cliente text;

-- Código do cliente escrito no texto do endereço. CA2692/AP5551 (letras coladas em 3+ dígitos) ou ID/COD/REF + número.
create or replace function public.rv_codigo_cliente_texto(t text)
 returns text
 language sql
 immutable
 set search_path to ''
as $function$
  select coalesce(
    (select m[1] || m[2] from regexp_match(upper(coalesce(t, '')),
       '(?:^|[^A-Z0-9])(CA|AP|CS|SB|SL|LJ|TE|GA|BL|CH|SA|PR|KN|AT|CM|GP|SO)(\d{3,7})(?![0-9])') m),
    (select m[1] || ' ' || m[2] from regexp_match(translate(upper(coalesce(t, '')), 'Ó', 'O'),
       '(?:^|[^A-Z0-9])(ID|COD|REF)\s*[-.:]?\s*(\d{2,8})(?![0-9])') m))
$function$;

-- Código do cliente de um agendamento (agendamento → imóvel → texto do endereço)
create or replace function public.rv_codigo_cliente_agenda(p_agenda text)
 returns text
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select coalesce(nullif(btrim(a.codigo_cliente), ''), nullif(btrim(im.codigo_imobiliaria), ''), public.rv_codigo_cliente_texto(a.imovel))
    from public.portal_agenda a left join public.rv_imoveis im on im.id = a.imovel_id
   where a.id = p_agenda
$function$;

-- Definir/corrigir o código do cliente (gestor). Vale para o agendamento e, se o imóvel ainda não tem código, para o
-- cadastro do imóvel. Laudo já liberado é refeito com o código novo.
create or replace function public.rv_definir_codigo_cliente(p_agenda text, p_codigo text)
 returns text
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_cod text := nullif(upper(btrim(coalesce(p_codigo, ''))), ''); v_imovel uuid; v record;
begin
  perform public.rv_exigir_gestor();
  if v_cod is not null and char_length(v_cod) > 30 then raise exception 'Código do cliente com no máximo 30 caracteres.' using errcode = '22023'; end if;
  update public.portal_agenda set codigo_cliente = v_cod, atualizado = now() where id = p_agenda returning imovel_id into v_imovel;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if v_cod is not null and v_imovel is not null then
    update public.rv_imoveis set codigo_imobiliaria = v_cod, atualizado_em = now()
     where id = v_imovel and nullif(btrim(codigo_imobiliaria), '') is null;
  end if;
  for v in select x.id from public.app_vistorias x where x.agenda_id = p_agenda loop
    perform public.rv_laudo_pedir(v.id);
  end loop;
  return public.rv_codigo_cliente_agenda(p_agenda);
end $function$;

revoke execute on function public.rv_codigo_cliente_agenda(text), public.rv_definir_codigo_cliente(text, text) from public, anon;
grant execute on function public.rv_codigo_cliente_agenda(text), public.rv_definir_codigo_cliente(text, text) to authenticated, service_role;

-- Lista "Todas as vistorias": codigo_imovel = código do cliente (mesma função de antes, só esta coluna mudou)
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
           ag.geo_lat, ag.geo_lng, ag.imovel_id as ag_imovel, ag.obs as ag_obs, ag.atualizado as ag_atu,
           ag.codigo_cliente as ag_codcli, ag.imovel as ag_imovel_txt,
           case when ag.id is not null then
             ((ag.dia + coalesce(substring(ag.inicio from '(\d{2}:\d{2})')::time,
                                 case when public.app_sem_acento(ag.inicio) like 'tarde%' then time '13:00' else time '09:00' end))
               at time zone 'America/Sao_Paulo') end as ag_quando,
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
           coalesce(im.lat, x.geo_lat) as lat, coalesce(im.lng, x.geo_lng) as lng,
           coalesce(x.ag_quando, public.rv_ts(x.snapshot -> 'vistoria' ->> 'agendada_para')) as agendada_para,
           public.rv_ts(x.snapshot -> 'vistoria' ->> 'inicio') as realizada_inicio,
           public.rv_ts(x.snapshot -> 'vistoria' ->> 'fim') as realizada_fim,
           greatest(x.atualizado_em, x.r_atu, x.ag_atu) as ultima_interacao,
           nullif(btrim(coalesce(x.ag_obs, x.snapshot -> 'vistoria' ->> 'observacoes')), '') as obs,
           coalesce(nullif(btrim(x.ag_codcli), ''), nullif(btrim(im.codigo_imobiliaria), ''),
                    public.rv_codigo_cliente_texto(coalesce(x.ag_imovel_txt, x.endereco))) as codigo_imovel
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
           coalesce(im.lat, a.geo_lat), coalesce(im.lng, a.geo_lng),
           ((a.dia + coalesce(substring(a.inicio from '(\d{2}:\d{2})')::time,
                              case when public.app_sem_acento(a.inicio) like 'tarde%' then time '13:00' else time '09:00' end))
             at time zone 'America/Sao_Paulo'),
           null::timestamptz, null::timestamptz,
           greatest(a.criado_em, a.atualizado),
           nullif(btrim(a.obs), ''),
           coalesce(nullif(btrim(a.codigo_cliente), ''), nullif(btrim(im.codigo_imobiliaria), ''), public.rv_codigo_cliente_texto(a.imovel))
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
       and (v_busca is null or public.app_sem_acento(concat_ws(' ', b.codigo_rv, b.chave, b.codigo_imovel, b.endereco, b.cidade, b.imobiliaria, b.vistoriador))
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
                                       s.sem_registro, s.alerta, s.lat, s.lng, s.agendada_para, s.realizada_inicio,
                                       s.realizada_fim, s.ultima_interacao, s.obs, s.codigo_imovel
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
