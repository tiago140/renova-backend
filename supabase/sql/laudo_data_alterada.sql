-- Data do laudo alterada (pedido do Tiago, 30/10/2026): só o ADMINISTRADOR DA IMOBILIÁRIA da vistoria (não a equipe
-- operacional) muda a "Data do laudo" de um laudo liberado — por exemplo, para reaproveitar o laudo. A data da vistoria
-- e a data de cada foto continuam as reais. Toda alteração fica num registro imutável (rv_laudo_datas) que só o ADM
-- master vê, com destaque quando a nova data é no FUTURO.

alter table public.rv_revisoes add column if not exists data_laudo date;
comment on column public.rv_revisoes.data_laudo is
  'Data do laudo definida pelo administrador da imobiliária (null = automática: a da liberação). Registro em rv_laudo_datas.';

create table if not exists public.rv_laudo_datas (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  imob_id text,
  data_anterior date,                 -- null = estava na data automática
  data_nova date,                     -- null = voltou para a data automática
  data_automatica date,               -- a data que vale sem alteração (liberação)
  data_vistoria date,                 -- quando a vistoria foi feita (fotos)
  futura boolean not null default false,  -- data_nova depois do dia da alteração (horário de Brasília)
  motivo text not null,
  por text not null default coalesce(nullif(public.app_meu_email(), ''), 'sistema'),
  em timestamptz not null default now()
);
create index if not exists rv_laudo_datas_em on public.rv_laudo_datas (em desc);
create index if not exists rv_laudo_datas_vistoria on public.rv_laudo_datas (vistoria_id);

-- registro: não se edita nem se apaga
create or replace function public.rv_laudo_datas_imutavel()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'O registro de alteração da data do laudo não pode ser alterado nem apagado.' using errcode = 'P0001';
end $$;
drop trigger if exists rv_laudo_datas_imutavel on public.rv_laudo_datas;
create trigger rv_laudo_datas_imutavel before update or delete on public.rv_laudo_datas
  for each row execute function public.rv_laudo_datas_imutavel();

alter table public.rv_laudo_datas enable row level security;
drop policy if exists rv_laudo_datas_master on public.rv_laudo_datas;
create policy rv_laudo_datas_master on public.rv_laudo_datas for select to authenticated
  using ((select public.rv_eh_master()));
revoke all on public.rv_laudo_datas from anon;
grant select on public.rv_laudo_datas to authenticated;

-- Data em que a vistoria foi feita (início no app; senão a criação do registro).
create or replace function public.rv_data_da_vistoria(p_vistoria uuid)
returns date language sql stable security definer set search_path = '' as $$
  select coalesce(
    (nullif(av.snapshot -> 'vistoria' ->> 'inicio', '')::timestamptz at time zone 'America/Sao_Paulo')::date,
    (av.criado_em at time zone 'America/Sao_Paulo')::date)
  from public.app_vistorias av where av.id = p_vistoria
$$;

