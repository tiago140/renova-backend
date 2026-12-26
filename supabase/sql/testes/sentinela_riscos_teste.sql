-- Testes do sentinela em banco local de mentira (ver sentinela_riscos_testar.sh). Nunca rodar em produção.
\set ON_ERROR_STOP on
create function pg_temp.confere(p_nome text, p_ok boolean) returns void language plpgsql as $$ begin if p_ok is not true then raise exception 'FALHOU: %', p_nome; end if; raise notice 'ok: %', p_nome; end $$;
create function pg_temp.emails() returns bigint language sql as $$ select count(*) from public.portal_emails where origem = 'seguranca:sentinela' $$;
-- outra varredura "10 minutos depois": envelhece o que já foi gravado (now() é fixo dentro da transação)
create function pg_temp.passa(p interval) returns void language sql as $$
  update public.rv_sentinela_ocorrencias set email_em = email_em - p, ultima_vez = ultima_vez - p, primeira_vez = primeira_vez - p;
  update public.rv_sentinela_envios set em = em - p; update public.rv_sentinela_config set ultima_ok = ultima_ok - p $$;

begin;
select pg_temp.confere('nasce desligado', (public.rv_sentinela_varrer() ->> 'ligado') = 'false');
do $$ begin perform public.rv_sentinela_ligar(array['<E-MAIL DO DESTINATARIO>']); raise exception 'aceitou o marcador'; exception when raise_exception then if sqlerrm not like 'Informe%' then raise; end if; end $$;
insert into public.portal_contas_receb (id, nome, banco) values (901, 'BANCO TESTE', 'X'), (902, 'BANCO TESTE', 'X'); -- nome repetido não pode impedir de ligar
select public.rv_sentinela_ligar(array['destino@exemplo.test']);
update public.rv_sentinela_config set ativado_em = now() - interval '3 days';
select pg_temp.confere('toda regra roda sem erro', (public.rv_sentinela_varrer() ->> 'erros') = '0');
select pg_temp.confere('sem achado, sem e-mail', pg_temp.emails() = 0);

-- cada achado vira um e-mail, e só um
insert into public.portal_auditoria (quem, tabela, chave, op, campos, antes, depois) values ('a@exemplo.test', 'gestores', 'b@exemplo.test', 'update', array['papel'], '{"papel":"administrativo"}', '{"papel":"master"}');
insert into public.rv_vistorias_apagadas_log (codigo, endereco, por) values ('TESTE-1', 'Rua Inventada, 1', 'a@exemplo.test');
select public.rv_sentinela_varrer();
select pg_temp.confere('um e-mail por ocorrência', pg_temp.emails() = 2);
select pg_temp.confere('texto completo', (select texto like '%O QUE HOUVE%QUANDO%QUEM%ONDE CONFERIR%O QUE FAZER%' from public.portal_emails order by id limit 1));
select public.rv_sentinela_varrer();
select pg_temp.confere('repetida não manda de novo', pg_temp.emails() = 2);

-- piora: contagem dobra depois de 1 h
insert into public.rv_links (id, tipo, papel) values ('00000000-0000-0000-0000-000000000001', 'contestacao', 'inquilino');
insert into public.rv_link_acessos (link_id, ip) select '00000000-0000-0000-0000-000000000001', '10.0.0.1' from generate_series(1, 130);
select public.rv_sentinela_varrer();
select pg_temp.confere('link em volume anormal avisa', pg_temp.emails() = 3);
insert into public.rv_link_acessos (link_id, ip) select '00000000-0000-0000-0000-000000000001', '10.0.0.1' from generate_series(1, 200);
select public.rv_sentinela_varrer();
select pg_temp.confere('piora antes de 1 h espera', pg_temp.emails() = 3);
select pg_temp.passa(interval '61 minutes');
select public.rv_sentinela_varrer();
select pg_temp.confere('piora reavisa', pg_temp.emails() = 4 and (select texto like '%a situação piorou%' from public.portal_emails order by id desc limit 1));
select pg_temp.confere('texto usa locatário', (select detalhe like '%do locatário%' from public.rv_sentinela_ocorrencias where regra = 'link_volume'));

