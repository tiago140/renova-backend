-- Fotos da vistoria de entrada pelo ZIP da Guess (Tiago, 26/11/2026). O painel abre o ZIP no navegador, sobe só as
-- fotos (bucket rescisoes, agenda/<agenda>/entrada-fotos/<quando>/...) e grava aqui o índice ambiente → item → fotos.
-- O laudo da saída montada pelo PDF (sem vistoria de origem no sistema) põe essas fotos como ENTRADA em cada item,
-- casando pelo nome do ambiente e do item (painel-laudo-dados → snapshot_para_laudo._fotos_zip_por_item).
alter table public.portal_agenda add column if not exists entrada_fotos jsonb;

create or replace function public.rv_agenda_entrada_fotos(p_agenda text, p_indice jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_pasta text := p_indice ->> 'pasta';
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova anexa as fotos da entrada.' using errcode = '42501';
  end if;
  if p_indice is null then
    update public.portal_agenda set entrada_fotos = null, entrada_zip_path = null where id = p_agenda;
    return jsonb_build_object('ok', true);
  end if;
  if v_pasta is null or split_part(v_pasta, '/', 1) <> 'agenda' or split_part(v_pasta, '/', 2) <> p_agenda
     or jsonb_typeof(p_indice -> 'ambientes') <> 'array' then
    raise exception 'Índice de fotos inválido.' using errcode = '22023';
  end if;
  update public.portal_agenda set entrada_fotos = p_indice, entrada_zip_path = v_pasta where id = p_agenda;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  return jsonb_build_object('ok', true, 'fotos', p_indice -> 'total');
end $$;
revoke all on function public.rv_agenda_entrada_fotos(text, jsonb) from public, anon;
grant execute on function public.rv_agenda_entrada_fotos(text, jsonb) to authenticated;
