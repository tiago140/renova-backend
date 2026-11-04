-- Reenviar a vistoria do app e corrigir o agendamento dela pelo painel (Tiago, 04/11/2026).
--  1) "Reenviar agora": o painel deixa um pedido; o celular de quem tem a vistoria vê o pedido (a cada minuto com
--     o app aberto) e manda de novo a versão atual dos dados e as fotos que faltam no servidor.
--  2) "Não é deste agendamento": desliga a vistoria do agendamento ou liga a outro. A correção fica guardada e
--     vale mais que o celular: quando o app reenviar, o agendamento certo continua (gatilho em app_vistorias).
-- Pode rodar mais de uma vez.

-- ---------------------------------------------------------------- tabelas
create table if not exists public.rv_reenvio_pedidos (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  pedido_por text,
  pedido_em timestamptz not null default now(),
  visto_em timestamptz,          -- o celular leu o pedido
  feito_em timestamptz,          -- o celular reenviou
  feito_por text,
  resultado jsonb,               -- {fotos_faltando, fotos_reenviadas, dados: true}
  cancelado_em timestamptz
);
create index if not exists rv_reenvio_pedidos_vist on public.rv_reenvio_pedidos (vistoria_id, pedido_em desc);
alter table public.rv_reenvio_pedidos enable row level security;
do $$ begin
  if not exists (select 1 from pg_policy where polname = 'rv_reenvio_gestor_ler' and polrelid = 'public.rv_reenvio_pedidos'::regclass) then
    create policy rv_reenvio_gestor_ler on public.rv_reenvio_pedidos for select to authenticated using ((select public.app_eh_gestor()));
  end if;
end $$;

create table if not exists public.rv_vistoria_agenda_ajuste (
  vistoria_id uuid primary key,
  agenda_id text,                -- null = desligada de qualquer agendamento
  agenda_antes text,
  motivo text,
  por text,
  em timestamptz not null default now()
);
alter table public.rv_vistoria_agenda_ajuste enable row level security;
do $$ begin
  if not exists (select 1 from pg_policy where polname = 'rv_agenda_ajuste_gestor_ler' and polrelid = 'public.rv_vistoria_agenda_ajuste'::regclass) then
    create policy rv_agenda_ajuste_gestor_ler on public.rv_vistoria_agenda_ajuste for select to authenticated using ((select public.app_eh_gestor()));
  end if;
end $$;

-- ---------------------------------------------------------------- a correção do painel vale mais que o celular
create or replace function public.rv_app_vistorias_agenda_fixa()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_aj public.rv_vistoria_agenda_ajuste;
begin
  select * into v_aj from public.rv_vistoria_agenda_ajuste where vistoria_id = new.id;
  if found then new.agenda_id := v_aj.agenda_id; end if;
  return new;
end $function$;
drop trigger if exists rv_app_vistorias_agenda_fixa on public.app_vistorias;
create trigger rv_app_vistorias_agenda_fixa before insert or update on public.app_vistorias
  for each row execute function public.rv_app_vistorias_agenda_fixa();

-- ---------------------------------------------------------------- painel: vistorias do app de um agendamento
create or replace function public.rv_painel_vistorias_do_agendamento(p_agenda text)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to ''
as $function$
begin
  perform public.rv_exigir_gestor();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', v.id, 'tipo', v.tipo, 'status', v.status, 'endereco', v.endereco,
      'vistoriador_email', v.vistoriador_email,
      'vistoriador_nome', (select m.nome from public.portal_membros m where lower(m.email) = lower(v.vistoriador_email) limit 1),
      'total_fotos', v.total_fotos,
      'fotos_no_servidor', (select count(*) from public.app_fotos f where f.vistoria_id = v.id),
      'atualizado_em', v.atualizado_em, 'criado_em', v.criado_em,
      'ajuste', (select to_jsonb(a) - 'vistoria_id' from public.rv_vistoria_agenda_ajuste a where a.vistoria_id = v.id),
      'pedido', (select to_jsonb(p) from public.rv_reenvio_pedidos p where p.vistoria_id = v.id and p.cancelado_em is null order by p.pedido_em desc limit 1),
      'membros', (select coalesce(jsonb_agg(x.membro_email), '[]'::jsonb) from public.app_vistorias_partes x where x.vistoria_id = v.id)
    ) order by v.criado_em)
    from public.app_vistorias v where v.agenda_id = p_agenda), '[]'::jsonb);
