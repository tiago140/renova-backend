-- Agendamento depois que a vistoria subiu do celular (Tiago, 05/11/2026).
--  * Depois que o celular sobe a vistoria (app_vistorias com snapshot ligado ao agendamento), só quem está em
--    rv_agenda_editores (hoje: tiago@renovavistoria.com.br) pode alterar ou apagar o agendamento.
--    Os demais (inclusive outros Masters) recebem: "Esta vistoria já subiu do celular. Só o Tiago pode alterar".
--  * O que o Tiago alterar vai junto para a vistoria que subiu: endereço, imobiliária, tipo e metragem entram
--    no laudo (app_vistorias + snapshot) e na revisão (rv_revisoes). Tudo registrado em rv_master_acoes.
--  * Observação (obs) continua livre para a equipe. Rotinas do servidor (sem usuário) não são travadas.
-- Pode rodar mais de uma vez.

-- 1) Quem pode alterar depois que subiu
create table if not exists public.rv_agenda_editores (
  email     text primary key,
  ativo     boolean not null default true,
  criado_em timestamptz not null default now()
);
alter table public.rv_agenda_editores enable row level security;
revoke all on public.rv_agenda_editores from public, anon, authenticated;
insert into public.rv_agenda_editores (email) values ('tiago@renovavistoria.com.br') on conflict (email) do nothing;

create or replace function public.rv_pode_editar_agenda_subida()
 returns boolean
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select exists (select 1 from public.rv_agenda_editores e
                  where e.ativo and e.email = lower(btrim(coalesce(public.app_meu_email(), ''))))
$function$;

-- 2) O agendamento já tem vistoria que subiu do celular?
create or replace function public.rv_agenda_subiu(p_agenda text)
 returns boolean
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select p_agenda is not null and exists (select 1 from public.app_vistorias v
                                           where v.agenda_id = p_agenda and v.snapshot is not null)
$function$;

-- 3) Para a tela: subiu? posso alterar?
create or replace function public.rv_agenda_edicao(p_agenda text)
 returns jsonb
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select jsonb_build_object('subiu', public.rv_agenda_subiu(p_agenda),
                            'pode', not public.rv_agenda_subiu(p_agenda) or public.rv_pode_editar_agenda_subida())
   where public.app_eh_gestor()
$function$;

-- 4) Trava (antes de alterar ou apagar)
create or replace function public.rv_portal_agenda_trava_subida()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_eu text := lower(btrim(coalesce(public.app_meu_email(), '')));
begin
  if v_eu = '' then return coalesce(new, old); end if; -- rotinas do servidor
  if not public.rv_agenda_subiu(old.id) or public.rv_pode_editar_agenda_subida() then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    raise exception 'Esta vistoria já subiu do celular. Só o Tiago pode apagar o agendamento.' using errcode = '42501';
  end if;
  if (new.dia, new.inicio, new.grupo, new.empresa, new.imob_id, new.imovel, new.imovel_id, new.tipo, new.m2,
      new.mobilia, new.mobiliado, new.planejados, new.locacao_id, new.vist_email, new.bairro, new.cidade, new.acompanhada)
     is distinct from
     (old.dia, old.inicio, old.grupo, old.empresa, old.imob_id, old.imovel, old.imovel_id, old.tipo, old.m2,
      old.mobilia, old.mobiliado, old.planejados, old.locacao_id, old.vist_email, old.bairro, old.cidade, old.acompanhada) then
    raise exception 'Esta vistoria já subiu do celular. Só o Tiago pode alterar o agendamento.' using errcode = '42501';
  end if;
  return new;
end $function$;

drop trigger if exists rv_portal_agenda_trava_subida on public.portal_agenda;
create trigger rv_portal_agenda_trava_subida
  before update or delete on public.portal_agenda
  for each row execute function public.rv_portal_agenda_trava_subida();

-- 5) O que o Tiago alterar vai para a vistoria que subiu (laudo e revisão)
create or replace function public.rv_portal_agenda_propagar_subida()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_tipo text := case upper(coalesce(new.tipo, ''))
                   when 'ENTRADA' then 'entrada' when 'SAIDA' then 'saida'
                   when 'CONSTATACAO' then 'constatacao' when 'REVISTORIA' then 'revistoria' end;
  v record;
begin
  if (new.imovel, new.empresa, new.imob_id, new.imovel_id, new.tipo, new.m2)
     is not distinct from (old.imovel, old.empresa, old.imob_id, old.imovel_id, old.tipo, old.m2) then
    return null;
  end if;
  for v in select x.id, x.tipo, x.endereco from public.app_vistorias x
            where x.agenda_id = new.id and x.snapshot is not null loop
    update public.app_vistorias x set
      endereco = coalesce(new.imovel, x.endereco),
      tipo = coalesce(v_tipo, x.tipo),
      snapshot = jsonb_set(jsonb_set(jsonb_set(jsonb_set(x.snapshot,
                   '{vistoria,endereco}', to_jsonb(coalesce(new.imovel, x.snapshot -> 'vistoria' ->> 'endereco', ''))),
                   '{vistoria,tipo}', to_jsonb(coalesce(v_tipo, x.tipo))),
                   '{vistoria,solicitante}', to_jsonb(coalesce(new.empresa, x.snapshot -> 'vistoria' ->> 'solicitante', ''))),
                   '{vistoria,metragem}', coalesce(to_jsonb(new.m2), x.snapshot -> 'vistoria' -> 'metragem', 'null'::jsonb)),
      atualizado_em = now()
     where x.id = v.id;
    update public.rv_revisoes r set
      imob_id = coalesce(new.imob_id, r.imob_id), imovel_id = coalesce(new.imovel_id, r.imovel_id), atualizado_em = now()
     where r.vistoria_id = v.id;
    insert into public.rv_master_acoes (email, acao, vistoria_id, detalhe)
    values (lower(coalesce(public.app_meu_email(), '')), 'agenda_alterada_apos_subir', v.id, jsonb_build_object(
      'agenda', new.id,
      'antes', jsonb_build_object('imovel', old.imovel, 'empresa', old.empresa, 'imob_id', old.imob_id, 'tipo', old.tipo, 'm2', old.m2),
      'depois', jsonb_build_object('imovel', new.imovel, 'empresa', new.empresa, 'imob_id', new.imob_id, 'tipo', new.tipo, 'm2', new.m2)));
  end loop;
  return null;
end $function$;

drop trigger if exists rv_portal_agenda_propagar_subida on public.portal_agenda;
create trigger rv_portal_agenda_propagar_subida
  after update on public.portal_agenda
  for each row execute function public.rv_portal_agenda_propagar_subida();

revoke execute on function public.rv_pode_editar_agenda_subida() from public, anon;
revoke execute on function public.rv_agenda_subiu(text) from public, anon;
revoke execute on function public.rv_agenda_edicao(text) from public, anon;
grant execute on function public.rv_pode_editar_agenda_subida() to authenticated;
grant execute on function public.rv_agenda_subiu(text) to authenticated;
grant execute on function public.rv_agenda_edicao(text) to authenticated;
