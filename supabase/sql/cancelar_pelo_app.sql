-- Cancelar vistoria pelo app (Tiago, 26/11/2026). Depois que o vistoriador aceitou, só ele cancela — pelo app, com o
-- motivo. Mesmo registro do cancelamento do painel (rv_agendas_canceladas, laranja no painel) e o pop-up para a
-- equipe e a imobiliária. Só o vistoriador atribuído; vistoria com fotos no app não cancela (vira visita frustrada).
create or replace function public.rv_app_cancelar_vistoria(agenda_id text, motivo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(public.app_meu_email(), ''));
  a public.portal_agenda;
  v_atr jsonb;
  v_mot text := nullif(left(btrim(coalesce(motivo, '')), 500), '');
begin
  if me = '' then raise exception 'Entre no aplicativo para cancelar.' using errcode = '42501'; end if;
  select x.* into a from public.portal_agenda x where x.id = rv_app_cancelar_vistoria.agenda_id for update;
  if not found then
    if exists (select 1 from public.rv_agendas_canceladas c where c.id = rv_app_cancelar_vistoria.agenda_id) then
      return jsonb_build_object('ok', true, 'ja_cancelada', true);
    end if;
    raise exception 'Agendamento não encontrado.' using errcode = 'P0002';
  end if;
  if lower(coalesce(a.vist_email, '')) <> me then
    raise exception 'Só o vistoriador desta vistoria pode cancelar pelo app.' using errcode = '42501';
  end if;
  if v_mot is null then raise exception 'Conte o motivo do cancelamento.' using errcode = '22023'; end if;
  if exists (select 1 from public.rv_visitas_frustradas f where f.agenda_id::text = a.id) then
    raise exception 'Esta vistoria já foi registrada como frustrada.' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.app_fotos p join public.app_vistorias v on v.id = p.vistoria_id where v.agenda_id::text = a.id) then
    raise exception 'A vistoria já tem fotos enviadas: registre como visita frustrada ou fale com a Renova.' using errcode = 'P0001';
  end if;
  select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) into v_atr from public.rv_agenda_atribuicoes t where t.agenda_id::text = a.id;
  insert into public.rv_agendas_canceladas (id, dia, inicio, tipo, imovel, bairro, cidade, imob_id, empresa, codigo_rv, codigo_cliente,
                                            vist_nome, dados, motivo, por, por_tipo)
  values (a.id, a.dia::date, a.inicio, a.tipo, a.imovel, a.bairro, a.cidade, a.imob_id, a.empresa, a.codigo_rv, a.codigo_cliente,
          a.vist_nome, jsonb_build_object('agenda', to_jsonb(a), 'atribuicoes', v_atr), v_mot, me, 'vistoriador')
  on conflict (id) do update set dados = excluded.dados, motivo = excluded.motivo, por = excluded.por, por_tipo = excluded.por_tipo, em = now();
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', 'Vistoria cancelada',
          coalesce(nullif(a.codigo_rv, ''), initcap(lower(coalesce(a.tipo, 'vistoria')))) || ' · ' || coalesce(a.imovel, '') || ' · '
          || to_char(a.dia::date, 'DD/MM') || ' · cancelada pelo vistoriador ' || coalesce(nullif(a.vist_nome, ''), me)
          || '. Motivo: ' || v_mot || '.', 'agenda', a.id);
  if coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)) is not null then
    insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
    values ('imobt:' || coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)), 'Vistoria cancelada',
            coalesce(nullif(a.codigo_rv, ''), initcap(lower(coalesce(a.tipo, 'vistoria')))) || ' · ' || coalesce(a.imovel, '') || ' · '
            || to_char(a.dia::date, 'DD/MM') || ' · cancelada pela Renova. Motivo: ' || v_mot || '.', 'agenda', a.id);
  end if;
  delete from public.rv_agenda_atribuicoes t where t.agenda_id::text = a.id;
  delete from public.portal_agenda x where x.id = a.id;
  return jsonb_build_object('ok', true, 'id', a.id);
end $$;
revoke all on function public.rv_app_cancelar_vistoria(text, text) from public, anon;
grant execute on function public.rv_app_cancelar_vistoria(text, text) to authenticated;
