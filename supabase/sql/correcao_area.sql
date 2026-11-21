-- Área de Correção (Tiago, 21/11/2026): uma tela só para quem corrige laudos, dentro de Vistorias.
--   Fluxo: Chegando do app → Pendente → Em correção → Ajustes com o vistoriador → Aguardando liberação → Liberada.
--   Prazo de correção contado de quando as fotos terminam de chegar (rv_ajustes.correcao_prazo, 24 h por padrão).
--   Quem está corrigindo o quê (rv_correcao_presenca), o sinal de "mudou" para todas as telas abertas
--   (rv_correcao_sinal, no tempo real do Supabase) e a linha do tempo de cada vistoria com o antes e o depois.

-- ---------------------------------------------------------------------------
-- Prazo
-- ---------------------------------------------------------------------------
insert into public.rv_ajustes (chave, valor)
values ('correcao_prazo', '{"horas": 24, "aviso_pct": 75}'::jsonb)
on conflict (chave) do nothing;

-- ---------------------------------------------------------------------------
-- "Correção concluída": quem corrige marca e a vistoria passa a "Aguardando liberação"
-- ---------------------------------------------------------------------------
alter table public.rv_revisoes add column if not exists correcao_ok_em timestamptz;
alter table public.rv_revisoes add column if not exists correcao_ok_por text;

-- ---------------------------------------------------------------------------
-- Presença: uma linha por aba aberta na vistoria (fica como histórico: abriu, saiu)
-- ---------------------------------------------------------------------------
create table if not exists public.rv_correcao_presenca (
  vistoria_id uuid not null,
  email text not null,
  aba text not null,
  nome text,
  desde timestamptz not null default now(),
  visto_em timestamptz not null default now(),
  saiu_em timestamptz,
  primary key (vistoria_id, email, aba)
);
create index if not exists rv_correcao_presenca_ativa on public.rv_correcao_presenca (visto_em desc) where saiu_em is null;
alter table public.rv_correcao_presenca enable row level security;
revoke all on public.rv_correcao_presenca from anon, authenticated;
grant select on public.rv_correcao_presenca to authenticated;
drop policy if exists rcp_ler on public.rv_correcao_presenca;
create policy rcp_ler on public.rv_correcao_presenca for select to authenticated using ((select public.app_eh_gestor()));

-- ---------------------------------------------------------------------------
-- Sinal de mudança: uma linha por vistoria, atualizada por gatilhos. As telas abertas escutam só esta tabela
-- (linha pequena) e recarregam o que precisam. Nunca pode quebrar a gravação que o disparou.
-- ---------------------------------------------------------------------------
create table if not exists public.rv_correcao_sinal (
  vistoria_id uuid primary key,
  em timestamptz not null default now(),
  o_que text,
  quem text
);
alter table public.rv_correcao_sinal enable row level security;
revoke all on public.rv_correcao_sinal from anon, authenticated;
grant select on public.rv_correcao_sinal to authenticated;
drop policy if exists rcs_ler on public.rv_correcao_sinal;
create policy rcs_ler on public.rv_correcao_sinal for select to authenticated using ((select public.app_eh_gestor()));

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'rv_correcao_sinal') then
    alter publication supabase_realtime add table public.rv_correcao_sinal;
  end if;
end $$;

create or replace function public.rv_correcao_sinalizar()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  begin
    if tg_table_name = 'app_vistorias' then
      v := coalesce(new.id, old.id);
    else
      v := coalesce(new.vistoria_id, old.vistoria_id);
    end if;
    if v is not null then
      insert into public.rv_correcao_sinal (vistoria_id, em, o_que, quem)
      values (v, now(), tg_table_name, coalesce(public.app_meu_email(), 'sistema'))
      on conflict (vistoria_id) do update set em = excluded.em, o_que = excluded.o_que, quem = excluded.quem
        where public.rv_correcao_sinal.em < now() - interval '1 second';
    end if;
  exception when others then null; -- o sinal é conforto: nunca derruba a gravação
  end;
  return null;
end $$;
revoke all on function public.rv_correcao_sinalizar() from public, anon, authenticated;