end $function$;

-- ---------------------------------------------------------------- painel: pedir o reenvio
create or replace function public.rv_painel_reenvio_pedir(p_vistoria uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_id uuid; v_ag text;
begin
  perform public.rv_exigir_gestor();
  select agenda_id into v_ag from public.app_vistorias where id = p_vistoria;
  if not found then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  -- um pedido aberto por vez: um novo substitui o anterior que ainda não foi feito
  update public.rv_reenvio_pedidos set cancelado_em = now() where vistoria_id = p_vistoria and feito_em is null and cancelado_em is null;
  insert into public.rv_reenvio_pedidos (vistoria_id, pedido_por) values (p_vistoria, public.app_meu_email()) returning id into v_id;
  if v_ag is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por) values (v_ag, 'reenvio', 'Pedido ao celular para reenviar a vistoria', public.app_meu_email());
  end if;
  perform public.rv_master_registrar('reenvio_pedido', p_vistoria, null);
  return (select to_jsonb(p) from public.rv_reenvio_pedidos p where p.id = v_id);
end $function$;

create or replace function public.rv_painel_reenvio_cancelar(p_pedido uuid)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  perform public.rv_exigir_gestor();
  update public.rv_reenvio_pedidos set cancelado_em = now() where id = p_pedido and feito_em is null and cancelado_em is null;
end $function$;

-- ---------------------------------------------------------------- painel: desligar ou ligar a outro agendamento
create or replace function public.rv_painel_vistoria_agenda(p_vistoria uuid, p_agenda text, p_motivo text default null)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_antes text; v_eu text := public.app_meu_email(); v_txt text;
begin
  perform public.rv_exigir_gestor();
  select agenda_id into v_antes from public.app_vistorias where id = p_vistoria;
  if not found then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  p_agenda := nullif(trim(coalesce(p_agenda, '')), '');
  if p_agenda is not null and not exists (select 1 from public.portal_agenda where id = p_agenda) then
    raise exception 'Agendamento não encontrado.' using errcode = 'P0002';
  end if;
  insert into public.rv_vistoria_agenda_ajuste as t (vistoria_id, agenda_id, agenda_antes, motivo, por, em)
    values (p_vistoria, p_agenda, v_antes, nullif(trim(coalesce(p_motivo, '')), ''), v_eu, now())
    on conflict (vistoria_id) do update set agenda_id = excluded.agenda_id, agenda_antes = coalesce(t.agenda_antes, excluded.agenda_antes),
      motivo = excluded.motivo, por = excluded.por, em = excluded.em;
  update public.app_vistorias set agenda_id = p_agenda where id = p_vistoria;  -- o gatilho mantém o valor do ajuste
  v_txt := coalesce(' · ' || nullif(trim(coalesce(p_motivo, '')), ''), '');
  if v_antes is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
      values (v_antes, 'vistoria_desligada', case when p_agenda is null then 'Vistoria do app desligada deste agendamento' else 'Vistoria do app levada para outro agendamento' end || v_txt, v_eu);
  end if;
  if p_agenda is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por) values (p_agenda, 'vistoria_ligada', 'Vistoria do app ligada a este agendamento pelo painel' || v_txt, v_eu);
  end if;
  perform public.rv_master_registrar('vistoria_agenda', p_vistoria, jsonb_build_object('antes', v_antes, 'depois', p_agenda, 'motivo', p_motivo));
end $function$;

-- busca para "ligar a outro agendamento": código RV, imóvel, imobiliária ou bairro (90 dias para trás e para frente)
create or replace function public.rv_painel_agendas_para_ligar(p_busca text)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to ''
as $function$
declare q text := '%' || lower(trim(coalesce(p_busca, ''))) || '%';
begin
  perform public.rv_exigir_gestor();
  if length(trim(coalesce(p_busca, ''))) < 2 then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.dia desc) from (
    select a.id, a.dia, a.inicio, a.tipo, a.empresa, a.imovel, a.bairro, a.codigo_rv, a.vist_email,
      (select count(*) from public.app_vistorias v where v.agenda_id = a.id) as vistorias
    from public.portal_agenda a
    where a.dia between current_date - 90 and current_date + 90
      and (lower(coalesce(a.codigo_rv, '')) like q or lower(coalesce(a.imovel, '')) like q or lower(coalesce(a.empresa, '')) like q or lower(coalesce(a.bairro, '')) like q)
    order by a.dia desc limit 20) x), '[]'::jsonb);
