-- Imobiliária inclui ambiente e item (Tiago, 30/11/2026): o login da imobiliária pode incluir ambiente (comum ou
-- telhado) e item, com texto e fotos, SÓ nas vistorias dela JÁ LIBERADAS e ainda não assinadas. Ela só altera e exclui
-- o que ela mesma incluiu; no laudo o nome sai com " · incluído pela imobiliária".
do $mig$
declare d text;
begin
execute $f$
create or replace function public.rv_imob_pode_incluir(p_vistoria uuid)
 returns boolean language sql stable security definer set search_path to ''
as $b$
  select not coalesce(public.app_eh_gestor(), false)
     and p_vistoria in (select x from public.rv_vistorias_liberadas_minhas() x)
     and exists (select 1 from public.rv_revisoes r where r.vistoria_id = p_vistoria and r.situacao = 'liberada')
     and not public.rv_laudo_assinado_fechado(p_vistoria)
$b$
$f$;
revoke all on function public.rv_imob_pode_incluir(uuid) from public, anon;
grant execute on function public.rv_imob_pode_incluir(uuid) to authenticated;

-- item do painel incluído pela imobiliária (para as fotos)
execute $f$
create or replace function public.rv_item_da_imob(p_vistoria uuid, p_item text)
 returns boolean language sql stable security definer set search_path to ''
as $b$
  select exists (select 1 from public.rv_revisoes r, jsonb_array_elements(coalesce(r.ambientes_painel, '[]'::jsonb)) a,
                        jsonb_array_elements(coalesce(a -> 'itens', '[]'::jsonb)) i
                  where r.vistoria_id = p_vistoria and i ->> 'id' = p_item and i ->> 'imob' = 'true')
$b$
$f$;
revoke all on function public.rv_item_da_imob(uuid, text) from public, anon;
grant execute on function public.rv_item_da_imob(uuid, text) to authenticated;

