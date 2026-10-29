-- rv_app_refazer_feito (app: "Refeito") reabria a revisão (em_revisao) a cada chamada sem pendências, até de vistoria
-- encerrada e até quando o pedido já estava feito (app reenviando). Agora reabre só quando ESTA chamada mudou um
-- pedido de pendente para feito e não sobrou nenhum pendente, e nunca a partir de 'encerrada'.
-- Resposta ganha 'reaberta' (boolean); 'ok' e 'pendentes' iguais.
-- A substituição das correções antigas pelo texto refeito marca a transação (rv.correcoes_sistema) para o gatilho
-- rv_correcoes_antes não barrar como "laudo assinado" (o refazer foi pedido pela Renova).
-- Aditivo: CREATE OR REPLACE.
-- Aplicado como migração "rv_app_refazer_feito_reabrir".

CREATE OR REPLACE FUNCTION public.rv_app_refazer_feito(p_refazer_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  f record;
  v_pend integer;
  v_mudou boolean := false;
  v_reaberta boolean := false;
begin
  select x.*, v.vistoriador_email, v.snapshot into f
    from public.rv_refazer x join public.app_vistorias v on v.id = x.vistoria_id
   where x.id = p_refazer_id for update of x;
  if not found or lower(coalesce(f.vistoriador_email, '')) <> public.app_meu_email() or public.app_meu_email() = '' then
    raise exception 'Pedido para refazer não encontrado.' using errcode = 'P0002';
  end if;
  if f.situacao = 'pendente' then
    update public.rv_refazer x set situacao = 'feito' where x.id = p_refazer_id;
    v_mudou := true;
    update public.rv_ia_execucoes e set substituido_em = now()
     where e.vistoria_id = f.vistoria_id and e.substituido_em is null
       and (e.item_id is null
            or e.item_id = f.item_id
            or (f.item_id is null and e.item_id in (
                  select i ->> 'id' from jsonb_array_elements(coalesce(f.snapshot -> 'itens', '[]'::jsonb)) i
                   where i ->> 'ambiente_id' = f.ambiente_id)));
    -- Texto refeito no app vale mais que a correção antiga do painel. Pedido de refazer aprovado pela Renova: a
    -- trava de laudo assinado (rv_correcoes_antes) não se aplica a esta substituição.
    perform set_config('rv.correcoes_sistema', 'on', true);
    update public.rv_correcoes c set situacao = 'substituida'
      from jsonb_array_elements(coalesce(f.snapshot -> 'itens', '[]'::jsonb)) i
     where c.vistoria_id = f.vistoria_id
       and c.situacao in ('aplicada', 'aceita', 'sugerida')
       and c.item_id = i ->> 'id'
       and (c.item_id = f.item_id or (f.item_id is null and i ->> 'ambiente_id' = f.ambiente_id))
       and btrim(coalesce(i ->> 'descricao', '')) <> ''
       and not exists (select 1 from public.rv_correcoes o
                        where o.vistoria_id = c.vistoria_id and o.item_id = c.item_id
                          and btrim(i ->> 'descricao') in (btrim(o.texto_original), btrim(o.texto_corrigido)));
  end if;
  select count(*) into v_pend from public.rv_refazer x where x.vistoria_id = f.vistoria_id and x.situacao = 'pendente';
  -- Reabre a revisão só quando ESTA chamada concluiu o último pedido pendente (repetir a chamada não reabre de novo)
  -- e nunca uma vistoria encerrada.
  if v_mudou and v_pend = 0 then
    update public.rv_revisoes r set situacao = 'em_revisao', liberada_em = null, atualizado_em = now()
     where r.vistoria_id = f.vistoria_id and r.situacao not in ('em_revisao', 'encerrada');
    v_reaberta := found;
  end if;
  return jsonb_build_object('ok', true, 'pendentes', v_pend, 'reaberta', v_reaberta);
end $function$;

create or replace function public.rv_correcoes_antes()
 returns trigger
 language plpgsql
 set search_path to ''
as $function$
begin
  -- Laudo assinado: o texto que a pessoa assinou não muda sem reabrir a revisão (exceto chave de serviço e as
  -- funções do banco que marcam rv.correcoes_sistema, como o "Refeito" do app).
  if not public.rv_eh_servico() and coalesce(current_setting('rv.correcoes_sistema', true), '') <> 'on'
     and public.rv_laudo_assinado_fechado(new.vistoria_id)
     and (tg_op = 'INSERT' and new.situacao in ('aplicada', 'aceita')
          or tg_op = 'UPDATE' and new.situacao is distinct from old.situacao
             and (new.situacao in ('aplicada', 'aceita') or old.situacao in ('aplicada', 'aceita'))) then
    raise exception 'Este laudo já foi assinado. Para corrigir o texto, reabra a revisão da vistoria (situação "Em revisão") e corrija de novo; as assinaturas continuam registradas com o texto que foi assinado.'
      using errcode = 'P0001';
  end if;
  if tg_op = 'INSERT' then
    if new.por is null or new.por = '' then new.por := coalesce(nullif(public.app_meu_email(), ''), 'IA'); end if;
    return new;
  end if;
  if new.situacao is distinct from old.situacao then
    new.decidido_por := coalesce(nullif(public.app_meu_email(), ''), 'IA');
    new.decidido_em := now();
    if new.situacao = 'aceita' then new.em := now(); end if;
  end if;
  return new;
end $function$;
