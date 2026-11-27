-- Planilha AGENDA SEMANAL (Drive): a OBS vai como no app e no "copiar agenda" do vistoriador (Tiago, 26/11/2026):
-- onde estão as chaves, o tipo de garantia e a observação, sem a marca "Pedido pela imobiliária (…)".
-- A planilha não grava a OBS de volta no portal (portal_agenda_vist_drive só lê o vistoriador), então isso é só leitura.

create or replace function public.rv_agenda_obs_vistoriador(p_obs text, p_chaves_local text, p_chaves_contato text,
                                                           p_garantia text)
returns text language sql immutable set search_path to '' as $$
  select nullif(concat_ws(' · ',
    nullif('Chaves: ' || concat_ws(', ',
      nullif(case p_chaves_local when 'imobiliaria' then 'na imobiliária' when 'portaria' then 'na portaria'
               when 'inquilino' then 'com o inquilino' when 'cofre' then 'no cofre' when 'outro' then 'outro lugar'
               else coalesce(p_chaves_local, '') end, ''),
      nullif(btrim(coalesce(p_chaves_contato, '')), '')), 'Chaves: '),
    nullif('Garantia: ' || case p_garantia when 'fianca' then 'seguro fiança' when 'caucao' then 'caução'
             when 'fiador' then 'fiador' when 'titulo' then 'título de capitalização' when 'credaluga' then 'Credaluga'
             when 'garantidora' then 'garantidora' when 'sem' then 'sem garantia' else coalesce(p_garantia, '') end,
           'Garantia: '),
    nullif(btrim(regexp_replace(regexp_replace(coalesce(p_obs, ''), '\s*Pedido pela imobiliária \([^)]*\)\.?', '', 'g'),
                                '^[\s·;,.-]+|[\s·;,-]+$', '', 'g')), '')
  ), '')
$$;

create or replace function public.portal_agenda_drive(p_token text)
 returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v jsonb;
begin
  if p_token is null or not exists (select 1 from portal_integracao where token = p_token) then raise exception 'token inválido'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('dia', a.dia, 'grupo', a.grupo, 'empresa', a.empresa, 'imovel', a.imovel, 'tipo', a.tipo, 'inicio', a.inicio,
    'bairro', coalesce(nullif(a.bairro, ''), a.cidade), 'vist', coalesce(m.nome, a.vist_nome, ''),
    'obs', coalesce(public.rv_agenda_obs_vistoriador(a.obs, a.chaves_local, a.chaves_contato, a.garantia), ''),
    'm2', a.m2, 'mobiliado', a.mobiliado) order by a.dia, a.grupo, a.empresa, a.inicio), '[]')
  into v from portal_agenda a left join portal_membros m on m.email = a.vist_email
  where a.dia >= (now() at time zone 'America/Sao_Paulo')::date;
  return jsonb_build_object('linhas', v, 'versao', md5(v::text));
end $function$;
