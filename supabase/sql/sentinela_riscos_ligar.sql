-- Liga o sentinela de riscos (rodar DEPOIS de sentinela_riscos.sql e só com o "pode aplicar" do Tiago).
-- NÃO APLICADO. A partir daqui saem e-mails. O destinatário fica só no banco: troque o marcador na hora de rodar e
-- não grave o endereço neste arquivo (com o marcador, a função recusa).

begin;
select public.rv_sentinela_ligar(array['<E-MAIL DO DESTINATARIO>']);
-- varredura a cada 10 min (minutos 4, 14, 24...: fora do minuto cheio, quando as outras rotinas rodam)
select cron.schedule('renova-sentinela', '4-59/10 * * * *', $$set statement_timeout = '20s'; set lock_timeout = '2s'; select public.rv_sentinela_varrer()$$);
-- vigia do sentinela e resumo diário, em rotina separada
select cron.schedule('renova-sentinela-vigia', '9,39 * * * *', $$set statement_timeout = '20s'; set lock_timeout = '2s'; select public.rv_sentinela_vigiar()$$);
commit;

-- Pausar tudo, sem apagar nada:     update public.rv_sentinela_config set ligado = false where id = 1;
-- Mudar uma regra:                  update public.rv_sentinela_regras set aviso = 'resumo' where chave = 'liberada_reaberta';   -- na_hora | resumo | desligada
-- Mudar um limite:                  update public.rv_sentinela_regras set limite = 200 where chave = 'link_volume';
-- Ver a saúde:                      select ligado, ultima_ok, ultima_ms, ultimo_erro from public.rv_sentinela_config;
--                                   select chave, ultimo_ms, erros_seguidos, ultimo_erro from public.rv_sentinela_regras order by ultimo_ms desc nulls last;
