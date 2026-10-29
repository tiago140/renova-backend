-- Imóvel bem separado por imobiliária (pedido do dono, 28/10: "precisa deixar bem separado").
--   * rv_imoveis_antes: se o mesmo endereço já é imóvel de OUTRA imobiliária, o novo registro fica com a chave
--     "endereço#imob" (a chave única continua valendo); quem chegou primeiro mantém a chave pura.
--   * rv_upsert_imovel_interno: procura primeiro o imóvel desta imobiliária (#imob), depois o do endereço puro só se for
--     dela ou sem dona; achou de outra imobiliária → cria um imóvel NOVO desta imobiliária (nada é mesclado nem vaza).
--   * rv_imob_agendar (imovel_sem_mistura_entre_imobs.sql) continua igual: agora o imóvel achado é sempre desta
--     imobiliária, então o pedido já sai vinculado ao imóvel dela (sem "a vincular pela equipe").
-- Aditivo: só CREATE OR REPLACE. Aplicado como migração "rv_imovel_separado_por_imob".

CREATE OR REPLACE FUNCTION public.rv_imoveis_antes()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  v_base text;
begin
  v_base := public.rv_chave_endereco(new.cep, new.logradouro, new.numero, new.complemento, new.cidade);
  new.chave_endereco := v_base;
  -- Mesmo endereço já cadastrado por OUTRA imobiliária: este imóvel fica separado, com a chave "endereço#imob".
  -- Quem chegou primeiro mantém a chave pura; nada é mesclado entre imobiliárias.
  if v_base is not null and exists (select 1 from public.rv_imoveis i
                                     where i.chave_endereco = v_base and i.id is distinct from new.id
                                       and coalesce(i.imob_id, '') <> coalesce(new.imob_id, '')) then
    new.chave_endereco := v_base || '#' || coalesce(nullif(new.imob_id, ''), 'sem');
  end if;
  new.cep := nullif(regexp_replace(coalesce(new.cep, ''), '\D', '', 'g'), '');
  new.uf := upper(trim(coalesce(new.uf, '')));
  new.atualizado_em := now();
  return new;
end $function$;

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
      -- Cada imobiliária tem o seu imóvel: primeiro o desta imobiliária (chave com o sufixo #imob, ver rv_imoveis_antes),
      -- depois o do endereço puro, só se for desta imobiliária ou ainda sem dona.
      if nullif(p ->> 'imob_id', '') is not null then
        select i.id into v_id from public.rv_imoveis i where i.chave_endereco = v_chave || '#' || (p ->> 'imob_id');
      end if;
      if v_id is null then
        select i.id into v_id from public.rv_imoveis i where i.chave_endereco = v_chave
           and (nullif(p ->> 'imob_id', '') is null or nullif(i.imob_id, '') is null or i.imob_id = p ->> 'imob_id');
      end if;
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
