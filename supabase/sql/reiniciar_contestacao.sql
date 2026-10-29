-- Reiniciar a contestação de um link (28/10/2026). Só o ADM master. Pode repetir quantas vezes precisar.
--
-- rv_reiniciar_contestacao(p_link, p_dias, p_motivo)
--   - guarda em rv_contestacao_reinicios uma cópia do que havia (contestação, apontamentos, validade do link);
--   - limpa: os apontamentos saem de vista (substituido_em, ficam no histórico), a contestação volta a "aberta"
--     sem nome e sem data de envio, e o contador de fotos do link zera (os arquivos no Storage ficam guardados);
--   - reabre o MESMO link (o QR/link impresso no laudo continua valendo) com p_dias de prazo (1 a 30);
--   - vistoria encerrada volta para "em contestação"; em contestação sem nada pendente volta para "liberada"
--     sem disparar de novo o aviso de vistoria liberada.
--   Evidências (rv_link_acessos, rv_assinaturas, rv_laudos_pdf) não são tocadas.
--
-- rv_links: a validade continua limitada a 10 dias na criação; link reiniciado pelo master pode valer até
--   30 dias contados do reinício (colunas reaberto_em/reaberto_por/reaberturas).

alter table public.rv_links
  add column if not exists reaberto_em timestamptz,
  add column if not exists reaberto_por text,
  add column if not exists reaberturas integer not null default 0;

do $$
declare c text;
begin
  for c in select conname from pg_constraint
            where conrelid = 'public.rv_links'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) like '%10 days%' loop
    execute format('alter table public.rv_links drop constraint %I', c);
  end loop;
end $$;
alter table public.rv_links add constraint rv_links_validade check (
  expira_em > criado_em and (
    expira_em <= criado_em + interval '10 days'
    or (reaberto_em is not null and expira_em <= reaberto_em + interval '30 days')));

create table if not exists public.rv_contestacao_reinicios (
  id bigint generated always as identity primary key,
  em timestamptz not null default now(),
  por text not null,
  link_id uuid not null,
  vistoria_id uuid not null,
  contestacao_id uuid,
  motivo text,
  dias integer not null,
  antes jsonb not null
);
alter table public.rv_contestacao_reinicios enable row level security;
revoke all on public.rv_contestacao_reinicios from anon, authenticated;
grant select on public.rv_contestacao_reinicios to authenticated;
drop policy if exists rv_contestacao_reinicios_master on public.rv_contestacao_reinicios;
create policy rv_contestacao_reinicios_master on public.rv_contestacao_reinicios
  for select to authenticated using (coalesce(public.rv_eh_master(), false));

-- aviso "vistoria liberada": não repete quando a volta para liberada vem de um reinício de contestação
create or replace function public.rv_avisos_tg_revisao()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao <> 'liberada' or old.situacao = 'liberada' then return null; end if;
  if coalesce(current_setting('rv.sem_aviso_liberada', true), '') = '1' then return null; end if;
  perform public.rv_avisar_evento('liberada', new.vistoria_id, new.imob_id);
  return null;
end $$;

create or replace function public.rv_reiniciar_contestacao(p_link uuid, p_dias integer default 10, p_motivo text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  l public.rv_links;
  c public.rv_contestacoes;
  v_sit text;
  v_nova text;
  n_ap integer := 0;
  antes jsonb;
  v_expira timestamptz;
begin
  if me = '' or not coalesce(public.rv_eh_master(), false) then
    raise exception 'Só o ADM master pode reiniciar uma contestação.' using errcode = '42501';
  end if;
  if p_dias is null or p_dias < 1 or p_dias > 30 then
    raise exception 'O novo prazo vai de 1 a 30 dias.' using errcode = '22023';
  end if;
  select x.* into l from public.rv_links x where x.id = p_link for update;
  if not found or l.tipo <> 'contestacao' then
    raise exception 'Link de contestação não encontrado.' using errcode = 'P0002';
  end if;
  select r.situacao into v_sit from public.rv_revisoes r where r.vistoria_id = l.vistoria_id for update;
  if v_sit is null or v_sit = 'em_revisao' then
    raise exception 'A vistoria precisa estar liberada para reabrir a contestação.' using errcode = 'P0001';
  end if;
  select x.* into c from public.rv_contestacoes x where x.link_id = l.id for update;

  antes := jsonb_build_object(
    'link', jsonb_build_object('expira_em', l.expira_em, 'cancelado_em', l.cancelado_em, 'reaberturas', l.reaberturas),
    'situacao_revisao', v_sit,
    'contestacao', case when c.id is null then null else to_jsonb(c) end,
    'apontamentos', coalesce((select jsonb_agg(to_jsonb(a) order by a.criado_em) from public.rv_apontamentos a
                               where a.contestacao_id = c.id and a.substituido_em is null), '[]'::jsonb),
    'fotos_preparadas', (select count(*) from public.rv_publico_uploads u where u.link_id = l.id));

  if c.id is not null then
    update public.rv_apontamentos a set substituido_em = now()
     where a.contestacao_id = c.id and a.substituido_em is null;
    get diagnostics n_ap = row_count;
    update public.rv_contestacoes x set situacao = 'aberta', nome = '', enviada_em = null where x.id = c.id;
  end if;
  delete from public.rv_publico_uploads u where u.link_id = l.id;

  v_expira := now() + make_interval(days => p_dias);
  update public.rv_links x
     set cancelado_em = null, reaberto_em = now(), reaberto_por = me, reaberturas = x.reaberturas + 1, expira_em = v_expira
   where x.id = l.id;

  if v_sit = 'encerrada' then
    v_nova := 'em_contestacao';
  elsif v_sit = 'em_contestacao' and not exists (
      select 1 from public.rv_contestacoes x
       where x.vistoria_id = l.vistoria_id and x.situacao = 'aberta' and x.enviada_em is not null) then
    v_nova := 'liberada';
  end if;
  if v_nova is not null then
    perform set_config('rv.sem_aviso_liberada', '1', true);
    update public.rv_revisoes r set situacao = v_nova, atualizado_em = now() where r.vistoria_id = l.vistoria_id;
    perform set_config('rv.sem_aviso_liberada', '', true);
  end if;

  insert into public.rv_contestacao_reinicios (por, link_id, vistoria_id, contestacao_id, motivo, dias, antes)
  values (me, l.id, l.vistoria_id, c.id, nullif(left(btrim(coalesce(p_motivo, '')), 500), ''), p_dias, antes);

  return jsonb_build_object('ok', true, 'expira_em', v_expira, 'apontamentos_limpos', n_ap,
    'situacao_revisao', coalesce(v_nova, v_sit), 'reinicios', l.reaberturas + 1);
end $$;
revoke all on function public.rv_reiniciar_contestacao(uuid, integer, text) from public, anon;
grant execute on function public.rv_reiniciar_contestacao(uuid, integer, text) to authenticated;
