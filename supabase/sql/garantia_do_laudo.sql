-- Garantia locatícia em vistoria SEM agendamento (Tiago 13/11/2026: "Agendamento não encontrado." ao salvar a
-- garantia de um laudo cujo agendamento foi apagado da agenda). A garantia continua morando na agenda e no contrato
-- quando eles existem; quando a vistoria não tem agendamento, ou ele não existe mais, ela é gravada no próprio laudo
-- (rv_revisoes.garantia) e o PDF lê de lá (painel-laudo-dados). Aditivo: uma coluna; as duas funções são regravadas
-- com o mesmo contrato de garantia_editar.sql.
alter table public.rv_revisoes add column if not exists garantia text;
comment on column public.rv_revisoes.garantia is
  'Garantia locatícia gravada no laudo, usada quando a vistoria não tem agendamento (ou ele foi apagado).';

create or replace function public.rv_garantia_da_vistoria(p_vistoria uuid)
returns text language sql stable security definer set search_path = '' as $$
  select coalesce(a.garantia, l.garantia, r.garantia)
    from public.app_vistorias v
    left join public.portal_agenda a on a.id = v.agenda_id
    left join public.rv_locacoes l on l.id = a.locacao_id
    left join public.rv_revisoes r on r.vistoria_id = v.id
   where v.id = p_vistoria and public.app_eh_gestor()
$$;
revoke all on function public.rv_garantia_da_vistoria(uuid) from public, anon;
grant execute on function public.rv_garantia_da_vistoria(uuid) to authenticated;

create or replace function public.rv_alterar_garantia(p_vistoria uuid, p_garantia text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_nova text := public.rv_garantia_codigo(p_garantia);
  v_agenda text;
  v_loc uuid;
  v_antes text;
  v_tem_agenda boolean := false;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova pode alterar a garantia.' using errcode = '42501';
  end if;
  select v.agenda_id into v_agenda from public.app_vistorias v where v.id = p_vistoria;
  if not found then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0001';
  end if;
  if v_agenda is not null then
    select a.garantia, a.locacao_id into v_antes, v_loc from public.portal_agenda a where a.id = v_agenda for update;
    v_tem_agenda := found;
  end if;

  if v_tem_agenda then
    v_antes := coalesce(v_antes, (select l.garantia from public.rv_locacoes l where l.id = v_loc));
    if v_nova is not distinct from v_antes then
      return jsonb_build_object('ok', true, 'mudou', false, 'garantia', v_nova);
    end if;
    update public.portal_agenda set garantia = v_nova, atualizado = now() where id = v_agenda;
    if v_loc is not null then
      update public.rv_locacoes set garantia = v_nova where id = v_loc;   -- a garantia é do contrato
    end if;
  else
    -- sem agendamento (ou apagado): a garantia fica no próprio laudo
    select r.garantia into v_antes from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
    if not found then
      raise exception 'Esta vistoria ainda não tem revisão; conclua a vistoria no app antes de gravar a garantia.'
        using errcode = 'P0001';
    end if;
    if v_nova is not distinct from v_antes then
      return jsonb_build_object('ok', true, 'mudou', false, 'garantia', v_nova);
    end if;
    update public.rv_revisoes set garantia = v_nova where vistoria_id = p_vistoria;
  end if;

  insert into public.rv_garantia_log (vistoria_id, agenda_id, garantia_anterior, garantia_nova)
  values (p_vistoria, case when v_tem_agenda then v_agenda end, v_antes, v_nova);
  if exists (select 1 from public.rv_revisoes r where r.vistoria_id = p_vistoria
              and r.situacao in ('liberada', 'em_contestacao', 'encerrada')) then
    begin
      perform public.rv_laudo_pedir(p_vistoria);   -- o PDF sai de novo com a garantia nova
    exception when others then
      raise warning 'rv_alterar_garantia: %', sqlerrm;
    end;
  end if;
  return jsonb_build_object('ok', true, 'mudou', true, 'garantia', v_nova);
end $$;
revoke all on function public.rv_alterar_garantia(uuid, text) from public, anon;
grant execute on function public.rv_alterar_garantia(uuid, text) to authenticated;