-- teto por hora com um só e-mail de excedente
select pg_temp.passa(interval '61 minutes');
insert into public.rv_master_acoes (email, acao, vistoria_id, detalhe) select 'a@exemplo.test', 'liberar_forcado', gen_random_uuid(), '{"bloqueios":[{"codigo":"nao_concluida"}]}' from generate_series(1, 25);
select public.rv_sentinela_varrer();
select pg_temp.confere('teto: 9 individuais e 1 excedente', pg_temp.emails() = 14 and (select count(*) = 1 from public.rv_sentinela_envios where tipo = 'excedente'));
select pg_temp.confere('nenhuma ocorrência fica sem aviso', not exists (select 1 from public.rv_sentinela_ocorrencias o join public.rv_sentinela_regras r on r.chave = o.regra where r.aviso = 'na_hora' and o.email_em is null));
insert into public.rv_imobs_apagadas (imob_id, nome, por) values ('x', 'Imobiliária Inventada', 'a@exemplo.test');
select public.rv_sentinela_varrer();
select pg_temp.confere('com o teto cheio, espera e não perde', pg_temp.emails() = 14 and exists (select 1 from public.rv_sentinela_ocorrencias where regra = 'imobiliaria_apagada' and email_em is null));
select pg_temp.passa(interval '61 minutes');
select public.rv_sentinela_varrer();
select pg_temp.confere('sai na hora seguinte', pg_temp.emails() = 15);

-- situação contínua: um e-mail enquanto dura, outro se voltar depois de 24 h
select pg_temp.passa(interval '61 minutes');
insert into public.portal_sync_log (origem, destino, assunto, detalhe, ok) values ('drive', 'portal', 'erro imob', '{"arquivo":"X.xlsx","erro":"data inválida"}', false);
select public.rv_sentinela_varrer(); select public.rv_sentinela_varrer();
select pg_temp.confere('contínua avisa uma vez', pg_temp.emails() = 16);
select pg_temp.passa(interval '25 hours');
select public.rv_sentinela_registrar('integracao_falha', (select chave from public.rv_sentinela_ocorrencias where regra = 'integracao_falha'), null, 'Integração com erro', 'x', 'x', now(), 1);
select public.rv_sentinela_enviar();
select pg_temp.confere('voltou depois de 24 h: episódio e e-mail novos', pg_temp.emails() = 17 and (select episodios = 2 from public.rv_sentinela_ocorrencias where regra = 'integracao_falha'));

-- mudanças no banco, Pix e dinheiro sem registro
update public.rv_sentinela_config set ultima_ok = now(); 
create function public.funcao_teste_aberta() returns int language sql security definer as 'select 1';
grant execute on function public.funcao_teste_aberta() to anon;
create table public.tabela_teste_aberta (id int);
insert into public.portal_membros_dados (email, pix_chave) values ('v@exemplo.test', 'chave-inventada');
insert into public.portal_imobiliarias (id, precos) values ('i1', '{"a":1}');
select public.rv_sentinela_varrer();
select pg_temp.confere('função aberta, tabela sem proteção, banco e Pix', (select count(distinct regra) = 4 from public.rv_sentinela_ocorrencias where regra in ('funcao_aberta', 'tabela_sem_rls', 'banco_alterado', 'pix_alterado')));
select pg_temp.confere('Pix não aparece em lugar nenhum', not exists (select 1 from public.rv_sentinela_ocorrencias o where o::text like '%chave-inventada%') and not exists (select 1 from public.rv_sentinela_estado e where e::text like '%chave-inventada%') and not exists (select 1 from public.portal_emails e where e::text like '%chave-inventada%'));
update public.portal_imobiliarias set precos = '{"a":2}' where id = 'i1';
select public.rv_sentinela_varrer();
select pg_temp.confere('preço mudado direto no banco', exists (select 1 from public.rv_sentinela_ocorrencias where regra = 'dinheiro_sem_registro'));

