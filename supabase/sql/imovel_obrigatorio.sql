-- Cadastro de imóvel obrigatório e único (Tiago, 18/11/2026): tudo gira em torno do cadastro de imóveis.
-- Não se cadastra nem se agenda sem endereço completo (CEP, rua, número, bairro, cidade, UF), tipo, m², mobília e
-- planejados (tem ou não). Vale para a imobiliária e para a equipe Renova. Imóveis e agendamentos antigos ficam como
-- estão: a cobrança vem quando o imóvel é usado de novo. A importação do arquivo do dia não muda (vai sair de uso).

create or replace function public.rv_imovel_faltas(p_imovel uuid)
returns text[] language sql stable security definer set search_path = '' as $$
  select coalesce((select array_remove(array[
      case when length(regexp_replace(coalesce(i.cep, ''), '\D', '', 'g')) <> 8 then 'CEP' end,
      case when btrim(coalesce(i.logradouro, '')) = '' then 'rua' end,
      case when btrim(coalesce(i.numero, '')) = '' then 'número' end,
      case when btrim(coalesce(i.bairro, '')) = '' then 'bairro' end,
      case when btrim(coalesce(i.cidade, '')) = '' then 'cidade' end,
      case when length(btrim(coalesce(i.uf, ''))) <> 2 then 'UF' end,
      case when coalesce(i.tipo, '') = '' then 'tipo do imóvel' end,
      case when coalesce(i.m2, 0) <= 0 then 'área (m²)' end,
      case when coalesce(i.mobilia, '') = '' then 'mobília' end,
      case when i.planejados is null then 'planejados (tem ou não)' end], null)
    from public.rv_imoveis i where i.id = p_imovel), array['imóvel'])
$$;
revoke all on function public.rv_imovel_faltas(uuid) from public, anon;
grant execute on function public.rv_imovel_faltas(uuid) to authenticated;

create or replace function public.rv_exigir_imovel_completo(p_imovel uuid)
returns void language plpgsql stable security definer set search_path = '' as $$
declare f text[] := public.rv_imovel_faltas(p_imovel);
begin
  if coalesce(array_length(f, 1), 0) > 0 then
    raise exception 'Complete o cadastro do imóvel antes de continuar. Falta: %.', array_to_string(f, ', ') using errcode = 'P0001';
  end if;
end $$;
revoke all on function public.rv_exigir_imovel_completo(uuid) from public, anon, authenticated;

