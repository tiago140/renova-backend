-- NOVA autônoma (Tiago, 21/12/2026): auditoria e desfazer das ações que ela faz na hora.
--
-- PREPARADO, AINDA NÃO APLICADO. Aguarda o "pode aplicar" do Tiago.
--
-- Por que: a partir de 21/12/2026 a NOVA faz na hora o que dá para voltar atrás (corrigir texto, renomear item ou
-- ambiente, situação do item, nomes das partes, imóvel, vistoriador, reagendar, endereço da vistoria, tirar foto,
-- etapa da rescisão, correção pelas fotos, agendar, cancelar, FixIn, suporte). Sem estas colunas não dá para saber
-- o que havia antes, nem se a pessoa desfez. Tirar item da vistoria NÃO entrou nas ações diretas: quem restaura é
-- rv_restaurar_exclusao, que só aceita o Tiago e a contato@, então ela continua pedindo um toque.
--
-- Só ADITIVO: três colunas novas em rv_nova_acoes e dois índices. Nada é apagado, nada muda de tipo, nenhuma política
-- (RLS) é tocada. A tabela e a política rv_nova_acoes_gestor continuam como estão
-- (ver supabase/sql/nova_licoes_perguntas_acoes.sql).
--
-- A Edge Function nova-conversa funciona com e sem estas colunas: enquanto não forem aplicadas, ela grava o registro sem
-- elas (nucleo.ts, gravarAcao/abrirRegistro/fecharRegistro). Depois de aplicadas, o registro passa a guardar o estado
-- anterior e a marca de desfeito.

-- `antes`: o estado anterior ao que a ação mudou, sem dado pessoal (texto do item, nome do item ou do ambiente, situação,
--          nomes das partes, ids das fotos). É o que permite dizer "antes estava assim" e conferir o desfazer.
alter table public.rv_nova_acoes add column if not exists antes jsonb;

-- `modo`: como a ação aconteceu. 'direto' = a NOVA fez na hora (ação reversível); 'confirmado' = a pessoa clicou no
--         botão com o verbo (ação irreversível ou que sai da Renova); 'desfazer' = foi a volta de uma ação anterior.
alter table public.rv_nova_acoes add column if not exists modo text;

-- `desfeito_em`: quando a pessoa clicou em Desfazer na bolha da conversa (a ação original fica marcada).
alter table public.rv_nova_acoes add column if not exists desfeito_em timestamptz;

comment on column public.rv_nova_acoes.antes is 'Estado anterior do que a ação mudou, sem dado pessoal (para auditoria e para o desfazer).';
comment on column public.rv_nova_acoes.modo is 'direto (feita na hora, reversível), confirmado (um toque) ou desfazer (volta de uma ação anterior).';
comment on column public.rv_nova_acoes.desfeito_em is 'Quando a pessoa desfez esta ação pela bolha da conversa.';

-- Consulta do dia a dia: "o que a NOVA fez hoje", "o que foi desfeito", "o que ficou em iniciada" (ação que começou e
-- cujo registro não foi fechado: é por aí que se vê gravação sem resultado registrado).
create index if not exists rv_nova_acoes_modo_em on public.rv_nova_acoes (modo, criado_em desc);
create index if not exists rv_nova_acoes_desfeitas on public.rv_nova_acoes (criado_em desc) where desfeito_em is not null;

-- Conferência depois de aplicar (não muda nada):
-- select column_name, data_type from information_schema.columns
--  where table_schema = 'public' and table_name = 'rv_nova_acoes' order by ordinal_position;
-- select modo, resultado, count(*) from public.rv_nova_acoes
--  where criado_em > now() - interval '1 day' group by 1, 2 order by 3 desc;