-- exclusão em massa pelos contadores; contador zerado (reinício do banco) não dispara
update public.rv_sentinela_estado set valor = '0|0' where tipo = 'linhas' and objeto = 'public.gestores';
select pg_temp.confere('fotografia tem os contadores', (select count(*) > 5 from public.rv_sentinela_estado where tipo = 'linhas'));
update public.rv_sentinela_estado set valor = '900|0' where tipo = 'linhas' and objeto = 'public.rv_links';
select pg_temp.confere('contador zerado não dispara', not exists (select 1 from public.rv_sentinela_detectar('exclusao_massa', now(), now(), 20)));
update public.rv_sentinela_estado set valor = '-50|0' where tipo = 'linhas' and objeto = 'public.rv_links';
select pg_temp.confere('50 apagadas disparam', exists (select 1 from public.rv_sentinela_detectar('exclusao_massa', now(), now(), 20) where o_n >= 50));
update public.rv_sentinela_estado set valor = '0|300' where tipo = 'linhas' and objeto = 'public.portal_lotes';
select pg_temp.confere('tabela esvaziada dispara', exists (select 1 from public.rv_sentinela_detectar('exclusao_massa', now(), now(), 20) where o_titulo = 'Tabela esvaziada'));

-- conta desativada: ex-master que segue vistoriador não dispara; quem saiu de tudo dispara
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000a1', 'ex@exemplo.test'), ('00000000-0000-0000-0000-0000000000a2', 'saiu@exemplo.test');
insert into auth.sessions (user_id, created_at) select id, now() - interval '5 minutes' from auth.users;
insert into public.rv_masters (email, ativo) values ('ex@exemplo.test', false), ('saiu@exemplo.test', false);
insert into public.portal_membros (email, papel, ativo) values ('ex@exemplo.test', 'vistoriador', true);
select pg_temp.confere('conta desativada sem falso alarme', (select count(*) = 1 and max(o_quem) = 'saiu@exemplo.test' from public.rv_sentinela_detectar('conta_desativada', now() - interval '1 hour', now())));

-- rotinas falhando: uma é uma, muitas viram um aviso só
insert into cron.job (jobid, jobname, schedule, command) select g, 'rotina-' || g, '* * * * *', 'x' from generate_series(1, 6) g;
insert into cron.job_run_details (jobid, status, return_message, start_time) select 1, 'failed', 'erro inventado', now() - interval '5 minutes' from generate_series(1, 4);
select pg_temp.confere('uma rotina falhando', (select count(*) = 1 and max(o_chave) = 'rotina-1' from public.rv_sentinela_detectar('cron_falhando', now() - interval '40 minutes', now(), 3)));
insert into cron.job_run_details (jobid, status, start_time) select g, 'failed', now() - interval '5 minutes' from generate_series(2, 6) g, generate_series(1, 4);
select pg_temp.confere('queda geral vira um aviso só', (select count(*) = 1 and max(o_chave) = 'geral' from public.rv_sentinela_detectar('cron_falhando', now() - interval '40 minutes', now(), 3)));

-- regra quebrada não derruba as outras e é denunciada
alter table public.rv_exclusoes rename column por to por_quebrado;
select pg_temp.confere('uma regra quebrada, uma falha', (public.rv_sentinela_varrer() ->> 'erros') = '1');
select public.rv_sentinela_varrer(); select public.rv_sentinela_varrer();
select pg_temp.confere('regra quebrada é denunciada', exists (select 1 from public.rv_sentinela_ocorrencias where regra = 'sentinela_parado' and chave = 'regra:item_excluido'));
alter table public.rv_exclusoes rename column por_quebrado to por;

