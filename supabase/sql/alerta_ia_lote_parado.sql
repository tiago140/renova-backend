-- Alerta à equipe: a revisão da IA em lote parou (Tiago, 26/12/2026). De 21 a 24/12 a fila ficou travada e 19 vistorias
-- foram liberadas sem nenhuma revisão da IA, sem ninguém saber.
-- ADITIVO: 1 função e 1 rotina a cada 30 min. Só avisa (portal_notificacoes); não altera a fila nem gasta IA.
--
-- Parou = há item esperando na fila há mais de 2 h E nada foi enviado à IA nem concluído nas últimas 2 h.
-- Só o tempo de espera não serve: em dia cheio alguns itens passam de 2 h com a fila andando. No histórico de 25/11 a
-- 26/12 a regra teria avisado em 21/12 às 10:00, sem alarme de 10 a 18/12.
-- No máximo um aviso a cada 6 h enquanto continuar parada.
create or replace function public.rv_alerta_ia_lote_parado()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_desde timestamptz; v_itens integer; v_vist integer; v_codigos text; v_pausa boolean;
begin
  if not coalesce((public.rv_ia_lote_config() ->> 'ativo')::boolean, true) then return 0; end if; -- desligada de propósito
  select min(l.criado_em), count(*) into v_desde, v_itens from public.rv_ia_lote l where l.situacao = 'fila';
  if v_desde is null or v_desde > now() - interval '2 hours' then return 0; end if;
  if exists (select 1 from public.rv_ia_lote l
              where l.enviado_em > now() - interval '2 hours'
                 or (l.situacao = 'concluido' and l.concluido_em > now() - interval '2 hours')) then return 0; end if;
  if exists (select 1 from public.portal_notificacoes p
              where p.para = 'equipe' and p.ref = 'ia-lote-parado' and p.criado_em > now() - interval '6 hours') then return 0; end if;

  -- só as que ainda dá para segurar: revisão aberta
  select count(*), string_agg(x.cod, ', ' order by x.cod) filter (where x.n <= 10) into v_vist, v_codigos
    from (select coalesce(r.codigo_rv, 'sem código') cod, row_number() over (order by r.codigo_rv) n
            from public.rv_revisoes r
           where r.situacao = 'em_revisao'
             and exists (select 1 from public.rv_ia_lote l where l.vistoria_id = r.vistoria_id and l.situacao = 'fila')) x;
  if v_vist = 0 then return 0; end if;

  v_pausa := coalesce((public.rv_ia_politica() ->> 'automatico_pausado')::boolean, false);
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', 'REVISÃO DA IA PARADA',
          v_vist || ' vistoria(s) esperando a IA desde ' || to_char(v_desde at time zone 'America/Sao_Paulo', 'DD/MM HH24:MI')
          || ' (' || v_itens || ' itens na fila). '
          || case when v_pausa then 'Motivo: limite de gasto da IA atingido. ' else 'A fila não está andando: avise o Tiago. ' end
          || 'Antes de liberar, use "Revisar agora" ou confira com mais atenção: ' || v_codigos
          || case when v_vist > 10 then ' e mais ' || (v_vist - 10) else '' end || '.',
          'vistorias', 'ia-lote-parado');
  return 1;
end $$;
revoke all on function public.rv_alerta_ia_lote_parado() from public, anon, authenticated;

select cron.schedule('renova-alerta-ia-lote-parado', '*/30 * * * *', $$select public.rv_alerta_ia_lote_parado()$$)
 where not exists (select 1 from cron.job where jobname = 'renova-alerta-ia-lote-parado');
