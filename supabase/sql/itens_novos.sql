-- ITENS NOVOS (Lens e itens digitados à mão, pedido do Tiago, 01/11/2026): quando o vistoriador adiciona um item que a
-- ficha não conhece (cai na ficha genérica) ou identifica um item pela foto, o app registra o nome, a ficha sugerida e a
-- marca lida. O gestor vê a lista, e o que se repete entra no catálogo do app.
-- Aditivo: tabela nova e uma função nova. Nada existente muda.

create table if not exists public.rv_itens_novos (
  id uuid primary key default gen_random_uuid(),
  criado_em timestamptz not null default now(),
  nome text not null check (length(btrim(nome)) between 1 and 80),
  chave text not null,                          -- nome sem acento/pontuação, para somar repetidos
  ficha text not null default 'generica',       -- ficha sugerida (id em fichas_itens.json)
  origem text not null default 'digitado' check (origem in ('digitado', 'lens')),
  confianca text,
  marca text,
  modelo text,
  ambiente text,
  item_pai text,
  vistoria_id text,
  registrado_por text not null,
  situacao text not null default 'novo' check (situacao in ('novo', 'no_catalogo', 'descartado')),
  unique (chave, registrado_por, vistoria_id)
);
create index if not exists rv_itens_novos_chave on public.rv_itens_novos (chave, criado_em desc);

alter table public.rv_itens_novos enable row level security;
revoke all on public.rv_itens_novos from anon;
revoke insert, update, delete on public.rv_itens_novos from authenticated;
grant select on public.rv_itens_novos to authenticated;
drop policy if exists rv_itens_novos_ler on public.rv_itens_novos;
create policy rv_itens_novos_ler on public.rv_itens_novos for select to authenticated
  using ((select public.app_eh_gestor()));

-- O app registra pelo RPC (quem entrou no app). Repetido na mesma vistoria pela mesma pessoa não duplica.
create or replace function public.rv_item_novo_registrar(p jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_nome text := left(btrim(coalesce(p->>'nome', '')), 80);
  v_email text := (select public.app_meu_email());
begin
  if v_nome = '' or v_email is null or v_email = '' then return; end if;
  insert into public.rv_itens_novos (nome, chave, ficha, origem, confianca, marca, modelo, ambiente, item_pai, vistoria_id, registrado_por)
  values (
    v_nome,
    (select public.rv_chave_texto(v_nome)),
    coalesce(nullif(left(btrim(p->>'ficha'), 40), ''), 'generica'),
    case when p->>'origem' = 'lens' then 'lens' else 'digitado' end,
    nullif(left(btrim(coalesce(p->>'confianca', '')), 10), ''),
    nullif(left(btrim(coalesce(p->>'marca', '')), 60), ''),
    nullif(left(btrim(coalesce(p->>'modelo', '')), 60), ''),
    nullif(left(btrim(coalesce(p->>'ambiente', '')), 80), ''),
    nullif(left(btrim(coalesce(p->>'item_pai', '')), 80), ''),
    coalesce(nullif(left(btrim(coalesce(p->>'vistoria_id', '')), 60), ''), ''),
    v_email
  )
  on conflict (chave, registrado_por, vistoria_id) do nothing;
end $$;
revoke all on function public.rv_item_novo_registrar(jsonb) from public, anon;
grant execute on function public.rv_item_novo_registrar(jsonb) to authenticated;
