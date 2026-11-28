-- Partes do contrato (locador, locatário, fiador, caucionante, procurador, testemunha, administradora, outro) sem
-- cadastro de pessoas: por segurança os dados ficam SÓ dentro do agendamento (portal_agenda.partes) e da vistoria
-- (rv_revisoes.partes), informados no agendamento ou na hora de imprimir o laudo. A tela "Inquilinos e locadores"
-- saiu do painel; rv_pessoas / rv_locacoes continuam (nada é apagado) e servem só de reserva para os dados antigos.
--
-- Formato (jsonb, lista):
--   [{papel: 'locador'|'locatario'|'fiador'|'caucionante'|'procurador'|'testemunha'|'administradora'|'outro',
--     papel_livre?: texto (papel 'outro'), tipo: 'pf'|'pj', nome (obrigatório), documento?: só dígitos (CPF/CNPJ),
--     email?, whats?: só dígitos, procurador_de?: nome de quem o procurador representa,
--     socios?: [{nome, documento?, cargo?, pp?}] (pj: sócios / representantes; pp = assina por procuração)}]
--
-- Funções:
--   rv_partes_validas(jsonb)                  normaliza (trim, dígitos, até 40 partes e 20 sócios; sem nome = descartada)
--   rv_agenda_partes_salvar(text, jsonb)      gestor; imobiliária só nos agendamentos dela
--   rv_vistoria_partes(uuid)                  {partes, origem}: as da vistoria; senão as do agendamento; senão (saída/
--                                             revistoria) as da vistoria de origem; senão as antigas (rv_locacoes ->
--                                             rv_pessoas). origem: vistoria | agendamento | entrada | locacao | nenhuma
--   rv_vistoria_partes_salvar(uuid, jsonb)    gestor, ADM master ou admin da imobiliária da vistoria; grava em
--                                             rv_revisoes.partes (sem revisão ainda: no agendamento da vistoria)
--   rv_vistoria_partes_interno(uuid, int)     o mesmo cálculo sem conferência de acesso (só service role: Edge
--                                             Function painel-laudo-dados)
--   rv_imob_agendar                           passa a gravar p_dados->'partes' em portal_agenda.partes
--                                             (definição viva + só essa linha; resto igual)
-- Aditivo: só ADD COLUMN IF NOT EXISTS e CREATE OR REPLACE. Aplicado como migração "rv_partes_do_contrato".

alter table public.portal_agenda add column if not exists partes jsonb;
alter table public.rv_revisoes add column if not exists partes jsonb;
comment on column public.portal_agenda.partes is 'Partes do contrato informadas no agendamento (rv_partes_validas). Sem cadastro de pessoas.';
comment on column public.rv_revisoes.partes is 'Partes do contrato do laudo (editadas na impressão; rv_partes_validas). Prevalecem sobre as do agendamento.';

