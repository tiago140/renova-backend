-- Indicadores (Tiago, 28/11/2026): os números da empresa num lugar só (painel /indicadores).
-- 1ª aba: Fechamentos. A definição que vale é a do banco (migração indicadores_fechamentos): rv_pode_indicadores()
-- (Master, Financeiro e Administrativo + código do celular) e rv_ind_fechamentos(p_de, p_ate) com meses 'AAAA-MM':
--   resumo (faturado, vistorias cobradas, ticket médio, imobiliárias abaixo do piso, quanto falta até o piso),
--   serie por mês, imobs (ticket, volume, sem m², imóveis pequenos, outros tipos), tipos, faixas de m² e
--   mobilia (agendado "sem mobília", mas o app registrou móveis).
-- Base: portal_vistorias ativas e cobráveis; valor = valor_manual (o valor final do fechamento); ticket = média das
-- não frustradas com valor. Piso: rv_ajustes 'ticket_minimo' {"valor": 120}.
-- Para ver o texto atual: select pg_get_functiondef('public.rv_ind_fechamentos(text,text)'::regprocedure);
insert into public.rv_ajustes (chave, valor) values ('ticket_minimo', '{"valor": 120}'::jsonb) on conflict (chave) do nothing;
