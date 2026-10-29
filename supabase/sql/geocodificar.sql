-- Geocodificação automática (mapa da Operação): preenche portal_agenda.geo_lat/geo_lng e rv_imoveis.lat/lng.
-- Quem faz o trabalho é a Edge Function `geocodificar` (backend/supabase/functions/geocodificar/index.ts).
-- Doc: painel/OPERACAO.md › "6. Coordenadas automáticas".
--
-- ADITIVO: 2 tabelas novas (rv_geo_cache, rv_geo_estado), funções novas rv_geo_*, 1 job do pg_cron, 1 segredo no
-- Vault + o hash dele em privado.rv_segredos_servico. Não muda tabela nem função do portal antigo.
-- portal_geo_fix (correções de check-in aprovado) só é LIDA: a função `campo` trata qualquer linha de lá como
-- "posição certa", então resultado automático não vai para lá (vai para rv_geo_cache).

-- 1. Cache das consultas ao provedor (Nominatim/OpenStreetMap). Guarda também "não achou" (achou=false),
--    para não perguntar de novo o mesmo endereço (esses expiram em 30 dias, na própria função).
create table if not exists public.rv_geo_cache (
  consulta text primary key,          -- parâmetros normalizados da busca (ex.: "q=rua x 10, centro, sorocaba, sp, brasil")
  achou boolean not null,
  lat double precision,
  lng double precision,
  cidade text,                        -- cidade/município devolvido pelo provedor (para conferir com a agenda)
  uf text,                            -- estado devolvido pelo provedor
  provedor text not null default 'nominatim',
  em timestamptz not null default now()
);
alter table public.rv_geo_cache enable row level security; -- sem políticas: só service role

-- 2. Estado da rotina: trava (uma execução por vez, para respeitar 1 consulta/s) e resultado da última.
create table if not exists public.rv_geo_estado (
  id smallint primary key default 1 check (id = 1),
  ocupado_ate timestamptz,
  ultima_em timestamptz,
  ultima jsonb
);
alter table public.rv_geo_estado enable row level security;
insert into public.rv_geo_estado (id) values (1) on conflict (id) do nothing;

-- 3. Trava / solta (service role)
create or replace function public.rv_geo_travar(p_segundos int)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  update public.rv_geo_estado set ocupado_ate = now() + make_interval(secs => greatest(p_segundos, 10))
   where id = 1 and (ocupado_ate is null or ocupado_ate < now());
  return found;
end $$;

create or replace function public.rv_geo_soltar(p_resultado jsonb)
returns void language sql security definer set search_path = '' as $$
  update public.rv_geo_estado set ocupado_ate = null, ultima_em = now(), ultima = p_resultado where id = 1;
$$;

-- 4. Fila (service role): agendamentos sem coordenada (de 7 dias atrás em diante; hoje e futuros primeiro) e imóveis
--    sem lat. Traz o endereço do imóvel ligado (rv_imoveis) para usar/propagar.
create or replace function public.rv_geo_fila(p_limite int default 80)
returns jsonb language sql stable security definer set search_path = '' as $$
  with h as (select (now() at time zone 'America/Sao_Paulo')::date as hoje)
  select jsonb_build_object(
    'agenda', coalesce((
      select jsonb_agg(to_jsonb(x)) from (
        select a.id, a.dia, a.inicio, a.imovel, a.bairro, a.cidade, a.grupo, a.imovel_id,
               i.lat as im_lat, i.lng as im_lng, i.logradouro as im_logradouro, i.numero as im_numero,
               i.bairro as im_bairro, i.cidade as im_cidade, i.uf as im_uf
          from public.portal_agenda a cross join h
          left join public.rv_imoveis i on i.id = a.imovel_id
         where a.geo_lat is null and coalesce(a.geo_tentado, false) = false and a.dia >= h.hoje - 7
         order by (a.dia < h.hoje), a.dia, a.inicio
         limit greatest(p_limite, 1)) x), '[]'::jsonb),
    'imoveis', coalesce((
      select jsonb_agg(to_jsonb(y)) from (
        select i.id, i.logradouro, i.numero, i.bairro, i.cidade, i.uf, i.cep
          from public.rv_imoveis i
         where i.lat is null and coalesce(i.logradouro, '') <> ''
         order by i.criado_em desc
         limit greatest(p_limite, 1)) y), '[]'::jsonb));
