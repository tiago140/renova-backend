-- Nuvem do app Renova Vistoria: fotos sobem em segundo plano (bucket privado
-- "vistorias") e a vistoria inteira (snapshot) fica no servidor para ser baixada
-- em outro celular (montar a saída a partir da entrada de outro vistoriador).
-- Pode rodar de novo sem problema (idempotente).

-- Quem está logado (e-mail do JWT, minúsculo).
create or replace function public.app_meu_email()
returns text language sql stable set search_path = '' as $$
  select lower(coalesce(auth.jwt() ->> 'email', ''))
$$;

-- Gestor: e-mail da Renova ou cadastrado em public.gestores.
create or replace function public.app_eh_gestor()
returns boolean language sql stable security definer set search_path = '' as $$
  select public.app_meu_email() like '%@renovavistoria.com.br'
      or exists (select 1 from public.gestores g where lower(g.email) = public.app_meu_email())
$$;

-- A mesma conferência de email_vistoriador_ok(), sem o limitador público (que grava): app_pode_baixar() é STABLE e
-- roda em transação só de leitura (PostgREST e Storage); gravando, falhava com "read-only transaction" (HTTP 405)
-- para o vistoriador que baixa a vistoria de um colega (06/12/2026). Quem chama já está logado (e-mail do JWT).
create or replace function public.rv_email_eh_vistoriador(p_email text)
returns boolean language sql stable security definer set search_path = '' as $$
  with e as (select lower(trim(coalesce(p_email, ''))) as v)
  select e.v ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' and e.v not like '%@pendente.local' and (
      e.v like '%@renovavistoria.com.br'
      or exists (select 1 from public.portal_agenda a where lower(trim(a.vist_email)) = e.v)
      or exists (select 1 from public.portal_membros m where lower(trim(m.email)) = e.v and coalesce(m.ativo, true))
      or exists (select 1 from public.gestores g where lower(trim(g.email)) = e.v))
  from e
$$;
revoke all on function public.rv_email_eh_vistoriador(text) from public, anon, authenticated;

-- Vistoriador da Renova (pode buscar a entrada feita por outro vistoriador).
create or replace function public.app_pode_baixar()
returns boolean language sql stable security definer set search_path = '' as $$
  select public.app_eh_gestor()
      or public.rv_email_eh_vistoriador(public.app_meu_email())
      or (public.app_meu_email() like '%@pendente.local'
          and exists (select 1 from auth.users u
                      where lower(u.email) = public.app_meu_email() and u.email_confirmed_at is not null))
$$;

-- Texto sem acento e sem caixa (busca por endereço).
create or replace function public.app_sem_acento(t text)
returns text language sql immutable set search_path = '' as $$
  select translate(lower(coalesce(t, '')),
                   'áàâãäéèêëíìîïóòôõöúùûüçñ', 'aaaaaeeeeiiiiooooouuuucn')
$$;

create table if not exists public.app_vistorias (
  id uuid primary key,
  tipo text not null default 'entrada',
  status text not null default '',
  endereco text not null default '',
  vistoriador_email text not null default public.app_meu_email(),
  agenda_id text,
  entrada_id text,
  snapshot jsonb,
  snapshot_hash text,
  total_fotos integer not null default 0,
  fotos_confirmadas integer not null default 0,
  atualizado_em timestamptz not null default now(),
  criado_em timestamptz not null default now()
);
create index if not exists app_vistorias_email on public.app_vistorias (vistoriador_email);
create index if not exists app_vistorias_tipo on public.app_vistorias (tipo, atualizado_em desc);

create table if not exists public.app_fotos (
  id uuid primary key,
  vistoria_id uuid not null,
  item_id text,
  storage_path text not null,
  sha256 text not null,
  bytes bigint not null,
  midia text not null default 'foto',
  marcacao text,
  origem text,
  capturada_em timestamptz,
  confirmada boolean not null default false,
  confirmada_em timestamptz,
  vistoriador_email text not null default public.app_meu_email(),
  criado_em timestamptz not null default now()
);
create index if not exists app_fotos_vistoria on public.app_fotos (vistoria_id);
create index if not exists app_fotos_email on public.app_fotos (vistoriador_email);

