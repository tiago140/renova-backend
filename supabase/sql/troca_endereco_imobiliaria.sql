-- Trocar o endereço da vistoria leva junto a imobiliária, o código e o imóvel do agendamento novo.
-- Antes a ficha (rv_revisoes) ficava com os dados do agendamento antigo, e "Migrar de imobiliária" recusava com
-- "A vistoria já está nesta imobiliária", porque olhava só o agendamento. Só aditivo: duas funções, sem mudar tabelas.

create or replace function public.rv_painel_vistoria_agenda(p_vistoria uuid, p_agenda text, p_motivo text default null::text)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_antes text; v_eu text := public.app_meu_email(); v_txt text; a public.portal_agenda; r public.rv_revisoes;
begin
  perform public.rv_exigir_gestor();
  select agenda_id into v_antes from public.app_vistorias where id = p_vistoria;
  if not found then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  p_agenda := nullif(trim(coalesce(p_agenda, '')), '');
  if p_agenda is not null then
    select * into a from public.portal_agenda where id = p_agenda;
    if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  end if;
  insert into public.rv_vistoria_agenda_ajuste as t (vistoria_id, agenda_id, agenda_antes, motivo, por, em)
    values (p_vistoria, p_agenda, v_antes, nullif(trim(coalesce(p_motivo, '')), ''), v_eu, now())
    on conflict (vistoria_id) do update set agenda_id = excluded.agenda_id, agenda_antes = coalesce(t.agenda_antes, excluded.agenda_antes),
      motivo = excluded.motivo, por = excluded.por, em = excluded.em;
  update public.app_vistorias set agenda_id = p_agenda where id = p_vistoria;  -- o gatilho mantém o valor do ajuste
  -- a ficha acompanha o agendamento novo; o que ele não tem continua como estava
  if p_agenda is not null then
    select * into a from public.portal_agenda where id = p_agenda;  -- de novo: o código pode ter nascido no gatilho
    select * into r from public.rv_revisoes where vistoria_id = p_vistoria;
    update public.rv_revisoes x
       set imob_id = coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa), x.imob_id),
           codigo_rv = coalesce(a.codigo_rv, x.codigo_rv),
           imovel_id = coalesce(a.imovel_id, x.imovel_id)
     where x.vistoria_id = p_vistoria;
  end if;
  v_txt := coalesce(' · ' || nullif(trim(coalesce(p_motivo, '')), ''), '');
  if v_antes is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
      values (v_antes, 'vistoria_desligada', case when p_agenda is null then 'Vistoria do app desligada deste agendamento' else 'Vistoria do app levada para outro agendamento' end || v_txt, v_eu);
  end if;
  if p_agenda is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por) values (p_agenda, 'vistoria_ligada', 'Vistoria do app ligada a este agendamento pelo painel' || v_txt, v_eu);
  end if;
  perform public.rv_master_registrar('vistoria_agenda', p_vistoria, jsonb_build_object('antes', v_antes, 'depois', p_agenda, 'motivo', p_motivo,
    'ficha_antes', jsonb_build_object('imob_id', r.imob_id, 'codigo_rv', r.codigo_rv, 'imovel_id', r.imovel_id)));
end $function$;

create or replace function public.rv_painel_vistoria_imob(p_vistoria uuid, p_imob text, p_motivo text default null::text, p_forcar boolean default false)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v public.app_vistorias; v_antes text; v_ficha text; v_nome text; v_rec text; v_eu text := public.app_meu_email(); v_uids text[];
begin
  perform public.rv_exigir_gestor();
  select * into v from public.app_vistorias where id = p_vistoria;
  if not found then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  select i.nome into v_nome from public.portal_imobiliarias i where i.id = p_imob;
  if v_nome is null then raise exception 'Imobiliária não encontrada.' using errcode = 'P0002'; end if;
  select coalesce(a.imob_id, r.imob_id), r.imob_id into v_antes, v_ficha
    from (select 1) x left join public.portal_agenda a on a.id = v.agenda_id left join public.rv_revisoes r on r.vistoria_id = p_vistoria;
  if v_antes = p_imob then
    -- o agendamento já é desta imobiliária, mas a ficha ficou na antiga: acerta a ficha em vez de recusar
    if v_ficha is distinct from p_imob then
      update public.rv_revisoes set imob_id = p_imob where vistoria_id = p_vistoria;
      if found then
        perform public.rv_master_registrar('vistoria_imobiliaria', p_vistoria,
          jsonb_build_object('antes', v_ficha, 'depois', p_imob, 'motivo', p_motivo, 'so_ficha', true));
        perform public.rv_laudo_pedir(p_vistoria);
        return jsonb_build_object('ok', true, 'imobiliaria', v_nome);
      end if;
    end if;
    raise exception 'A vistoria já está nesta imobiliária.' using errcode = '22023';
  end if;
  select coalesce(array_agg(e.uid), '{}') into v_uids from public.portal_vistorias_elo e where e.vistoria_id = p_vistoria;
  select string_agg(distinct l.mes || ' · ' || coalesce(i.nome, l.imob_id), '; ') into v_rec
    from public.portal_vistorias pv
    join public.portal_lotes l on l.mes = pv.mes and l.imob_id in (pv.imob_id, p_imob) and coalesce(l.recebido, false)
    left join public.portal_imobiliarias i on i.id = l.imob_id
   where pv.uid = any (v_uids);
  if v_rec is not null and not coalesce(p_forcar, false) then
    return jsonb_build_object('ok', false, 'recebido', v_rec,
      'aviso', 'Há fechamento já recebido (' || v_rec || '). A cobrança e a nota já registradas ficam com o valor antigo.');
  end if;
  insert into public.rv_vistoria_ajustes_log (vistoria_id, tipo, antes, depois, motivo, por)
  values (p_vistoria, 'imobiliaria', jsonb_build_object('imob_id', v_antes, 'uids', to_jsonb(v_uids)),
          jsonb_build_object('imob_id', p_imob, 'nome', v_nome), nullif(btrim(coalesce(p_motivo, '')), ''), v_eu);
  update public.portal_agenda set imob_id = p_imob, empresa = v_nome where id = v.agenda_id;
  update public.rv_revisoes set imob_id = p_imob where vistoria_id = p_vistoria;
  update public.portal_vistorias set imob_id = p_imob, empresa = v_nome where uid = any (v_uids);
  perform public.rv_master_registrar('vistoria_imobiliaria', p_vistoria,
    jsonb_build_object('antes', v_antes, 'depois', p_imob, 'motivo', p_motivo));
  perform public.rv_laudo_pedir(p_vistoria);
  return jsonb_build_object('ok', true, 'imobiliaria', v_nome);
end $function$;
