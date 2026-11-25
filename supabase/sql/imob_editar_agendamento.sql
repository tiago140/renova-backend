-- Imobiliária edita o próprio agendamento enquanto o vistoriador ainda não foi definido (Tiago, 25/11/2026).
--
-- Regra: vale para o agendamento feito pelo painel (origem_painel = 'rv') SEM vistoriador (portal_agenda.vist_email
-- nulo), sem vistoria no app, sem visita frustrada e com a data ainda por vir. Depois que a Renova define o vistoriador,
-- só a Renova muda. Agendamento lançado pela equipe no portal antigo fica de fora: lá o vistoriador nem sempre é marcado
-- no agendamento, então "sem vistoriador" não quer dizer que ainda não foi para ninguém.
--   · Pedido feito pela própria imobiliária ("Pedido pela imobiliária (…)" na observação): muda tudo
--     (imóvel, tipo, data, horário, área, mobília, chaves, garantia, observações, partes, código do contrato).
--   · Agendamento criado pela equipe Renova no painel: muda data, horário, área, mobília, chaves, garantia, partes e
--     código do contrato. Tipo, imóvel e observações continuam com a Renova.
-- Toda alteração avisa a equipe ("Agendamento alterado") e fica na linha do tempo do agendamento. Mudou data, horário,
-- tipo ou imóvel de um pedido do painel: a sugestão de vistoriador é refeita.

-- ---------- Observação: parte escrita pela imobiliária × marcas do sistema ----------
create or replace function public.rv_imob_obs_parte(p_obs text, p_sistema boolean)
returns text language sql immutable set search_path to '' as $$
  select nullif(string_agg(t.s, ' · ' order by t.ord), '')
    from unnest(string_to_array(coalesce(p_obs, ''), ' · ')) with ordinality as t(s, ord)
   where btrim(t.s) <> ''
     and (t.s like 'Pedido pela imobiliária (%' or t.s = 'Imóvel a vincular pela equipe Renova') = p_sistema
$$;

-- ---------- Por que a imobiliária não pode mais editar (null = pode) ----------
create or replace function public.rv_imob_agenda_bloqueio(p_agenda text)
returns text language sql stable security definer set search_path to '' as $$
  select case
    when a.origem_painel is distinct from 'rv' then
      'Este agendamento foi lançado pela equipe Renova. Para mudar, fale com a Renova.'
    when a.vist_email is not null then
      'Este agendamento já foi para o vistoriador' || coalesce(' (' || nullif(btrim(a.vist_nome), '') || ')', '') || '. Para mudar, fale com a Renova.'
    when exists (select 1 from public.app_vistorias v where v.agenda_id = a.id) then
      'A vistoria deste agendamento já começou. Para mudar, fale com a Renova.'
    when exists (select 1 from public.rv_visitas_frustradas f where f.agenda_id = a.id and f.situacao <> 'anulada') then
      'Este agendamento tem uma visita frustrada registrada. Para mudar, fale com a Renova.'
    when a.dia < (now() at time zone 'America/Sao_Paulo')::date then
      'A data deste agendamento já passou. Para mudar, fale com a Renova.'
  end
  from public.portal_agenda a where a.id = p_agenda
$$;

-- ---------- Leitura para a tela de edição ----------
create or replace function public.rv_imob_agendamento(p_imob_id text, p_agenda text)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare
  a public.portal_agenda;
  v_bloq text;
  v_proprio boolean;
begin
  perform public.rv_exigir_imob(p_imob_id);
  select x.* into a from public.portal_agenda x where x.id = p_agenda;
  if not found or not public.rv_agenda_da_imob(p_imob_id, a.imob_id, a.empresa) then return null; end if;
  v_bloq := public.rv_imob_agenda_bloqueio(a.id);
  v_proprio := coalesce(a.obs, '') like '%Pedido pela imobiliária (%';
  return to_jsonb(a) || jsonb_build_object(
    'editavel', v_bloq is null, 'bloqueio', v_bloq, 'proprio', coalesce(v_proprio, false),
    'obs_usuario', case when coalesce(v_proprio, false) then public.rv_imob_obs_parte(a.obs, false) end);
end $$;

-- ---------- Edição ----------
create or replace function public.rv_imob_editar_agendamento(p_imob_id text, p_agenda text, p_dados jsonb)
returns text language plpgsql security definer set search_path to '' as $$
declare
  a public.portal_agenda;
  n public.portal_agenda;
  val jsonb;
  cfg jsonb;
  v_bloq text;
  v_proprio boolean;
  v_troca boolean;
  v_pediu boolean;
  v_alheio boolean := false;
  v_im uuid;
  im public.rv_imoveis;
  v_manter boolean;
  v_mob text;
  v_m2 numeric;
  v_plan boolean;
  v_obs text;
  v_gar text;
  v_partes jsonb;
  v_cod text;
  v_extras text[];
  v_mud text[] := '{}';
  v_eu text := public.app_meu_email();