-- 1) salvar
d := pg_get_functiondef('public.rv_ambiente_painel_salvar'::regproc);
if position('rv_imob_pode_incluir' in d) = 0 then
  d := replace(d, $x$  v_snap jsonb; v_lista jsonb; v_id text; v_nome text; v_tipo text; v_itens jsonb := '[]'::jsonb; i jsonb; v_novo jsonb; v_in text;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova inclui ambientes pelo painel.' using errcode = '42501';
  end if;$x$, $x$  v_snap jsonb; v_lista jsonb; v_id text; v_nome text; v_tipo text; v_itens jsonb := '[]'::jsonb; i jsonb; v_novo jsonb; v_in text;
  v_imob boolean := false; v_ant jsonb;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    v_imob := coalesce(public.rv_imob_pode_incluir(p_vistoria), false);
    if not v_imob then
      raise exception 'A imobiliária inclui ambiente e item só nas vistorias dela já liberadas e ainda não assinadas.' using errcode = '42501';
    end if;
  end if;$x$);
  d := replace(d, $x$  v_nome := left(btrim(coalesce(p_ambiente ->> 'nome', '')), 80);$x$,
                  $x$  v_nome := left(btrim(regexp_replace(coalesce(p_ambiente ->> 'nome', ''), '\s*·\s*incluído pela imobiliária\s*$', '', 'i')), 80);$x$);
  d := replace(d, $x$    v_in := left(btrim(coalesce(i ->> 'nome', '')), 80);
    continue when v_in = '';
    v_itens := v_itens || jsonb_build_array(jsonb_build_object(
      'id', coalesce(nullif(i ->> 'id', ''), 'painel-' || gen_random_uuid()::text),
      'nome', v_in, 'descricao', left(btrim(coalesce(i ->> 'descricao', '')), 6000)));
  end loop;$x$, $x$    v_in := left(btrim(regexp_replace(coalesce(i ->> 'nome', ''), '\s*·\s*incluído pela imobiliária\s*$', '', 'i')), 80);
    continue when v_in = '';
    -- imobiliária: só entra item novo ou item que ela mesma incluiu; os da Renova são mantidos como estão (abaixo)
    continue when v_imob and nullif(i ->> 'id', '') is not null and not exists (
      select 1 from jsonb_array_elements(v_lista) a, jsonb_array_elements(coalesce(a -> 'itens', '[]'::jsonb)) x
       where a ->> 'id' = v_id and x ->> 'id' = i ->> 'id' and x ->> 'imob' = 'true');
    v_itens := v_itens || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'id', coalesce(nullif(i ->> 'id', ''), 'painel-' || gen_random_uuid()::text),
      'nome', v_in, 'descricao', left(btrim(coalesce(i ->> 'descricao', '')), 6000),
      'imob', case when v_imob or exists (
          select 1 from jsonb_array_elements(v_lista) a, jsonb_array_elements(coalesce(a -> 'itens', '[]'::jsonb)) x
           where a ->> 'id' = v_id and x ->> 'id' = i ->> 'id' and x ->> 'imob' = 'true') then true end)));
  end loop;
  select x into v_ant from jsonb_array_elements(v_lista) x where x ->> 'id' = v_id;
  if v_imob then
    if v_ant is not null and v_tipo <> 'extra' and v_ant ->> 'origem' is distinct from 'imobiliaria' then
      raise exception 'Este ambiente foi incluído pela Renova: a imobiliária só altera o que ela mesma incluiu.' using errcode = '42501';
    end if;
    -- mantém os itens da Renova deste ambiente, na frente dos da imobiliária
    v_itens := coalesce((select jsonb_agg(x order by o) from jsonb_array_elements(coalesce(v_ant -> 'itens', '[]'::jsonb)) with ordinality t(x, o)
                          where x ->> 'imob' is distinct from 'true'), '[]'::jsonb) || v_itens;
  end if;$x$);
  d := replace(d, $x$  v_novo := jsonb_build_object('id', v_id, 'nome', v_nome, 'tipo', v_tipo, 'itens', v_itens, 'por', me,$x$,
                  $x$  v_novo := jsonb_build_object('id', v_id, 'nome', v_nome, 'tipo', v_tipo, 'itens', v_itens,
                               'origem', case when v_tipo <> 'extra' and (v_imob or v_ant ->> 'origem' = 'imobiliaria') then 'imobiliaria' else 'renova' end,
                               'por', case when v_ant is not null and not v_imob and v_tipo <> 'extra' then coalesce(v_ant ->> 'por', me) else me end,$x$);
  if position('v_imob := coalesce' in d) = 0 or position('v_ant ->> ''origem''' in d) = 0 or position('''imob'', case' in d) = 0 then
    raise exception 'rv_ambiente_painel_salvar: trecho nao encontrado';
  end if;
  execute d;
end if;

-- 2) excluir
d := pg_get_functiondef('public.rv_ambiente_painel_excluir'::regproc);
if position('rv_imob_pode_incluir' in d) = 0 then
  d := replace(d, $x$  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova exclui ambientes do painel.' using errcode = '42501';
  end if;$x$, $x$  if not coalesce(public.app_eh_gestor(), false) then
    if not coalesce(public.rv_imob_pode_incluir(p_vistoria), false)
       or not exists (select 1 from public.rv_revisoes r, jsonb_array_elements(coalesce(r.ambientes_painel, '[]'::jsonb)) x
                       where r.vistoria_id = p_vistoria and x ->> 'id' = p_id and x ->> 'origem' = 'imobiliaria') then
      raise exception 'A imobiliária só exclui ambiente que ela mesma incluiu, em vistoria liberada e ainda não assinada.' using errcode = '42501';
    end if;
  end if;$x$);
  if position('rv_imob_pode_incluir' in d) = 0 then raise exception 'rv_ambiente_painel_excluir: trecho nao encontrado'; end if;
  execute d;
end if;

-- 3) fotos e vídeos no item que a imobiliária incluiu
d := pg_get_functiondef('public.rv_midia_painel'::regproc);
if position('rv_item_da_imob' in d) = 0 then
  d := replace(d, $x$                                  where a.vistoria_id = p_vistoria and a.foto_id = p_foto and a.acao = 'adicionar' limit 1), '') like 'painel-%')) then$x$,
  $x$                                  where a.vistoria_id = p_vistoria and a.foto_id = p_foto and a.acao = 'adicionar' limit 1), '') like 'painel-%')
       or (p_acao in ('adicionar', 'excluir') and coalesce(public.rv_imob_pode_incluir(p_vistoria), false)
           and public.rv_item_da_imob(p_vistoria, coalesce(p_item, (select a.item_id from public.rv_midias_ajustes a
                                  where a.vistoria_id = p_vistoria and a.foto_id = p_foto and a.acao = 'adicionar' limit 1), '')))) then$x$);
  if position('rv_item_da_imob' in d) = 0 then raise exception 'rv_midia_painel: trecho nao encontrado'; end if;
  execute d;
end if;

-- 4) o nome sai marcado no laudo (PDF, web e link)
d := pg_get_functiondef('public.rv_snapshot_com_ambientes_painel'::regproc);
if position('incluído pela imobiliária' in d) = 0 then
  d := replace(d, $x$        'id', a ->> 'id', 'nome', a ->> 'nome', 'vistoria_id', p_vistoria,$x$,
                  $x$        'id', a ->> 'id', 'nome', (a ->> 'nome') || case when a ->> 'origem' = 'imobiliaria' then ' · incluído pela imobiliária' else '' end, 'vistoria_id', p_vistoria,$x$);
  d := replace(d, $x$        'id', i ->> 'id', 'ambiente_id', a ->> 'id', 'nome', i ->> 'nome', 'descricao', coalesce(i ->> 'descricao', ''),$x$,
                  $x$        'id', i ->> 'id', 'ambiente_id', a ->> 'id', 'nome', (i ->> 'nome') || case when i ->> 'imob' = 'true' and a ->> 'origem' is distinct from 'imobiliaria' then ' · incluído pela imobiliária' else '' end, 'descricao', coalesce(i ->> 'descricao', ''), 'por_imob', (i ->> 'imob' = 'true'),$x$);
  d := replace(d, $x$        'origem', 'painel', 'tipo', coalesce(a ->> 'tipo', 'comum')));$x$,
                  $x$        'origem', 'painel', 'tipo', coalesce(a ->> 'tipo', 'comum'), 'por_imob', (a ->> 'origem' = 'imobiliaria')));$x$);
  if position('incluído pela imobiliária' in d) = 0 or position('''por_imob'', (a' in d) = 0 then raise exception 'snapshot: trecho nao encontrado'; end if;
  execute d;
end if;
end $mig$;

-- 5) a imobiliária envia o arquivo para a pasta <vistoria>/painel/
create or replace function public.rv_imob_pode_incluir_pasta(p_pasta text)
 returns boolean language plpgsql stable security definer set search_path to ''
as $b$
begin
  if p_pasta !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then return false; end if;
  return coalesce(public.rv_imob_pode_incluir(p_pasta::uuid), false);
end $b$;
revoke all on function public.rv_imob_pode_incluir_pasta(text) from public, anon;
grant execute on function public.rv_imob_pode_incluir_pasta(text) to authenticated;
drop policy if exists rv_imob_midias_painel_inserir on storage.objects;
create policy rv_imob_midias_painel_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'vistorias' and (storage.foldername(name))[2] = 'painel'
              and (select public.rv_imob_pode_incluir_pasta((storage.foldername(name))[1])));

-- 6) (migração imob_inclui_ambiente_item_trava) a trava rv_app_vistorias_travar_liberada deixa passar a inclusão da
-- imobiliária feita pelas funções acima: elas marcam set_config('rv.imob_inclui', <vistoria>, true) e a trava confere
-- rv_imob_pode_incluir de novo. Atualização direta do snapshot pela imobiliária continua travada.
