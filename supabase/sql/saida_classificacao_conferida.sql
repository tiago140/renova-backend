-- Saída (Tiago, 28/11/2026): toda alteração ("situacao" = alterado) precisa ter a classificação conferida pelo revisor
-- contra o texto da entrada antes de liberar. Bloqueio DURO (vale até para o ADM master).
-- Aplicado no banco em 28/11/2026 pelas migrações rv_saida_classificacao_conferida e rv_saida_classificacao_bloqueio.
create table if not exists public.rv_classificacoes (
  vistoria_id uuid not null,
  item_id text not null,
  classificacao text not null check (classificacao in ('dano', 'desgaste', 'alteracao', 'manutencao', 'ja_constava')),
  obs text,
  por text not null,
  em timestamptz not null default now(),
  primary key (vistoria_id, item_id)
);
alter table public.rv_classificacoes enable row level security;
revoke all on public.rv_classificacoes from anon, authenticated;
-- Funções: rv_classificar_item(vistoria, item, classificacao, obs) (gestor; depois de liberada só o master),
-- rv_classificacoes_lista(vistoria), rv_saida_sem_classificacao(vistoria) → nomes dos itens pendentes.
-- rv_bloqueios_interno ganhou o bloqueio 'classificacao'; rv_bloqueios_duros_meus o trata como duro.
-- painel-laudo-dados aplica a classificação conferida no snapshot entregue ao laudo (PDF e web).
