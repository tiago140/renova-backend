-- IA com intervenção (29/10/2026, pedido do Tiago): no primeiro "Revisar com a IA" o texto de cada item já sai
-- corrigido no padrão — escrita E informação (termo oficial, ordem do molde, o que os campos e a ficha dizem e o texto
-- não trazia) — numa correção só por item, 'aplicada' (o laudo já mostra o texto novo). O revisor confere: Aceitar
-- (vira 'aceita') ou Desfazer (vira 'desfeita', volta o texto anterior). Correção da IA que muda informação
-- (tipo 'fato') e ainda não foi aceita BLOQUEIA a liberação (código 'correcoes_ia'), inclusive a automática.
-- Antes: fato da IA virava 'sugerida' (uma linha por troca) e o texto do laudo só mudava depois de aceitar.

create or replace function public.rv_ia_gravar(p_execucao_id uuid, p_resultado jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  e record;
  v_escopo text;
  v_original text := coalesce(p_resultado ->> 'texto_original', '');
  v_texto text := btrim(coalesce(p_resultado ->> 'texto', ''));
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
  v_fato boolean := false;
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
    -- sugestões antigas (modelo anterior) do item saem: a correção nova já traz tudo
    update public.rv_correcoes c set situacao = 'substituida'
     where c.vistoria_id = e.vistoria_id and c.item_id = e.item_id and c.origem = 'ia' and c.situacao = 'sugerida';
    if v_texto <> '' then
      -- troca de fato que a IA listou mas não aplicou no texto (resposta no formato antigo): aplica aqui
      for a in select * from jsonb_array_elements(coalesce(p_resultado -> 'alteracoes', '[]'::jsonb)) x
                where x ->> 'tipo' = 'fato' loop
        v_fato := true;
        v_de := coalesce(a ->> 'de', '');
        v_para := coalesce(a ->> 'para', '');
        if v_para <> '' and position(v_para in v_texto) > 0 then
          continue;   -- já está no texto
        end if;
        v_pos := case when v_de = '' then 0 else position(v_de in v_texto) end;
        if v_pos > 0 then
          v_texto := overlay(v_texto placing v_para from v_pos for char_length(v_de));
        elsif v_de <> '' or v_para <> '' then
          insert into public.rv_ia_achados (vistoria_id, execucao_id, escopo, ambiente_id, item_id, origem, tipo,
                                            gravidade, descricao, evidencia)
          values (e.vistoria_id, e.id, 'item', p_resultado ->> 'ambiente_id', e.item_id, 'ia', 'divergencia', 'media',
                  'A IA sugere trocar "' || v_de || '" por "' || v_para || '" (' || coalesce(a ->> 'motivo', '') || ').',
                  jsonb_build_object('alteracao', a));
          v_ach := v_ach + 1;
        end if;
      end loop;
      v_texto := btrim(v_texto);
    end if;
    if v_texto <> '' and v_texto <> btrim(v_original) then
      -- uma correção só por item, já aplicada (o laudo mostra o texto novo); fato = muda informação, espera Aceitar
      insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido, por,
                                       origem, situacao, tipo, alteracoes, avisos)
      values (e.vistoria_id, e.item_id, coalesce(p_resultado ->> 'ambiente', ''), coalesce(p_resultado ->> 'item', ''),
              v_original, v_texto, 'IA', 'ia', 'aplicada', case when v_fato then 'fato' else 'escrita' end,
              coalesce(p_resultado -> 'alteracoes', '[]'::jsonb), p_resultado -> 'avisos')
      returning id into v_corr;
      v_sug := case when v_fato then 1 else 0 end;
    end if;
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
end $$;
revoke all on function public.rv_ia_gravar(uuid, jsonb) from public, anon, authenticated;

-- Bloqueio novo: correção da IA que muda informação, ainda não aceita (nem desfeita).
do $$
declare d text := pg_get_functiondef('public.rv_bloqueios_interno(uuid)'::regprocedure);
begin
  if d like '%correcoes_ia%' then return; end if;
  d := replace(d, $x$  select count(*) into n from public.rv_refazer r where r.vistoria_id = p_vistoria_id and r.situacao = 'pendente';$x$,
               $x$  select count(*) into n from public.rv_correcoes c
   where c.vistoria_id = p_vistoria_id and c.origem = 'ia' and c.tipo = 'fato' and c.situacao = 'aplicada';
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'correcoes_ia', 'quantidade', n,
                                 'mensagem', n || ' texto(s) corrigido(s) pela IA com mudança de informação para conferir (Aceitar ou Desfazer).');
  end if;
  select count(*) into n from public.rv_refazer r where r.vistoria_id = p_vistoria_id and r.situacao = 'pendente';$x$);
  if d not like '%correcoes_ia%' then raise exception 'rv_bloqueios_interno: trecho não encontrado'; end if;
  execute d;
end $$;
