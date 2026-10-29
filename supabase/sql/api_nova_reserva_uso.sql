-- API da Nova (nova-api): o limite por chave (dia e minuto) era contado em rv_api_autenticar, mas o uso só era gravado
-- no fim da chamada — várias chamadas ao mesmo tempo passavam todas antes de qualquer uma contar.
--   rv_api_autenticar_v2(p_hash, p_escopo) → jsonb: as mesmas respostas de rv_api_autenticar; nas rotas de IA, com a
--     chave travada (pg_advisory_xact_lock), conta e já RESERVA a chamada (linha em rv_api_uso com status 0) e devolve
--     uso_id. Reserva conta para o limite como chamada feita.
--   rv_api_finalizar_uso(p_uso_id, p_status, p_ms, p_tokens_entrada, p_tokens_saida): grava o status real na reserva
--     (e ultimo_uso da chave). Reserva que nunca for finalizada (função caiu) continua contando — a favor do limite.
-- rv_api_autenticar e rv_api_registrar_uso continuam iguais (rotas sem IA e compatibilidade).
-- Só chave de serviço. Aditivo: funções novas. Aplicado como migração "rv_api_nova_reserva_uso".

create or replace function public.rv_api_autenticar_v2(p_hash text, p_escopo text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  c public.rv_api_chaves;
  v_hoje timestamptz := date_trunc('day', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo';
  v_usados integer := 0;
  v_minuto integer := 0;
  v_por_minuto constant integer := 30;
  v_uso bigint;
begin
  perform public.rv_exigir_servico();
  select * into c from public.rv_api_chaves k where k.hash = lower(coalesce(p_hash, ''));
  if c.id is null then
    return jsonb_build_object('ok', false, 'codigo', 'chave_invalida');
  end if;
  if c.revogada_em is not null then
    return jsonb_build_object('ok', false, 'codigo', 'chave_revogada', 'chave_id', c.id);
  end if;
  if p_escopo is not null and not (p_escopo = any (c.escopos)) then
    return jsonb_build_object('ok', false, 'codigo', 'escopo_negado', 'chave_id', c.id, 'escopos', to_jsonb(c.escopos));
  end if;
  if p_escopo = any (public.rv_api_rotas_ia()) then
    -- Uma conferência por vez por chave: contar e reservar são atômicos.
    perform pg_advisory_xact_lock(hashtextextended('rv_api|' || c.id::text, 0));
    select count(*) filter (where u.em >= v_hoje),
           count(*) filter (where u.em >= now() - interval '60 seconds')
      into v_usados, v_minuto
      from public.rv_api_uso u
     where u.chave_id = c.id and u.em >= least(v_hoje, now() - interval '60 seconds')
       and u.rota = any (public.rv_api_rotas_ia()) and u.status not between 400 and 499;
    if v_usados >= c.limite_dia then
      return jsonb_build_object('ok', false, 'codigo', 'limite_diario', 'chave_id', c.id,
                                'limite_dia', c.limite_dia, 'usados_hoje', v_usados);
    end if;
    if v_minuto >= v_por_minuto then
      return jsonb_build_object('ok', false, 'codigo', 'limite_minuto', 'chave_id', c.id, 'por_minuto', v_por_minuto);
    end if;
    insert into public.rv_api_uso (chave_id, rota, status, ms)
    values (c.id, left(p_escopo, 40), 0, null)
    returning id into v_uso;
  end if;
  return jsonb_build_object('ok', true, 'chave_id', c.id, 'nome', c.nome, 'limite_dia', c.limite_dia,
                            'usados_hoje', v_usados, 'escopos', to_jsonb(c.escopos), 'uso_id', v_uso);
end $function$;
revoke execute on function public.rv_api_autenticar_v2(text, text) from public, anon, authenticated;
grant execute on function public.rv_api_autenticar_v2(text, text) to service_role;

create or replace function public.rv_api_finalizar_uso(p_uso_id bigint, p_status integer, p_ms integer,
                                                      p_tokens_entrada integer default null, p_tokens_saida integer default null)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_chave uuid;
begin
  perform public.rv_exigir_servico();
  update public.rv_api_uso u
     set status = coalesce(p_status, 0), ms = p_ms, tokens_entrada = p_tokens_entrada, tokens_saida = p_tokens_saida
   where u.id = p_uso_id and u.status = 0
  returning u.chave_id into v_chave;
  if v_chave is not null then
    update public.rv_api_chaves c set ultimo_uso = now() where c.id = v_chave;
  end if;
end $function$;
revoke execute on function public.rv_api_finalizar_uso(bigint, integer, integer, integer, integer) from public, anon, authenticated;
grant execute on function public.rv_api_finalizar_uso(bigint, integer, integer, integer, integer) to service_role;
