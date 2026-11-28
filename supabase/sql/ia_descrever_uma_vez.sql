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

-- Textos 100% no Haiku 5.5 (Tiago, 28/11/2026): corrigir, painel_texto, painel_geral e comparar_texto, nos dois modos.
update public.rv_ajustes set valor = jsonb_set(jsonb_set(valor,
  '{economico}', (valor->'economico') || '{"corrigir":"claude-haiku-5-5","painel_texto":"claude-haiku-5-5","painel_geral":"claude-haiku-5-5","comparar_texto":"claude-haiku-5-5"}'::jsonb),
  '{completo}', (valor->'completo') || '{"corrigir":"claude-haiku-5-5","painel_texto":"claude-haiku-5-5","painel_geral":"claude-haiku-5-5","comparar_texto":"claude-haiku-5-5"}'::jsonb)
where chave='ia_modelos';