end $function$;

-- ---------------------------------------------------------------- app: pedidos para este celular
-- Vistorias de quem está logado (dono ou membro da equipe). Traz os ids das fotos que o servidor já tem.
create or replace function public.rv_app_reenvios()
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_eu text := lower(coalesce(public.app_meu_email(), ''));
begin
  if v_eu = '' then return '[]'::jsonb; end if;
  update public.rv_reenvio_pedidos p set visto_em = coalesce(p.visto_em, now())
   where p.feito_em is null and p.cancelado_em is null and p.pedido_em > now() - interval '30 days'
     and (exists (select 1 from public.app_vistorias v where v.id = p.vistoria_id and lower(v.vistoriador_email) = v_eu)
       or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = p.vistoria_id and lower(x.membro_email) = v_eu));
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'vistoria_id', p.vistoria_id, 'pedido_em', p.pedido_em,
      'fotos', (select coalesce(jsonb_agg(f.id), '[]'::jsonb) from public.app_fotos f where f.vistoria_id = p.vistoria_id)))
    from public.rv_reenvio_pedidos p
    where p.feito_em is null and p.cancelado_em is null and p.pedido_em > now() - interval '30 days'
      and (exists (select 1 from public.app_vistorias v where v.id = p.vistoria_id and lower(v.vistoriador_email) = v_eu)
        or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = p.vistoria_id and lower(x.membro_email) = v_eu))), '[]'::jsonb);
end $function$;

create or replace function public.rv_app_reenvio_feito(p_pedido uuid, p_resultado jsonb default null)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_eu text := lower(coalesce(public.app_meu_email(), '')); v_vist uuid; v_ag text;
begin
  select p.vistoria_id into v_vist from public.rv_reenvio_pedidos p where p.id = p_pedido;
  if not found then raise exception 'Pedido não encontrado.' using errcode = 'P0002'; end if;
  if not (exists (select 1 from public.app_vistorias v where v.id = v_vist and lower(v.vistoriador_email) = v_eu)
       or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = v_vist and lower(x.membro_email) = v_eu)) then
    raise exception 'Sem acesso a esta vistoria.' using errcode = '42501';
  end if;
  update public.rv_reenvio_pedidos set feito_em = now(), feito_por = v_eu, resultado = p_resultado
   where id = p_pedido and feito_em is null;
  select agenda_id into v_ag from public.app_vistorias where id = v_vist;
  if v_ag is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
      values (v_ag, 'reenvio', 'O celular reenviou a vistoria' || coalesce(' · ' || nullif(p_resultado->>'fotos_reenviadas', '0') || ' foto(s) que faltavam', ''), v_eu);
  end if;
end $function$;

-- ---------------------------------------------------------------- acessos
revoke execute on function public.rv_painel_vistorias_do_agendamento(text) from public, anon;
revoke execute on function public.rv_painel_reenvio_pedir(uuid) from public, anon;
revoke execute on function public.rv_painel_reenvio_cancelar(uuid) from public, anon;
revoke execute on function public.rv_painel_vistoria_agenda(uuid, text, text) from public, anon;
revoke execute on function public.rv_painel_agendas_para_ligar(text) from public, anon;
revoke execute on function public.rv_app_reenvios() from public, anon;
revoke execute on function public.rv_app_reenvio_feito(uuid, jsonb) from public, anon;
revoke execute on function public.rv_app_vistorias_agenda_fixa() from public, anon, authenticated;
grant execute on function public.rv_painel_vistorias_do_agendamento(text) to authenticated;
grant execute on function public.rv_painel_reenvio_pedir(uuid) to authenticated;
grant execute on function public.rv_painel_reenvio_cancelar(uuid) to authenticated;
grant execute on function public.rv_painel_vistoria_agenda(uuid, text, text) to authenticated;
grant execute on function public.rv_painel_agendas_para_ligar(text) to authenticated;
grant execute on function public.rv_app_reenvios() to authenticated;
grant execute on function public.rv_app_reenvio_feito(uuid, jsonb) to authenticated;
