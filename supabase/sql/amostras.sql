-- Vistoria de amostra (Tiago, 22/12/2026): link para mostrar uma vistoria real sem nome, imobiliária nem endereço.
-- Só aditivo. Quem tira os dados é a função painel-laudo-dados (amostra.ts); aqui fica só qual vistoria e o que mostrar.
create table if not exists public.rv_amostras (
  id           uuid primary key default gen_random_uuid(),
  token        text not null unique default public.rv_novo_token() check (char_length(token) >= 32),
  vistoria_id  uuid not null,
  codigo       text not null check (codigo ~ '^AMOSTRA-[0-9]{2,3}$'),
  descricao    text not null check (char_length(descricao) between 3 and 120),
  fotos_fora   uuid[] not null default '{}',
  criado_por   text not null default 'renova',
  criado_em    timestamptz not null default now(),
  expira_em    timestamptz not null default now() + interval '1 year',
  cancelado_em timestamptz
);
comment on table public.rv_amostras is 'Links de vistoria de amostra, sem identificação. fotos_fora: fotos escolhidas para não aparecer.';
alter table public.rv_amostras enable row level security;
revoke all on public.rv_amostras from public, anon, authenticated;
grant select, insert, update on public.rv_amostras to service_role;

insert into public.rv_amostras (vistoria_id, codigo, descricao)
select v.id::uuid, v.codigo, v.descricao from (values
  ('8c94de14-7690-4dd5-abcf-6a1a5d9ef7e7', 'AMOSTRA-01', 'Residência de alto padrão · Sorocaba/SP'),
  ('11d43772-92f0-471d-9aaf-1f40ef8c5b9f', 'AMOSTRA-02', 'Apartamento mobiliado · Sorocaba/SP'),
  ('cd31f9e1-2202-468d-9769-a2a7ff68c204', 'AMOSTRA-03', 'Imóvel residencial · Capivari/SP'),
  ('6cd58285-c279-4dac-bee2-37185f890fec', 'AMOSTRA-04', 'Imóvel residencial · Cosmópolis/SP')) v(id, codigo, descricao)
where not exists (select 1 from public.rv_amostras a where a.codigo = v.codigo);
