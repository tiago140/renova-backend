-- Agenda ao vivo (Tiago, 20/12/2026): o cartão da agenda mostra que a vistoria começou e o andamento.
-- Só leitura, só aditivo: uma função nova. Não cria tabela, coluna, gatilho nem política.
--
-- O que devolve, por agendamento do período que já tem vistoria no app (app_vistorias.agenda_id):
--   agenda_id, situacao ('em_andamento' | 'concluida'), iniciada_em (primeira vez que a vistoria chegou do app),
--   atualizada_em (última atividade), total_fotos e fotos_confirmadas (só os números).
--   Para a equipe Renova vem também chegada_em (check-in "Cheguei" do portal de campo) dos agendamentos sem vistoria no app.
-- O que NÃO devolve: snapshot, fotos, nomes de pessoas, endereço. A imobiliária só recebe a hora de início, a situação
-- e a contagem de fotos dos agendamentos dela (mesma regra de rv_imob_agenda / rv_canceladas_periodo).

create or replace function public.rv_agenda_ao_vivo(p_de date, p_ate date, p_imob_id text default null)
returns setof jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_gestor boolean := coalesce(public.app_eh_gestor(), false);
begin
  if not v_gestor then
    perform public.rv_exigir_imob(p_imob_id);
  end if;
  if p_de is null or p_ate is null or p_ate < p_de or p_ate - p_de > 92 then
    raise exception 'Período inválido (máximo de 92 dias).' using errcode = '22023';
  end if;
  return query
    with ag as (
      select a.id from public.portal_agenda a
       where a.dia between p_de and p_ate
         and (v_gestor or public.rv_agenda_da_imob(p_imob_id, a.imob_id, a.empresa))
    ), vi as (
      -- mais de uma vistoria no mesmo agendamento (refeita): vale a de atividade mais recente; o início é o da primeira
      select distinct on (v.agenda_id) v.agenda_id, v.status, v.atualizado_em, v.total_fotos, v.fotos_confirmadas,
             min(v.criado_em) over (partition by v.agenda_id) as iniciada_em
        from public.app_vistorias v join ag on ag.id = v.agenda_id
       order by v.agenda_id, v.atualizado_em desc nulls last
    ), ch as (
      select c.agenda_id, min(c.em) as chegada_em
        from public.portal_checkins c join ag on ag.id = c.agenda_id
       where v_gestor and c.tipo = 'chegada' and not coalesce(c.teste, false)
       group by c.agenda_id
    )
    select jsonb_strip_nulls(jsonb_build_object(
             'agenda_id', ag.id,
             'situacao', case when vi.agenda_id is null then null when vi.status = 'emAndamento' then 'em_andamento' else 'concluida' end,
             'iniciada_em', vi.iniciada_em,
             'atualizada_em', vi.atualizado_em,
             'total_fotos', vi.total_fotos,
             'fotos_confirmadas', vi.fotos_confirmadas,
             'chegada_em', ch.chegada_em))
      from ag
      left join vi on vi.agenda_id = ag.id
      left join ch on ch.agenda_id = ag.id
     where vi.agenda_id is not null or ch.agenda_id is not null;
end $$;
revoke all on function public.rv_agenda_ao_vivo(date, date, text) from public, anon;
grant execute on function public.rv_agenda_ao_vivo(date, date, text) to authenticated;
