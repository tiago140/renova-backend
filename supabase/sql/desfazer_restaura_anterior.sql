-- Desfazer correção da IA volta a anterior (20/12/2026).
-- Defeito (REVIST-2026-00489, Piso do Banheiro): ao desfazer a correção das 17:08, ela virou 'desfeita', mas a correção
-- anterior (16:27), que tinha virado 'substituida' quando a nova entrou, continuou 'substituida'. Sem correção vigente,
-- o item voltou ao texto do app, que era vazio: o item ficou em branco.
-- Agora, no gatilho rv_correcoes_antes, quando uma correção da IA vigente ('aplicada' ou 'aceita') vira 'desfeita':
--   1) a correção da IA do mesmo item que ela substituiu (a 'substituida' mais recente, gravada antes dela) volta a valer,
--      desde que nenhuma outra correção vigente do item seja mais nova que ela. Volta como no momento em que entrou:
--      escrita = 'aceita'; fato = 'aplicada' (para conferir de novo, como em rv_desfazer_substituicao).
--      O horário (em) dela não muda: a linha do tempo continua mostrando quando ela foi feita.
--   2) se não há o que restaurar nem outra correção vigente, e o texto de antes da correção desfeita (texto_original)
--      não é vazio e é diferente do texto do app, grava esse texto como correção manual 'aceita' (escrita), para o
--      item nunca ficar vazio quando havia texto.
-- Nada é apagado; só muda a situação ou entra uma linha nova. Não mexe em correções já gravadas (a REVIST-2026-00489
-- continua como está): vale só para os próximos "Desfazer".
-- Base: a definição em produção em 20/12/2026 (trava de laudo assinado com app_eh_gestor + rv_master_registrar).
-- Aditivo: CREATE OR REPLACE da função do gatilho; o gatilho já existe e não muda.

create or replace function public.rv_correcoes_antes()
returns trigger
language plpgsql
set search_path to ''
as $function$
declare
  v_ant public.rv_correcoes%rowtype;
  v_app text;
begin
  if not public.rv_eh_servico() and coalesce(current_setting('rv.correcoes_sistema', true), '') <> 'on'
     and public.rv_laudo_assinado_fechado(new.vistoria_id)
     and (tg_op = 'INSERT' and new.situacao in ('aplicada', 'aceita')
          or tg_op = 'UPDATE' and new.situacao is distinct from old.situacao
             and (new.situacao in ('aplicada', 'aceita') or old.situacao in ('aplicada', 'aceita'))) then
    if coalesce(public.app_eh_gestor(), false) then
      perform public.rv_master_registrar('corrigir_laudo_assinado', new.vistoria_id,
        jsonb_build_object('operacao', tg_op, 'item_id', new.item_id, 'situacao', new.situacao,
                           'situacao_anterior', to_jsonb(old) ->> 'situacao'));
    else
      raise exception 'Este laudo já foi assinado. Para corrigir o texto, reabra a revisão da vistoria (situação "Em revisão") e corrija de novo; as assinaturas continuam registradas com o texto que foi assinado.'
        using errcode = 'P0001';
    end if;
  end if;
  if tg_op = 'INSERT' then
    if new.por is null or new.por = '' then new.por := coalesce(nullif(public.app_meu_email(), ''), 'IA'); end if;
    if new.origem = 'ia' and new.situacao in ('aplicada', 'aceita') then
      update public.rv_correcoes c set situacao = 'substituida'
       where c.vistoria_id = new.vistoria_id and c.item_id = new.item_id and c.origem = 'ia'
         and c.situacao in ('aplicada', 'aceita');
      if new.situacao = 'aplicada' and coalesce(new.tipo, 'escrita') <> 'fato' then new.situacao := 'aceita'; end if;
    end if;
    return new;
  end if;
  if new.situacao is distinct from old.situacao then
    new.decidido_por := coalesce(nullif(public.app_meu_email(), ''), 'IA');
    new.decidido_em := now();
    if new.situacao = 'aceita' then
      if old.situacao = 'aplicada' and exists (select 1 from public.rv_correcoes c
                  where c.vistoria_id = new.vistoria_id and c.item_id = new.item_id and c.id <> new.id
                    and c.situacao in ('aplicada', 'aceita') and c.em > old.em) then
        new.situacao := 'substituida';
      elsif old.situacao is distinct from 'substituida' then
        -- restaurada ao desfazer a seguinte: mantém o horário em que foi feita
        new.em := now();
      end if;
    end if;

    -- Desfazer correção da IA vigente: volta a que ela substituiu ou, sem ela, o texto de antes
    if new.situacao = 'desfeita' and old.situacao in ('aplicada', 'aceita') and old.origem = 'ia' then
      select c.* into v_ant
        from public.rv_correcoes c
       where c.vistoria_id = old.vistoria_id and c.item_id = old.item_id and c.id <> old.id
         and c.origem = 'ia' and c.situacao = 'substituida' and c.em <= old.em
       order by c.em desc
       limit 1;
      if found and not exists (select 1 from public.rv_correcoes x
                                where x.vistoria_id = old.vistoria_id and x.item_id = old.item_id
                                  and x.id <> old.id and x.id <> v_ant.id
                                  and x.situacao in ('aplicada', 'aceita') and x.em >= v_ant.em) then
        update public.rv_correcoes c
           set situacao = case when coalesce(c.tipo, 'escrita') = 'fato' then 'aplicada' else 'aceita' end
         where c.id = v_ant.id;
      elsif not found
        and coalesce(btrim(old.texto_original), '') <> ''
        and not exists (select 1 from public.rv_correcoes x
                         where x.vistoria_id = old.vistoria_id and x.item_id = old.item_id
                           and x.id <> old.id and x.situacao in ('aplicada', 'aceita')) then
        select i ->> 'descricao' into v_app
          from public.app_vistorias v,
               jsonb_array_elements(case when jsonb_typeof(v.snapshot -> 'itens') = 'array'
                                         then v.snapshot -> 'itens' else '[]'::jsonb end) i
         where v.id = old.vistoria_id and i ->> 'id' = old.item_id
         limit 1;
        if coalesce(btrim(v_app), '') is distinct from btrim(old.texto_original) then
          insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido,
                                           origem, situacao, tipo, avisos)
          values (old.vistoria_id, old.item_id, old.ambiente, old.item, coalesce(v_app, ''), old.texto_original,
                  'manual', 'aceita', 'escrita',
                  jsonb_build_array('Texto de antes restaurado ao desfazer a correção da NOVA.'));
        end if;
      end if;
    end if;
  end if;
  return new;
end $function$;
