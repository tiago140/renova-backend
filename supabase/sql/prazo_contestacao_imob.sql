-- Prazo de contestação por imobiliária e por tipo de vistoria (Tiago, 04/11/2026).
--  * No cadastro do cliente: 5, 10 ou 15 dias para entrada, constatação, saída e revistoria (sem escolha = padrão Renova:
--    entrada e constatação 10, saída e revistoria 5).
--  * O link de contestação do laudo vale exatamente esse prazo, contado da liberação; depois sai do ar.
--  * "Dar mais prazo" e "Reabrir link": só Renova ADM (Master ou Administrativo), com motivo; nada é apagado.
--  * Laudo já liberado guarda o prazo com que saiu (rv_links.prazo_dias).
-- Pode rodar mais de uma vez.

alter table public.portal_imobiliarias add column if not exists prazos_contestacao jsonb;
create or replace function public.rv_prazos_validos(p jsonb)
 returns boolean
 language sql
 immutable
 set search_path to ''
as $function$
  select p is null or (jsonb_typeof(p) = 'object' and not exists (
    select 1 from jsonb_each(p) e where e.key not in ('entrada', 'constatacao', 'saida', 'revistoria') or e.value::text not in ('5', '10', '15')))
$function$;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'portal_imob_prazos_contestacao_ok') then
    alter table public.portal_imobiliarias add constraint portal_imob_prazos_contestacao_ok check (public.rv_prazos_validos(prazos_contestacao));
  end if;
end $$;

alter table public.rv_links add column if not exists prazo_dias integer;

-- ---------------------------------------------------------------- o prazo de uma imobiliária para um tipo
create or replace function public.rv_prazo_contestacao(p_imob text, p_tipo text)
 returns integer
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select coalesce(
    (select (i.prazos_contestacao ->> lower(coalesce(p_tipo, '')))::integer from public.portal_imobiliarias i where i.id = p_imob),
    case lower(coalesce(p_tipo, '')) when 'saida' then 5 when 'revistoria' then 5 else 10 end)
$function$;

-- o prazo de uma vistoria do app (imobiliária do agendamento + tipo da vistoria)
create or replace function public.rv_prazo_contestacao_vistoria(p_vistoria uuid)
 returns integer
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select public.rv_prazo_contestacao(public.rv_vistoria_imob(p_vistoria),
    (select v.tipo from public.app_vistorias v where v.id = p_vistoria))
$function$;

-- ---------------------------------------------------------------- na liberação: o link vale o prazo da imobiliária
create or replace function public.rv_links_laudo_tg()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_dias integer;
begin
  if new.situacao in ('liberada', 'em_contestacao', 'encerrada')
     and (tg_op = 'INSERT' or old.situacao is distinct from new.situacao) then
    begin
      perform public.rv_garantir_links_laudo(new.vistoria_id);
      if tg_op = 'INSERT' or old.situacao not in ('liberada', 'em_contestacao', 'encerrada') then
        v_dias := public.rv_prazo_contestacao_vistoria(new.vistoria_id);
        update public.rv_links l set expira_em = now() + make_interval(days => v_dias), prazo_dias = v_dias
         where l.vistoria_id = new.vistoria_id and l.tipo = 'contestacao' and l.do_laudo
           and l.cancelado_em is null
           and not exists (select 1 from public.rv_contestacoes c where c.link_id = l.id and c.enviada_em is not null);
        perform public.rv_laudo_pedir(new.vistoria_id);
        perform public.rv_laudo_enviar(new.vistoria_id);
      end if;
    exception when others then
      raise warning 'rv_links_laudo_tg: %', sqlerrm;
    end;
  end if;
  return null;
end $function$;

-- ---------------------------------------------------------------- quem é Renova ADM
create or replace function public.rv_eh_renova_adm()
 returns boolean
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select coalesce(public.rv_eh_master(), false) or coalesce(public.portal_nivel_em(array['master', 'administrativo']), false)
$function$;

