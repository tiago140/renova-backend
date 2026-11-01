-- Data do laudo também pela equipe Renova (pedido do Tiago, 01/11/2026).
-- Antes: só o administrador da imobiliária. Agora: ele OU o gestor (equipe Renova), sempre com o laudo liberado,
-- sem assinatura e com motivo. O registro (rv_laudo_datas, imutável) já guarda quem alterou (e-mail do gestor).
-- Não muda a RPC do Portal. Aplicar ANTES de publicar o painel.

create or replace function public.rv_pode_alterar_data_laudo(p_vistoria uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(public.rv_imob_admin_pode_corrigir(p_vistoria), false)
      or (coalesce(public.app_eh_gestor(), false)
          and exists (select 1 from public.rv_revisoes r
                       where r.vistoria_id = p_vistoria
                         and r.situacao in ('liberada', 'em_contestacao', 'encerrada')))
$$;
revoke all on function public.rv_pode_alterar_data_laudo(uuid) from public, anon;
grant execute on function public.rv_pode_alterar_data_laudo(uuid) to authenticated;

create or replace function public.rv_data_laudo_situacao(p_vistoria uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  r record;
begin
  select rv.situacao, rv.data_laudo, rv.liberada_em, rv.imob_id into r
    from public.rv_revisoes rv where rv.vistoria_id = p_vistoria;
  if not found then return jsonb_build_object('pode', false, 'motivo', 'Vistoria sem revisão.'); end if;
  return jsonb_build_object(
    'pode', public.rv_pode_alterar_data_laudo(p_vistoria)
            and not exists (select 1 from public.rv_assinaturas a where a.vistoria_id = p_vistoria),
    'motivo', case
      when not public.rv_pode_alterar_data_laudo(p_vistoria) then 'Só o administrador da imobiliária ou a equipe Renova, com o laudo liberado.'
      when exists (select 1 from public.rv_assinaturas a where a.vistoria_id = p_vistoria) then 'O laudo já tem assinatura: a data não muda mais.'
      else null end,
    'data_laudo', r.data_laudo,
    'data_automatica', (r.liberada_em at time zone 'America/Sao_Paulo')::date,
    'data_vistoria', public.rv_data_da_vistoria(p_vistoria),
    'maxima', (now() at time zone 'America/Sao_Paulo')::date + 365);
end $$;

create or replace function public.rv_alterar_data_laudo(p_vistoria uuid, p_data date, p_motivo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r record;
  v_vistoria date;
  v_auto date;
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_futura boolean;
begin
  if not coalesce(public.rv_pode_alterar_data_laudo(p_vistoria), false) then
    raise exception 'Só o administrador da imobiliária ou a equipe Renova pode alterar a data do laudo (com o laudo liberado).'
      using errcode = '42501';
  end if;
  if exists (select 1 from public.rv_assinaturas a where a.vistoria_id = p_vistoria) then
    raise exception 'O laudo já tem assinatura: a data não pode mais ser alterada.' using errcode = 'P0001';
  end if;
  if length(btrim(coalesce(p_motivo, ''))) < 5 then
    raise exception 'Escreva o motivo da alteração.' using errcode = 'P0001';
  end if;
  select rv.data_laudo, rv.liberada_em, rv.imob_id into r
    from public.rv_revisoes rv where rv.vistoria_id = p_vistoria for update;
  v_vistoria := public.rv_data_da_vistoria(p_vistoria);
  v_auto := (r.liberada_em at time zone 'America/Sao_Paulo')::date;
  if p_data is not null then
    if v_vistoria is not null and p_data < v_vistoria then
      raise exception 'A data do laudo não pode ser anterior à vistoria (%).', to_char(v_vistoria, 'DD/MM/YYYY')
        using errcode = 'P0001';
    end if;
    if p_data > v_hoje + 365 then
      raise exception 'A data do laudo pode ir no máximo até um ano para a frente.' using errcode = 'P0001';
    end if;
  end if;
  if p_data is not distinct from r.data_laudo then
    return jsonb_build_object('ok', true, 'mudou', false);
  end if;
  v_futura := p_data is not null and p_data > v_hoje;
  update public.rv_revisoes set data_laudo = p_data where vistoria_id = p_vistoria;
  insert into public.rv_laudo_datas (vistoria_id, imob_id, data_anterior, data_nova, data_automatica, data_vistoria,
                                     futura, motivo)
  values (p_vistoria, r.imob_id, r.data_laudo, p_data, v_auto, v_vistoria, v_futura, btrim(p_motivo));
  begin
    perform public.rv_laudo_pedir(p_vistoria);   -- o PDF sai de novo com a data nova
  exception when others then
    raise warning 'rv_alterar_data_laudo: %', sqlerrm;
  end;
  return jsonb_build_object('ok', true, 'mudou', true, 'futura', v_futura);
end $$;

revoke all on function public.rv_data_laudo_situacao(uuid) from public, anon;
revoke all on function public.rv_alterar_data_laudo(uuid, date, text) from public, anon;
grant execute on function public.rv_data_laudo_situacao(uuid) to authenticated;
grant execute on function public.rv_alterar_data_laudo(uuid, date, text) to authenticated;
