-- Devolução do imóvel e pré-orçamento — Tiago 06/11/2026. Pode rodar mais de uma vez. Rodar DEPOIS de
-- rescisao_partes_atribuicao.sql.
--
-- 1) Checklist de devolução no link do inquilino: montado da vistoria de entrada. As marcações ficam SÓ no celular
--    dele (nada vai para o servidor). A leitura da entrada da rescisão fica em portal_rescisoes.entrada_laudo_lido.
-- 2) Solicitar orçamento (inquilino): ele aceita o termo (só para o orçamento; não vira prova; apaga em 90 dias) e
--    envia fotos. Vai SÓ para a Renova (rv_orcamento_pedidos), não para a imobiliária nem para o histórico.
-- 3) Pré-orçamento (master): a partir do pedido do inquilino, da vistoria de saída (itens com reparo) ou da pré-saída,
--    com a tabela de preços da Fixin (rv_fixin_precos). O master revisa e envia ao inquilino.

-- ---------------------------------------------------------------- tabela de preços (Fixin)
create table if not exists public.rv_fixin_precos (
  id         uuid primary key default gen_random_uuid(),
  servico    text not null unique,              -- igual ao reparo do laudo ("Fazer pintura", "Fazer reparo"…)
  unidade    text not null default 'un',        -- un | m² | m | ambiente | hora
  valor      numeric(12, 2),                    -- null = ainda sem preço (o master preenche no painel)
  obs        text,
  ativo      boolean not null default true,
  atualizado_em timestamptz not null default now()
);
insert into public.rv_fixin_precos (servico, unidade) values
  ('Fazer pintura', 'm²'), ('Fazer reparo', 'un'), ('Fazer faxina', 'ambiente'), ('Trocar a lâmpada', 'un'),
  ('Fazer substituição', 'un'), ('Trocar torneira', 'un'), ('Fazer reparo no rejunte', 'm'),
  ('Fazer desentupimento', 'un'), ('Fazer descupinização e reparo', 'un'), ('Trocar a resistência', 'un'),
  ('Colocar pilhas no controle remoto', 'un'), ('Fazer substituição do controle remoto', 'un')
on conflict (servico) do nothing;
alter table public.rv_fixin_precos enable row level security;
drop policy if exists rv_fixin_precos_gestor on public.rv_fixin_precos;
create policy rv_fixin_precos_gestor on public.rv_fixin_precos for all to authenticated
  using (public.app_eh_gestor()) with check (public.app_eh_gestor());

-- ---------------------------------------------------------------- entrada lida da rescisão (para o checklist)
alter table public.portal_rescisoes add column if not exists entrada_laudo_lido uuid;

-- PDF da entrada de uma rescisão (função entrada-agenda com {rescisao_id}). Gestor ou a imobiliária da rescisão.
create or replace function public.rv_entrada_rescisao_pdf(p_rescisao uuid)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare r public.portal_rescisoes; d record;
begin
  select * into r from public.portal_rescisoes where id = p_rescisao;
  if not found then raise exception 'Rescisão não encontrada.' using errcode = 'P0002'; end if;
  if not (coalesce(public.app_eh_gestor(), false) or coalesce(r.imob_id in (select public.rv_minhas_imobs()), false)) then
    raise exception 'Sem acesso a esta rescisão.' using errcode = '42501';
  end if;
  select x.path, x.nome into d from public.portal_resc_docs x
   where x.rescisao_id = p_rescisao and x.categoria = 'vist_entrada' and (x.tipo ilike '%pdf%' or x.nome ilike '%.pdf')
   order by x.criado_em desc limit 1;
  return jsonb_build_object('path', d.path, 'nome', d.nome, 'imovel', r.imovel, 'agenda_id', r.agenda_id,
                            'ja_lido', r.entrada_laudo_lido is not null);
end $function$;
revoke execute on function public.rv_entrada_rescisao_pdf(uuid) from public, anon;
grant execute on function public.rv_entrada_rescisao_pdf(uuid) to authenticated;

-- ---------------------------------------------------------------- pedidos de orçamento do inquilino (privados)
create table if not exists public.rv_orcamento_pedidos (
  id              uuid primary key default gen_random_uuid(),
  rescisao_id     uuid not null references public.portal_rescisoes (id) on delete cascade,
  nome            text,                         -- quem pediu (inquilino)
  texto           text,
  fotos           jsonb not null default '[]'::jsonb,   -- [{path, nome}] no bucket rescisoes, pasta <rid>/privado/
  termo_versao    text not null,
  termo_aceito_em timestamptz not null,
  situacao        text not null default 'recebido' check (situacao in ('recebido', 'orcado', 'enviado', 'apagado')),
  apagar_em       timestamptz not null default now() + interval '90 days',
  apagado_em      timestamptz,
  criado_em       timestamptz not null default now()
);
create index if not exists rv_orcamento_pedidos_resc on public.rv_orcamento_pedidos (rescisao_id, criado_em desc);
alter table public.rv_orcamento_pedidos enable row level security;
drop policy if exists rv_orcamento_pedidos_gestor on public.rv_orcamento_pedidos;
create policy rv_orcamento_pedidos_gestor on public.rv_orcamento_pedidos for select to authenticated using (public.app_eh_gestor());
drop policy if exists rv_orcamento_pedidos_gestor_upd on public.rv_orcamento_pedidos;
create policy rv_orcamento_pedidos_gestor_upd on public.rv_orcamento_pedidos for update to authenticated
  using (public.app_eh_gestor()) with check (public.app_eh_gestor());