create or replace trigger rv_correcao_sinal_rev after insert or update on public.rv_revisoes
  for each row execute function public.rv_correcao_sinalizar();
create or replace trigger rv_correcao_sinal_corr after insert or update or delete on public.rv_correcoes
  for each row execute function public.rv_correcao_sinalizar();
create or replace trigger rv_correcao_sinal_ref after insert or update or delete on public.rv_refazer
  for each row execute function public.rv_correcao_sinalizar();
create or replace trigger rv_correcao_sinal_ach after insert or update on public.rv_ia_achados
  for each row execute function public.rv_correcao_sinalizar();
create or replace trigger rv_correcao_sinal_exe after insert or update of situacao, concluido_em on public.rv_ia_execucoes
  for each row execute function public.rv_correcao_sinalizar();
create or replace trigger rv_correcao_sinal_reenv after insert or update on public.rv_reenvio_pedidos
  for each row execute function public.rv_correcao_sinalizar();
create or replace trigger rv_correcao_sinal_midia after insert or update on public.rv_midias_ajustes
  for each row execute function public.rv_correcao_sinalizar();
create or replace trigger rv_correcao_sinal_app after insert or update of status, fotos_confirmadas, total_fotos on public.app_vistorias
  for each row execute function public.rv_correcao_sinalizar();
-- presença: só entrada e saída (o "ainda estou aqui" de 30 em 30 s não sinaliza)
create or replace trigger rv_correcao_sinal_pres after insert or update of saiu_em on public.rv_correcao_presenca
  for each row execute function public.rv_correcao_sinalizar();

-- ---------------------------------------------------------------------------
-- Nome de quem fez (equipe, portal, NOVA)
-- ---------------------------------------------------------------------------
create or replace function public.rv_correcao_nome(p_email text)
returns text language sql stable security definer set search_path = '' as $$
  select case when p_email is null or p_email = '' then null
              when upper(p_email) in ('IA', 'NOVA') then 'NOVA'
              when lower(p_email) = 'app' then 'App'
              when position('@' in p_email) = 0 then 'Sistema'
              else coalesce((select nullif(btrim(m.nome), '') from public.rv_membros m where lower(m.email) = lower(p_email) limit 1),
                            (select nullif(btrim(m.nome), '') from public.portal_membros m where lower(m.email) = lower(p_email) limit 1),
                            (select nullif(btrim(m.nome), '') from public.gestores m where lower(m.email) = lower(p_email) limit 1),
                            (select nullif(btrim(m.nome), '') from public.rv_masters m where lower(m.email) = lower(p_email) limit 1),
                            (select nullif(btrim(u.raw_user_meta_data ->> 'nome'), '') from auth.users u where lower(u.email) = lower(p_email) limit 1),
                            split_part(p_email, '@', 1)) end
$$;
revoke all on function public.rv_correcao_nome(text) from public, anon;
grant execute on function public.rv_correcao_nome(text) to authenticated;

