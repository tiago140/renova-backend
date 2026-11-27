-- Horário livre na agenda (fora da grade e acima da lotação): Tiago, Luiz (contato@) e Junno (suporte@) — 27/11/2026.
-- Lista em rv_ajustes 'agenda_horario_livre' {"emails": [...]}; rv_pode_agenda_livre() substitui rv_eh_master()
-- em rv_inicio_agendamento e rv_conferir_capacidade (aplicado pela migração agenda_horario_livre_lista).
insert into public.rv_ajustes (chave, valor)
values ('agenda_horario_livre', '{"emails": ["tiago@renovavistoria.com.br", "contato@renovavistoria.com.br", "suporte@renovavistoria.com.br"]}'::jsonb)
on conflict (chave) do update set valor = excluded.valor;

create or replace function public.rv_pode_agenda_livre()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_ajustes a, jsonb_array_elements_text(coalesce(a.valor -> 'emails', '[]'::jsonb)) e
                  where a.chave = 'agenda_horario_livre'
                    and lower(e) = lower(btrim(coalesce(public.app_meu_email(), ''))))
     and public.rv_mfa_ok()
$$;
revoke all on function public.rv_pode_agenda_livre() from public, anon;
grant execute on function public.rv_pode_agenda_livre() to authenticated;
