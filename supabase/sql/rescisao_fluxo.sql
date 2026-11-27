-- Rescisão mais fluida (Tiago, 26/11/2026): as etapas da vistoria de saída se concluem sozinhas.
--   * agendamento: quando a rescisão ganha o agendamento (agenda_id);
--   * vistoria: quando o laudo da vistoria de saída ligada à rescisão é liberado.

create or replace function public.rv_resc_etapa_feita(p_etapas jsonb, p_etapa text)
returns jsonb language sql stable set search_path = '' as $$
  select case when coalesce(p_etapas -> p_etapa ->> 'feito_em', '') <> '' then coalesce(p_etapas, '{}'::jsonb)
              else jsonb_set(coalesce(p_etapas, '{}'::jsonb), array[p_etapa], jsonb_build_object('feito_em', now(), 'por', 'sistema')) end
$$;

create or replace function public.rv_resc_agendou_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.agenda_id is not null and new.agenda_id is distinct from old.agenda_id then
    new.etapas := public.rv_resc_etapa_feita(new.etapas, 'agendamento');
  end if;
  return new;
end $$;
revoke all on function public.rv_resc_agendou_tg() from public, anon, authenticated;
drop trigger if exists rv_resc_agendou on public.portal_rescisoes;
create trigger rv_resc_agendou before update of agenda_id on public.portal_rescisoes
  for each row execute function public.rv_resc_agendou_tg();

create or replace function public.rv_resc_laudo_liberado_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao = 'liberada' and new.situacao is distinct from old.situacao then
    update public.portal_rescisoes r
       set etapas = public.rv_resc_etapa_feita(public.rv_resc_etapa_feita(r.etapas, 'agendamento'), 'vistoria')
     where r.status = 'ativa'
       and r.agenda_id::text = (select v.agenda_id::text from public.app_vistorias v where v.id = new.vistoria_id and v.tipo = 'saida')
       and coalesce(r.etapas -> 'vistoria' ->> 'feito_em', '') = '';
  end if;
  return new;
end $$;
revoke all on function public.rv_resc_laudo_liberado_tg() from public, anon, authenticated;
drop trigger if exists rv_resc_laudo_liberado on public.rv_revisoes;
create trigger rv_resc_laudo_liberado after update of situacao on public.rv_revisoes
  for each row execute function public.rv_resc_laudo_liberado_tg();

-- as que já têm agendamento: marca o "agendamento" como feito (o passo saiu da tela)
update public.portal_rescisoes set etapas = public.rv_resc_etapa_feita(etapas, 'agendamento')
 where agenda_id is not null and coalesce(etapas -> 'agendamento' ->> 'feito_em', '') = '';
