-- Índices nas chaves estrangeiras para rv_pessoas (pessoa_id em rv_links e rv_assinaturas): deixam rápidas a busca
-- dos links/assinaturas de uma pessoa e o ON DELETE de rv_pessoas (que hoje varre as duas tabelas inteiras).
-- O índice em portal_membros(lower(email)) sugerido junto NÃO entra aqui: portal_* é do portal (outro responsável).
-- Aditivo: só CREATE INDEX IF NOT EXISTS (tabelas pequenas). Aplicado como migração "rv_indices_pessoa".

create index if not exists rv_links_pessoa on public.rv_links (pessoa_id) where pessoa_id is not null;
create index if not exists rv_assinaturas_pessoa on public.rv_assinaturas (pessoa_id) where pessoa_id is not null;
