-- ADM master (sem travas): só Tiago, Luiz Gustavo e Junno Campos (pedido do dono, 28/10).
-- Reginaldo deixa de ser master (desativado, nada apagado). Aplicado como migração "rv_masters_so_tiago_luiz_junno".
update public.rv_masters set ativo = false where email = 'reginaldo@pendente.local';
