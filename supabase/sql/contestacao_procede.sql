-- Contestação (Tiago 12/11/2026):
--   1) Termos da resposta: Procede, Não procede e Manutenção. Os códigos antigos continuam valendo
--      ('corrigido' e 'revistoria' = procede; 'mantido' = não procede) e entra 'manutencao' (responsabilidade do
--      locador: só grava a resposta, o laudo não muda). Os números do ranking não mudam (procedentes = corrigido + revistoria).
--   2) Fotos: de 1 a 5 por item contestado (antes 0 a 4). O mínimo é conferido na função painel-publico e na página;
--      o máximo também aqui, na tabela.
-- As funções são ajustadas em cima da definição que está no ar (não são reescritas), como em contestacao_identificada.sql.

alter table public.rv_apontamentos drop constraint if exists rv_apontamentos_fotos_check;
alter table public.rv_apontamentos add constraint rv_apontamentos_fotos_check
  check (coalesce(array_length(fotos, 1), 0) <= 5);

alter table public.rv_apontamentos drop constraint if exists rv_apontamentos_resposta_situacao_check;
alter table public.rv_apontamentos add constraint rv_apontamentos_resposta_situacao_check
  check (resposta_situacao is null or resposta_situacao in ('mantido', 'corrigido', 'revistoria', 'manutencao'));

do $$
declare
  f record;
  d text;
  n text;
begin
  for f in
    select p.oid, p.proname from pg_proc p join pg_namespace s on s.oid = p.pronamespace
     where s.nspname = 'public' and p.proname in ('rv_responder_apontamento', 'rv_responder_apontamento_v2', 'rv_publico_contestar')
  loop
    d := pg_get_functiondef(f.oid);
    n := d;
    n := replace(n, $x$('mantido', 'corrigido', 'revistoria')$x$, $x$('mantido', 'corrigido', 'revistoria', 'manutencao')$x$);
    n := replace(n, $x$Resposta inválida (mantido, corrigido ou revistoria).$x$, $x$Resposta inválida (procede, não procede ou manutenção).$x$);
    n := replace(n, $x$responda "Mantido" explicando ou peça revistoria.$x$, $x$peça revistoria ou responda "Não procede" explicando.$x$);
    n := replace(n, $x$No máximo 4 fotos por item contestado.$x$, $x$No máximo 5 fotos por item contestado.$x$);
    if n = d then
      -- já aplicado (rodar de novo não muda nada) ou a função mudou: só avisa
      raise notice 'contestacao_procede: % sem alteração', f.proname;
    else
      execute n;
    end if;
  end loop;
  -- confere que as duas funções de resposta aceitam 'manutencao'
  if exists (select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace
              where s.nspname = 'public' and p.proname in ('rv_responder_apontamento', 'rv_responder_apontamento_v2')
                and pg_get_functiondef(p.oid) not like '%''manutencao''%') then
    raise exception 'contestacao_procede: a função de resposta não aceitou "manutencao"; confira a definição no ar.';
  end if;
end $$;
