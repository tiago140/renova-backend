-- Tela "Renova ao vivo" (portal, Hoje › Renova ao vivo). Só leitura e só totais: não devolve nome, endereço, cliente nem CPF.
-- Quem lê: gestor (rv_exigir_gestor). Os custos só vão para os níveis master e financeiro, com o código do celular confirmado.
-- Custos: IA pelo valor registrado em cada chamada; repasse estimado pela média paga por vistoria nos meses pagos; equipe proporcional
-- aos dias; contas a pagar pelo que estiver lançado. Aditivo: cria uma função nova, não altera nada.
create or replace function public.rv_renova_ao_vivo() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $ao_vivo$
declare v_renova json; v_extra json; v_custos json;
begin
  perform public.rv_exigir_gestor();
  select q.j into v_renova from (
with h as (select (now() at time zone 'America/Sao_Paulo')::date d),
per(p,ini) as (select * from (select 'hoje', d from h union all select 'd7', d-6 from h union all select 'd30', d-29 from h union all select 'tudo', date '2020-01-01' from h) z),
ag as materialized (select id, dia, criado_em, imob_id, case upper(trim(grupo)) when 'PIRACICABA' then 'Piracicaba' when 'SOROCABA' then 'Sorocaba' when 'PAULINIA' then 'Paulínia' when 'CERQUILHO E TIETÊ' then 'Cerquilho e Tietê' when 'LIMEIRA' then 'Limeira' else 'Outras' end reg, translate(lower(trim(tipo)),'íçãá','icaa') tipo from portal_agenda where imovel not ilike 'TESTE%' and id not like 'treino-%' and id not like 'teste-%'),
ap as materialized (select a.id, a.status, a.criado_em, a.atualizado_em, a.total_fotos, translate(lower(a.tipo),'íçãá','icaa') tipo, coalesce(g.reg,'Outras') reg, case when a.snap_vistoria->>'fim' ~ '^\d{4}-\d\d-\d\dT' then (a.snap_vistoria->>'fim')::timestamptz end fim, r.liberada_em from app_vistorias a left join ag g on g.id=a.agenda_id left join rv_revisoes r on r.vistoria_id=a.id where a.endereco not ilike 'TESTE%' and coalesce(a.agenda_id,'') not like 'treino-%' and coalesce(a.agenda_id,'') not like 'teste-%'),
pd as materialized (select l.gerado_em em, ap.tipo, ap.reg from rv_laudos_pdf l join ap on ap.id=l.vistoria_id),
lk as materialized (select x.em, k.vistoria_id, ap.tipo, ap.reg from rv_link_acessos x join rv_links k on k.id=x.link_id join ap on ap.id=k.vistoria_id),
tr as materialized (
 select 'nova' k, (em at time zone 'America/Sao_Paulo')::date dia, count(*) n from rv_ia_execucoes where situacao='concluida' group by 2 union all
 select 'avisos', (criado_em at time zone 'America/Sao_Paulo')::date, count(*) from portal_notificacoes group by 2 union all
 select 'emails', (enviado_em at time zone 'America/Sao_Paulo')::date, count(*) from portal_emails where status='ok' group by 2 union all
 select 'assinaturas', (assinado_em at time zone 'America/Sao_Paulo')::date, count(*) from rv_rubricas_laudo group by 2 union all
 select 'respondidas', (enviada_em at time zone 'America/Sao_Paulo')::date, count(*) from rv_contestacoes where situacao='respondida' group by 2 union all
 select 'rescisoes', (criado_em at time zone 'America/Sao_Paulo')::date, count(*) from portal_rescisoes group by 2 union all
 select 'fixin', (criado_em at time zone 'America/Sao_Paulo')::date, count(*) from (select criado_em from rv_vistoria_orcamentos union all select criado_em from rv_orcamento_pedidos) o group by 2 union all
 select 'f_app', (ocorrido_em at time zone 'America/Sao_Paulo')::date, count(*) from app_erros group by 2 union all
 select 'f_ia', (em at time zone 'America/Sao_Paulo')::date, count(*) from rv_ia_execucoes where situacao='erro' group by 2 union all
 select 'f_email', (criado_em at time zone 'America/Sao_Paulo')::date, count(*) from portal_emails where status='erro' group by 2)
select json_build_object('periodos', (select json_object_agg(p, json_build_object(
 'agendadas',(select count(*) from ag,h where dia between ini and d),
 'campo',(select count(*) from ap where (criado_em at time zone 'America/Sao_Paulo')::date>=ini),
 'fotos',(select coalesce(sum(total_fotos),0) from ap where (criado_em at time zone 'America/Sao_Paulo')::date>=ini),
 'saidas',(select count(*) from ap where (fim at time zone 'America/Sao_Paulo')::date>=ini and status<>'emAndamento'),
 'liberadas',(select count(*) from ap where (liberada_em at time zone 'America/Sao_Paulo')::date>=ini),
 'impressoes',(select count(*) from pd where (em at time zone 'America/Sao_Paulo')::date>=ini),
 'aberturas',(select count(distinct vistoria_id) from lk where (em at time zone 'America/Sao_Paulo')::date>=ini),
 'horas',(select round((percentile_cont(0.5) within group (order by extract(epoch from liberada_em-fim)/3600))::numeric,1) from ap where liberada_em>fim and (liberada_em at time zone 'America/Sao_Paulo')::date>=ini),
 'imobs',(select count(distinct imob_id) from ag,h where dia between ini and d),
 'trocas',(select json_object_agg(k,n) from (select k, coalesce(sum(n) filter (where dia>=ini),0) n from tr group by 1) x),
 'regioes',(select json_object_agg(reg,n) from (select reg,count(*) n from ag,h where dia between ini and d group by 1) x),
 'tipos',(select json_object_agg(tipo,n) from (select tipo,count(*) n from ag,h where dia between ini and d group by 1) x))) from per),
'maquina',(select json_build_object('ok',count(*) filter (where status='succeeded'),'falha',count(*) filter (where status='failed')) from (select status,start_time from cron.job_run_details order by runid desc limit 1500) q where start_time>now()-interval '60 minutes'),
'banco',json_build_object('tarefas',(select count(*) from cron.job where active),'tabelas',(select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and relkind='r'),'funcoes',(select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public'),'mb',(select round(pg_database_size(current_database())/1048576.0)),'fotos',(select sum(total_fotos) from ap)),
'em_campo',(select count(*) from ap where status='emAndamento' and atualizado_em>now()-interval '3 hours'),
'proximos7',(select count(*) from ag,h where dia>d and dia<=d+7),
'eventos',(select json_agg(json_build_array(e,extract(epoch from em)::bigint,tipo,reg) order by em desc) from (
 (select 'agendada' e, criado_em em, tipo, reg from ag where criado_em<=now() order by 2 desc limit 8) union all
 (select 'campo', criado_em, tipo, reg from ap order by 2 desc limit 8) union all
 (select 'saida', fim, tipo, reg from ap where fim is not null and status<>'emAndamento' order by 2 desc limit 8) union all
 (select 'liberada', liberada_em, tipo, reg from ap where liberada_em is not null order by 2 desc limit 8) union all
 (select 'impressa', em, tipo, reg from pd order by 2 desc limit 8) union all
 (select 'falha', ocorrido_em, 'falha', '' from app_erros order by 2 desc limit 6) union all
 (select 'aberta', max(em), tipo, reg from lk group by vistoria_id, tipo, reg order by 2 desc limit 8)) q)) j
  ) q;
  select q.j into v_extra from (
with h as (select (now() at time zone 'America/Sao_Paulo')::date d),
per(p,ini) as (select 'hoje', d from h union all select 'd7', d-6 from h union all select 'd30', d-29 from h union all select 'tudo', date '2020-01-01' from h),
cob as materialized (select cobranca c, recebido_em is not null pago from portal_lotes where jsonb_typeof(cobranca)='object' union all select cobranca, status='paga' from portal_avulsas where jsonb_typeof(cobranca)='object'),
nf as materialized (select nota_fiscal n from portal_lotes where jsonb_typeof(nota_fiscal)='object' union all select nota_fiscal from portal_avulsas where jsonb_typeof(nota_fiscal)='object' union all select nota_fiscal from portal_notas_livres where jsonb_typeof(nota_fiscal)='object'),
cobd as materialized (select (coalesce(c->>'criado_em',c->>'em'))::timestamptz em, c->>'status' st, pago from cob where coalesce(c->>'criado_em',c->>'em') ~ '^\d{4}-\d\d-\d\d'),
nfd as materialized (select (n->>'criado_em')::timestamptz em, n->>'status' st from nf where n->>'criado_em' ~ '^\d{4}-\d\d-\d\d'),
tr as materialized (
 select 'claude' k, (em at time zone 'America/Sao_Paulo')::date dia, count(*) n from rv_ia_custos where modelo like 'claude%' group by 2 union all
 select 'tokens', (em at time zone 'America/Sao_Paulo')::date, sum(coalesce(tokens_entrada,0)+coalesce(tokens_saida,0)) from rv_ia_custos where modelo like 'claude%' group by 2 union all
 select 'a_'||papel, (em at time zone 'America/Sao_Paulo')::date, count(*) from portal_acessos where papel in ('imobiliaria','equipe','vistoriador') group by 1,2 union all
 select 'boletos', (em at time zone 'America/Sao_Paulo')::date, count(*) from cobd where st is distinct from 'ERRO' group by 2 union all
 select 'boletos_erro', (em at time zone 'America/Sao_Paulo')::date, count(*) from cobd where st='ERRO' group by 2 union all
 select 'boletos_pagos', (em at time zone 'America/Sao_Paulo')::date, count(*) from cobd where pago group by 2 union all
 select 'notas', (em at time zone 'America/Sao_Paulo')::date, count(*) from nfd where st not in ('ERRO','CANCELED') group by 2 union all
 select 'notas_ok', (em at time zone 'America/Sao_Paulo')::date, count(*) from nfd where st='AUTHORIZED' group by 2 union all
 select 'notas_erro', (em at time zone 'America/Sao_Paulo')::date, count(*) from nfd where st='ERRO' group by 2 union all
 select 'fechados', (fechado_em at time zone 'America/Sao_Paulo')::date, count(*) from portal_lotes where fechado_em is not null group by 2)
select json_build_object('periodos',(select json_object_agg(p, json_build_object(
 'n',(select json_object_agg(k,n) from (select k, coalesce(sum(n) filter (where dia>=ini),0) n from tr group by 1) x),
 'pessoas_imob',(select count(distinct email) from portal_acessos where papel='imobiliaria' and (em at time zone 'America/Sao_Paulo')::date>=ini),
 'vist_campo',(select count(distinct lower(vistoriador_email)) from app_vistorias where endereco not ilike 'TESTE%' and (criado_em at time zone 'America/Sao_Paulo')::date>=ini),
 'alertas',(select count(*) from rv_sentinela_ocorrencias where (ultima_vez at time zone 'America/Sao_Paulo')::date>=ini))) from per),
'agora',json_build_object('contas',(select count(*) from auth.users where banned_until>now()),'travadas',(select count(*) from rv_proxima_vistoria_liberacoes where liberado_em is null),'removidos',(select count(*) from rv_imob_acessos_removidos where reativado_em is null),'minima',(select valor->>'minima' from rv_ajustes where chave='app_versao_minima'),'regras',(select count(*) from rv_sentinela_regras),'sentinela',(select ligado from rv_sentinela_config limit 1),'imobs',(select count(*) from portal_imobiliarias),'imobs_acesso',(select count(distinct imob_id) from portal_imob_acessos),'vist',(select count(*) from portal_membros where ativo and papel='vistoriador'),'contest',(select count(*) from rv_contestacoes where situacao='aberta'),'resc',(select count(*) from portal_rescisoes where status='ativa'),'online',(select count(distinct email) from portal_acessos where em>now()-interval '15 minutes')),
'eventos',(select json_agg(json_build_array(e,extract(epoch from em)::bigint,tipo,'') order by em desc) from (
 (select 'entrou' e, em, papel tipo from portal_acessos where evento='entrou' and papel in ('imobiliaria','vistoriador') order by em desc limit 6) union all
 (select 'claude', max(em), 'claude' from rv_ia_custos) union all
 (select 'boleto', em, 'boleto' from cobd where st is distinct from 'ERRO' order by em desc limit 4) union all
 (select 'nota', em, 'nota' from nfd where st not in ('ERRO','CANCELED') order by em desc limit 4) union all
 (select 'alerta', ultima_vez, 'alerta' from rv_sentinela_ocorrencias order by ultima_vez desc limit 4)) q)) j
  ) q;
  if public.rv_mfa_ok() and coalesce(public.portal_meus_niveis() && array['master','financeiro']::text[], false) then
  select q.j into v_custos from (
with h as (select (now() at time zone 'America/Sao_Paulo')::date d),
base as (select least((select min(dia) from portal_agenda where dia >= date '2020-01-01'), (select d from h)) i0),
per(p,ini) as (select 'hoje', d from h union all select 'd7', d-6 from h union all select 'd30', d-29 from h union all select 'tudo', i0 from base),
ia as materialized (select (em at time zone 'America/Sao_Paulo')::date dia, origem, lote, vistoria_id, custo_brl v from rv_ia_custos),
rm as (select coalesce(sum(r.v),0) / nullif(sum(q.n),0) media from (select mes, sum(coalesce(valor_final,total)) v from portal_repasses_mes where status='pago' group by 1) r join lateral (select count(*) n from portal_vistorias v where v.mes=r.mes and v.ativo) q on true),
vi as materialized (select dia, count(*) n from portal_agenda where imovel not ilike 'TESTE%' and id not like 'treino-%' and id not like 'teste-%' group by 1),
f as materialized (select coalesce(pago_em, vencimento) dia, sum(valor) v from portal_financeiro where tipo='pagar' group by 1),
eq as (select coalesce(sum(coalesce(salario,0)*(1+coalesce(encargos_pct,0)/100)+coalesce(beneficios,0)),0)/30.0 dia from fin_pessoas where ativo),
c as materialized (select per.p, per.ini, (select coalesce(sum(n),0) from vi,h where dia between per.ini and d) vist,
  (select coalesce(sum(v),0) from ia where dia>=per.ini) ia, (select coalesce(sum(v),0) from f,h where dia between per.ini and d) contas from per)
select json_build_object('repasse_medio',(select round(media,2) from rm),
'periodos',(select json_object_agg(c.p, json_build_object('vistorias',c.vist,'ia',round(c.ia,2),'contas',round(c.contas,2),
 'repasse',round(c.vist*(select media from rm),2),'equipe',round((h.d-c.ini+1)*(select dia from eq),2),
 'total',round(c.ia+c.contas+c.vist*coalesce((select media from rm),0)+(h.d-c.ini+1)*(select dia from eq),2),
 'ia_vistoria',(select round(avg(s),2) from (select sum(v) s from ia where dia>=c.ini and vistoria_id is not null group by vistoria_id) z),
 'economia',(select round(coalesce(sum(v),0),2) from ia where dia>=c.ini and lote))) from c,h)) j
  ) q;
  end if;
  return jsonb_build_object('renova', v_renova, 'extra', v_extra, 'custos', v_custos);
end $ao_vivo$;
revoke all on function public.rv_renova_ao_vivo() from public, anon;
grant execute on function public.rv_renova_ao_vivo() to authenticated;
