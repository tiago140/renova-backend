-- Ajuste do "Master sem travas" (master_sem_travas.sql), a pedido do dono: "liberar é liberar o que foi concluído".
-- O ADM master continua passando por cima de achados abertos, IA pendente, sugestões, refazer pendente, medidores
-- etc. (registrado em rv_master_acoes), mas NÃO libera vistoria que ainda não foi concluída/enviada pelo app
-- (status finalizadaAguardandoEnvio/enviada) — o bloqueio 'nao_concluida' (e 'inexistente') vale para todos.
--   * rv_bloqueios_duros(b): bloqueios que nem o master pula.
--   * rv_bloqueios_liberacao (master): pode = sem bloqueios duros; devolve também bloqueios_duros.
--   * rv_liberar (master): só força quando não há bloqueio duro; senão a mesma mensagem de erro de sempre.
--   * rv_definir_situacao (master): só cria a revisão ao liberar/encerrar (e o rv_liberar segura a não concluída).
-- Editar e gerar o PDF/página continuam sem trava para o master.
-- Aditivo: função nova e CREATE OR REPLACE. Aplicado como migração "rv_master_libera_so_concluida".

create or replace function public.rv_bloqueios_duros(b jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(x), '[]'::jsonb)
    from jsonb_array_elements(coalesce(b -> 'bloqueios', '[]'::jsonb)) x
   where x ->> 'codigo' in ('nao_concluida', 'inexistente')
$$;
revoke execute on function public.rv_bloqueios_duros(jsonb) from public, anon;
grant execute on function public.rv_bloqueios_duros(jsonb) to authenticated, service_role;

create or replace function public.rv_bloqueios_liberacao(vistoria_id uuid)
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare b jsonb; v_duros jsonb;
begin
  perform public.rv_exigir_gestor();
  b := public.rv_bloqueios_interno(rv_bloqueios_liberacao.vistoria_id);
  if coalesce(public.rv_eh_master(), false) then
    -- Master: só "vistoria não concluída no app" (e inexistente) segura; o resto só informa.
    v_duros := public.rv_bloqueios_duros(b);
    return b || jsonb_build_object('pode', jsonb_array_length(v_duros) = 0, 'master', true,
                                   'pode_sem_master', b -> 'pode', 'bloqueios_duros', v_duros);
  end if;
  return b;
end $function$;

create or replace function public.rv_liberar(vistoria_id uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_id uuid := rv_liberar.vistoria_id;
  r record;
  b jsonb;
  v_duros jsonb;
  v_forcado boolean := false;
begin
  perform public.rv_exigir_gestor();
  perform public.rv_garantir_revisao(v_id);
  select x.* into r from public.rv_revisoes x where x.vistoria_id = v_id for update;
  if not found then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0002';
  end if;
  if r.situacao <> 'em_revisao' then
    return jsonb_build_object('ok', true, 'ja_liberada', true, 'situacao', r.situacao, 'codigo_rv', r.codigo_rv,
                              'liberada_em', r.liberada_em, 'revisor_email', r.revisor_email);
  end if;
  b := public.rv_bloqueios_interno(v_id);
  if not (b ->> 'pode')::boolean then
    v_duros := public.rv_bloqueios_duros(b);
    if coalesce(public.rv_eh_master(), false) and jsonb_array_length(v_duros) = 0 then
      -- ADM master: libera o que já foi concluído no app, passando por cima do resto; registra o que estava pendente.
      v_forcado := true;
      perform public.rv_master_registrar('liberar_forcado', v_id, jsonb_build_object('bloqueios', b -> 'bloqueios'));
    else
      raise exception 'Não é possível liberar: %',
        (select string_agg(x ->> 'mensagem', ' ')
           from jsonb_array_elements(case when coalesce(public.rv_eh_master(), false) then v_duros
                                          else b -> 'bloqueios' end) x)
        using errcode = 'P0001', detail = (b -> 'bloqueios')::text;
    end if;
  end if;
  update public.rv_revisoes x
     set situacao = 'liberada', revisor_email = public.app_meu_email(), liberada_em = now(), atualizado_em = now()
   where x.vistoria_id = v_id;
  perform public.rv_pos_liberacao(v_id, public.app_meu_email());
  return jsonb_build_object('ok', true, 'ja_liberada', false, 'situacao', 'liberada', 'codigo_rv', r.codigo_rv,
                            'liberada_em', now(), 'revisor_email', public.app_meu_email(),
                            'forcado_master', v_forcado,
                            'bloqueios_ignorados', case when v_forcado then b -> 'bloqueios' else '[]'::jsonb end);
end $function$;

create or replace function public.rv_definir_situacao(vistoria_id uuid, situacao text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_id uuid := rv_definir_situacao.vistoria_id;
  v_nova text := rv_definir_situacao.situacao;
  v_atual text;
  v_master boolean := coalesce(public.rv_eh_master(), false);
begin
  perform public.rv_exigir_gestor();
  if v_nova not in ('em_revisao', 'liberada', 'em_contestacao', 'encerrada') then
    raise exception 'Situação inválida.' using errcode = '22023';
  end if;
  -- Master: garante a revisão só quando vai liberar/encerrar (rv_liberar ainda exige vistoria concluída).
  if v_master and v_nova <> 'em_revisao' then perform public.rv_garantir_revisao(v_id); end if;
  select x.situacao into v_atual from public.rv_revisoes x where x.vistoria_id = v_id for update;
  if v_atual is null then
    raise exception 'Esta vistoria ainda não entrou em revisão (não foi concluída no app).' using errcode = 'P0001';
  end if;
  if v_nova = 'liberada' and v_atual = 'em_revisao' then
    return public.rv_liberar(v_id);
  end if;
  if v_nova in ('em_contestacao', 'encerrada') and v_atual = 'em_revisao' then
    if not v_master then
      raise exception 'Libere a vistoria antes.' using errcode = 'P0001';
    end if;
    perform public.rv_liberar(v_id); -- master: libera (forçado se preciso) e segue para a situação pedida
  end if;
  update public.rv_revisoes x
     set situacao = v_nova, atualizado_em = now(),
         liberada_em = case when v_nova = 'em_revisao' then null else x.liberada_em end
   where x.vistoria_id = v_id;
  return jsonb_build_object('ok', true, 'situacao', v_nova);
end $function$;
