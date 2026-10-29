-- Medidores conferidos também no servidor (antes só o app travava).
-- O laudo não é liberado enquanto algum medidor (energia, água, gás) não tiver
-- 2 fotos confirmadas ou a marcação "não possui" no retrato da vistoria.
-- Vale para vistorias criadas a partir de 28/10/2026 (as anteriores não travam).
-- Aditivo: só acrescenta um bloqueio em rv_bloqueios_interno.

create or replace function public.rv_medidores_faltando(p_vistoria_id uuid)
returns text[]
language sql
stable
security definer
set search_path to ''
as $$
  select coalesce(array_agg(t.rotulo order by t.ordem), '{}')
    from (values ('energia', 'energia', 1), ('agua', 'água', 2), ('gas', 'gás', 3)) as t(tipo, rotulo, ordem)
    join public.app_vistorias v on v.id = p_vistoria_id
   where not exists (
           select 1 from jsonb_array_elements(coalesce(v.snapshot -> 'medidores', '[]'::jsonb)) m
            where m ->> 'tipo' = t.tipo and coalesce(m ->> 'nao_possui', '0') in ('1', 'true'))
     and (select count(*) from public.app_fotos f
           where f.vistoria_id = v.id and f.item_id = 'medidor:' || v.id || ':' || t.tipo
             and coalesce(f.confirmada, false) and coalesce(f.midia, 'foto') = 'foto') < 2;
$$;

create or replace function public.rv_bloqueios_interno(p_vistoria_id uuid)
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare
  b jsonb := '[]'::jsonb;
  n integer;
  s jsonb;
  v_status text;
  v_criado timestamptz;
  v_med text[];
begin
  select v.status, v.criado_em into v_status, v_criado from public.app_vistorias v where v.id = p_vistoria_id;
  if v_status is null then
    return jsonb_build_object('pode', false, 'bloqueios', jsonb_build_array(jsonb_build_object(
      'codigo', 'inexistente', 'quantidade', 1, 'mensagem', 'Vistoria não encontrada.')));
  end if;
  if v_status not in ('finalizadaAguardandoEnvio', 'enviada') then
    b := b || jsonb_build_object('codigo', 'nao_concluida', 'quantidade', 1,
                                 'mensagem', 'A vistoria ainda não foi concluída no app.');
  end if;
  if v_criado >= timestamptz '2026-10-28 00:00:00-03' then
    v_med := public.rv_medidores_faltando(p_vistoria_id);
    if cardinality(v_med) > 0 then
      b := b || jsonb_build_object('codigo', 'medidores', 'quantidade', cardinality(v_med), 'itens', to_jsonb(v_med),
                                   'mensagem', 'Faltam as 2 fotos do medidor de ' || array_to_string(v_med, ', ')
                                               || ' (ou a marcação "não possui").');
    end if;
  end if;
  select count(*) into n from public.rv_ia_achados a
   where a.vistoria_id = p_vistoria_id and a.substituido_em is null and a.situacao = 'aberto'
     and a.gravidade in ('alta', 'media');
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'achados', 'quantidade', n,
                                 'mensagem', n || ' achado(s) de gravidade alta/média em aberto (resolva ou ignore com justificativa).');
  end if;
  s := public.rv_ia_situacao(p_vistoria_id);
  n := jsonb_array_length(s -> 'itens_pendentes');
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'ia_pendente', 'quantidade', n, 'itens', s -> 'itens_pendentes',
                                 'mensagem', n || ' item(ns) ainda sem revisão da IA concluída.');
  end if;
  if not (s ->> 'geral_concluida')::boolean then
    b := b || jsonb_build_object('codigo', 'ia_geral_pendente', 'quantidade', 1,
                                 'mensagem', 'Falta a revisão geral da IA (regras da vistoria inteira).');
  end if;
  select count(*) into n from public.rv_correcoes c where c.vistoria_id = p_vistoria_id and c.situacao = 'sugerida';
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'sugestoes', 'quantidade', n,
                                 'mensagem', n || ' sugestão(ões) de fato da IA esperando aceitar ou rejeitar.');
  end if;
  select count(*) into n from public.rv_refazer r where r.vistoria_id = p_vistoria_id and r.situacao = 'pendente';
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'refazer', 'quantidade', n,
                                 'mensagem', n || ' pedido(s) para refazer ainda pendente(s).');
  end if;
  return jsonb_build_object('pode', jsonb_array_length(b) = 0, 'bloqueios', b);
end $function$;

revoke execute on function public.rv_medidores_faltando(uuid) from public, anon;