CREATE OR REPLACE FUNCTION public.rv_partes_validas(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare
  saida jsonb := '[]'::jsonb;
  x jsonb;
  s jsonb;
  socios jsonb;
  v_papel text;
  v_tipo text;
  v_nome text;
  v_doc text;
  v_item jsonb;
  n int := 0;
  ns int;
begin
  if p is null or jsonb_typeof(p) <> 'array' then return '[]'::jsonb; end if;
  for x in select e from jsonb_array_elements(p) e loop
    exit when n >= 40;
    continue when jsonb_typeof(x) <> 'object';
    v_nome := left(regexp_replace(btrim(coalesce(x ->> 'nome', '')), '\s+', ' ', 'g'), 200);
    continue when v_nome = '';
    v_papel := lower(btrim(coalesce(x ->> 'papel', '')));
    if v_papel not in ('locador', 'locatario', 'fiador', 'caucionante', 'procurador', 'testemunha', 'administradora', 'outro') then
      v_papel := 'outro';
    end if;
    v_tipo := case when lower(coalesce(x ->> 'tipo', '')) = 'pj' then 'pj' else 'pf' end;
    v_doc := left(regexp_replace(coalesce(x ->> 'documento', ''), '\D', '', 'g'), 14);
    v_item := jsonb_build_object('papel', v_papel, 'tipo', v_tipo, 'nome', v_nome);
    if v_papel = 'outro' and nullif(btrim(coalesce(x ->> 'papel_livre', '')), '') is not null then
      v_item := v_item || jsonb_build_object('papel_livre', left(btrim(x ->> 'papel_livre'), 60));
    end if;
    if v_doc <> '' then v_item := v_item || jsonb_build_object('documento', v_doc); end if;
    if nullif(btrim(coalesce(x ->> 'email', '')), '') is not null then
      v_item := v_item || jsonb_build_object('email', left(lower(btrim(x ->> 'email')), 200));
    end if;
    if regexp_replace(coalesce(x ->> 'whats', ''), '\D', '', 'g') <> '' then
      v_item := v_item || jsonb_build_object('whats', left(regexp_replace(x ->> 'whats', '\D', '', 'g'), 20));
    end if;
    if v_papel = 'procurador' and nullif(btrim(coalesce(x ->> 'procurador_de', '')), '') is not null then
      v_item := v_item || jsonb_build_object('procurador_de', left(btrim(x ->> 'procurador_de'), 200));
    end if;
    if v_tipo = 'pj' and jsonb_typeof(x -> 'socios') = 'array' then
      socios := '[]'::jsonb;
      ns := 0;
      for s in select e from jsonb_array_elements(x -> 'socios') e loop
        exit when ns >= 20;
        continue when jsonb_typeof(s) <> 'object' or btrim(coalesce(s ->> 'nome', '')) = '';
        socios := socios || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
          'nome', left(regexp_replace(btrim(s ->> 'nome'), '\s+', ' ', 'g'), 200),
          'documento', nullif(left(regexp_replace(coalesce(s ->> 'documento', ''), '\D', '', 'g'), 14), ''),
          'cargo', nullif(left(btrim(coalesce(s ->> 'cargo', '')), 60), ''),
          -- assina por procuração (p.p.) pela empresa — ex.: a imobiliária pelo locador (Tiago, 28/11/2026)
          'pp', case when s ->> 'pp' = 'true' then true end)));
        ns := ns + 1;
      end loop;
      if ns > 0 then v_item := v_item || jsonb_build_object('socios', socios); end if;
    end if;
    saida := saida || jsonb_build_array(v_item);
    n := n + 1;
  end loop;
  return saida;
end $function$;

