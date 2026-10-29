-- Corrida da IA no mesmo item (achado da auditoria):
--   * rv_ia_iniciar: trava (pg_advisory_xact_lock) por vistoria+item e, se já existe uma execução do mesmo item
--     sem concluido_em iniciada há menos de 10 min (a mesma janela de rv_ia_situacao.rodando), recusa com
--     SQLSTATE 'RV001' (hint = id da execução em andamento). A Edge Function painel-ia responde 200
--     {ok: true, em_andamento: true, codigo: 'em_andamento', aviso} — o painel pode só pular o item.
--   * rv_ia_gravar: a mesma trava por vistoria+item antes de substituir achados/correções.
-- Mantém o que veio de ia_sem_reescrever_liberada.sql (revisão fechada → RV002 / resultado descartado).
-- Aditivo: CREATE OR REPLACE. Aplicado como migração "rv_ia_uma_execucao_por_item".

create or replace function public.rv_ia_iniciar(p_vistoria_id uuid, p_item_id text, p_modelo text, p_por text)
 returns uuid
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v uuid;
  v_sit text;
begin
  perform public.rv_exigir_servico();
  -- Uma execução por vez para o mesmo item (ou a revisão geral) da mesma vistoria.
  perform pg_advisory_xact_lock(hashtextextended('rv_ia:' || p_vistoria_id::text || ':' || coalesce(nullif(p_item_id, ''), '*geral*'), 0));
  select r.situacao into v_sit from public.rv_revisoes r where r.vistoria_id = p_vistoria_id;
  if v_sit is not null and v_sit <> 'em_revisao' then
    raise exception 'A revisão desta vistoria não está aberta (situação: %). Reabra a revisão para a IA revisar de novo.', v_sit
      using errcode = 'RV002';
  end if;
  select x.id into v from public.rv_ia_execucoes x
   where x.vistoria_id = p_vistoria_id and x.item_id is not distinct from nullif(p_item_id, '')
     and x.concluido_em is null and x.erro is null and x.substituido_em is null
     and x.iniciado_em > now() - interval '10 minutes'
   order by x.iniciado_em desc limit 1;
  if v is not null then
    raise exception 'A IA já está revisando este item (execução %, iniciada há menos de 10 minutos).', v
      using errcode = 'RV001', hint = v::text;
  end if;
  insert into public.rv_ia_execucoes (vistoria_id, item_id, modelo, por)
  values (p_vistoria_id, nullif(p_item_id, ''), p_modelo, p_por) returning id into v;
  return v;
end $function$;

