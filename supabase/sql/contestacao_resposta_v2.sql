-- Contestação: a resposta "Corrigido" passa a corrigir o laudo de verdade e "Revistoria" passa a pedir o refazer
-- (antes rv_responder_apontamento só gravava a situação). Função NOVA, para não criar sobrecarga ambígua no
-- PostgREST; a antiga continua igual e é chamada por dentro (mesmas regras de fechamento da contestação).
--
--   rv_responder_apontamento_v2(p_apontamento_id uuid, p_resposta_situacao text,
--                               p_resposta text default null, p_texto_corrigido text default null) → jsonb
--     'mantido'    → só grava a resposta (igual à antiga).
--     'corrigido'  → exige p_texto_corrigido e apontamento de item: grava rv_correcoes (manual, aplicada,
--                    escrita; texto_original = texto vigente do item) — o PDF muda de hash e o próximo pedido
--                    gera uma versão nova; laudo já assinado só com a revisão reaberta (gatilho rv_correcoes_antes).
--     'revistoria' → cria um pedido rv_refazer pendente (o item, ou o ambiente inteiro) com o texto do apontamento;
--                    o app mostra o pedido ao vistoriador.
--   Resposta: {ok, situacao, correcao_id, refazer_id, contestacao_id, contestacao_situacao, revisao_situacao}.
-- Só gestor. Aditivo: função nova. Aplicado como migração "rv_contestacao_resposta_v2".

create or replace function public.rv_responder_apontamento_v2(p_apontamento_id uuid, p_resposta_situacao text,
                                                              p_resposta text default null,
                                                              p_texto_corrigido text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  a record;
  v_texto text := nullif(btrim(coalesce(p_texto_corrigido, '')), '');
  v_original text;
  v_corr uuid;
  v_ref uuid;
  v_csit text;
  v_rsit text;
begin
  perform public.rv_exigir_gestor();
  if p_resposta_situacao is null or p_resposta_situacao not in ('mantido', 'corrigido', 'revistoria') then
    raise exception 'Resposta inválida (mantido, corrigido ou revistoria).' using errcode = '22023';
  end if;
  select x.id, x.contestacao_id, x.ambiente_id, x.ambiente, x.item_id, x.item, x.texto, c.vistoria_id, v.snapshot
    into a
    from public.rv_apontamentos x
    join public.rv_contestacoes c on c.id = x.contestacao_id
    left join public.app_vistorias v on v.id = c.vistoria_id
   where x.id = p_apontamento_id and x.substituido_em is null
   for update of x;
  if not found then raise exception 'Apontamento não encontrado.' using errcode = 'P0002'; end if;

  if p_resposta_situacao = 'corrigido' then
    if v_texto is null then
      raise exception 'Informe o texto corrigido do item.' using errcode = '22023';
    end if;
    if a.item_id is null then
      raise exception 'Este apontamento não é de um item do laudo; responda "Mantido" explicando ou peça revistoria.'
        using errcode = '22023';
    end if;
    select c.texto_corrigido into v_original from public.rv_correcoes c
     where c.vistoria_id = a.vistoria_id and c.item_id = a.item_id and c.situacao in ('aplicada', 'aceita')
     order by c.em desc, c.id desc limit 1;
    if v_original is null then
      select i ->> 'descricao' into v_original
        from jsonb_array_elements(case when jsonb_typeof(a.snapshot -> 'itens') = 'array' then a.snapshot -> 'itens' else '[]'::jsonb end) i
       where i ->> 'id' = a.item_id limit 1;
    end if;
    if btrim(coalesce(v_original, '')) <> v_texto then
      insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido, por,
                                       origem, situacao, tipo, avisos)
      values (a.vistoria_id, a.item_id, coalesce(a.ambiente, ''), coalesce(a.item, ''), coalesce(v_original, ''), v_texto,
              public.app_meu_email(), 'manual', 'aplicada', 'escrita',
              jsonb_build_array('Correção feita na resposta à contestação (apontamento ' || a.id || ').'))
      returning id into v_corr;
    end if;
  elsif p_resposta_situacao = 'revistoria' then
    select f.id into v_ref from public.rv_refazer f
     where f.vistoria_id = a.vistoria_id and f.situacao = 'pendente'
       and f.item_id is not distinct from a.item_id and f.ambiente_id is not distinct from a.ambiente_id
     limit 1;
    if v_ref is null then
      insert into public.rv_refazer (vistoria_id, ambiente_id, item_id, motivo, situacao, por)
      values (a.vistoria_id, a.ambiente_id, a.item_id,
              left('Contestação: ' || coalesce(nullif(btrim(a.texto), ''), 'conferir no local')
                   || coalesce(' — ' || nullif(btrim(coalesce(p_resposta, '')), ''), ''), 2000),
              'pendente', public.app_meu_email())
      returning id into v_ref;
    end if;
  end if;

  perform public.rv_responder_apontamento(p_apontamento_id, p_resposta_situacao, p_resposta);
  select c.situacao into v_csit from public.rv_contestacoes c where c.id = a.contestacao_id;
  select r.situacao into v_rsit from public.rv_revisoes r where r.vistoria_id = a.vistoria_id;
  return jsonb_build_object('ok', true, 'situacao', p_resposta_situacao, 'correcao_id', v_corr, 'refazer_id', v_ref,
                            'contestacao_id', a.contestacao_id, 'contestacao_situacao', v_csit,
                            'revisao_situacao', v_rsit);
end $function$;
revoke execute on function public.rv_responder_apontamento_v2(uuid, text, text, text) from public, anon;
grant execute on function public.rv_responder_apontamento_v2(uuid, text, text, text) to authenticated;