alter table public.app_vistorias enable row level security;
alter table public.app_fotos enable row level security;

drop policy if exists app_vistorias_ler on public.app_vistorias;
create policy app_vistorias_ler on public.app_vistorias for select to authenticated
  using (vistoriador_email = (select public.app_meu_email()) or (select public.app_eh_gestor()));
drop policy if exists app_vistorias_inserir on public.app_vistorias;
create policy app_vistorias_inserir on public.app_vistorias for insert to authenticated
  with check (vistoriador_email = (select public.app_meu_email()));
drop policy if exists app_vistorias_alterar on public.app_vistorias;
create policy app_vistorias_alterar on public.app_vistorias for update to authenticated
  using (vistoriador_email = (select public.app_meu_email()))
  with check (vistoriador_email = (select public.app_meu_email()));

drop policy if exists app_fotos_ler on public.app_fotos;
create policy app_fotos_ler on public.app_fotos for select to authenticated
  using (vistoriador_email = (select public.app_meu_email()) or (select public.app_eh_gestor()));
drop policy if exists app_fotos_inserir on public.app_fotos;
create policy app_fotos_inserir on public.app_fotos for insert to authenticated
  with check (vistoriador_email = (select public.app_meu_email()));
drop policy if exists app_fotos_alterar on public.app_fotos;
create policy app_fotos_alterar on public.app_fotos for update to authenticated
  using (vistoriador_email = (select public.app_meu_email()))
  with check (vistoriador_email = (select public.app_meu_email()));

-- Contagem de fotos confirmadas na vistoria (para o painel e o selo "Na nuvem").
create or replace function public.app_contar_fotos()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.app_vistorias v
     set fotos_confirmadas = (select count(*) from public.app_fotos f
                              where f.vistoria_id = v.id and f.confirmada)
   where v.id = new.vistoria_id;
  return null;
end $$;
drop trigger if exists app_fotos_contar on public.app_fotos;
create trigger app_fotos_contar after insert or update of confirmada on public.app_fotos
  for each row execute function public.app_contar_fotos();

-- Vistoria que chega depois das fotos já nasce com a contagem certa.
create or replace function public.app_contar_ao_criar()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  new.fotos_confirmadas := (select count(*) from public.app_fotos f
                            where f.vistoria_id = new.id and f.confirmada);
  return new;
end $$;
drop trigger if exists app_vistorias_contar on public.app_vistorias;
create trigger app_vistorias_contar before insert on public.app_vistorias
  for each row execute function public.app_contar_ao_criar();
revoke all on function public.app_contar_ao_criar() from public, anon, authenticated;

-- Pasta {vistoria_id}/ do Storage: só o dono da vistoria grava nela.
create or replace function public.app_pode_gravar_pasta(p_pasta text)
returns boolean language sql stable security definer set search_path = '' as $$
  select not exists (select 1 from public.app_vistorias v
                     where v.id::text = p_pasta and v.vistoriador_email <> public.app_meu_email())
     and not exists (select 1 from public.app_fotos f
                     where f.vistoria_id::text = p_pasta and f.vistoriador_email <> public.app_meu_email())
$$;

-- Ler a pasta: dono, gestor, ou vistoriador baixando uma entrada/constatação.
create or replace function public.app_pode_ler_pasta(p_pasta text)
returns boolean language sql stable security definer set search_path = '' as $$
  select public.app_eh_gestor()
      or exists (select 1 from public.app_vistorias v where v.id::text = p_pasta
                 and (v.vistoriador_email = public.app_meu_email()
                      or (v.tipo in ('entrada', 'constatacao') and public.app_pode_baixar())))
      or exists (select 1 from public.app_fotos f where f.vistoria_id::text = p_pasta
                 and f.vistoriador_email = public.app_meu_email())
