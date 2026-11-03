-- Liberação automática pela IA também respeita "partes x garantia" (Tiago, 03/11/2026): fiador só com garantia Fiador,
-- caucionante só com Caução. Com conflito, a IA não libera sozinha e o laudo fica para a equipe (o painel mostra o aviso
-- e trava o Liberar). Aditivo: 1 função nova + a mesma rv_ia_tentar_liberar com uma checagem a mais.

create or replace function public.rv_partes_conflito_garantia(p_vistoria_id uuid)
returns boolean language plpgsql stable security definer set search_path = '' as $$
declare
  v_gar text;
  v_partes jsonb;
begin
  select coalesce(a.garantia, l.garantia) into v_gar
    from public.app_vistorias v
    left join public.portal_agenda a on a.id = v.agenda_id
    left join public.rv_locacoes l on l.id = a.locacao_id
   where v.id = p_vistoria_id;
  if coalesce(v_gar, '') = '' then return false; end if;           -- sem garantia informada: não trava
  begin
    v_partes := public.rv_vistoria_partes_interno(p_vistoria_id, 0) -> 'partes';
  exception when others then
    return false;
  end;
  if v_partes is null or jsonb_typeof(v_partes) <> 'array' then return false; end if;
  return exists (
    select 1 from jsonb_array_elements(v_partes) p
     where (p ->> 'papel' = 'fiador' and v_gar <> 'fiador')
        or (p ->> 'papel' = 'caucionante' and v_gar <> 'caucao'));
end $$;
revoke all on function public.rv_partes_conflito_garantia(uuid) from public, anon;
grant execute on function public.rv_partes_conflito_garantia(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.rv_ia_tentar_liberar(p_vistoria_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- Liberação sem humano: nenhum achado em aberto (nem de gravidade baixa) e nenhuma sugestão da IA pendente.
  if exists (select 1 from public.rv_ia_achados a
              where a.vistoria_id = p_vistoria_id and a.substituido_em is null and a.situacao = 'aberto') then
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
end $function$;
