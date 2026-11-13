-- Laudo de Contestação (Tiago 13/11/2026): PDF no formato do laudo de entrada, só com os itens contestados e as
-- respostas da Renova. Gerado quando a contestação está respondida; a equipe confere a prévia e clica em
-- "Confirmar e salvar". O confirmado fica junto da vistoria (bucket "laudos", {vistoria}/contestacao/vN.pdf) e entra
-- sozinho no documento "Contestação" da rescisão do contrato (função rescisao, ação anexar_contestacao).
-- Aditivo: uma tabela e três funções novas.
create table if not exists public.rv_contestacao_laudos (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null references public.app_vistorias(id) on delete cascade,
  versao int not null check (versao > 0),
  caminho text not null,
  bytes bigint not null check (bytes > 0),
  contestacoes uuid[] not null default '{}',
  itens int not null default 0,
  gerado_em timestamptz not null default now(),
  gerado_por text,
  confirmado_em timestamptz,          -- null = prévia (só a equipe Renova vê)
  confirmado_por text,
  unique (vistoria_id, versao)
);
create index if not exists rv_contestacao_laudos_vist on public.rv_contestacao_laudos (vistoria_id, confirmado_em desc);
alter table public.rv_contestacao_laudos enable row level security;
revoke all on public.rv_contestacao_laudos from anon, authenticated;

-- O que existe para a vistoria: {salvo: o último confirmado | null, previa: prévia mais nova que o salvo (só gestor) | null}.
create or replace function public.rv_contestacao_laudo_situacao(p_vistoria uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_gestor boolean := coalesce(public.app_eh_gestor(), false);
  v_salvo jsonb;
  v_previa jsonb;
begin
  if not v_gestor and p_vistoria not in (select public.rv_vistorias_liberadas_minhas()) then
    return jsonb_build_object('salvo', null, 'previa', null);
  end if;
  select jsonb_build_object('id', l.id, 'versao', l.versao, 'itens', l.itens, 'gerado_em', l.gerado_em,
                            'confirmado_em', l.confirmado_em, 'confirmado_por', case when v_gestor then l.confirmado_por end)
    into v_salvo
    from public.rv_contestacao_laudos l
   where l.vistoria_id = p_vistoria and l.confirmado_em is not null
   order by l.versao desc limit 1;
  if v_gestor then
    select jsonb_build_object('id', l.id, 'versao', l.versao, 'itens', l.itens, 'gerado_em', l.gerado_em)
      into v_previa
      from public.rv_contestacao_laudos l
     where l.vistoria_id = p_vistoria and l.confirmado_em is null
       and l.versao > coalesce((v_salvo ->> 'versao')::int, 0)
     order by l.versao desc limit 1;
  end if;
  return jsonb_build_object('salvo', v_salvo, 'previa', v_previa);
end $$;
revoke all on function public.rv_contestacao_laudo_situacao(uuid) from public, anon;
grant execute on function public.rv_contestacao_laudo_situacao(uuid) to authenticated;

-- "Confirmar e salvar": a prévia vira o laudo de contestação da vistoria.
create or replace function public.rv_contestacao_laudo_confirmar(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v record;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova confirma o laudo de contestação.' using errcode = '42501';
  end if;
  select l.* into v from public.rv_contestacao_laudos l where l.id = p_id for update;
  if not found then raise exception 'Prévia não encontrada. Gere o laudo de contestação de novo.' using errcode = 'P0002'; end if;
  if v.confirmado_em is null then
    update public.rv_contestacao_laudos
       set confirmado_em = now(), confirmado_por = public.app_meu_email() where id = p_id;
  end if;
  return jsonb_build_object('ok', true, 'id', v.id, 'versao', v.versao, 'vistoria_id', v.vistoria_id);
end $$;
revoke all on function public.rv_contestacao_laudo_confirmar(uuid) from public, anon;
grant execute on function public.rv_contestacao_laudo_confirmar(uuid) to authenticated;

-- Rescisão → laudos de contestação confirmados das vistorias do mesmo contrato (para a função rescisao anexar no
-- documento "Contestação"): a saída da rescisão, a entrada dela (app_vistorias.entrada_id, ou o agendamento de
-- entrada do mesmo contrato em portal_agenda.locacao_id) e as revistorias dessa saída. O último confirmado de cada
-- vistoria. Só o servidor chama.
create or replace function public.rv_contestacao_laudos_da_rescisao(p_rescisao uuid)
returns table (laudo_id uuid, vistoria_id uuid, tipo text, versao int, caminho text, bytes bigint)
language sql stable security definer set search_path = '' as $$
  with resc as (
    select r.id, r.agenda_id from public.portal_rescisoes r where r.id = p_rescisao and r.agenda_id is not null
  ), saidas as (
    select s.id::text as vid, s.entrada_id::text as entrada   -- entrada_id é texto no app
      from resc join public.app_vistorias s on s.agenda_id = resc.agenda_id
  ), alvo as (
    select vid from saidas
    union
    select entrada from saidas where entrada is not null
    union
    select e.id::text
      from resc
      join public.portal_agenda sa on sa.id = resc.agenda_id and sa.locacao_id is not null
      join public.portal_agenda ea on ea.locacao_id = sa.locacao_id and ea.id <> sa.id
      join public.app_vistorias e on e.agenda_id = ea.id and lower(e.tipo) = 'entrada'
    union
    select rv.id::text
      from saidas join public.app_vistorias rv on rv.entrada_id::text = saidas.vid and lower(rv.tipo) = 'revistoria'
  )
  select distinct on (l.vistoria_id) l.id, l.vistoria_id, lower(v.tipo), l.versao, l.caminho, l.bytes
    from alvo x
    join public.rv_contestacao_laudos l on l.vistoria_id::text = x.vid
    join public.app_vistorias v on v.id = l.vistoria_id
   where l.confirmado_em is not null
   order by l.vistoria_id, l.versao desc
$$;
revoke all on function public.rv_contestacao_laudos_da_rescisao(uuid) from public, anon, authenticated;
grant execute on function public.rv_contestacao_laudos_da_rescisao(uuid) to service_role;