-- Cadastro pelo painel (equipe Renova): formulário completo (traz o logradouro) só grava se ficar completo.
create or replace function public.rv_upsert_imovel(dados jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  perform public.rv_exigir_gestor();
  v := public.rv_upsert_imovel_interno(rv_upsert_imovel.dados,
         case when nullif(rv_upsert_imovel.dados ->> 'id', '') is not null then 'sobrescrever' else 'mesclar' end);
  if rv_upsert_imovel.dados ? 'logradouro' then perform public.rv_exigir_imovel_completo(v); end if;
  return v;
end $$;

-- Rescisão ligada ao cadastro único
alter table public.portal_rescisoes add column if not exists imovel_id uuid references public.rv_imoveis(id);

-- Lista os imóveis da imobiliária para a tela da rescisão (busca) ou um só (p_id).
create or replace function public.rv_rescisao_imoveis(p_imob text, p_busca text, p_id uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_b text := public.app_sem_acento(lower(btrim(coalesce(p_busca, ''))));
begin
  if not coalesce(public.app_eh_gestor(), false) then perform public.rv_exigir_imob(p_imob); end if;
  return coalesce((select jsonb_agg(x.j) from (
    select to_jsonb(i) - 'chave_endereco' - 'lat' - 'lng' - 'obs'
           || jsonb_build_object('texto', concat_ws(' - ', nullif(i.codigo_imobiliaria, ''), public.rv_endereco_texto(i.id)),
                                 'incompleto', coalesce(array_length(public.rv_imovel_faltas(i.id), 1), 0) > 0) as j
      from public.rv_imoveis i
     where i.imob_id = p_imob
       and (case when p_id is not null then i.id = p_id
                 else length(v_b) >= 3 and public.app_sem_acento(lower(concat_ws(' ', i.codigo_imobiliaria, i.logradouro, i.numero, i.complemento, i.bairro, i.cidade, i.cep))) like '%' || v_b || '%' end)
     order by i.atualizado_em desc nulls last limit 12) x), '[]'::jsonb);
end $$;
revoke all on function public.rv_rescisao_imoveis(text, text, uuid) from public, anon;
grant execute on function public.rv_rescisao_imoveis(text, text, uuid) to authenticated;

-- Grava (ou completa) o imóvel da rescisão no cadastro único e devolve o id e o texto do endereço.
-- Equipe Renova com imóvel escolhido: corrige o cadastro. Imobiliária: só preenche o que estava vazio.
create or replace function public.rv_rescisao_imovel_salvar(p_imob text, p_dados jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_gestor boolean := coalesce(public.app_eh_gestor(), false);
  v_id uuid; v uuid;
  d jsonb := coalesce(p_dados, '{}'::jsonb) - 'id' - 'imob_id' - 'lat' - 'lng' - 'obs';
begin
  if not v_gestor then perform public.rv_exigir_imob(p_imob); end if;
  if not exists (select 1 from public.portal_imobiliarias i where i.id = p_imob) then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  begin v_id := nullif(p_dados ->> 'id', '')::uuid; exception when others then v_id := null; end;
  if v_id is not null and not exists (select 1 from public.rv_imoveis i where i.id = v_id and i.imob_id = p_imob) then
    v_id := null; -- imóvel de outra imobiliária (ou apagado): trata como endereço novo desta
  end if;
  if v_id is not null then
    v := public.rv_upsert_imovel_interno(d || jsonb_build_object('id', v_id, 'imob_id', p_imob), case when v_gestor then 'sobrescrever' else 'preencher' end);
  else
    v := public.rv_upsert_imovel_interno(d || jsonb_build_object('imob_id', p_imob), 'preencher');
    if not exists (select 1 from public.rv_imoveis i where i.id = v and i.imob_id = p_imob) then
      raise exception 'Este endereço já está no cadastro de outra imobiliária. Fale com a Renova para ligar o imóvel.' using errcode = 'P0001';
    end if;
  end if;
  perform public.rv_exigir_imovel_completo(v);
  return (select jsonb_build_object('id', i.id, 'texto', concat_ws(' - ', nullif(i.codigo_imobiliaria, ''), public.rv_endereco_texto(i.id)),
                                    'cidade', i.cidade, 'm2', i.m2, 'mobilia', i.mobilia, 'planejados', i.planejados)
            from public.rv_imoveis i where i.id = v);
end $$;
revoke all on function public.rv_rescisao_imovel_salvar(text, jsonb) from public, anon;
grant execute on function public.rv_rescisao_imovel_salvar(text, jsonb) to authenticated;

-- Rescisão nova só entra ligada a um imóvel completo, com m², mobília e planejados.
create or replace function public.rv_rescisao_exigir_imovel_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.imovel_id is null then
    raise exception 'Cadastre o imóvel da rescisão (endereço completo, tipo, m², mobília e planejados).' using errcode = 'P0001';
  end if;
  perform public.rv_exigir_imovel_completo(new.imovel_id);
  if new.m2 is null or new.mobilia is null or new.planejados is null then
    raise exception 'Informe a área (m²), a mobília e se tem planejados.' using errcode = 'P0001';
  end if;
  return new;
end $$;
revoke all on function public.rv_rescisao_exigir_imovel_tg() from public, anon, authenticated;
drop trigger if exists rv_rescisao_exigir_imovel on public.portal_rescisoes;
create trigger rv_rescisao_exigir_imovel before insert on public.portal_rescisoes
  for each row execute function public.rv_rescisao_exigir_imovel_tg();

-- Agendamentos: emendas nas funções que já existem (o resto delas fica igual).
do $$
declare d text; n text;
  a_cap constant text := 'perform public.rv_conferir_capacidade((val ->> ''dia'')::date, v_grupo, val ->> ''inicio'', null);';
begin
  -- 1) agendamento novo pela equipe Renova
  d := pg_get_functiondef('public.rv_salvar_agendamento(jsonb)'::regprocedure);
  if position('rv_exigir_imovel_completo' in d) = 0 then
    if position(a_cap in d) = 0 then raise exception 'rv_salvar_agendamento: ponto de emenda não encontrado'; end if;
    execute replace(d, a_cap, 'perform public.rv_exigir_imovel_completo(im.id); ' || a_cap);
  end if;
  -- 2) pedido da imobiliária: completa o cadastro com o que veio da tela e exige o imóvel completo
  d := pg_get_functiondef('public.rv_imob_agendar(text, jsonb)'::regprocedure);
  if position('rv_exigir_imovel_completo' in d) = 0 then
    n := 'perform public.rv_upsert_imovel_interno(jsonb_strip_nulls(jsonb_build_object(';
    if position(a_cap in d) = 0 or position(n in d) = 0 then raise exception 'rv_imob_agendar: ponto de emenda não encontrado'; end if;
    d := replace(d, n, 'perform public.rv_upsert_imovel_interno(coalesce(case when jsonb_typeof(p_dados -> ''imovel'') = ''object'' then (p_dados -> ''imovel'') - ''id'' - ''imob_id'' end, ''{}''::jsonb) || jsonb_strip_nulls(jsonb_build_object(');
    d := replace(d, a_cap, 'if v_alheio then if nullif(p_dados ->> ''m2'', '''') is null or nullif(p_dados ->> ''mobilia'', '''') is null or nullif(p_dados ->> ''planejados'', '''') is null then raise exception ''Informe a área (m²), a mobília e se tem planejados.'' using errcode = ''P0001''; end if; else perform public.rv_exigir_imovel_completo(v_im); end if; ' || a_cap);
    execute d;
  end if;
  -- 3) vistoria de saída da rescisão: usa o imóvel ligado à rescisão (em vez de adivinhar pelo texto) e exige completo
  d := pg_get_functiondef('public.rv_agendar_da_rescisao(uuid, date, text, text, text)'::regprocedure);
  if position('r.imovel_id' in d) = 0 then
    n := 'v_im := public.rv_upsert_imovel_interno(jsonb_build_object(';
    if position(n in d) = 0 or position('''imob_id'', r.imob_id), ''preencher'');' in d) = 0 then raise exception 'rv_agendar_da_rescisao: ponto de emenda não encontrado'; end if;
    d := replace(d, n, 'v_im := coalesce(r.imovel_id, public.rv_upsert_imovel_interno(jsonb_build_object(');
    d := replace(d, '''imob_id'', r.imob_id), ''preencher'');', '''imob_id'', r.imob_id), ''preencher''));');
    execute d;
  end if;
  d := pg_get_functiondef('public.rv_agendar_da_rescisao(uuid, date, text, text, text, text)'::regprocedure);
  if position('rv_exigir_imovel_completo' in d) = 0 then
    n := 'v_partes := public.rv_partes_da_rescisao(p_rescisao_id);';
    if position(n in d) = 0 then raise exception 'rv_agendar_da_rescisao (garantia): ponto de emenda não encontrado'; end if;
    execute replace(d, n, 'perform public.rv_exigir_imovel_completo((r ->> ''imovel_id'')::uuid); ' || n);
  end if;
end $$;
