-- Visita frustrada junto com as vistorias (Tiago, 24/11/2026): no painel › Vistorias a frustrada aparece com o status
-- FRUSTRADA (cor própria) e abre o laudo "VISTORIA FRUSTRADA" (foto da frente + mapa do local do registro),
-- disponível na hora para a imobiliária.

-- 1) rv_vistorias_painel: agendamento com frustrada registrada (não anulada) vira etapa 'frustrada' (e conta no resumo).
do $$ declare d text; begin
  d := pg_get_functiondef('public.rv_vistorias_painel(date,date,jsonb)'::regprocedure);
  if position('''frustrada''' in d) > 0 then return; end if;
  d := replace(d, '''agendada''::text, null::text, null::text,',
    'case when exists (select 1 from public.rv_visitas_frustradas vf where vf.agenda_id = a.id and vf.situacao <> ''anulada'') then ''frustrada'' else ''agendada'' end, null::text, null::text,');
  d := replace(d, '''agendada'', count(*) filter (where etapa = ''agendada''),',
    '''frustrada'', count(*) filter (where etapa = ''frustrada''), ''agendada'', count(*) filter (where etapa = ''agendada''),');
  execute d;
end $$;

-- 2) Dados do laudo da frustrada (pelo agendamento). Equipe, quem registrou e a imobiliária da vistoria.
create or replace function public.rv_frustrada_laudo(p_agenda text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select to_jsonb(x) from (
    select f.id, f.agenda_id, f.motivo, public.rv_frustrada_rotulo(f.motivo) as motivo_rotulo, f.obs, f.foto_path,
           f.lat, f.lng, f.dist_m, f.registrada_em, f.situacao, f.cobrar, f.fechamento_mes,
           a.dia, a.inicio, upper(coalesce(a.tipo, '')) as tipo, coalesce(nullif(btrim(a.imovel), ''), a.bairro) as imovel,
           a.bairro, coalesce(im.cidade, a.cidade) as cidade, a.codigo_rv,
           coalesce(im.lat, a.geo_lat) as imovel_lat, coalesce(im.lng, a.geo_lng) as imovel_lng,
           coalesce(imb.nome, a.empresa) as imobiliaria, imb.id as imob_id,
           coalesce((select m.nome from public.portal_membros m where lower(m.email) = lower(f.registrada_por) limit 1), a.vist_nome, f.registrada_por) as vistoriador
      from public.rv_visitas_frustradas f
      join public.portal_agenda a on a.id = f.agenda_id
      left join public.rv_imoveis im on im.id = a.imovel_id
      left join public.portal_imobiliarias imb on imb.id = coalesce(f.imob_id, a.imob_id, im.imob_id)
     where f.agenda_id = p_agenda and f.situacao <> 'anulada'
       and (public.app_eh_gestor() or f.registrada_por = public.app_meu_email()
            or (coalesce(f.imob_id, a.imob_id) in (select public.rv_minhas_imobs())))
  ) x
$$;
revoke all on function public.rv_frustrada_laudo(text) from public, anon;
grant execute on function public.rv_frustrada_laudo(text) to authenticated;
