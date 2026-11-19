-- Link da rescisão (Tiago, 18/11/2026): a trava de tentativas de CPF passa a ser uma por pessoa
-- ({"inquilino": {"n": 2}, "locador": {"ate": "..."}}). Antes era uma só para a rescisão: o erro do inquilino
-- bloqueava o proprietário, e abrir o link sem CPF já contava como tentativa.
alter table public.portal_rescisoes add column if not exists link_travas jsonb not null default '{}'::jsonb;
comment on column public.portal_rescisoes.link_travas is 'Tentativas de CPF errado no link, por papel (inquilino/locador). Substitui tentativas/bloqueado_ate.';
