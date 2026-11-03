-- Visita frustrada: o vistoriador desfaz em até 2 horas ("o morador chegou") — Tiago, 03/11/2026.
-- Só quem registrou, só registro ainda valendo, só nas 2 horas seguintes. Anula, tira da cobrança
-- (rv_frustrada_lancar) e avisa a equipe. Depois de 2 horas, só a equipe Renova corrige (rv_frustrada_corrigir).
create or replace function public.rv_app_frustrada_desfazer(agenda_id text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id text := rv_app_frustrada_desfazer.agenda_id;
  eu text := nullif(public.app_meu_email(), '');
  f public.rv_visitas_frustradas;
  ag public.portal_agenda;
begin
  if eu is null then raise exception 'Sem login.' using errcode = '42501'; end if;
  select x.* into f from public.rv_visitas_frustradas x where x.agenda_id = v_id for update;
  if not found then return jsonb_build_object('ok', true, 'nada', true); end if;
  if f.situacao = 'anulada' then return jsonb_build_object('ok', true, 'repetido', true); end if;
  if lower(f.registrada_por) <> eu and not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só quem registrou pode desfazer.' using errcode = '42501';
  end if;
  if now() > greatest(f.registrada_em, f.criada_em) + interval '2 hours' and not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Passou o prazo de 2 horas: peça à Renova para corrigir.' using errcode = 'P0001';
  end if;
  update public.rv_visitas_frustradas
     set situacao = 'anulada', cobrar = false, cobranca_motivo = 'Desfeita pelo vistoriador no app (o morador chegou)',
         cobranca_por = eu, cobranca_em = now()
   where id = f.id returning * into f;
  perform public.rv_frustrada_lancar(f.id);
  perform public.rv_atrib_evento(v_id, 'frustrada_corrigida', 'Visita frustrada desfeita no app: o morador chegou', eu);
  select a.* into ag from public.portal_agenda a where a.id = v_id;
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', 'Visita frustrada desfeita' || coalesce(' · ' || ag.codigo_rv, ''),
          'O vistoriador desfez no app (o morador chegou) · ' || coalesce(ag.empresa, '') || ' · ' || coalesce(ag.imovel, ''),
          'agenda', v_id);
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.rv_app_frustrada_desfazer(text) from public, anon;
grant execute on function public.rv_app_frustrada_desfazer(text) to authenticated;