-- O administrador da imobiliária pode mudar a data deste laudo? (motivo do "não", para a tela)
create or replace function public.rv_data_laudo_situacao(p_vistoria uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  r record;
begin
  select rv.situacao, rv.data_laudo, rv.liberada_em, rv.imob_id into r
    from public.rv_revisoes rv where rv.vistoria_id = p_vistoria;
  if not found then return jsonb_build_object('pode', false, 'motivo', 'Vistoria sem revisão.'); end if;
  return jsonb_build_object(
    'pode', public.rv_imob_admin_pode_corrigir(p_vistoria)
            and not exists (select 1 from public.rv_assinaturas a where a.vistoria_id = p_vistoria),
    'motivo', case
      when not public.rv_imob_admin_pode_corrigir(p_vistoria) then 'Só o administrador da imobiliária, com o laudo liberado.'
      when exists (select 1 from public.rv_assinaturas a where a.vistoria_id = p_vistoria) then 'O laudo já tem assinatura: a data não muda mais.'
      else null end,
    'data_laudo', r.data_laudo,
    'data_automatica', (r.liberada_em at time zone 'America/Sao_Paulo')::date,
    'data_vistoria', public.rv_data_da_vistoria(p_vistoria),
    'maxima', (now() at time zone 'America/Sao_Paulo')::date + 365);
end $$;

-- Altera (ou, com p_data null, devolve à automática) a data do laudo. Só o administrador da imobiliária da vistoria.
create or replace function public.rv_alterar_data_laudo(p_vistoria uuid, p_data date, p_motivo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r record;
  v_vistoria date;
  v_auto date;
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_futura boolean;
begin
  if not coalesce(public.rv_imob_admin_pode_corrigir(p_vistoria), false) then
    raise exception 'Só o administrador da imobiliária pode alterar a data do laudo (com o laudo liberado).'
      using errcode = '42501';
  end if;
  if exists (select 1 from public.rv_assinaturas a where a.vistoria_id = p_vistoria) then
    raise exception 'O laudo já tem assinatura: a data não pode mais ser alterada.' using errcode = 'P0001';
  end if;
  if length(btrim(coalesce(p_motivo, ''))) < 5 then
    raise exception 'Escreva o motivo da alteração.' using errcode = 'P0001';
  end if;
  select rv.data_laudo, rv.liberada_em, rv.imob_id into r
    from public.rv_revisoes rv where rv.vistoria_id = p_vistoria for update;
  v_vistoria := public.rv_data_da_vistoria(p_vistoria);
  v_auto := (r.liberada_em at time zone 'America/Sao_Paulo')::date;
  if p_data is not null then
    if v_vistoria is not null and p_data < v_vistoria then
      raise exception 'A data do laudo não pode ser anterior à vistoria (%).', to_char(v_vistoria, 'DD/MM/YYYY')
        using errcode = 'P0001';
    end if;
    if p_data > v_hoje + 365 then
      raise exception 'A data do laudo pode ir no máximo até um ano para a frente.' using errcode = 'P0001';
    end if;
  end if;
  if p_data is not distinct from r.data_laudo then
    return jsonb_build_object('ok', true, 'mudou', false);
  end if;
  v_futura := p_data is not null and p_data > v_hoje;
  update public.rv_revisoes set data_laudo = p_data where vistoria_id = p_vistoria;
  insert into public.rv_laudo_datas (vistoria_id, imob_id, data_anterior, data_nova, data_automatica, data_vistoria,
                                     futura, motivo)
  values (p_vistoria, r.imob_id, r.data_laudo, p_data, v_auto, v_vistoria, v_futura, btrim(p_motivo));
  begin
    perform public.rv_laudo_pedir(p_vistoria);   -- o PDF sai de novo com a data nova
  exception when others then
    raise warning 'rv_alterar_data_laudo: %', sqlerrm;
  end;
  return jsonb_build_object('ok', true, 'mudou', true, 'futura', v_futura);
end $$;

-- Relatório do ADM master: todas as alterações, as mais recentes primeiro.
create or replace function public.rv_log_datas_laudo(p_limite integer default 300)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not coalesce(public.rv_eh_master(), false) then
    raise exception 'Só o ADM master vê o registro de datas do laudo.' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(x order by x.em desc) from (
      select l.id, l.vistoria_id, l.em, l.por, l.data_anterior, l.data_nova, l.data_automatica, l.data_vistoria,
             l.futura, l.motivo, rv.codigo_rv, av.endereco, i.nome as imobiliaria,
             (select m.nome from public.portal_membros m where lower(m.email) = lower(l.por) limit 1) as por_nome
        from public.rv_laudo_datas l
        left join public.rv_revisoes rv on rv.vistoria_id = l.vistoria_id
        left join public.app_vistorias av on av.id = l.vistoria_id
        left join public.portal_imobiliarias i on i.id = l.imob_id
       order by l.em desc
       limit greatest(1, least(coalesce(p_limite, 300), 2000))) x), '[]'::jsonb);
end $$;

revoke all on function public.rv_data_da_vistoria(uuid) from public, anon;
revoke all on function public.rv_data_laudo_situacao(uuid) from public, anon;
revoke all on function public.rv_alterar_data_laudo(uuid, date, text) from public, anon;
revoke all on function public.rv_log_datas_laudo(integer) from public, anon;
grant execute on function public.rv_data_laudo_situacao(uuid) to authenticated;
grant execute on function public.rv_alterar_data_laudo(uuid, date, text) to authenticated;
grant execute on function public.rv_log_datas_laudo(integer) to authenticated;
