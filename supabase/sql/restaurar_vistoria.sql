-- Restaurar uma vistoria apagada pelo "reiniciar agenda" (29/10/2026) + código REVIST sem repetição.
--
-- rv_gerar_codigo_rv: depois de recomeçar a numeração, pula códigos que já existem (agenda ou revisão), para uma
--   vistoria restaurada (ex.: REVIST-2026-00032) nunca ganhar um gêmeo quando a contagem chegar nela.
-- rv_restaurar_vistoria(p_vistoria, p_sufixo): copia de volta, do backup rv_backup.<tabela>_<sufixo>, a vistoria,
--   as fotos registradas, a revisão, o agendamento (com check-ins, atribuições e eventos) e o histórico da IA.
--   Só o que não existe hoje (on conflict do nothing). Gatilhos desligados durante a cópia (sem avisos, sem novo
--   código, sem nova revisão): os dados voltam exatamente como estavam. Uso só pelo SQL (service role).

create or replace function public.rv_gerar_codigo_rv(p_dia date)
returns text language plpgsql security definer set search_path = '' as $$
declare
  c text;
  n integer := 0;
begin
  loop
    c := 'REVIST-' || to_char(coalesce(p_dia, current_date), 'YYYY') || '-' || lpad(nextval('public.rv_codigo_seq')::text, 5, '0');
    exit when not exists (select 1 from public.portal_agenda g where g.codigo_rv = c)
          and not exists (select 1 from public.rv_revisoes r where r.codigo_rv = c);
    n := n + 1;
    if n > 1000 then raise exception 'rv_gerar_codigo_rv: sem código livre'; end if;
  end loop;
  return c;
end $$;

create or replace function public.rv_restaurar_vistoria(p_vistoria uuid, p_sufixo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  ag text;
  t text;
  n bigint;
  res jsonb := '{}'::jsonb;
  filtro text;
  cols text;
begin
  if p_sufixo !~ '^\d{8}_\d{4}$' then raise exception 'Sufixo de backup inválido.'; end if;
  execute format('select count(*), max(agenda_id) from rv_backup.%I where id = $1', 'app_vistorias_' || p_sufixo) into n, ag using p_vistoria;
  if n = 0 then raise exception 'Vistoria não está neste backup.'; end if;
  set local session_replication_role = replica;
  foreach t in array array['portal_agenda', 'app_vistorias', 'app_fotos', 'rv_revisoes', 'portal_checkins',
                           'rv_agenda_atribuicoes', 'rv_agenda_eventos', 'rv_posicoes', 'rv_ia_achados',
                           'rv_ia_execucoes', 'rv_master_acoes', 'rv_laudos_pdf_reservas'] loop
    if to_regclass(format('rv_backup.%I', t || '_' || p_sufixo)) is null then continue; end if;
    filtro := case
      when t = 'portal_agenda' then 'id::text = $2'
      when t = 'app_vistorias' then 'id = $1'
      when t in ('portal_checkins', 'rv_agenda_atribuicoes', 'rv_agenda_eventos') then 'agenda_id::text = $2'
      else 'vistoria_id = $1' end;
    -- colunas da tabela atual que não são calculadas e existem no backup
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into cols
      from pg_attribute a
     where a.attrelid = format('public.%I', t)::regclass and a.attnum > 0 and not a.attisdropped and a.attgenerated = ''
       and exists (select 1 from pg_attribute b where b.attrelid = format('rv_backup.%I', t || '_' || p_sufixo)::regclass
                    and b.attname = a.attname and not b.attisdropped);
    execute format('insert into public.%I (%s) overriding system value select %s from rv_backup.%I where %s on conflict do nothing',
                   t, cols, cols, t || '_' || p_sufixo, filtro) using p_vistoria, ag;
    get diagnostics n = row_count;
    res := res || jsonb_build_object(t, n);
  end loop;
  set local session_replication_role = origin;
  return res;
end $$;
revoke all on function public.rv_restaurar_vistoria(uuid, text) from public, anon, authenticated;

-- 29/10/2026: restaurada a REVIST-2026-00032 (backup 20261028_2016): 1 vistoria, 23 fotos, revisão liberada,
-- agendamento, 73 achados da IA. Os 2 PDFs dela já estavam preservados (rv_laudos_pdf é imutável).
