-- Custo medido no 1º dia (30/10/2026): o Sonnet com 4 fotos em TODO item saiu R$ 0,12–0,21 por item (estourou o teto
-- de R$ 20 do dia). A correção do texto com fotos volta para o Haiku; o Sonnet fica só no item crítico (a painel-ia
-- usa o modelo do nível crítico nele) e na revisão geral. (Aplicado em 30/10/2026.)
update public.rv_ajustes
   set valor = jsonb_set(valor, '{economico,painel_texto}', '"claude-haiku-5-5"'::jsonb)
 where chave = 'ia_modelos';

-- IA na hora: com o orçamento do dia (ou do mês) estourado a política cai no modo mínimo (Haiku, sem fotos). Uma
-- revisão "mínima" conta como feita e o item não seria revisto com as fotos depois — então a revisão automática espera
-- o orçamento voltar (o gestor ainda pode usar "Revisar agora" no painel). (Aplicado em 30/10/2026.)
create or replace function public.rv_ia_agora_ha_trabalho()
returns boolean language plpgsql stable security definer set search_path = '' as $$
declare v uuid; s jsonb;
begin
  if not coalesce((select (a.valor ->> 'ativo')::boolean from public.rv_ajustes a where a.chave = 'ia_agora'), false) then
    return false;
  end if;
  if coalesce(public.rv_ia_politica() ->> 'modo_efetivo', '') = 'minimo' then
    return false;
  end if;
  for v in select * from public.rv_ia_lote_candidatas() loop
    s := public.rv_ia_situacao(v);
    if jsonb_array_length(coalesce(s -> 'itens_pendentes', '[]'::jsonb)) > 0
       or not coalesce((s ->> 'geral_concluida')::boolean, false) then
      return true;
    end if;
  end loop;
  return false;
end $$;
revoke all on function public.rv_ia_agora_ha_trabalho() from public, anon, authenticated;