CREATE OR REPLACE FUNCTION public.rv_agenda_partes_salvar(p_agenda_id text, p_partes jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_imob text;
  v_partes jsonb := public.rv_partes_validas(p_partes);
begin
  select a.imob_id into v_imob from public.portal_agenda a where a.id = p_agenda_id;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if not coalesce(public.app_eh_gestor(), false)
     and (v_imob is null or v_imob not in (select public.rv_minhas_imobs())) then
    raise exception 'Sem acesso a este agendamento.' using errcode = '42501';
  end if;
  update public.portal_agenda a set partes = case when jsonb_array_length(v_partes) = 0 then null else v_partes end
   where a.id = p_agenda_id;
  return v_partes;
end $function$;

-- Partes efetivas de uma vistoria, sem conferir acesso (p_nivel evita laço entre saída e entrada).
CREATE OR REPLACE FUNCTION public.rv_vistoria_partes_interno(p_vistoria_id uuid, p_nivel int DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_rev jsonb;
  v record;
  v_ag_partes jsonb;
  v_locacao uuid;
  v_orig text;
  v_oid uuid;
  r jsonb;
  loc record;
  pes record;
  lista jsonb := '[]'::jsonb;
begin
  select rv.partes into v_rev from public.rv_revisoes rv where rv.vistoria_id = p_vistoria_id;
  if jsonb_typeof(v_rev) = 'array' and jsonb_array_length(v_rev) > 0 then
    return jsonb_build_object('partes', v_rev, 'origem', 'vistoria');
  end if;
  select x.id, x.agenda_id, x.entrada_id, x.snapshot -> 'vistoria' as sv into v
    from public.app_vistorias x where x.id = p_vistoria_id;
  if v.agenda_id is not null then
    select a.partes, a.locacao_id into v_ag_partes, v_locacao from public.portal_agenda a where a.id = v.agenda_id;
    if jsonb_typeof(v_ag_partes) = 'array' and jsonb_array_length(v_ag_partes) > 0 then
      return jsonb_build_object('partes', v_ag_partes, 'origem', 'agendamento');
    end if;
  end if;
  -- saída / revistoria: as partes da vistoria de origem (mesmo critério de painel-laudo-dados idOrigem)
  if p_nivel < 3 then
    foreach v_orig in array array[v.entrada_id, v.sv ->> 'entrada_id', v.sv ->> 'origem_remota'] loop
      continue when v_orig is null or v_orig = '';
      if left(v_orig, 1) = '{' then
        begin
          v_orig := (v_orig::jsonb) ->> 'id';
        exception when others then
          continue;
        end;
      end if;
      continue when v_orig is null or length(v_orig) <> 36;
      begin
        v_oid := v_orig::uuid;
      exception when others then
        continue;
      end;
      continue when v_oid = p_vistoria_id;
      r := public.rv_vistoria_partes_interno(v_oid, p_nivel + 1);
      if jsonb_array_length(coalesce(r -> 'partes', '[]'::jsonb)) > 0 and r ->> 'origem' <> 'locacao' then
        return jsonb_build_object('partes', r -> 'partes', 'origem', 'entrada');
      end if;
      exit;
    end loop;
  end if;
  -- dados antigos: inquilino e locador da locação do agendamento (rv_pessoas)
  if v_locacao is not null then
    select l.inquilino_id, l.locador_id into loc from public.rv_locacoes l where l.id = v_locacao;
    for pes in
      select 'locador' as papel, p.nome, p.documento, p.email, p.whats from public.rv_pessoas p where p.id = loc.locador_id
      union all
      select 'locatario', p.nome, p.documento, p.email, p.whats from public.rv_pessoas p where p.id = loc.inquilino_id
    loop
      lista := lista || jsonb_build_array(jsonb_build_object(
        'papel', pes.papel, 'nome', pes.nome, 'documento', pes.documento, 'email', pes.email, 'whats', pes.whats,
        'tipo', case when length(regexp_replace(coalesce(pes.documento, ''), '\D', '', 'g')) = 14 then 'pj' else 'pf' end));
    end loop;
    lista := public.rv_partes_validas(lista);
    if jsonb_array_length(lista) > 0 then
      return jsonb_build_object('partes', lista, 'origem', 'locacao');
    end if;
  end if;
  -- sem locação própria: as antigas da vistoria de origem, se houver
  if jsonb_array_length(coalesce(r -> 'partes', '[]'::jsonb)) > 0 then
    return jsonb_build_object('partes', r -> 'partes', 'origem', 'entrada');
  end if;
  return jsonb_build_object('partes', '[]'::jsonb, 'origem', 'nenhuma');
end $function$;

CREATE OR REPLACE FUNCTION public.rv_vistoria_imob(p_vistoria_id uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce((select r.imob_id from public.rv_revisoes r where r.vistoria_id = p_vistoria_id),
                  (select a.imob_id from public.app_vistorias v join public.portal_agenda a on a.id = v.agenda_id
                    where v.id = p_vistoria_id))
$function$;

CREATE OR REPLACE FUNCTION public.rv_vistoria_partes(p_vistoria_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_imob text;
begin
  if not exists (select 1 from public.app_vistorias v where v.id = p_vistoria_id) then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0002';
  end if;
  if not (public.rv_eh_servico() or coalesce(public.app_eh_gestor(), false) or coalesce(public.rv_eh_master(), false)) then
    v_imob := public.rv_vistoria_imob(p_vistoria_id);
    if v_imob is null or v_imob not in (select public.rv_minhas_imobs()) then
      raise exception 'Sem acesso a esta vistoria.' using errcode = '42501';
    end if;
  end if;
  return public.rv_vistoria_partes_interno(p_vistoria_id, 0);
end $function$;

CREATE OR REPLACE FUNCTION public.rv_vistoria_partes_salvar(p_vistoria_id uuid, p_partes jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_imob text;
  v_agenda text;
  v_partes jsonb := public.rv_partes_validas(p_partes);
  v_valor jsonb;
begin
  select v.agenda_id into v_agenda from public.app_vistorias v where v.id = p_vistoria_id;
  if not found then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  if not (coalesce(public.app_eh_gestor(), false) or coalesce(public.rv_eh_master(), false)) then
    v_imob := public.rv_vistoria_imob(p_vistoria_id);
    if v_imob is null or v_imob not in (select public.rv_minhas_imobs_admin()) then
      raise exception 'Só a equipe Renova ou o administrador da imobiliária altera as partes do laudo.' using errcode = '42501';
    end if;
  end if;
  v_valor := case when jsonb_array_length(v_partes) = 0 then null else v_partes end;
  update public.rv_revisoes r set partes = v_valor where r.vistoria_id = p_vistoria_id;
  if not found then
    -- vistoria ainda sem revisão: guarda no agendamento dela
    if v_agenda is null then
      raise exception 'Esta vistoria não tem revisão nem agendamento onde guardar as partes.' using errcode = 'P0002';
    end if;
    update public.portal_agenda a set partes = v_valor where a.id = v_agenda;
  end if;
  return v_partes;
end $function$;

-- Pedido da imobiliária: a definição viva (imovel_sem_mistura_entre_imobs.sql) + as partes do contrato (p_dados.partes).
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
                                    chaves_local, chaves_contato, imob_id, acompanhada, origem_painel, codigo_rv, garantia,
                                    partes)
  values (v_id, (val ->> 'dia')::date, v_grupo, v_empresa, public.rv_endereco_texto(im.id),
          val ->> 'tipo', val ->> 'inicio', nullif(im.bairro, ''), nullif(im.cidade, ''),
          null, null, v_obs, coalesce(nullif(p_dados ->> 'm2', '')::numeric, im.m2),
          case when v_mob is null then null else v_mob <> 'sem' end, im.lat, im.lng,
          case when v_alheio then null else im.id end, v_mob,
          coalesce(nullif(p_dados ->> 'planejados', '')::boolean, im.planejados),
          nullif(p_dados ->> 'chaves_local', ''), nullif(btrim(coalesce(p_dados ->> 'chaves_contato', '')), ''),
          p_imob_id, (val ->> 'acompanhada')::boolean, 'rv', public.rv_gerar_codigo_rv((val ->> 'dia')::date),
          public.rv_garantia_codigo(p_dados ->> 'garantia'),
          nullif(public.rv_partes_validas(p_dados -> 'partes'), '[]'::jsonb));
  return v_id;
end $function$;

revoke all on function public.rv_partes_validas(jsonb) from public, anon;
revoke all on function public.rv_agenda_partes_salvar(text, jsonb) from public, anon;
revoke all on function public.rv_vistoria_partes_interno(uuid, int) from public, anon, authenticated;
revoke all on function public.rv_vistoria_imob(uuid) from public, anon, authenticated;
revoke all on function public.rv_vistoria_partes(uuid) from public, anon;
revoke all on function public.rv_vistoria_partes_salvar(uuid, jsonb) from public, anon;
grant execute on function public.rv_partes_validas(jsonb) to authenticated, service_role;
grant execute on function public.rv_agenda_partes_salvar(text, jsonb) to authenticated, service_role;
grant execute on function public.rv_vistoria_partes_interno(uuid, int) to service_role;
grant execute on function public.rv_vistoria_imob(uuid) to service_role;
grant execute on function public.rv_vistoria_partes(uuid) to authenticated, service_role;
grant execute on function public.rv_vistoria_partes_salvar(uuid, jsonb) to authenticated, service_role;
