-- Imóvel de outra imobiliária não se mistura nem vaza pelo pedido de agendamento da imobiliária.
--   * rv_upsert_imovel_interno: quando o imóvel é achado pelo ENDEREÇO (sem id) e já pertence a outra imobiliária
--     (imob_id diferente do enviado), não mescla nenhum campo e não troca o imob_id; só devolve o id.
--     Edição pelo id (painel do gestor) continua igual.
--   * rv_imob_agendar: se o endereço digitado cai num imóvel que não é desta imobiliária (rv_imovel_da_imob falso),
--     o agendamento é criado sem imovel_id (a equipe vincula depois; obs "Imóvel a vincular pela equipe Renova"),
--     sem copiar m2/mobília/planejados/coordenadas daquele imóvel e sem gravar nada nele.
-- Aditivo: só CREATE OR REPLACE. Aplicado como migração "rv_imovel_sem_mistura_entre_imobs".

CREATE OR REPLACE FUNCTION public.rv_upsert_imovel_interno(p jsonb, p_modo text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_id uuid;
  v_chave text;
  v_modo text := p_modo;
begin
  if p ? 'mobilia' and nullif(p ->> 'mobilia', '') is not null and p ->> 'mobilia' not in ('sem', 'semi', 'mobiliado') then
    raise exception 'Mobília inválida (sem, semi ou mobiliado).' using errcode = '22023';
  end if;
  if p ? 'tipo' and nullif(p ->> 'tipo', '') is not null
     and p ->> 'tipo' not in ('casa', 'apartamento', 'sobrado', 'comercial', 'terreno', 'outro') then
    raise exception 'Tipo de imóvel inválido.' using errcode = '22023';
  end if;
  if nullif(p ->> 'id', '') is not null then
    v_id := (p ->> 'id')::uuid;
    if not exists (select 1 from public.rv_imoveis i where i.id = v_id) then
      raise exception 'Imóvel não encontrado.' using errcode = 'P0002';
    end if;
  else
    v_chave := public.rv_chave_endereco(p ->> 'cep', p ->> 'logradouro', p ->> 'numero', p ->> 'complemento', p ->> 'cidade');
    if v_chave is not null then
      select i.id into v_id from public.rv_imoveis i where i.chave_endereco = v_chave;
    end if;
    if v_id is null then
      if btrim(coalesce(p ->> 'logradouro', '')) = '' then
        raise exception 'Informe o logradouro do imóvel.' using errcode = '22023';
      end if;
      insert into public.rv_imoveis (cep, logradouro, numero, complemento, bairro, cidade, uf, tipo, m2, mobilia,
                                     planejados, imob_id, codigo_imobiliaria, lat, lng, obs)
      values (p ->> 'cep', btrim(p ->> 'logradouro'), btrim(coalesce(p ->> 'numero', '')),
              btrim(coalesce(p ->> 'complemento', '')), btrim(coalesce(p ->> 'bairro', '')),
              btrim(coalesce(p ->> 'cidade', '')), coalesce(p ->> 'uf', ''), nullif(p ->> 'tipo', ''),
              nullif(p ->> 'm2', '')::numeric, nullif(p ->> 'mobilia', ''), nullif(p ->> 'planejados', '')::boolean,
              nullif(p ->> 'imob_id', ''), nullif(btrim(coalesce(p ->> 'codigo_imobiliaria', '')), ''),
              nullif(p ->> 'lat', '')::double precision, nullif(p ->> 'lng', '')::double precision,
              coalesce(p ->> 'obs', ''))
      returning id into v_id;
      return v_id;
    end if;
    -- Achou pelo endereço um imóvel que já é de OUTRA imobiliária: não mistura os dados nem troca o dono.
    if nullif(p ->> 'imob_id', '') is not null
       and exists (select 1 from public.rv_imoveis i where i.id = v_id
                    and nullif(i.imob_id, '') is not null and i.imob_id <> p ->> 'imob_id') then
      return v_id;
    end if;
    if v_modo = 'sobrescrever' then v_modo := 'mesclar'; end if;
  end if;
  update public.rv_imoveis i set
    cep = public.rv_escolher(v_modo, p ? 'cep', p ->> 'cep', i.cep),
    logradouro = coalesce(public.rv_escolher(v_modo, p ? 'logradouro', btrim(p ->> 'logradouro'), i.logradouro), ''),
    numero = coalesce(public.rv_escolher(v_modo, p ? 'numero', btrim(p ->> 'numero'), i.numero), ''),
    complemento = coalesce(public.rv_escolher(v_modo, p ? 'complemento', btrim(p ->> 'complemento'), i.complemento), ''),
    bairro = coalesce(public.rv_escolher(v_modo, p ? 'bairro', btrim(p ->> 'bairro'), i.bairro), ''),
    cidade = coalesce(public.rv_escolher(v_modo, p ? 'cidade', btrim(p ->> 'cidade'), i.cidade), ''),
    uf = coalesce(public.rv_escolher(v_modo, p ? 'uf', p ->> 'uf', i.uf), ''),
    tipo = nullif(public.rv_escolher(v_modo, p ? 'tipo', p ->> 'tipo', i.tipo), ''),
    m2 = nullif(public.rv_escolher(v_modo, p ? 'm2', p ->> 'm2', i.m2::text), '')::numeric,
    mobilia = nullif(public.rv_escolher(v_modo, p ? 'mobilia', p ->> 'mobilia', i.mobilia), ''),
    planejados = nullif(public.rv_escolher(v_modo, p ? 'planejados', p ->> 'planejados', i.planejados::text), '')::boolean,
    imob_id = nullif(public.rv_escolher(v_modo, p ? 'imob_id', p ->> 'imob_id', i.imob_id), ''),
    codigo_imobiliaria = nullif(public.rv_escolher(v_modo, p ? 'codigo_imobiliaria', btrim(p ->> 'codigo_imobiliaria'), i.codigo_imobiliaria), ''),
    lat = nullif(public.rv_escolher(v_modo, p ? 'lat', p ->> 'lat', i.lat::text), '')::double precision,
    lng = nullif(public.rv_escolher(v_modo, p ? 'lng', p ->> 'lng', i.lng::text), '')::double precision,
    obs = coalesce(public.rv_escolher(v_modo, p ? 'obs', p ->> 'obs', i.obs), '')
  where i.id = v_id;
  return v_id;
exception
  when unique_violation then
    raise exception 'Já existe outro imóvel com este endereço.' using errcode = 'P0001';
  when invalid_text_representation or numeric_value_out_of_range then
    raise exception 'Dados do imóvel inválidos (metragem, coordenadas ou planejados).' using errcode = '22023';
end $function$;

CREATE OR REPLACE FUNCTION public.rv_imob_agendar(p_imob_id text, p_dados jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  val jsonb;
  v_im uuid;
  im record;
  v_empresa text;
  v_id text;
  v_mob text;
  v_obs text;
  v_grupo text;
  v_alheio boolean := false;
begin
  perform public.rv_exigir_imob(p_imob_id);
  select i.nome into v_empresa from public.portal_imobiliarias i where i.id = p_imob_id;
  if v_empresa is null then raise exception 'Imobiliária não encontrada.' using errcode = 'P0002'; end if;
  val := public.rv_validar_agendamento(p_dados);
  if (val ->> 'dia')::date < (now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'A data do agendamento já passou.' using errcode = '22023';
  end if;
  if nullif(p_dados ->> 'imovel_id', '') is not null then
    begin
      v_im := (p_dados ->> 'imovel_id')::uuid;
    exception when others then
      raise exception 'Imóvel inválido.' using errcode = '22023';
    end;
    if not public.rv_imovel_da_imob(v_im, p_imob_id) then
      raise exception 'Imóvel não encontrado.' using errcode = 'P0002';
    end if;
  else
    if jsonb_typeof(p_dados -> 'imovel') is distinct from 'object' then
      raise exception 'Informe o endereço do imóvel.' using errcode = '22023';
    end if;
    v_im := public.rv_upsert_imovel_interno((p_dados -> 'imovel') - 'id' || jsonb_build_object('imob_id', p_imob_id), 'preencher');
    -- O endereço já é de um imóvel de outra imobiliária: o pedido não se liga a ele (senão esta imobiliária passaria a
    -- ver aquele imóvel e o histórico) nem usa os dados dele; a equipe Renova vincula depois.
    v_alheio := not public.rv_imovel_da_imob(v_im, p_imob_id);
  end if;
  if not v_alheio then
    perform public.rv_upsert_imovel_interno(jsonb_strip_nulls(jsonb_build_object(
              'id', v_im, 'imob_id', p_imob_id, 'm2', p_dados -> 'm2', 'mobilia', p_dados -> 'mobilia',
              'planejados', p_dados -> 'planejados')), 'preencher');
  end if;
  select i.* into im from public.rv_imoveis i where i.id = v_im;
  if v_alheio then
    im.m2 := null; im.mobilia := null; im.planejados := null; im.lat := null; im.lng := null;
    im.bairro := btrim(coalesce(p_dados -> 'imovel' ->> 'bairro', ''));
    im.cidade := btrim(coalesce(p_dados -> 'imovel' ->> 'cidade', ''));
  end if;
  v_mob := coalesce(nullif(p_dados ->> 'mobilia', ''), im.mobilia);
  v_obs := concat_ws(' · ',
             nullif(btrim(coalesce(p_dados ->> 'obs', '')), ''),
             case when v_alheio then 'Imóvel a vincular pela equipe Renova' end,
             'Inquilino: ' || nullif(btrim(coalesce(p_dados ->> 'inquilino', '')), ''),
             'Locador: ' || nullif(btrim(coalesce(p_dados ->> 'locador', '')), ''),
             'Pedido pela imobiliária (' || public.app_meu_email() || ')');
  v_grupo := public.rv_grupo_da_imob(p_imob_id);
  perform public.rv_conferir_capacidade((val ->> 'dia')::date, v_grupo, val ->> 'inicio', null);
  v_id := 'rv-' || encode(extensions.gen_random_bytes(12), 'hex');
  insert into public.portal_agenda (id, dia, grupo, empresa, imovel, tipo, inicio, bairro, cidade, vist_email, vist_nome,
                                    obs, m2, mobiliado, geo_lat, geo_lng, imovel_id, mobilia, planejados,
                                    chaves_local, chaves_contato, imob_id, acompanhada, origem_painel, codigo_rv, garantia)
  values (v_id, (val ->> 'dia')::date, v_grupo, v_empresa, public.rv_endereco_texto(im.id),
          val ->> 'tipo', val ->> 'inicio', nullif(im.bairro, ''), nullif(im.cidade, ''),
          null, null, v_obs, coalesce(nullif(p_dados ->> 'm2', '')::numeric, im.m2),
          case when v_mob is null then null else v_mob <> 'sem' end, im.lat, im.lng,
          case when v_alheio then null else im.id end, v_mob,
          coalesce(nullif(p_dados ->> 'planejados', '')::boolean, im.planejados),
          nullif(p_dados ->> 'chaves_local', ''), nullif(btrim(coalesce(p_dados ->> 'chaves_contato', '')), ''),
          p_imob_id, (val ->> 'acompanhada')::boolean, 'rv', public.rv_gerar_codigo_rv((val ->> 'dia')::date),
          public.rv_garantia_codigo(p_dados ->> 'garantia'));
  return v_id;
end $function$;
