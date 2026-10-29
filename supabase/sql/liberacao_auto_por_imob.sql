-- Liberação automática pela IA: DESLIGADA por padrão e ligada por imobiliária (decisão do dono).
--   * rv_ajustes 'liberacao_automatica' (o interruptor do painel › Ajustes) passa a ser "todas as
--     imobiliárias" e fica false; sem a linha também vale false (antes o padrão era true).
--   * rv_ajustes 'liberacao_automatica_imobs' = JSON array com os ids (portal_imobiliarias.id) das
--     imobiliárias que aceitam a liberação pela IA. Lido e gravado só pelas RPCs abaixo (gestor):
--       rv_liberacao_auto_imobs()                         → {todas, imobs: [{id, nome}]}
--       rv_liberacao_auto_imobs_definir(p_imobs text[])   → mesma resposta, já gravada
--   * rv_ia_tentar_liberar só libera quando a imobiliária da vistoria está ligada (ou "todas"), a revisão
--     está em_revisao, nada da IA rodando, ZERO achados em aberto (de qualquer gravidade), nenhuma
--     sugestão da IA esperando um humano (rv_correcoes origem 'ia' situação 'sugerida') e sem nenhum
--     bloqueio de rv_bloqueios_interno.
-- Aditivo: CREATE OR REPLACE, funções novas e UPDATE de um ajuste. Aplicado como migração
-- "rv_liberacao_auto_por_imob".

update public.rv_ajustes set valor = 'false'::jsonb, atualizado_em = now(), atualizado_por = 'sistema'
 where chave = 'liberacao_automatica';
insert into public.rv_ajustes (chave, valor, atualizado_por)
values ('liberacao_automatica', 'false'::jsonb, 'sistema'), ('liberacao_automatica_imobs', '[]'::jsonb, 'sistema')
on conflict (chave) do nothing;

-- A imobiliária aceita a liberação automática?
create or replace function public.rv_liberacao_auto_ligada(p_imob_id text)
 returns boolean
 language sql
 stable security definer
 set search_path to ''
as $function$
  select public.rv_ajuste_bool('liberacao_automatica', false)
      or (coalesce(p_imob_id, '') <> ''
          and coalesce(public.rv_ajuste_json('liberacao_automatica_imobs', '[]'::jsonb), '[]'::jsonb) ? p_imob_id)
$function$;
revoke execute on function public.rv_liberacao_auto_ligada(text) from public, anon, authenticated;

create or replace function public.rv_liberacao_auto_imobs()
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare v jsonb := coalesce(public.rv_ajuste_json('liberacao_automatica_imobs', '[]'::jsonb), '[]'::jsonb);
begin
  perform public.rv_exigir_gestor();
  if jsonb_typeof(v) <> 'array' then v := '[]'::jsonb; end if;
  return jsonb_build_object(
    'todas', public.rv_ajuste_bool('liberacao_automatica', false),
    'imobs', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'nome', coalesce(i.nome, x.id)) order by coalesce(i.nome, x.id))
                         from (select jsonb_array_elements_text(v) as id) x
                         left join public.portal_imobiliarias i on i.id = x.id), '[]'::jsonb));
end $function$;
revoke execute on function public.rv_liberacao_auto_imobs() from public, anon;
grant execute on function public.rv_liberacao_auto_imobs() to authenticated;

create or replace function public.rv_liberacao_auto_imobs_definir(p_imobs text[])
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_ids text[];
  v_falta text;
begin
  perform public.rv_exigir_gestor();
  select coalesce(array_agg(distinct btrim(x)) filter (where coalesce(btrim(x), '') <> ''), '{}')
    into v_ids from unnest(coalesce(p_imobs, '{}'::text[])) x;
  select x into v_falta from unnest(v_ids) x
   where not exists (select 1 from public.portal_imobiliarias i where i.id = x) limit 1;
  if v_falta is not null then
    raise exception 'Imobiliária não encontrada: %.', v_falta using errcode = 'P0002';
  end if;
  insert into public.rv_ajustes (chave, valor, atualizado_em, atualizado_por)
  values ('liberacao_automatica_imobs', to_jsonb(v_ids), now(), public.app_meu_email())
  on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  return public.rv_liberacao_auto_imobs();
end $function$;
revoke execute on function public.rv_liberacao_auto_imobs_definir(text[]) from public, anon;
grant execute on function public.rv_liberacao_auto_imobs_definir(text[]) to authenticated;

create or replace function public.rv_ia_tentar_liberar(p_vistoria_id uuid)
 returns boolean
 language plpgsql
 security definer
 set search_path to ''
as $function$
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
  update public.rv_revisoes x
     set situacao = 'liberada', revisor_email = 'IA', liberada_em = now(), atualizado_em = now()
   where x.vistoria_id = p_vistoria_id;
  perform public.rv_pos_liberacao(p_vistoria_id, 'IA');
  return true;
end $function$;