-- ---------------------------------------------------------------- pré-orçamentos (master)
create table if not exists public.rv_pre_orcamentos (
  id           uuid primary key default gen_random_uuid(),
  rescisao_id  uuid references public.portal_rescisoes (id) on delete cascade,
  pedido_id    uuid references public.rv_orcamento_pedidos (id) on delete set null,
  vistoria_id  uuid,
  origem       text not null check (origem in ('pedido', 'saida', 'pre_saida', 'manual')),
  itens        jsonb not null default '[]'::jsonb,  -- [{ambiente, item, descricao, servico, unidade, qtd, valor_unit, total}]
  total        numeric(12, 2) not null default 0,
  obs          text,
  situacao     text not null default 'rascunho' check (situacao in ('rascunho', 'enviado')),
  enviado_em   timestamptz,
  criado_por   text,
  criado_em    timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create index if not exists rv_pre_orcamentos_resc on public.rv_pre_orcamentos (rescisao_id, criado_em desc);
alter table public.rv_pre_orcamentos enable row level security;
drop policy if exists rv_pre_orcamentos_gestor on public.rv_pre_orcamentos;
create policy rv_pre_orcamentos_gestor on public.rv_pre_orcamentos for all to authenticated
  using (public.app_eh_gestor()) with check (public.app_eh_gestor());

-- Itens da vistoria de saída que pedem reparo, já com o preço da tabela (rascunho do pré-orçamento).
create or replace function public.rv_pre_orcamento_da_saida(p_vistoria uuid)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare v record;
begin
  perform public.rv_exigir_gestor();
  select x.snapshot into v from public.app_vistorias x where x.id = p_vistoria;
  if v.snapshot is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'ambiente', coalesce(a ->> 'nome', ''), 'item', i ->> 'nome', 'descricao', i ->> 'descricao',
             'entrada', i ->> 'entrada_texto', 'servico', i ->> 'reparo', 'unidade', coalesce(p.unidade, 'un'),
             'qtd', 1, 'valor_unit', p.valor, 'total', p.valor) order by (a ->> 'ordem')::int, (i ->> 'ordem')::int)
      from jsonb_array_elements(v.snapshot -> 'itens') i
      left join lateral (select a from jsonb_array_elements(v.snapshot -> 'ambientes') a where a ->> 'id' = i ->> 'ambiente_id' limit 1) amb on true
      left join public.rv_fixin_precos p on p.ativo and lower(p.servico) = lower(btrim(i ->> 'reparo'))
     where nullif(btrim(coalesce(i ->> 'reparo', '')), '') is not null), '[]'::jsonb);
end $function$;
revoke execute on function public.rv_pre_orcamento_da_saida(uuid) from public, anon;
grant execute on function public.rv_pre_orcamento_da_saida(uuid) to authenticated;

-- Lista para o painel: pedidos do inquilino e pré-orçamentos, com o imóvel e a vistoria de saída da rescisão.
create or replace function public.rv_orcamentos_painel()
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object(
    'pedidos', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'rescisao_id', p.rescisao_id, 'numero', r.numero,
                 'imovel', r.imovel, 'imobiliaria', i.nome, 'nome', p.nome, 'texto', p.texto, 'fotos', jsonb_array_length(p.fotos),
                 'situacao', p.situacao, 'criado_em', p.criado_em, 'termo_aceito_em', p.termo_aceito_em, 'apagar_em', p.apagar_em)
                 order by p.criado_em desc), '[]'::jsonb)
                  from public.rv_orcamento_pedidos p join public.portal_rescisoes r on r.id = p.rescisao_id
                  left join public.portal_imobiliarias i on i.id = r.imob_id where p.situacao <> 'apagado'),
    'rescisoes', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'numero', r.numero, 'imovel', r.imovel,
                 'imobiliaria', i.nome, 'status', r.status, 'agenda_id', r.agenda_id,
                 'vistoria_saida', (select v.id from public.app_vistorias v where v.agenda_id = r.agenda_id and v.tipo = 'saida'
                                     and v.snapshot is not null order by v.atualizado_em desc limit 1))
                 order by r.criado_em desc), '[]'::jsonb)
                  from public.portal_rescisoes r left join public.portal_imobiliarias i on i.id = r.imob_id where r.status = 'ativa'),
    'pre_orcamentos', (select coalesce(jsonb_agg(to_jsonb(o) order by o.criado_em desc), '[]'::jsonb) from public.rv_pre_orcamentos o));
end $function$;
revoke execute on function public.rv_orcamentos_painel() from public, anon;
grant execute on function public.rv_orcamentos_painel() to authenticated;

revoke all on public.rv_orcamento_pedidos from anon;
revoke all on public.rv_pre_orcamentos, public.rv_fixin_precos from anon;