CREATE OR REPLACE FUNCTION public.rv_ia_gravar(p_execucao_id uuid, p_resultado jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  e record;
  v_escopo text;
  v_original text := coalesce(p_resultado ->> 'texto_original', '');
  v_texto text := btrim(coalesce(p_resultado ->> 'texto', ''));
  v_base text;
  v_corr uuid;
  v_sug integer := 0;
  v_ach integer := 0;
  a jsonb;
  v_de text;
  v_para text;
  v_pos integer;
  v_lib boolean;
  v_sit text;
  v_vist uuid;
  v_item text;
begin
  perform public.rv_exigir_servico();
  -- Duas gravações do mesmo item ao mesmo tempo se atropelavam (achados/correções substituídos pela metade).
  select x.vistoria_id, x.item_id into v_vist, v_item from public.rv_ia_execucoes x where x.id = p_execucao_id;
  if found then
    perform pg_advisory_xact_lock(hashtextextended('rv_ia:' || v_vist::text || ':' || coalesce(v_item, '*geral*'), 0));
  end if;
  select x.* into e from public.rv_ia_execucoes x where x.id = p_execucao_id for update;
  if not found then raise exception 'Execução da IA não encontrada.' using errcode = 'P0002'; end if;
  if e.concluido_em is not null then raise exception 'Execução da IA já encerrada.' using errcode = 'P0001'; end if;
  v_escopo := case when e.item_id is null then 'geral' else 'item' end;

  -- Revisão fechada (liberada / em contestação / encerrada): a IA não reescreve laudo liberado ou assinado.
  -- O resultado é descartado (a execução fica com erro) e a resposta diz por quê.
  select r.situacao into v_sit from public.rv_revisoes r where r.vistoria_id = e.vistoria_id;
  if v_sit is not null and v_sit <> 'em_revisao' then
    update public.rv_ia_execucoes x
       set concluido_em = now(), erro = 'fora_de_revisao: revisão ' || v_sit || ' — resultado descartado'
     where x.id = e.id;
    return jsonb_build_object('execucao_id', e.id, 'ignorado', true, 'motivo', 'fora_de_revisao', 'situacao', v_sit,
                              'achados', 0, 'correcao_id', null, 'sugestoes', 0, 'liberada', false);
  end if;

  -- Nova passada substitui (marca) os achados ainda em aberto da passada anterior.
  update public.rv_ia_achados x set substituido_em = now()
   where x.vistoria_id = e.vistoria_id and x.substituido_em is null and x.situacao = 'aberto'
     and x.escopo = v_escopo and (v_escopo = 'geral' or x.item_id = e.item_id);

  for a in select * from jsonb_array_elements(coalesce(p_resultado -> 'achados', '[]'::jsonb)) loop
    if exists (select 1 from public.rv_ia_achados x
                where x.vistoria_id = e.vistoria_id and x.substituido_em is null
                  and x.situacao in ('resolvido', 'ignorado')
                  and x.item_id is not distinct from coalesce(a ->> 'item_id', e.item_id)
                  and x.tipo = a ->> 'tipo' and x.descricao = a ->> 'descricao') then
      continue;
    end if;
    insert into public.rv_ia_achados (vistoria_id, execucao_id, escopo, ambiente_id, item_id, origem, tipo,
                                      gravidade, descricao, evidencia, foto_indice)
    values (e.vistoria_id, e.id, v_escopo,
            coalesce(a ->> 'ambiente_id', p_resultado ->> 'ambiente_id'),
            coalesce(a ->> 'item_id', e.item_id),
            coalesce(a ->> 'origem', 'ia'), a ->> 'tipo', a ->> 'gravidade', left(a ->> 'descricao', 2000),
            a -> 'evidencia', (a ->> 'foto_indice')::integer);
    v_ach := v_ach + 1;
  end loop;

  if v_escopo = 'item' then
    update public.rv_correcoes c set situacao = 'substituida'
     where c.vistoria_id = e.vistoria_id and c.item_id = e.item_id and c.origem = 'ia' and c.situacao = 'sugerida';
    v_base := v_original;
    if v_texto <> '' and v_texto <> btrim(v_original) then
      insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido, por,
                                       origem, situacao, tipo, alteracoes, avisos)
      values (e.vistoria_id, e.item_id, coalesce(p_resultado ->> 'ambiente', ''), coalesce(p_resultado ->> 'item', ''),
              v_original, v_texto, 'IA', 'ia', 'aplicada', 'escrita',
              (select coalesce(jsonb_agg(x), '[]'::jsonb) from jsonb_array_elements(coalesce(p_resultado -> 'alteracoes', '[]'::jsonb)) x
                where x ->> 'tipo' = 'escrita'),
              p_resultado -> 'avisos')
      returning id into v_corr;
      v_base := v_texto;
    end if;
    for a in select * from jsonb_array_elements(coalesce(p_resultado -> 'alteracoes', '[]'::jsonb)) x
              where x ->> 'tipo' = 'fato' loop
      v_de := coalesce(a ->> 'de', '');
      v_para := coalesce(a ->> 'para', '');
      v_pos := case when v_de = '' then 0 else position(v_de in v_base) end;
      if v_pos > 0 then
        insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido, por,
                                         origem, situacao, tipo, alteracoes)
        values (e.vistoria_id, e.item_id, coalesce(p_resultado ->> 'ambiente', ''), coalesce(p_resultado ->> 'item', ''),
                v_base, overlay(v_base placing v_para from v_pos for char_length(v_de)), 'IA', 'ia', 'sugerida', 'fato',
                jsonb_build_array(a));
        v_sug := v_sug + 1;
      else
        insert into public.rv_ia_achados (vistoria_id, execucao_id, escopo, ambiente_id, item_id, origem, tipo,
                                          gravidade, descricao, evidencia)
        values (e.vistoria_id, e.id, 'item', p_resultado ->> 'ambiente_id', e.item_id, 'ia', 'divergencia', 'media',
                'A IA sugere trocar "' || v_de || '" por "' || v_para || '" (' || coalesce(a ->> 'motivo', '') || ').',
                jsonb_build_object('alteracao', a));
        v_ach := v_ach + 1;
      end if;
    end loop;
  end if;

  update public.rv_ia_execucoes x
     set concluido_em = now(), avisos = p_resultado -> 'avisos',
         modelo = coalesce(p_resultado ->> 'modelo', x.modelo)
   where x.id = e.id;
  if v_escopo = 'geral' then
    update public.rv_revisoes r set ia_em = now(), atualizado_em = now() where r.vistoria_id = e.vistoria_id;
  end if;
  v_lib := public.rv_ia_tentar_liberar(e.vistoria_id);
  return jsonb_build_object('execucao_id', e.id, 'achados', v_ach, 'correcao_id', v_corr,
                            'sugestoes', v_sug, 'liberada', v_lib);
end $function$;
