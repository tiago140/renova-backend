-- Registro dos erros que hoje só viravam "warning" no log do banco (e ninguém via):
--   * rv_app_vistorias_revisao (gatilho de app_vistorias que cria a revisão da vistoria);
--   * rv_pos_liberacao (avisa a rescisão do portal quando o laudo é liberado).
-- As duas continuam sem derrubar a operação principal: o erro vai para public.rv_erros_internos e segue.
-- rv_erros_internos: só leitura para gestor (RLS); grava só por rv_erro_registrar (interna, sem acesso de cliente),
-- que também nunca falha. Só metadados técnicos (origem, vistoria, código e mensagem do erro, até 2000 caracteres).
-- Aditivo: tabela e função novas, CREATE OR REPLACE. Aplicado como migração "rv_erros_internos".

create table if not exists public.rv_erros_internos (
  id bigint generated always as identity primary key,
  em timestamptz not null default now(),
  origem text not null,
  vistoria_id uuid,
  mensagem text not null default ''
);
create index if not exists rv_erros_internos_em on public.rv_erros_internos (em desc);
alter table public.rv_erros_internos enable row level security;
revoke all on table public.rv_erros_internos from anon, authenticated;
grant select on table public.rv_erros_internos to authenticated;
do $$ begin
  if not exists (select 1 from pg_policy where polname = 'rv_erros_internos_gestor_ler'
                  and polrelid = 'public.rv_erros_internos'::regclass) then
    create policy rv_erros_internos_gestor_ler on public.rv_erros_internos for select to authenticated
      using (public.app_eh_gestor());
  end if;
end $$;

create or replace function public.rv_erro_registrar(p_origem text, p_vistoria_id uuid, p_mensagem text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into public.rv_erros_internos (origem, vistoria_id, mensagem)
  values (left(coalesce(p_origem, '?'), 100), p_vistoria_id, left(coalesce(p_mensagem, ''), 2000));
exception when others then
  raise warning 'rv_erro_registrar: %', sqlerrm;
end $$;
revoke execute on function public.rv_erro_registrar(text, uuid, text) from public, anon, authenticated;
grant execute on function public.rv_erro_registrar(text, uuid, text) to service_role;

create or replace function public.rv_app_vistorias_revisao()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  begin
    perform public.rv_garantir_revisao(new.id);
  exception when others then
    raise warning 'rv_app_vistorias_revisao: %', sqlerrm;
    perform public.rv_erro_registrar('rv_app_vistorias_revisao', new.id, sqlstate || ': ' || sqlerrm);
  end;
  return null;
end $function$;

create or replace function public.rv_pos_liberacao(p_vistoria_id uuid, p_autor text)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_agenda text;
  v_cod text;
  v_url text;
  rid uuid;
begin
  begin
    select x.agenda_id into v_agenda from public.app_vistorias x where x.id = p_vistoria_id;
    if v_agenda is null then return; end if;
    select coalesce(rv.codigo_rv, (select a.codigo_rv from public.portal_agenda a where a.id = v_agenda))
      into v_cod from public.rv_revisoes rv where rv.vistoria_id = p_vistoria_id;
    v_url := rtrim(public.rv_ajuste_txt('painel_url', 'https://renova-painel.vercel.app'), '/')
             || '/vistorias/' || p_vistoria_id || '/laudo';
    for rid in select pr.id from public.portal_rescisoes pr where pr.agenda_id = v_agenda loop
      update public.portal_rescisoes x set laudo_liberado_em = now(), laudo_url = v_url where x.id = rid;
      insert into public.portal_rescisao_eventos (rescisao_id, tipo, autor_tipo, autor_nome, texto)
      values (rid, 'vistoria', 'renova', coalesce(nullif(p_autor, ''), 'Renova'),
              'Laudo de saída liberado · ' || coalesce(v_cod, 'sem código') || '. A cópia está disponível no painel Renova.');
    end loop;
  exception when others then
    raise warning 'rv_pos_liberacao: %', sqlerrm;
    perform public.rv_erro_registrar('rv_pos_liberacao', p_vistoria_id, sqlstate || ': ' || sqlerrm);
  end;
end $function$;
