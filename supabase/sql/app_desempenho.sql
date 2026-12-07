-- Medidor de desempenho do app de campo (iPhone): quanto cada coisa demorou e os tropeços.
-- Só números e nomes técnicos; nada de texto de vistoria. Guarda 30 dias.
create table if not exists public.rv_app_desempenho (
  id bigint generated always as identity primary key,
  recebido_em timestamptz not null default now(),
  em timestamptz not null,
  email text not null,
  aparelho text,
  versao text,
  vistoria_id uuid,
  tipo text not null,
  ms integer,
  extra jsonb
);
create index if not exists rv_app_desempenho_email_em on public.rv_app_desempenho (email, em desc);
create index if not exists rv_app_desempenho_tipo_em on public.rv_app_desempenho (tipo, em desc);
alter table public.rv_app_desempenho enable row level security;
revoke all on public.rv_app_desempenho from anon, authenticated;

create or replace function public.rv_app_desempenho_registrar(p_aparelho text, p_versao text, p_medidas jsonb)
returns integer language plpgsql security definer set search_path to '' as $$
declare v_email text := nullif(public.app_meu_email(), ''); n integer;
begin
  if v_email is null then raise exception 'sem login' using errcode = '42501'; end if;
  if jsonb_typeof(p_medidas) <> 'array' then return 0; end if;
  insert into public.rv_app_desempenho (em, email, aparelho, versao, vistoria_id, tipo, ms, extra)
  select coalesce((m->>'em')::timestamptz, now()), v_email, left(p_aparelho, 80), left(p_versao, 20),
         case when m->>'vistoria' ~ '^[0-9a-f-]{36}$' then (m->>'vistoria')::uuid end,
         left(m->>'tipo', 40), least(greatest((m->>'ms')::numeric, 0), 86400000)::integer,
         case when pg_column_size(m->'extra') < 2000 then nullif(m->'extra', 'null'::jsonb) end
    from (select m from jsonb_array_elements(p_medidas) m limit 200) x
   where coalesce(m->>'tipo', '') <> '';
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.rv_app_desempenho_registrar(text, text, jsonb) from public, anon;
grant execute on function public.rv_app_desempenho_registrar(text, text, jsonb) to authenticated;

select cron.schedule('renova-desempenho-limpar', '17 6 * * *', $$delete from public.rv_app_desempenho where em < now() - interval '30 days'$$);
