-- Projeto App Fixin. Totais das obras para a tela "Renova ao vivo". Só leitura, sem valores, nomes nem endereços.
-- Só a chave de serviço executa (função renova-totais). Aditivo.
create or replace function public.renova_totais_ao_vivo() returns json
language sql stable security definer set search_path = public, pg_temp as $totais$
with h as (select (now() at time zone 'America/Sao_Paulo')::date d),
per(p,ini) as (select 'hoje', d from h union all select 'd7', d-6 from h union all select 'd30', d-29 from h union all select 'tudo', date '2020-01-01' from h),
o as materialized (select o.id, o.tipo, o.status, o.criado_em, o.data_orcamento, o.aprovado_em, coalesce(a.fim, o.aprovado_em) fim from orcamentos o left join (select orcamento_id, max(concluido_em) fim from acompanhamentos group by 1) a on a.orcamento_id=o.id where coalesce(o.endereco,'') not ilike '%teste%'),
i as materialized (select o.data_orcamento dia, count(*) n from orcamento_itens x join o on o.id=x.orcamento_id group by 1)
select json_build_object('periodos',(select json_object_agg(p, json_build_object(
 'orcados',(select count(*) from o where data_orcamento>=ini),
 'aprovados',(select count(*) from o where (aprovado_em at time zone 'America/Sao_Paulo')::date>=ini),
 'obras',(select count(*) from o where status='em_execucao'),
 'finalizadas',(select count(*) from o where status='finalizado' and (fim at time zone 'America/Sao_Paulo')::date>=ini),
 'itens',(select coalesce(sum(n),0) from i where dia>=ini),
 'visitas',(select count(*) from visitas,h where status='confirmada' and (data_hora at time zone 'America/Sao_Paulo')::date between ini and d),
 'tipos',(select json_object_agg(tipo,n) from (select tipo,count(*) n from o where data_orcamento>=ini group by 1) x))) from per),
'eventos',(select json_agg(json_build_array(e,extract(epoch from em)::bigint,tipo,'') order by em desc) from (
 (select 'orcado' e, criado_em em, tipo from o order by 2 desc limit 6) union all
 (select 'aprovado', aprovado_em, tipo from o where aprovado_em is not null order by 2 desc limit 6) union all
 (select 'finalizada', fim, tipo from o where status='finalizado' and fim is not null order by 2 desc limit 6)) q)) j
$totais$;
revoke all on function public.renova_totais_ao_vivo() from public, anon, authenticated;
grant execute on function public.renova_totais_ao_vivo() to service_role;