-- ---------------------------------------------------------------------------
-- Presença: entrar / ainda aqui / sair. Devolve quem está nesta vistoria agora e se a correção já foi concluída.
-- ---------------------------------------------------------------------------
create or replace function public.rv_correcao_presente(p_vistoria uuid, p_aba text, p_sair boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_email text := public.app_meu_email();
  v_aba text := left(coalesce(nullif(btrim(p_aba), ''), 'aba'), 60);
begin
  perform public.rv_exigir_gestor();
  if p_sair then
    update public.rv_correcao_presenca set saiu_em = now(), visto_em = now()
     where vistoria_id = p_vistoria and email = v_email and aba = v_aba and saiu_em is null;
  else
    insert into public.rv_correcao_presenca (vistoria_id, email, aba, nome)
    values (p_vistoria, v_email, v_aba, public.rv_correcao_nome(v_email))
    on conflict (vistoria_id, email, aba) do update set visto_em = now(), saiu_em = null;
  end if;
  -- limpeza: abas que sumiram sem avisar e histórico antigo
  update public.rv_correcao_presenca set saiu_em = visto_em
   where saiu_em is null and visto_em < now() - interval '10 minutes';
  delete from public.rv_correcao_presenca where desde < now() - interval '120 days';
  return jsonb_build_object(
    'presentes', coalesce((
      select jsonb_agg(jsonb_build_object('email', p.email, 'nome', p.nome, 'desde', p.desde, 'eu', p.email = v_email) order by p.desde)
        from (select distinct on (email) * from public.rv_correcao_presenca
               where vistoria_id = p_vistoria and saiu_em is null and visto_em > now() - interval '90 seconds'
               order by email, desde) p), '[]'::jsonb),
    'correcao_ok_em', (select r.correcao_ok_em from public.rv_revisoes r where r.vistoria_id = p_vistoria),
    'correcao_ok_por', (select public.rv_correcao_nome(r.correcao_ok_por) from public.rv_revisoes r where r.vistoria_id = p_vistoria));
end $$;
revoke all on function public.rv_correcao_presente(uuid, text, boolean) from public, anon;
grant execute on function public.rv_correcao_presente(uuid, text, boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- Marcar / desmarcar "correção concluída"
-- ---------------------------------------------------------------------------
create or replace function public.rv_correcao_concluir(p_vistoria uuid, p_ok boolean default true)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  update public.rv_revisoes
     set correcao_ok_em = case when p_ok then now() end,
         correcao_ok_por = case when p_ok then public.app_meu_email() end
   where vistoria_id = p_vistoria;
  if not found then raise exception 'Vistoria sem revisão aberta.' using errcode = 'P0002'; end if;
end $$;
revoke all on function public.rv_correcao_concluir(uuid, boolean) from public, anon;
grant execute on function public.rv_correcao_concluir(uuid, boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- A fila de correção: tudo o que chegou do app e ainda não foi liberado, mais as liberadas desde p_liberadas_desde.
-- Os filtros ficam na tela (a fila é pequena; filtrar ali é instantâneo).
-- ---------------------------------------------------------------------------
create or replace function public.rv_correcao_painel(p_liberadas_desde date default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_cfg jsonb := public.rv_ajuste_json('correcao_prazo', '{"horas": 24, "aviso_pct": 75}'::jsonb);
  v_prazo numeric := greatest(1, coalesce((v_cfg ->> 'horas')::numeric, 24));
  v_lib timestamptz := (coalesce(p_liberadas_desde, (now() at time zone 'America/Sao_Paulo')::date)::timestamp) at time zone 'America/Sao_Paulo';
  r jsonb;
begin
  perform public.rv_exigir_gestor();
  with v0 as (
    select v.id, v.agenda_id, v.tipo, v.status, v.endereco, v.vistoriador_email, v.total_fotos, v.fotos_confirmadas,
           v.criado_em, v.atualizado_em, v.snapshot -> 'vistoria' as sv,
           r.situacao, r.revisor_email, r.liberada_em, r.ia_em, r.imob_id as r_imob, r.imovel_id as r_imovel,
           r.codigo_rv as r_cod, r.correcao_ok_em, r.correcao_ok_por, r.atualizado_em as r_atu,
           ag.codigo_rv as ag_cod, ag.cidade as ag_cidade, ag.imob_id as ag_imob, ag.empresa as ag_empresa, ag.imovel_id as ag_imovel
      from public.app_vistorias v
      left join public.rv_revisoes r on r.vistoria_id = v.id
      left join public.portal_agenda ag on ag.id = v.agenda_id
     where v.status = 'finalizadaAguardandoEnvio'
       and (coalesce(r.situacao, 'em_revisao') not in ('liberada', 'encerrada', 'em_contestacao') or r.liberada_em >= v_lib)
  ),
  b as (
    select x.*,
           coalesce(x.r_cod, x.ag_cod) as codigo_rv,
           imb.id as imob_id, imb.nome as imobiliaria,
           nullif(upper(public.app_sem_acento(btrim(coalesce(im.cidade, x.ag_cidade)))), '') as cidade,
           coalesce(public.rv_correcao_nome(x.vistoriador_email), x.sv ->> 'vistoriador') as vistoriador,
           coalesce(public.rv_ts(x.sv ->> 'inicio'), public.rv_ts(x.sv ->> 'agendada_para'), x.criado_em) as data,
           coalesce(ft.ultima, x.atualizado_em) as chegada,
           coalesce(cr.aplicadas_ia, 0) as aplicadas_ia, coalesce(cr.a_decidir, 0) as a_decidir,
           coalesce(cr.aceitas, 0) as aceitas, coalesce(cr.desfeitas, 0) as desfeitas,
           coalesce(cr.manuais, 0) as manuais, coalesce(cr.sugeridas, 0) as sugeridas,
           coalesce(ac.n, 0) as achados_abertos, coalesce(rf.n, 0) as refazer_pendentes, rf.desde as refazer_desde,
           coalesce(re.n, 0) as reenvio_pendente, re.desde as reenvio_desde,
           coalesce(ex.rodando, 0) as ia_rodando, coalesce(lt.n, 0) as ia_na_fila,
           ua.em as ultima_em, ua.quem as ultima_quem, ua.o_que as ultima_o_que
      from v0 x
      left join public.rv_imoveis im on im.id = coalesce(x.r_imovel, x.ag_imovel)
      left join lateral (select coalesce(x.r_imob, x.ag_imob, im.imob_id, public.rv_imob_por_nome(x.ag_empresa),
                                         public.rv_imob_por_nome(x.sv ->> 'solicitante')) as id) ii on true
      left join public.portal_imobiliarias imb on imb.id = ii.id
      left join lateral (select max(f.confirmada_em) as ultima from public.app_fotos f
                          where f.vistoria_id = x.id and f.confirmada and coalesce(f.origem, 'app') in ('app', 'galeria')) ft on true
      left join lateral (select count(*) filter (where c.origem = 'ia' and c.situacao in ('aplicada', 'aceita', 'desfeita')) as aplicadas_ia,
                                count(*) filter (where c.origem = 'ia' and c.situacao = 'aplicada') as a_decidir,
                                count(*) filter (where c.situacao = 'aceita') as aceitas,
                                count(*) filter (where c.situacao = 'desfeita') as desfeitas,
                                count(*) filter (where c.origem = 'manual' and c.situacao <> 'substituida') as manuais,
                                count(*) filter (where c.situacao = 'sugerida') as sugeridas
                           from public.rv_correcoes c where c.vistoria_id = x.id) cr on true
      left join lateral (select count(*)::int as n from public.rv_ia_achados a
                          where a.vistoria_id = x.id and a.substituido_em is null and a.situacao = 'aberto') ac on true
      left join lateral (select count(*)::int as n, min(q.em) as desde from public.rv_refazer q
                          where q.vistoria_id = x.id and q.situacao = 'pendente') rf on true
      left join lateral (select count(*)::int as n, min(q.pedido_em) as desde from public.rv_reenvio_pedidos q
                          where q.vistoria_id = x.id and q.feito_em is null and q.cancelado_em is null) re on true
      left join lateral (select count(*)::int as rodando from public.rv_ia_execucoes e
                          where e.vistoria_id = x.id and e.situacao = 'rodando' and e.substituido_em is null
                            and e.iniciado_em > now() - interval '15 minutes') ex on true
      left join lateral (select count(*)::int as n from public.rv_ia_lote l
                          where l.vistoria_id = x.id and l.situacao in ('fila', 'enviado')) lt on true
      left join lateral (
        select u.em, u.quem, u.o_que from (
          select max(c.em) as em, (array_agg(c.por order by c.em desc))[1] as quem, 'corrigiu' as o_que
            from public.rv_correcoes c where c.vistoria_id = x.id
          union all
          select max(c.decidido_em), (array_agg(c.decidido_por order by c.decidido_em desc nulls last))[1], 'decidiu'
            from public.rv_correcoes c where c.vistoria_id = x.id and c.decidido_em is not null
          union all
          select max(q.em), (array_agg(q.por order by q.em desc))[1], 'pediu refazer'
            from public.rv_refazer q where q.vistoria_id = x.id
          union all
          select max(m.em), (array_agg(m.por order by m.em desc))[1], 'mexeu nas fotos'
            from public.rv_midias_ajustes m where m.vistoria_id = x.id
          union all
          select x.correcao_ok_em, x.correcao_ok_por, 'concluiu a correção'
          union all
          select x.liberada_em, x.revisor_email, 'liberou'
        ) u where u.em is not null order by u.em desc limit 1) ua on true
  ),
  e as (
    select b.*,
           case when b.situacao in ('liberada', 'encerrada', 'em_contestacao') then 'liberada'
                when b.fotos_confirmadas < b.total_fotos then 'chegando'
                when b.refazer_pendentes > 0 or b.reenvio_pendente > 0 then 'ajustes'
                when b.achados_abertos = 0 and (b.correcao_ok_em is not null
                       or (b.ia_em is not null and b.a_decidir = 0 and b.sugeridas = 0 and b.ia_rodando = 0)) then 'liberar'
                when b.ia_em is not null or b.revisor_email is not null or b.manuais > 0 or b.aceitas > 0 or b.desfeitas > 0
                       or b.ia_rodando > 0 then 'correcao'
                else 'pendente' end as etapa
      from b
  )
  select jsonb_build_object(
    'gerado_em', now(),
    'prazo_h', v_prazo,
    'aviso_pct', coalesce((v_cfg ->> 'aviso_pct')::numeric, 75),
    'liberadas_desde', v_lib,
    'linhas', coalesce(jsonb_agg(jsonb_build_object(
        'vistoria_id', e.id, 'codigo_rv', e.codigo_rv, 'tipo', upper(public.app_sem_acento(e.tipo)), 'endereco', e.endereco,
        'cidade', e.cidade, 'imob_id', e.imob_id, 'imobiliaria', e.imobiliaria,
        'vistoriador', e.vistoriador, 'vistoriador_email', lower(e.vistoriador_email), 'data', e.data,
        'etapa', e.etapa,
        'etapa_desde', case e.etapa
            when 'liberada' then e.liberada_em
            when 'ajustes' then least(e.refazer_desde, e.reenvio_desde)
            when 'liberar' then coalesce(e.correcao_ok_em, greatest(e.ia_em, e.ultima_em), e.chegada)
            when 'correcao' then coalesce(e.ia_em, e.ultima_em, e.chegada)
            else e.chegada end,
        'chegada', e.chegada,
        'horas', round((extract(epoch from (coalesce(case when e.etapa = 'liberada' then e.liberada_em end, now()) - e.chegada)) / 3600)::numeric, 1),
        'prazo_em', e.chegada + make_interval(secs => (v_prazo * 3600)::double precision),
        'total_fotos', e.total_fotos, 'fotos_confirmadas', e.fotos_confirmadas,
        'correcoes', jsonb_build_object('ia', e.aplicadas_ia, 'a_decidir', e.a_decidir, 'aceitas', e.aceitas,
                                         'desfeitas', e.desfeitas, 'manuais', e.manuais, 'sugeridas', e.sugeridas),
        'achados_abertos', e.achados_abertos, 'refazer_pendentes', e.refazer_pendentes, 'reenvio_pendente', e.reenvio_pendente,
        'ia_em', e.ia_em, 'ia_rodando', e.ia_rodando, 'ia_na_fila', e.ia_na_fila,
        'correcao_ok_em', e.correcao_ok_em, 'correcao_ok_por', public.rv_correcao_nome(e.correcao_ok_por),
        'revisor', public.rv_correcao_nome(e.revisor_email), 'liberada_em', e.liberada_em,
        'ultima', case when e.ultima_em is null then null
                       else jsonb_build_object('em', e.ultima_em, 'quem', public.rv_correcao_nome(e.ultima_quem), 'o_que', e.ultima_o_que) end
      ) order by e.chegada), '[]'::jsonb),
    'presenca', coalesce((
        select jsonb_agg(jsonb_build_object('vistoria_id', p.vistoria_id, 'email', p.email, 'nome', p.nome, 'desde', p.desde) order by p.desde)
          from (select distinct on (vistoria_id, email) * from public.rv_correcao_presenca
                 where saiu_em is null and visto_em > now() - interval '90 seconds'
                 order by vistoria_id, email, desde) p), '[]'::jsonb),
    'eu', public.app_meu_email()
  ) into r
  from e;
  return r;
end $$;
revoke all on function public.rv_correcao_painel(date) from public, anon;
grant execute on function public.rv_correcao_painel(date) to authenticated;

-- ---------------------------------------------------------------------------
-- Linha do tempo de uma vistoria: o que foi feito, por quem, quando, e o antes/depois das correções.
-- Ações em sequência da mesma pessoa (até 15 min entre uma e outra) viram um passo só.
-- ---------------------------------------------------------------------------
create or replace function public.rv_correcao_historico(p_vistoria uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.rv_exigir_gestor();
  with ev as (
    -- app
    select v.criado_em as em, 'app' as tipo, lower(v.vistoriador_email) as quem, 'Vistoria aberta no app' as titulo,
           null::text as detalhe, 1 as n, null::jsonb as item
      from public.app_vistorias v where v.id = p_vistoria
    union all
    select max(f.confirmada_em), 'fotos', min(lower(f.vistoriador_email)), 'Fotos recebidas do app',
           count(*) || ' fotos e vídeos', count(*)::int, null
      from public.app_fotos f where f.vistoria_id = p_vistoria and f.confirmada and coalesce(f.origem, 'app') in ('app', 'galeria')
    having count(*) > 0
    -- NOVA revisando
    union all
    select coalesce(e.concluido_em, e.iniciado_em), case when e.situacao = 'erro' then 'nova_erro' else 'nova' end, 'IA',
           case when e.situacao = 'erro' then 'NOVA: falha ao revisar' else 'NOVA revisou' end,
           e.erro::text, 1, null
      from public.rv_ia_execucoes e where e.vistoria_id = p_vistoria and e.situacao in ('concluida', 'erro')
    -- correções (antes e depois)
    union all
    select c.em, case when c.origem = 'ia' then 'nova_corrigiu' else 'corrigiu' end, coalesce(c.por, 'IA'),
           case when c.origem = 'ia' then 'NOVA corrigiu' else 'Corrigiu' end, null, 1,
           jsonb_build_object('id', c.id, 'ambiente', c.ambiente, 'item', c.item, 'antes', c.texto_original,
                              'depois', c.texto_corrigido, 'situacao', c.situacao, 'tipo', c.tipo)
      from public.rv_correcoes c where c.vistoria_id = p_vistoria and c.situacao <> 'substituida'
    union all
    select c.decidido_em, case when c.situacao = 'desfeita' then 'desfez' else 'aceitou' end, c.decidido_por,
           case when c.situacao = 'desfeita' then 'Desfez correções da NOVA' else 'Aceitou correções da NOVA' end, null, 1,
           jsonb_build_object('id', c.id, 'ambiente', c.ambiente, 'item', c.item, 'antes', c.texto_original,
                              'depois', c.texto_corrigido, 'situacao', c.situacao, 'tipo', c.tipo)
      from public.rv_correcoes c
     where c.vistoria_id = p_vistoria and c.decidido_em is not null and c.situacao in ('aceita', 'desfeita')
       and c.decidido_por is distinct from c.por
    -- achados resolvidos
    union all
    select a.resolvido_em, 'achado', a.resolvido_por, 'Resolveu apontamentos da NOVA', null, 1,
           jsonb_build_object('item', a.descricao, 'depois', a.justificativa, 'situacao', a.situacao)
      from public.rv_ia_achados a where a.vistoria_id = p_vistoria and a.resolvido_em is not null
    -- refazer e reenvio
    union all
    select q.em, 'refazer', q.por, 'Pediu ao vistoriador para refazer', q.motivo::text, 1, null
      from public.rv_refazer q where q.vistoria_id = p_vistoria
    union all
    select q.pedido_em, 'reenvio', q.pedido_por, 'Pediu reenvio das fotos', null, 1, null
      from public.rv_reenvio_pedidos q where q.vistoria_id = p_vistoria
    union all
    select q.feito_em, 'reenvio_feito', coalesce(q.feito_por, 'app'), 'Vistoriador reenviou', null::text, 1, null
      from public.rv_reenvio_pedidos q where q.vistoria_id = p_vistoria and q.feito_em is not null
    -- fotos mexidas no painel
    union all
    select m.em, 'midia', m.por, 'Ajustou fotos', m.motivo::text, 1, jsonb_build_object('item', m.acao)
      from public.rv_midias_ajustes m where m.vistoria_id = p_vistoria
    -- quem abriu para corrigir
    union all
    select p.desde, 'abriu', p.email, 'Abriu para corrigir',
           case when p.saiu_em is not null then 'ficou ' || greatest(1, round(extract(epoch from (p.saiu_em - p.desde)) / 60))::int || ' min' end,
           1, null
      from public.rv_correcao_presenca p where p.vistoria_id = p_vistoria
    -- revisão (auditoria): dados do laudo, situação
    union all
    select a.em, case when a.campos @> array['situacao'] and a.depois ->> 'situacao' in ('liberada', 'encerrada') then 'liberou'
                      when a.campos @> array['situacao'] then 'situacao' else 'dados' end,
           a.quem,
           case when a.campos @> array['situacao'] and a.depois ->> 'situacao' = 'liberada' then 'Liberou o laudo'
                when a.campos @> array['situacao'] and a.depois ->> 'situacao' = 'em_revisao' then 'Voltou para revisão'
                when a.campos @> array['situacao'] then 'Mudou a situação'
                when a.campos @> array['correcao_ok_em'] and a.depois ->> 'correcao_ok_em' is not null then 'Concluiu a correção'
                when a.campos @> array['correcao_ok_em'] then 'Reabriu a correção'
                else 'Alterou dados do laudo' end,
           array_to_string(array(select case k when 'partes' then 'partes' when 'assinaturas' then 'assinaturas'
                                              when 'data_laudo' then 'data do laudo' when 'chaves' then 'chaves'
                                              when 'garantia' then 'garantia' when 'medidores' then 'medidores'
                                              when 'ambientes_painel' then 'ambientes' when 'ordem_ambientes' then 'ordem dos ambientes'
                                              when 'obs' then 'observação' else null end
                                   from unnest(a.campos) k), ', '),
           1, null
      from public.rv_auditoria a
     where a.tabela = 'rv_revisoes' and a.chave = p_vistoria::text and a.op = 'update'
       and not (a.campos <@ array['revisor_email', 'atualizado_em', 'ia_em', 'liberada_em', 'correcao_ok_por'])
    -- laudo em PDF e links
    union all
    select l.gerado_em, 'pdf', l.gerado_por, 'Gerou o laudo em PDF', 'versão ' || l.versao, 1, null
      from public.rv_laudos_pdf l where l.vistoria_id = p_vistoria
    union all
    select k.criado_em, 'link', k.criado_por, 'Criou link para ' || coalesce(k.papel, 'as partes'), k.tipo::text, 1, null
      from public.rv_links k where k.vistoria_id = p_vistoria
  ),
  ord as (
    select ev.*, coalesce(nullif(lower(ev.quem), ''), 'sistema') as q,
           lag(ev.em) over (partition by ev.tipo, coalesce(nullif(lower(ev.quem), ''), 'sistema') order by ev.em) as ant
      from ev where ev.em is not null
  ),
  grp as (
    select ord.*, sum(case when ant is null or em - ant > interval '15 minutes' or tipo not in
                               ('nova', 'nova_corrigiu', 'corrigiu', 'aceitou', 'desfez', 'achado', 'midia') then 1 else 0 end)
                    over (partition by tipo, q order by em) as g
      from ord
  ),
  passos as (
    select min(em) as de, max(em) as ate, tipo, q, min(titulo) as titulo,
           string_agg(distinct detalhe, ' · ') filter (where detalhe is not null and detalhe <> '') as detalhe,
           sum(n)::int as n,
           jsonb_agg(item order by em) filter (where item is not null) as itens
      from grp group by tipo, q, g
  )
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
           'de', p.de, 'ate', p.ate, 'tipo', p.tipo, 'quem', public.rv_correcao_nome(p.q), 'titulo', p.titulo,
           'detalhe', left(p.detalhe, 300), 'n', p.n,
           'itens', case when p.itens is null then null else (select jsonb_agg(i) from (select i from jsonb_array_elements(p.itens) i limit 80) s) end
         )) order by p.de), '[]'::jsonb)
    into r from passos p;
  return r;
end $$;
revoke all on function public.rv_correcao_historico(uuid) from public, anon;
grant execute on function public.rv_correcao_historico(uuid) to authenticated;
