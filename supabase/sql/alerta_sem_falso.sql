-- Alerta "vistorias não subiram" sem alarme falso (Tiago, 22/12/2026). Só troca o corpo de rv_vistorias_nao_subiram().
-- Base: supabase/sql/nao_subiram_mais_motivos.sql. Rodar uma vez só cada parte.

-- PARTE 1 (APLICADA em 22/12/2026: "Pode sumir"): vistoria de treino (agenda "treino-...") não entra no alerta.
do $t$
declare d text; o text;
begin
  d := pg_get_functiondef('public.rv_vistorias_nao_subiram()'::regprocedure); o := d;
  if d like '%treino-\%%' then return; end if;
  d := replace(d, $a$and not (v.agenda_id is null and coalesce(v.vistoriador_email, '') ilike '%@renovavistoria.com.br')$a$,
    $a$and not (v.agenda_id is null and coalesce(v.vistoriador_email, '') ilike '%@renovavistoria.com.br')
       and coalesce(v.agenda_id, '') not like 'treino-%'$a$);
  if d = o then raise exception 'nada mudou'; end if;
  execute d;
end $t$;

-- PARTE 2 (AGUARDA o "pode aplicar"): sai do alerta a vistoria que já está liberada, já foi entregue no portal ou
-- já foi enviada por outro registro da mesma agenda; e o teto sobe de 50 para 200 linhas, porque as mais antigas
-- vinham primeiro e escondiam as novas.
do $t$
declare d text; o text;
begin
  d := pg_get_functiondef('public.rv_vistorias_nao_subiram()'::regprocedure); o := d;
  if d like '%r.situacao = ''liberada''%' then return; end if;
  d := replace(d, $a$and coalesce(v.agenda_id, '') not like 'treino-%'$a$,
    $a$and coalesce(v.agenda_id, '') not like 'treino-%'
       and not exists (select 1 from public.app_vistorias o where o.agenda_id = v.agenda_id and o.id <> v.id and o.status <> 'emAndamento')
       and not exists (select 1 from public.portal_vistorias_elo e where e.agenda_id = v.agenda_id)
       and not exists (select 1 from public.rv_revisoes r where r.vistoria_id = v.id and r.situacao = 'liberada')$a$);
  d := replace(d, 'limit 50;', 'limit 200;');
  if d = o then raise exception 'nada mudou'; end if;
  execute d;
end $t$;
