-- "Refazer" derruba a correção antiga do item que o vistoriador reescreveu.
--
-- Antes: rv_app_refazer_feito anulava as execuções da IA, mas as correções do painel (rv_correcoes
-- aplicada/aceita/sugerida) continuavam valendo por cima do texto novo que veio do app — o laudo
-- mostrava o texto antigo corrigido. Agora, no mesmo momento, as correções dos itens do pedido cujo
-- texto no app mudou (o texto atual não é o texto_original de nenhuma correção do item) passam a
-- 'substituida' (valor que já existe). Item que o vistoriador não mexeu mantém a correção.
-- Só "create or replace" da função; nada é apagado.

create or replace function public.rv_app_refazer_feito(p_refazer_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  f record;
  v_pend integer;
begin
  select x.*, v.vistoriador_email, v.snapshot into f
    from public.rv_refazer x join public.app_vistorias v on v.id = x.vistoria_id
   where x.id = p_refazer_id for update of x;
  if not found or lower(coalesce(f.vistoriador_email, '')) <> public.app_meu_email() or public.app_meu_email() = '' then
    raise exception 'Pedido para refazer não encontrado.' using errcode = 'P0002';
  end if;
  if f.situacao = 'pendente' then
    update public.rv_refazer x set situacao = 'feito' where x.id = p_refazer_id;
    update public.rv_ia_execucoes e set substituido_em = now()
     where e.vistoria_id = f.vistoria_id and e.substituido_em is null
       and (e.item_id is null
            or e.item_id = f.item_id
            or (f.item_id is null and e.item_id in (
                  select i ->> 'id' from jsonb_array_elements(coalesce(f.snapshot -> 'itens', '[]'::jsonb)) i
                   where i ->> 'ambiente_id' = f.ambiente_id)));
    -- Texto refeito no app vale mais que a correção antiga do painel.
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
  if v_pend = 0 then
    update public.rv_revisoes r set situacao = 'em_revisao', liberada_em = null, atualizado_em = now()
     where r.vistoria_id = f.vistoria_id and r.situacao <> 'em_revisao';
  end if;
  return jsonb_build_object('ok', true, 'pendentes', v_pend);
end $$;
