-- Liberação automática pela IA: apontamento baixo ou médio não segura mais; vale para TODAS as imobiliárias
-- (decisão do Tiago, 25/11/2026 — antes: desligada por padrão, por imobiliária, e só com ZERO achados).
-- Continua segurando: apontamento ALTO em aberto, IA ainda rodando, sugestão de texto da IA esperando decisão,
-- bloqueios de rv_bloqueios_interno (pedido para refazer, fotos…) e conflito partes × garantia.
create or replace function public.rv_ia_tentar_liberar(p_vistoria_id uuid)
returns boolean language plpgsql security definer set search_path to '' as $$
declare
  v_sit text;
  v_imob text;
  s jsonb;
begin
  select x.situacao, x.imob_id into v_sit, v_imob from public.rv_revisoes x where x.vistoria_id = p_vistoria_id for update;
  if v_sit is distinct from 'em_revisao' then return false; end if;
  if v_imob is null then
    select a.imob_id into v_imob
      from public.app_vistorias v join public.portal_agenda a on a.id = v.agenda_id
     where v.id = p_vistoria_id;
  end if;
  if not public.rv_liberacao_auto_ligada(v_imob) then return false; end if;
  s := public.rv_ia_situacao(p_vistoria_id);
  if jsonb_array_length(s -> 'rodando') > 0 then return false; end if;
  -- Liberação sem humano: nenhum apontamento ALTO em aberto (baixo e médio não seguram) e nenhuma sugestão da IA pendente.
  if exists (select 1 from public.rv_ia_achados a
              where a.vistoria_id = p_vistoria_id and a.substituido_em is null and a.situacao = 'aberto'
                and a.gravidade = 'alta') then
    return false;
  end if;
  if exists (select 1 from public.rv_correcoes c
              where c.vistoria_id = p_vistoria_id and c.origem = 'ia' and c.situacao = 'sugerida') then
    return false;
  end if;
  if not (public.rv_bloqueios_interno(p_vistoria_id) ->> 'pode')::boolean then return false; end if;
  -- partes x garantia (fiador com "Seguro fiança"…): fica para a equipe
  if public.rv_partes_conflito_garantia(p_vistoria_id) then return false; end if;
  update public.rv_revisoes x
     set situacao = 'liberada', revisor_email = 'IA', liberada_em = now(), atualizado_em = now()
   where x.vistoria_id = p_vistoria_id;
  perform public.rv_pos_liberacao(p_vistoria_id, 'IA');
  return true;
end $$;

-- "Todas as imobiliárias" ligado.
update public.rv_ajustes set valor = 'true'::jsonb where chave = 'liberacao_automatica';
