-- Só começa a próxima vistoria com a anterior finalizada (22/12/2026). A trava fica no app; aqui ficam o pedido do
-- vistoriador e a liberação, que é de UMA pessoa só: quem está em rv_proxima_vistoria_dono (a linha é incluída na
-- aplicação, fora do repositório). Só aditivo.
create table if not exists public.rv_proxima_vistoria_dono (email text primary key check (email = lower(btrim(email))));
create table if not exists public.rv_proxima_vistoria_liberacoes (
  agenda_id text primary key,
  pedido_por text, pedido_em timestamptz, anterior_id uuid,
  liberado_por text, liberado_em timestamptz, motivo text
);
alter table public.rv_proxima_vistoria_dono enable row level security;
alter table public.rv_proxima_vistoria_liberacoes enable row level security;
revoke all on public.rv_proxima_vistoria_dono, public.rv_proxima_vistoria_liberacoes from public, anon, authenticated;

create or replace function public.rv_proxima_pode_liberar() returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.rv_proxima_vistoria_dono d where d.email = lower(btrim(coalesce(public.app_meu_email(), ''))))
$$;

-- App: o vistoriador da agenda pede para começar sem finalizar a anterior.
create or replace function public.rv_app_proxima_pedir(p_agenda text, p_anterior uuid default null) returns void
language plpgsql security definer set search_path to '' as $$
declare v_eu text := lower(btrim(coalesce(public.app_meu_email(), ''))); g public.portal_agenda; v_ant text;
begin
  if v_eu = '' then raise exception 'Entre de novo.' using errcode = '28000'; end if;
  select * into g from public.portal_agenda where id = p_agenda;
  if g.id is null or lower(btrim(coalesce(g.vist_email, ''))) <> v_eu then
    raise exception 'Esta vistoria não é sua.' using errcode = '42501';
  end if;
  if exists (select 1 from public.rv_proxima_vistoria_liberacoes l
              where l.agenda_id = p_agenda and (l.liberado_em is not null or l.pedido_em > now() - interval '5 minutes')) then
    return; -- já liberada, ou o mesmo pedido repetido
  end if;
  select a.endereco into v_ant from public.app_vistorias a where a.id = p_anterior and lower(a.vistoriador_email) = v_eu;
  insert into public.rv_proxima_vistoria_liberacoes (agenda_id, pedido_por, pedido_em, anterior_id)
  values (p_agenda, v_eu, now(), p_anterior)
  on conflict (agenda_id) do update set pedido_por = excluded.pedido_por, pedido_em = now(), anterior_id = excluded.anterior_id;
  insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
  values (p_agenda, 'proxima_vistoria', 'Vistoriador pediu para começar sem finalizar a anterior' || coalesce(' (' || v_ant || ')', ''), v_eu);
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  select 'g:' || d.email, 'Pedido para começar sem finalizar a anterior · ' || coalesce(g.codigo_rv, g.imovel, ''),
         coalesce(nullif(btrim(g.vist_nome), ''), v_eu) || ' quer começar ' || coalesce(g.imovel, '') ||
         coalesce('. Falta finalizar: ' || v_ant, '') || '. Libere no agendamento.', 'agenda', p_agenda
    from public.rv_proxima_vistoria_dono d;
end $$;

create or replace function public.rv_app_proxima_liberada(p_agenda text) returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.rv_proxima_vistoria_liberacoes l join public.portal_agenda g on g.id = l.agenda_id
                  where l.agenda_id = p_agenda and l.liberado_em is not null
                    and lower(btrim(coalesce(g.vist_email, ''))) = lower(btrim(coalesce(public.app_meu_email(), '-'))))
$$;

-- Painel: nulo para quem não libera (o cartão nem aparece).
create or replace function public.rv_painel_proxima_situacao(p_agenda text) returns jsonb
language sql stable security definer set search_path to '' as $$
  select case when public.rv_proxima_pode_liberar() then (
    select jsonb_build_object('pedido_em', l.pedido_em, 'pedido_por', l.pedido_por, 'liberado_em', l.liberado_em,
                              'anterior', a.endereco, 'anterior_id', l.anterior_id)
      from (select 1) x left join public.rv_proxima_vistoria_liberacoes l on l.agenda_id = p_agenda
      left join public.app_vistorias a on a.id = l.anterior_id) end
$$;

create or replace function public.rv_painel_proxima_liberar(p_agenda text, p_liberar boolean default true, p_motivo text default null) returns void
language plpgsql security definer set search_path to '' as $$
declare v_eu text := lower(btrim(coalesce(public.app_meu_email(), '')));
begin
  if not public.rv_proxima_pode_liberar() then
    raise exception 'Só o Tiago libera começar sem finalizar a anterior.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.portal_agenda where id = p_agenda) then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  insert into public.rv_proxima_vistoria_liberacoes (agenda_id, liberado_por, liberado_em, motivo)
  values (p_agenda, case when p_liberar then v_eu end, case when p_liberar then now() end, nullif(btrim(coalesce(p_motivo, '')), ''))
  on conflict (agenda_id) do update set liberado_por = excluded.liberado_por, liberado_em = excluded.liberado_em, motivo = excluded.motivo;
  insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
  values (p_agenda, 'proxima_vistoria', case when p_liberar then 'Liberada para começar sem finalizar a anterior' else 'Liberação para começar sem finalizar a anterior removida' end, v_eu);
end $$;

revoke all on function public.rv_proxima_pode_liberar(), public.rv_app_proxima_pedir(text, uuid), public.rv_app_proxima_liberada(text),
  public.rv_painel_proxima_situacao(text), public.rv_painel_proxima_liberar(text, boolean, text) from public, anon;
grant execute on function public.rv_app_proxima_pedir(text, uuid), public.rv_app_proxima_liberada(text),
  public.rv_painel_proxima_situacao(text), public.rv_painel_proxima_liberar(text, boolean, text) to authenticated;
