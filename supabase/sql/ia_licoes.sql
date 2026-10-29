-- Lições da NOVA: quando o gestor marca um achado da IA como "Não é problema" e pede para ensinar,
-- o caso fica aqui. A painel-ia lê as lições ativas do mesmo tipo de item e manda junto na revisão,
-- para não apontar de novo a mesma coisa em situação parecida. Desligar = ativa false (nada é apagado).
-- Só cria; pode rodar de novo sem efeito.

create table if not exists public.rv_ia_licoes (
  id uuid primary key default gen_random_uuid(),
  criado_em timestamptz not null default now(),
  por text not null default public.app_meu_email(),
  achado_id uuid references public.rv_ia_achados (id) on delete set null,
  escopo text not null default 'item' check (escopo in ('item', 'geral')),
  tipo text not null,
  item_nome text,
  achado text not null check (char_length(achado) between 3 and 2000),
  trecho text check (char_length(trecho) <= 1500),
  motivo text not null check (char_length(btrim(motivo)) between 3 and 500),
  ativa boolean not null default true,
  desligada_por text,
  desligada_em timestamptz
);
create index if not exists rv_ia_licoes_ativas on public.rv_ia_licoes (criado_em desc) where ativa;
create index if not exists rv_ia_licoes_achado on public.rv_ia_licoes (achado_id);

alter table public.rv_ia_licoes enable row level security;
do $$
begin
  if not exists (select 1 from pg_policy where polrelid = 'public.rv_ia_licoes'::regclass and polname = 'rv_ia_licoes_gestor') then
    create policy rv_ia_licoes_gestor on public.rv_ia_licoes for all to authenticated
      using ((select public.app_eh_gestor())) with check ((select public.app_eh_gestor()));
  end if;
end $$;
grant select, insert, update on public.rv_ia_licoes to authenticated;

-- Quem desligou/religou a lição (o painel só manda ativa).
create or replace function public.rv_ia_licoes_antes()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.ativa is distinct from old.ativa then
    if new.ativa then
      new.desligada_por := null;
      new.desligada_em := null;
    else
      new.desligada_por := coalesce(nullif(public.app_meu_email(), ''), 'sistema');
      new.desligada_em := now();
    end if;
  end if;
  return new;
end $$;
create or replace trigger rv_ia_licoes_antes before update on public.rv_ia_licoes
  for each row execute function public.rv_ia_licoes_antes();