$$;

insert into storage.buckets (id, name, public, allowed_mime_types)
values ('vistorias', 'vistorias', false, array['image/jpeg', 'video/mp4'])
on conflict (id) do update set public = false, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists app_vistorias_storage_ler on storage.objects;
create policy app_vistorias_storage_ler on storage.objects for select to authenticated
  using (bucket_id = 'vistorias'
         and (owner_id = (select auth.uid())::text or public.app_pode_ler_pasta((storage.foldername(name))[1])));
drop policy if exists app_vistorias_storage_inserir on storage.objects;
create policy app_vistorias_storage_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'vistorias' and public.app_pode_gravar_pasta((storage.foldername(name))[1]));
drop policy if exists app_vistorias_storage_alterar on storage.objects;
create policy app_vistorias_storage_alterar on storage.objects for update to authenticated
  using (bucket_id = 'vistorias' and owner_id = (select auth.uid())::text)
  with check (bucket_id = 'vistorias' and public.app_pode_gravar_pasta((storage.foldername(name))[1]));

-- Busca de entradas/constatações por endereço (para montar a saída em outro celular).
create or replace function public.app_buscar_entradas(busca text)
returns table (id uuid, endereco text, data timestamptz, vistoriador text, ambientes integer)
language sql stable security definer set search_path = '' as $$
  select v.id, v.endereco,
         coalesce(nullif(v.snapshot -> 'vistoria' ->> 'inicio', '')::timestamptz,
                  nullif(v.snapshot -> 'vistoria' ->> 'agendada_para', '')::timestamptz,
                  v.criado_em) as data,
         coalesce(nullif(v.snapshot -> 'vistoria' ->> 'vistoriador', ''), v.vistoriador_email) as vistoriador,
         coalesce(jsonb_array_length(case when jsonb_typeof(v.snapshot -> 'ambientes') = 'array'
                                          then v.snapshot -> 'ambientes' end), 0) as ambientes
    from public.app_vistorias v
   where public.app_pode_baixar()
     and v.tipo in ('entrada', 'constatacao')
     and v.snapshot is not null
     and public.app_sem_acento(v.endereco) like '%' || public.app_sem_acento(trim(coalesce(busca, ''))) || '%'
   order by data desc
   limit 50
$$;

-- Snapshot completo de uma vistoria (dono, gestor ou entrada/constatação para vistoriador).
create or replace function public.app_baixar_vistoria(p_id uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select v.snapshot from public.app_vistorias v
   where v.id = p_id
     and (v.vistoriador_email = public.app_meu_email()
          or public.app_eh_gestor()
          or (v.tipo in ('entrada', 'constatacao') and public.app_pode_baixar()))
$$;

revoke all on function public.app_buscar_entradas(text) from public, anon;
revoke all on function public.app_baixar_vistoria(uuid) from public, anon;
grant execute on function public.app_buscar_entradas(text) to authenticated;
grant execute on function public.app_baixar_vistoria(uuid) to authenticated;
revoke all on function public.app_pode_gravar_pasta(text) from public, anon;
revoke all on function public.app_pode_ler_pasta(text) from public, anon;
grant execute on function public.app_pode_gravar_pasta(text) to authenticated;
grant execute on function public.app_pode_ler_pasta(text) to authenticated;
revoke all on function public.app_contar_fotos() from public, anon, authenticated;
revoke all on function public.app_pode_baixar() from public, anon;
revoke all on function public.app_eh_gestor() from public, anon;
grant execute on function public.app_pode_baixar() to authenticated;
grant execute on function public.app_eh_gestor() to authenticated;
grant select, insert, update on public.app_vistorias, public.app_fotos to authenticated;
revoke all on public.app_vistorias, public.app_fotos from anon;
