-- "Descrever com IA" do painel: uma vez por item (Tiago, 28/11/2026). Aplicado no banco em 28/11/2026.
create table if not exists public.rv_ia_descricoes (
  vistoria_id uuid not null,
  item_id text not null,
  texto text,
  avisos jsonb not null default '[]'::jsonb,
  cor_locador text,
  fotos int,
  por text,
  em timestamptz not null default now(),
  primary key (vistoria_id, item_id)
);
alter table public.rv_ia_descricoes enable row level security;
revoke all on public.rv_ia_descricoes from anon, authenticated;