begin
  perform public.rv_exigir_imob(p_imob_id);
  if jsonb_typeof(p_dados) is distinct from 'object' then raise exception 'Dados inválidos.' using errcode = '22023'; end if;
  select x.* into a from public.portal_agenda x where x.id = p_agenda for update;
  if not found or not public.rv_agenda_da_imob(p_imob_id, a.imob_id, a.empresa) then
    raise exception 'Agendamento não encontrado.' using errcode = 'P0002';
  end if;
  v_bloq := public.rv_imob_agenda_bloqueio(a.id);
  if v_bloq is not null then raise exception '%', v_bloq using errcode = 'P0001'; end if;
  v_proprio := coalesce(a.obs, '') like '%Pedido pela imobiliária (%';

  -- manter_quando: a tela não mexeu em data, horário nem tipo → fica exatamente como está (agendamento do portal
  -- antigo pode ter horário fora da grade do painel; sem isso, mudar só as chaves obrigaria a escolher outro horário).
  v_manter := coalesce(nullif(p_dados ->> 'manter_quando', '')::boolean, false);
  if v_manter then
    if nullif(p_dados ->> 'mobilia', '') is not null and p_dados ->> 'mobilia' not in ('sem', 'semi', 'mobiliado') then
      raise exception 'Mobília inválida (sem, semi ou mobiliado).' using errcode = '22023';
    end if;
    if nullif(p_dados ->> 'chaves_local', '') is not null
       and p_dados ->> 'chaves_local' not in ('imobiliaria', 'portaria', 'inquilino', 'cofre', 'outro') then
      raise exception 'Local das chaves inválido.' using errcode = '22023';
    end if;
    val := jsonb_build_object('tipo', a.tipo, 'dia', a.dia, 'acompanhada', a.acompanhada, 'inicio', a.inicio);
  else
    -- Tipo: só no pedido da própria imobiliária.
    val := public.rv_validar_agendamento(p_dados || jsonb_build_object('tipo', case when v_proprio then p_dados ->> 'tipo' else a.tipo end));
    if (val ->> 'dia')::date < (now() at time zone 'America/Sao_Paulo')::date then
      raise exception 'Escolha uma data a partir de hoje.' using errcode = '22023';
    end if;
  end if;

  -- Imóvel: só troca no pedido da própria imobiliária, e só quando a tela pede (trocar_imovel).
  -- (trocar_imovel com o mesmo imóvel = a tela completou o cadastro dele: os dados preenchem o que estava vazio.)
  v_pediu := v_proprio and coalesce(nullif(p_dados ->> 'trocar_imovel', '')::boolean, false);
  v_troca := v_pediu;
  v_im := a.imovel_id;
  if v_troca then
    if nullif(p_dados ->> 'imovel_id', '') is not null then
      begin
        v_im := (p_dados ->> 'imovel_id')::uuid;
      exception when others then
        raise exception 'Imóvel inválido.' using errcode = '22023';
      end;
      if not public.rv_imovel_da_imob(v_im, p_imob_id) then raise exception 'Imóvel não encontrado.' using errcode = 'P0002'; end if;
    else
      if jsonb_typeof(p_dados -> 'imovel') is distinct from 'object' then
        raise exception 'Informe o endereço do imóvel.' using errcode = '22023';
      end if;
      v_im := public.rv_upsert_imovel_interno((p_dados -> 'imovel') - 'id' || jsonb_build_object('imob_id', p_imob_id), 'preencher');
      -- Endereço de imóvel de outra imobiliária: o pedido não se liga a ele (mesma regra de rv_imob_agendar).
      v_alheio := not public.rv_imovel_da_imob(v_im, p_imob_id);
    end if;
    v_troca := v_alheio or v_im is distinct from a.imovel_id;
  end if;
  -- Cadastro único do imóvel: o que a tela informou preenche o que estava vazio (nunca sobrescreve).
  if v_proprio and v_im is not null and not v_alheio then
    perform public.rv_upsert_imovel_interno(
      coalesce(case when v_pediu and jsonb_typeof(p_dados -> 'imovel') = 'object' then (p_dados -> 'imovel') - 'id' - 'imob_id' end, '{}'::jsonb)
      || jsonb_strip_nulls(jsonb_build_object('id', v_im, 'imob_id', p_imob_id, 'm2', p_dados -> 'm2', 'mobilia', p_dados -> 'mobilia',
                                              'planejados', p_dados -> 'planejados')), 'preencher');
  end if;
  if v_im is not null then select i.* into im from public.rv_imoveis i where i.id = v_im; end if;
  if v_troca and im.id is null then raise exception 'Imóvel não encontrado.' using errcode = 'P0002'; end if;

  begin
    v_m2 := coalesce(nullif(p_dados ->> 'm2', '')::numeric, case when v_troca and not v_alheio then im.m2 else a.m2 end);
  exception when others then
    raise exception 'Metragem inválida.' using errcode = '22023';
  end;
  v_mob := coalesce(nullif(p_dados ->> 'mobilia', ''), case when v_troca and not v_alheio then im.mobilia else a.mobilia end);
  v_plan := coalesce(nullif(p_dados ->> 'planejados', '')::boolean, case when v_troca and not v_alheio then im.planejados else a.planejados end);
  if v_troca then
    if v_alheio then
      if v_m2 is null or v_mob is null or v_plan is null then
        raise exception 'Informe a área (m²), a mobília e se tem planejados.' using errcode = 'P0001';
      end if;
    else
      perform public.rv_exigir_imovel_completo(v_im);
    end if;
  end if;

  v_obs := case when v_proprio then
             concat_ws(' · ', nullif(btrim(coalesce(p_dados ->> 'obs', '')), ''),
                       case when (v_troca and v_alheio) or (not v_troca and coalesce(a.obs, '') like '%Imóvel a vincular pela equipe Renova%')
                            then 'Imóvel a vincular pela equipe Renova' end,
                       (select string_agg(t.s, ' · ' order by t.ord)
                          from unnest(string_to_array(coalesce(a.obs, ''), ' · ')) with ordinality as t(s, ord)
                         where t.s like 'Pedido pela imobiliária (%'))
           else a.obs end;
  v_gar := case when p_dados ? 'garantia' then public.rv_garantia_codigo(p_dados ->> 'garantia') else a.garantia end;
  v_partes := case when p_dados ? 'partes' then nullif(public.rv_partes_validas(p_dados -> 'partes'), '[]'::jsonb) else a.partes end;
  -- Entrada não fica sem garantia (Tiago, 25/11/2026). Com manter_quando a validação geral não roda: confere aqui.
  if (case when v_proprio then val ->> 'tipo' else a.tipo end) = 'ENTRADA' and v_gar is null then
    raise exception 'Vistoria de entrada: informe a garantia locatícia (ou "Sem garantia").' using errcode = '22023';
  end if;
  -- Serviços extras do agendamento (telhado, drone): agenda_extras.sql.
  v_extras := case when p_dados ? 'extras' then public.rv_agenda_extras_validos(p_dados -> 'extras') else a.extras end;

  if (val ->> 'dia')::date is distinct from a.dia or val ->> 'inicio' is distinct from a.inicio then
    perform public.rv_conferir_capacidade((val ->> 'dia')::date, a.grupo, val ->> 'inicio', a.id);
  end if;

  update public.portal_agenda x set
    dia = (val ->> 'dia')::date, inicio = val ->> 'inicio', tipo = case when v_proprio then val ->> 'tipo' else x.tipo end,
    acompanhada = (val ->> 'acompanhada')::boolean,
    m2 = v_m2, mobilia = v_mob, mobiliado = case when v_mob is null then x.mobiliado else v_mob <> 'sem' end, planejados = v_plan,
    chaves_local = case when p_dados ? 'chaves_local' then nullif(p_dados ->> 'chaves_local', '') else x.chaves_local end,
    chaves_contato = case when p_dados ? 'chaves_contato' then nullif(btrim(coalesce(p_dados ->> 'chaves_contato', '')), '') else x.chaves_contato end,
    garantia = v_gar, partes = v_partes, obs = v_obs, extras = v_extras,
    imovel_id = case when v_troca then case when v_alheio then null else im.id end else x.imovel_id end,
    imovel = case when v_troca then public.rv_endereco_texto(im.id) else x.imovel end,
    bairro = case when not v_troca then x.bairro
                  when v_alheio then nullif(btrim(coalesce(p_dados -> 'imovel' ->> 'bairro', '')), '') else nullif(im.bairro, '') end,
    cidade = case when not v_troca then x.cidade
                  when v_alheio then nullif(btrim(coalesce(p_dados -> 'imovel' ->> 'cidade', '')), '') else nullif(im.cidade, '') end,
    geo_lat = case when not v_troca then x.geo_lat when v_alheio then null else im.lat end,
    geo_lng = case when not v_troca then x.geo_lng when v_alheio then null else im.lng end,
    geo_tentado = case when v_troca then false else x.geo_tentado end,
    atualizado = now()
   where x.id = a.id
  returning x.* into n;

  -- Código do contrato (o da imobiliária): mesma regra do lápis em "Minhas vistorias".
  if p_dados ? 'codigo_cliente' then
    v_cod := nullif(upper(btrim(coalesce(p_dados ->> 'codigo_cliente', ''))), '');
    if v_cod is distinct from nullif(btrim(coalesce(a.codigo_cliente, '')), '') then
      perform public.rv_definir_codigo_cliente(a.id, v_cod);
      v_mud := v_mud || ('código do contrato ' || coalesce(v_cod, '(sem código)'));
    end if;
  end if;

  -- O que mudou (para o aviso da equipe e a linha do tempo).
  if n.dia is distinct from a.dia then v_mud := array_prepend('data ' || to_char(a.dia, 'DD/MM') || ' → ' || to_char(n.dia, 'DD/MM'), v_mud); end if;
  if n.inicio is distinct from a.inicio and public.rv_atrib_quando(n.inicio) is distinct from public.rv_atrib_quando(a.inicio) then
    v_mud := v_mud || ('horário ' || coalesce(nullif(public.rv_atrib_quando(a.inicio), ''), '—') || ' → ' || coalesce(nullif(public.rv_atrib_quando(n.inicio), ''), '—'));
  end if;
  if n.tipo is distinct from a.tipo then v_mud := v_mud || ('tipo ' || public.rv_atrib_tipo(a.tipo) || ' → ' || public.rv_atrib_tipo(n.tipo)); end if;
  if n.imovel is distinct from a.imovel or n.imovel_id is distinct from a.imovel_id then v_mud := v_mud || ('imóvel → ' || coalesce(n.imovel, '—')); end if;
  if n.m2 is distinct from a.m2 then v_mud := v_mud || ('área ' || coalesce(a.m2::text, '—') || ' → ' || coalesce(n.m2::text, '—') || ' m²'); end if;
  if n.mobilia is distinct from a.mobilia or n.planejados is distinct from a.planejados then v_mud := v_mud || 'mobília'::text; end if;
  if n.chaves_local is distinct from a.chaves_local or n.chaves_contato is distinct from a.chaves_contato then v_mud := v_mud || 'chaves'::text; end if;
  if n.garantia is distinct from a.garantia then v_mud := v_mud || 'garantia'::text; end if;
  if n.partes is distinct from a.partes then v_mud := v_mud || 'partes do contrato'::text; end if;
  if n.obs is distinct from a.obs then v_mud := v_mud || 'observações'::text; end if;
  if n.extras is distinct from a.extras then
    v_mud := v_mud || ('extras: ' || coalesce(nullif(public.rv_agenda_extras_texto(n.extras), ''), 'nenhum'));
  end if;
  if coalesce(array_length(v_mud, 1), 0) = 0 then return a.id; end if;

  perform public.rv_atrib_evento(a.id, 'editada_imob', 'Imobiliária alterou: ' || array_to_string(v_mud, '; '), nullif(v_eu, ''));
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', 'Agendamento alterado',
          coalesce(nullif(n.empresa, ''), 'Imobiliária') || ' alterou ' || public.rv_atrib_resumo(n) || '. Mudou: ' || array_to_string(v_mud, '; ') || '.',
          'agenda', a.id);

  -- Mudou data, horário, tipo ou imóvel → a sugestão de vistoriador antiga não vale mais.
  if (n.dia, n.inicio, n.tipo, n.imovel) is distinct from (a.dia, a.inicio, a.tipo, a.imovel) then
    cfg := public.rv_atribuicao_cfg();
    if public.rv_cfg_bool(cfg, 'ativa', true) and coalesce(cfg ->> 'modo', 'automatica') in ('automatica', 'sugerida') then
      begin
        perform set_config('rv.atrib_interno', '1', true);
        perform public.rv_atribuir_auto(a.id, 'sugerida'); -- sempre como sugestão: quem confirma o vistoriador é a equipe
        perform set_config('rv.atrib_interno', '', true);
      exception when others then
        raise warning 'rv_imob_editar_agendamento (%): %', a.id, sqlerrm;
      end;
    end if;
  end if;
  return a.id;
end $$;

revoke all on function public.rv_imob_obs_parte(text, boolean) from public, anon, authenticated;
revoke all on function public.rv_imob_agenda_bloqueio(text) from public, anon, authenticated;
revoke all on function public.rv_imob_agendamento(text, text) from public, anon;
revoke all on function public.rv_imob_editar_agendamento(text, text, jsonb) from public, anon;
grant execute on function public.rv_imob_agendamento(text, text) to authenticated;
grant execute on function public.rv_imob_editar_agendamento(text, text, jsonb) to authenticated;
