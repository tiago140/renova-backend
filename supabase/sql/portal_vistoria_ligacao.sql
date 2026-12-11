-- Liga linhas de portal_vistorias (origem 'app', uid 'fr-'+agenda_id) à vistoria do app. Só gestor. Aditivo.
create or replace function public.rv_portal_vistoria_ligacao(p_uids text[])
returns table(uid text, vistoria_id uuid, status text, total_fotos integer)
language plpgsql security definer set search_path = '' as $f$
begin
  perform public.rv_exigir_gestor();
  return query
  select u, v.id, v.status::text, v.total_fotos::integer
    from unnest(p_uids) as u
    left join lateral (select av.id, av.status, av.total_fotos from public.app_vistorias av
                        where u like 'fr-%' and av.agenda_id = substring(u from 4)
                        order by av.atualizado_em desc nulls last limit 1) v on true;
end $f$;
revoke all on function public.rv_portal_vistoria_ligacao(text[]) from public, anon;
grant execute on function public.rv_portal_vistoria_ligacao(text[]) to authenticated;