-- vistoria liberada alterada: data perto não avisa, item alterado avisa
insert into public.rv_auditoria (quem, tabela, chave, op, campos, antes, depois) values
 ('a@exemplo.test', 'rv_revisoes', 'v1', 'update', array['data_laudo'], '{"situacao":"liberada","data_laudo":"2026-01-10"}', '{"situacao":"liberada","data_laudo":"2026-01-12"}'),
 ('a@exemplo.test', 'rv_revisoes', 'v2', 'update', array['situacoes_itens'], '{"situacao":"liberada"}', '{"situacao":"liberada","codigo_rv":"TESTE-2"}');
select pg_temp.confere('liberada alterada', (select count(*) = 1 and max(o_titulo) like '%TESTE-2' from public.rv_sentinela_detectar('liberada_alterada', now() - interval '1 hour', now(), 10)));
-- consultas repetidas de CPF e erro novo do aplicativo em 3 celulares
insert into public.rv_publico_limite values ('consulta:x', now() - interval '5 minutes', 16), ('consulta:y', now() - interval '5 minutes', 15);
select pg_temp.confere('CPF repetido', (select count(*) = 1 from public.rv_sentinela_detectar('chamada_negada', now() - interval '1 hour', now())));
insert into public.app_erros (email, versao, erro) select 'p' || g || '@exemplo.test', 'apk-1', 'Falha inventada ' || g from generate_series(1, 3) g;
insert into public.app_erros (email, erro) select 'p' || g || '@exemplo.test', 'Sem internet.' from generate_series(1, 5) g;
select pg_temp.confere('erro novo do aplicativo', (select count(*) = 1 from public.rv_sentinela_detectar('erro_app', now() - interval '1 hour', now(), 3)));

-- sentinela parado e resumo diário
update public.rv_sentinela_config set ultima_ok = now() - interval '2 hours', resumo_hora = 0;
select pg_temp.passa(interval '61 minutes');
select pg_temp.confere('vigia acusa parada e manda o resumo', public.rv_sentinela_vigiar() = '{"parado": true, "resumo": true}');
select pg_temp.confere('resumo só uma vez por dia', (public.rv_sentinela_vigiar() ->> 'resumo') = 'false');

-- assuntos não podem acionar selo ou botão de pagamento do modelo de e-mail
select pg_temp.confere('assunto neutro', not exists (select 1 from public.portal_emails where origem = 'seguranca:sentinela' and assunto ~* 'cobran|boleto|vence hoje|repasse.*pago'));
select pg_temp.confere('vocabulário', not exists (select 1 from public.portal_emails where origem = 'seguranca:sentinela' and (assunto || texto) ~* 'laudo|inquilino'));

-- acesso
select pg_temp.confere('sem execução pela API', not exists (select 1 from pg_proc p, unnest(array['anon', 'authenticated']) r where p.proname like 'rv\_sentinela\_%' and has_function_privilege(r, p.oid, 'execute') and not (r = 'authenticated' and p.proname = 'rv_sentinela_lista')));
select pg_temp.confere('tabelas fechadas', not exists (select 1 from pg_class c, unnest(array['anon', 'authenticated']) r where c.relname like 'rv\_sentinela\_%' and c.relkind = 'r' and (has_table_privilege(r, c.oid, 'select') or not c.relrowsecurity)));
do $$ begin perform public.rv_sentinela_lista(); raise exception 'leu sem ser gestor'; exception when insufficient_privilege then null; end $$;
set local teste.gestor = 'sim';
select pg_temp.confere('gestor lê', jsonb_array_length(public.rv_sentinela_lista() -> 'ocorrencias') > 5);
\if :{?exemplo}
select assunto || E'\n\n' || texto from public.portal_emails where assunto like '%Link%' order by id limit 1 \g /dev/stderr
select assunto || E'\n\n' || texto from public.portal_emails where assunto like '%resumo%' \g /dev/stderr
\endif
rollback;
