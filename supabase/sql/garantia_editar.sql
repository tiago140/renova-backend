-- Editar a garantia locatícia de uma vistoria já agendada (pedido do Tiago, 31/10/2026: "permita que eu edite a
-- garantia também, em algum botão"). A garantia mora na agenda (portal_agenda.garantia) e no contrato
-- (rv_locacoes.garantia); o laudo lê da agenda. Só a equipe Renova (gestores e masters) altera; toda mudança fica
-- num registro imutável (quem, quando, de/para) e o PDF do laudo sai de novo quando já estava liberado.
-- Aditivo: uma tabela de registro, uma função. Nenhuma política existente muda.

create table if not exists public.rv_garantia_log (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  agenda_id text,
  garantia_anterior text,
  garantia_nova text,
  por text not null default coalesce(nullif(public.app_meu_email(), ''), 'sistema'),
  em timestamptz not null default now()
);
create index if not exists rv_garantia_log_vistoria on public.rv_garantia_log (vistoria_id, em desc);

create or replace function public.rv_garantia_log_imutavel()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'O registro de alteração da garantia não pode ser alterado nem apagado.' using errcode = 'P0001';
end $$;
drop trigger if exists rv_garantia_log_imutavel on public.rv_garantia_log;
create trigger rv_garantia_log_imutavel before update or delete on public.rv_garantia_log
  for each row execute function public.rv_garantia_log_imutavel();

alter table public.rv_garantia_log enable row level security;
drop policy if exists rv_garantia_log_gestor on public.rv_garantia_log;
create policy rv_garantia_log_gestor on public.rv_garantia_log for select to authenticated
  using ((select public.app_eh_gestor()));
revoke all on public.rv_garantia_log from anon;
grant select on public.rv_garantia_log to authenticated;

-- Garantia atual da vistoria (agenda; senão a locação ligada) — para a tela abrir já com o valor certo.
create or replace function public.rv_garantia_da_vistoria(p_vistoria uuid)
returns text language sql stable security definer set search_path = '' as $$
  select coalesce(a.garantia, l.garantia)
    from public.app_vistorias v
    left join public.portal_agenda a on a.id = v.agenda_id
    left join public.rv_locacoes l on l.id = a.locacao_id
   where v.id = p_vistoria and public.app_eh_gestor()
$$;
revoke all on function public.rv_garantia_da_vistoria(uuid) from public, anon;
grant execute on function public.rv_garantia_da_vistoria(uuid) to authenticated;

-- Altera a garantia (fianca | caucao | fiador | titulo | sem; null = não informada).
create or replace function public.rv_alterar_garantia(p_vistoria uuid, p_garantia text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_nova text := public.rv_garantia_codigo(p_garantia);
  v_agenda text;
  v_loc uuid;
  v_antes text;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova pode alterar a garantia.' using errcode = '42501';
  end if;
  select v.agenda_id into v_agenda from public.app_vistorias v where v.id = p_vistoria;
  if v_agenda is null then
    raise exception 'Esta vistoria não está ligada a um agendamento; a garantia não tem onde ser gravada.'
      using errcode = 'P0001';
  end if;
  select a.garantia, a.locacao_id into v_antes, v_loc from public.portal_agenda a where a.id = v_agenda for update;
  if not found then
    raise exception 'Agendamento não encontrado.' using errcode = 'P0001';
  end if;
  v_antes := coalesce(v_antes, (select l.garantia from public.rv_locacoes l where l.id = v_loc));
  if v_nova is not distinct from v_antes then
    return jsonb_build_object('ok', true, 'mudou', false, 'garantia', v_nova);
  end if;
  update public.portal_agenda set garantia = v_nova, atualizado = now() where id = v_agenda;
  if v_loc is not null then
    update public.rv_locacoes set garantia = v_nova where id = v_loc;   -- a garantia é do contrato
  end if;
  insert into public.rv_garantia_log (vistoria_id, agenda_id, garantia_anterior, garantia_nova)
  values (p_vistoria, v_agenda, v_antes, v_nova);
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