$$;

-- 5. Contagem para o botão do painel (gestor) e para o pg_cron decidir se chama a função.
create or replace function public.rv_geo_contar()
returns jsonb language sql stable security definer set search_path = '' as $$
  with h as (select (now() at time zone 'America/Sao_Paulo')::date as hoje)
  select jsonb_build_object(
    'agenda', (select count(*) from public.portal_agenda a, h
                where a.geo_lat is null and coalesce(a.geo_tentado, false) = false and a.dia >= h.hoje - 7),
    'agenda_sem_achar', (select count(*) from public.portal_agenda a, h
                where a.geo_lat is null and a.geo_tentado and a.dia >= h.hoje - 7),
    'imoveis', (select count(*) from public.rv_imoveis i where i.lat is null and coalesce(i.logradouro, '') <> ''),
    'ocupado', (select coalesce(e.ocupado_ate > now(), false) from public.rv_geo_estado e where e.id = 1),
    'ultima_em', (select e.ultima_em from public.rv_geo_estado e where e.id = 1),
    'ultima', (select e.ultima from public.rv_geo_estado e where e.id = 1));
$$;

create or replace function public.rv_geo_pendentes()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return public.rv_geo_contar();
end $$;

-- 6. Disparo pelo pg_cron: só chama a função quando há fila de imóveis ainda não tentados (sem custo à toa).
--    Autenticação: header x-geo-segredo com o segredo do Vault ('rv_geo_segredo'); a função confere o SHA-256
--    em privado.rv_segredos_servico (nome 'geo') pela rpc rv_segredo_servico_confere (mesmo padrão do laudo).
create or replace function public.rv_geo_disparar()
returns void language plpgsql security definer set search_path = '' as $$
declare c jsonb := public.rv_geo_contar(); s text;
begin
  if (c ->> 'agenda')::int + (c ->> 'imoveis')::int = 0 or (c ->> 'ocupado')::boolean then return; end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_geo_segredo';
  if s is null then return; end if;
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/geocodificar',
    body := jsonb_build_object('origem', 'cron'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-geo-segredo', s),
    timeout_milliseconds := 150000);
end $$;

-- 7. Permissões (APLICADAS à parte via execute_sql):
-- revoke all on public.rv_geo_cache, public.rv_geo_estado from anon, authenticated;
-- revoke all on function public.rv_geo_travar(int), public.rv_geo_soltar(jsonb), public.rv_geo_fila(int),
--   public.rv_geo_contar(), public.rv_geo_disparar() from public, anon, authenticated;
-- grant execute on function public.rv_geo_travar(int), public.rv_geo_soltar(jsonb), public.rv_geo_fila(int),
--   public.rv_geo_contar() to service_role;
-- revoke all on function public.rv_geo_pendentes() from public, anon;
-- grant execute on function public.rv_geo_pendentes() to authenticated, service_role;

-- 8. Segredo (APLICADO à parte; o valor nunca aparece em arquivo nem em log):
-- do $$ declare s text := encode(extensions.gen_random_bytes(32), 'hex'); begin
--   perform vault.create_secret(s, 'rv_geo_segredo', 'pg_cron -> Edge Function geocodificar (header x-geo-segredo)');
--   insert into privado.rv_segredos_servico (nome, hash_sha256) values ('geo', encode(extensions.digest(s, 'sha256'), 'hex'))
--     on conflict (nome) do update set hash_sha256 = excluded.hash_sha256, atualizado_em = now();
-- end $$;

-- 9. Agendamento (APLICADO): a cada 10 minutos
-- select cron.schedule('renova-geocodificar', '*/10 * * * *', $$select public.rv_geo_disparar()$$);
