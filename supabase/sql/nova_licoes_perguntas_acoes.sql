-- NOVA: o que ela aprende (lições), o que não soube responder (perguntas) e o registro das ações.
-- Aplicado em produção em 19/12/2026 com "pode aplicar" do Tiago (migração nova_licoes_perguntas_acoes). Só cria.
create table if not exists public.rv_nova_licoes (
  id uuid primary key default gen_random_uuid(),
  escopo text not null check (escopo in ('pessoa','imobiliaria','geral')),
  email text, imob_id text,
  texto text not null check (char_length(texto) between 5 and 600),
  ensinada_por text not null,
  aprovada boolean not null default false, aprovada_por text,
  ativa boolean not null default true,
  criado_em timestamptz not null default now()
);
create index if not exists rv_nova_licoes_busca on public.rv_nova_licoes (escopo, email, imob_id) where ativa;
create table if not exists public.rv_nova_perguntas (
  id uuid primary key default gen_random_uuid(),
  pergunta text not null, tela text, perfil text,
  respondida boolean not null default false,
  licao_id uuid references public.rv_nova_licoes(id),
  criado_em timestamptz not null default now()
);
create table if not exists public.rv_nova_acoes (
  id uuid primary key default gen_random_uuid(),
  email text not null, acao text not null, alvo text, detalhe jsonb, resultado text,
  criado_em timestamptz not null default now()
);
alter table public.rv_nova_licoes enable row level security;
alter table public.rv_nova_perguntas enable row level security;
alter table public.rv_nova_acoes enable row level security;
create policy rv_nova_licoes_gestor on public.rv_nova_licoes for all using ((select app_eh_gestor())) with check ((select app_eh_gestor()));
create policy rv_nova_perguntas_gestor on public.rv_nova_perguntas for all using ((select app_eh_gestor())) with check ((select app_eh_gestor()));
create policy rv_nova_acoes_gestor on public.rv_nova_acoes for select using ((select app_eh_gestor()));