-- ---------------------------------------------------------------- dar mais prazo (sem apagar nada)
create or replace function public.rv_link_prorrogar(p_link uuid, p_dias integer, p_motivo text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare l public.rv_links; v_nova timestamptz; v_eu text := lower(coalesce(public.app_meu_email(), ''));
begin
  if not public.rv_eh_renova_adm() then raise exception 'Só a Renova ADM (Master ou Administrativo) pode dar mais prazo.' using errcode = '42501'; end if;
  if p_dias is null or p_dias not in (5, 10, 15) then raise exception 'O prazo extra é de 5, 10 ou 15 dias.' using errcode = '22023'; end if;
  if length(trim(coalesce(p_motivo, ''))) < 3 then raise exception 'Escreva o motivo.' using errcode = '22023'; end if;
  select * into l from public.rv_links where id = p_link for update;
  if not found then raise exception 'Link não encontrado.' using errcode = 'P0002'; end if;
  if l.cancelado_em is not null then raise exception 'Link cancelado: use Reabrir link.' using errcode = '22023'; end if;
  v_nova := greatest(l.expira_em, now()) + make_interval(days => p_dias);
  if l.do_laudo then
    update public.rv_links set expira_em = v_nova where id = p_link;
  else
    update public.rv_links set expira_em = least(v_nova, now() + interval '30 days'), reaberto_em = now(), reaberto_por = v_eu,
      reaberturas = reaberturas + 1 where id = p_link;
  end if;
  insert into public.rv_master_acoes (email, acao, vistoria_id, detalhe)
    values (v_eu, 'link_prorrogar', l.vistoria_id, jsonb_build_object('link', p_link, 'tipo', l.tipo, 'dias', p_dias, 'antes', l.expira_em, 'motivo', trim(p_motivo)));
  return (select jsonb_build_object('ok', true, 'expira_em', x.expira_em) from public.rv_links x where x.id = p_link);
end $function$;

-- ---------------------------------------------------------------- reabrir (venceu ou foi cancelado / enviado errado)
create or replace function public.rv_link_reabrir(p_link uuid, p_dias integer, p_motivo text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare l public.rv_links; v_eu text := lower(coalesce(public.app_meu_email(), ''));
begin
  if not public.rv_eh_renova_adm() then raise exception 'Só a Renova ADM (Master ou Administrativo) pode reabrir o link.' using errcode = '42501'; end if;
  if p_dias is null or p_dias not in (5, 10, 15) then raise exception 'O prazo é de 5, 10 ou 15 dias.' using errcode = '22023'; end if;
  if length(trim(coalesce(p_motivo, ''))) < 3 then raise exception 'Escreva o motivo.' using errcode = '22023'; end if;
  select * into l from public.rv_links where id = p_link for update;
  if not found then raise exception 'Link não encontrado.' using errcode = 'P0002'; end if;
  update public.rv_links set cancelado_em = null, expira_em = now() + make_interval(days => p_dias),
    reaberto_em = now(), reaberto_por = v_eu, reaberturas = reaberturas + 1 where id = p_link;
  insert into public.rv_master_acoes (email, acao, vistoria_id, detalhe)
    values (v_eu, 'link_reabrir', l.vistoria_id, jsonb_build_object('link', p_link, 'tipo', l.tipo, 'dias', p_dias, 'antes', l.expira_em, 'cancelado_em', l.cancelado_em, 'motivo', trim(p_motivo)));
  return (select jsonb_build_object('ok', true, 'expira_em', x.expira_em) from public.rv_links x where x.id = p_link);
end $function$;

revoke execute on function public.rv_prazo_contestacao(text, text) from public, anon;
revoke execute on function public.rv_prazo_contestacao_vistoria(uuid) from public, anon;
revoke execute on function public.rv_eh_renova_adm() from public, anon;
revoke execute on function public.rv_link_prorrogar(uuid, integer, text) from public, anon;
revoke execute on function public.rv_link_reabrir(uuid, integer, text) from public, anon;
grant execute on function public.rv_prazo_contestacao(text, text) to authenticated, service_role;
grant execute on function public.rv_prazo_contestacao_vistoria(uuid) to authenticated, service_role;
grant execute on function public.rv_eh_renova_adm() to authenticated;
grant execute on function public.rv_link_prorrogar(uuid, integer, text) to authenticated;
grant execute on function public.rv_link_reabrir(uuid, integer, text) to authenticated;
