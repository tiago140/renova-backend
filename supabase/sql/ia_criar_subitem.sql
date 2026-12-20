-- Subitem criado pela IA na correção completa pelas fotos (Tiago, 20/12/2026: "O vistoriador é obrigado a descrever a
-- parte, mas mantenha onde está posicionado - Você consegue criar um sub item e direcionar as fotos se for preciso para
-- o subitem?"). Só aditivo: uma função nova, nada existente muda.
--
-- Peça essencial que aparece nas fotos e não tem item (vaso sanitário, box, chuveiro, pia, tanque): a painel-ia cria o
-- item da peça no ambiente, com o texto escrito pelas fotos, e LIGA a ele as fotos onde a peça aparece. As fotos
-- originais continuam onde estão (nada é movido, ocultado ou apagado; nenhum arquivo é copiado nem removido).
--
-- Faz o mesmo que o painel faz ao incluir item e incluir foto, pelos mesmos caminhos:
--   - item: entra em rv_revisoes.ambientes_painel como item a mais ('extra') do ambiente do app, igual a
--     rv_ambiente_painel_salvar; o gatilho rv_ambientes_painel_reaplicar o reaplica a cada regravação do snapshot.
--   - fotos: cada ligação é uma inclusão em rv_midias_ajustes (acao 'adicionar') e uma linha em app_fotos (origem
--     'painel', confirmada), igual a rv_midia_painel; o gatilho rv_midias_reaplicar a reaplica. A diferença: a foto
--     ligada aponta para o MESMO arquivo da foto original (storage_path da original, "por referência"), em vez de um
--     arquivo novo em {vistoria}/painel/. Excluir a ligação pelo painel (rv_midia_painel 'excluir') só desliga a cópia
--     da lista; a foto original e o arquivo ficam.
--   - marca de IA: no ambientes_painel o item leva "ia": true e "por": "IA"; cada foto ligada leva "ia": true e
--     "referencia_de" (id da foto original) no snapshot; o motivo da inclusão diz que foi a IA. O aviso ao revisor e o
--     registro do texto ficam em rv_correcoes (gravados pela painel-ia).
--
-- Quem chama: só a painel-ia (chave de serviço). Sem usuário logado (as funções do painel exigem gestor/master).
-- p_so_conferir = true: só responde {ok, existe} (a painel-ia confere se a função está no banco antes de usar).
-- Reaplicar é seguro: item com o mesmo nome (sem acento, sem maiúscula) no ambiente → devolve o que já existe e só liga
-- as fotos que ainda não estão ligadas.

create or replace function public.rv_ia_criar_subitem(
  p_vistoria uuid, p_ambiente text, p_nome text, p_descricao text default '', p_fotos uuid[] default '{}',
  p_motivo text default null, p_so_conferir boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v public.app_vistorias;
  v_snap jsonb; v_lista jsonb; v_extra jsonb; v_itens jsonb;
  v_nome text := left(btrim(coalesce(p_nome, '')), 80);
  v_item text; v_criado boolean := false;
  v_motivo text := left('IA: ' || coalesce(nullif(btrim(p_motivo), ''), 'peça vista nas fotos e sem item próprio'), 500);
  v_foto uuid; f jsonb; v_novo uuid; v_tam bigint; v_tipo text; entrada jsonb;
  v_ligadas int := 0; v_ja int := 0; v_puladas jsonb := '[]'::jsonb; n_vis int;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Só o servidor da IA cria subitem.' using errcode = '42501';
  end if;
  if p_so_conferir then return jsonb_build_object('ok', true, 'existe', true); end if;
  if char_length(v_nome) < 2 then raise exception 'Dê um nome ao item.' using errcode = 'P0001'; end if;
  if public.rv_laudo_assinado_fechado(p_vistoria) then
    raise exception 'Este laudo já foi assinado: a IA não inclui item.' using errcode = 'P0001';
  end if;

  select x.* into v from public.app_vistorias x where x.id = p_vistoria for update;
  if not found or v.snapshot is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  v_snap := v.snapshot;
  if not exists (select 1 from jsonb_array_elements(coalesce(v_snap -> 'ambientes', '[]'::jsonb)) x
                  where x ->> 'id' = p_ambiente and x ->> 'origem' is distinct from 'painel') then
    raise exception 'Ambiente não encontrado nesta vistoria.' using errcode = 'P0002';
  end if;
  select coalesce(r.ambientes_painel, '[]'::jsonb) into v_lista from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not found then raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001'; end if;

  -- item com o mesmo nome no ambiente (do app ou do painel): reaproveita
  select i ->> 'id' into v_item from jsonb_array_elements(coalesce(v_snap -> 'itens', '[]'::jsonb)) i
   where i ->> 'ambiente_id' = p_ambiente
     and public.app_sem_acento(lower(btrim(i ->> 'nome'))) = public.app_sem_acento(lower(v_nome))
   limit 1;

  if v_item is null then
    -- item a mais no ambiente do app ('extra'), como o "Incluir item" do painel
    select x into v_extra from jsonb_array_elements(v_lista) x where x ->> 'id' = p_ambiente and x ->> 'tipo' = 'extra' limit 1;
    v_itens := case when jsonb_typeof(v_extra -> 'itens') = 'array' then v_extra -> 'itens' else '[]'::jsonb end;
    if jsonb_array_length(v_itens) >= 60 then raise exception 'No máximo 60 itens por ambiente.' using errcode = 'P0001'; end if;
    v_item := 'painel-' || gen_random_uuid()::text;
    v_itens := v_itens || jsonb_build_array(jsonb_build_object(
      'id', v_item, 'nome', v_nome, 'descricao', left(btrim(coalesce(p_descricao, '')), 6000), 'ia', true, 'por', 'IA',
      'em', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')));
    if v_extra is null then
      if jsonb_array_length(v_lista) >= 40 then raise exception 'No máximo 40 ambientes incluídos pelo painel.' using errcode = 'P0001'; end if;
      v_lista := v_lista || jsonb_build_array(jsonb_build_object(
        'id', p_ambiente, 'nome', '', 'tipo', 'extra', 'itens', v_itens, 'por', 'IA',
        'em', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')));
    else
      select jsonb_agg(case when x ->> 'id' = p_ambiente and x ->> 'tipo' = 'extra' then x || jsonb_build_object('itens', v_itens) else x end order by o)
        into v_lista from jsonb_array_elements(v_lista) with ordinality t(x, o);
    end if;
    update public.rv_revisoes set ambientes_painel = v_lista where vistoria_id = p_vistoria;
    v_snap := public.rv_snapshot_com_ambientes_painel(v_snap, p_vistoria, v_lista);
    v_criado := true;
  end if;

  -- fotos ligadas por referência (a original fica onde está)
  foreach v_foto in array coalesce(p_fotos, '{}'::uuid[]) loop
    select e into f from jsonb_array_elements(coalesce(v_snap -> 'fotos', '[]'::jsonb)) e where e ->> 'id' = v_foto::text limit 1;
    if f is null or coalesce(f ->> 'oculta', '0') in ('1', 'true') or coalesce(f ->> 'midia', 'foto') <> 'foto'
       or nullif(f ->> 'storage_path', '') is null
       or not exists (select 1 from jsonb_array_elements(v_snap -> 'itens') i
                       where i ->> 'id' = f ->> 'item_id' and i ->> 'ambiente_id' = p_ambiente) then
      v_puladas := v_puladas || to_jsonb(v_foto::text); continue;
    end if;
    -- já ligada a este item (reaplicação)
    if exists (select 1 from public.rv_midias_ajustes a where a.vistoria_id = p_vistoria and a.acao = 'adicionar'
                and a.desfeito_em is null and a.item_id = v_item and a.dados ->> 'referencia_de' = v_foto::text) then
      v_ja := v_ja + 1; continue;
    end if;
    select o.metadata ->> 'mimetype', coalesce((o.metadata ->> 'size')::bigint, 0) into v_tipo, v_tam
      from storage.objects o where o.bucket_id = 'vistorias' and o.name = f ->> 'storage_path';
    if not found or v_tam = 0 then v_puladas := v_puladas || to_jsonb(v_foto::text); continue; end if;
    select count(*) into n_vis from jsonb_array_elements(coalesce(v_snap -> 'fotos', '[]'::jsonb)) e
     where e ->> 'item_id' = v_item and coalesce(e ->> 'oculta', '0') not in ('1', 'true');
    if n_vis + v_ligadas >= 60 then v_puladas := v_puladas || to_jsonb(v_foto::text); continue; end if;
    v_novo := gen_random_uuid();
    -- a mesma foto (arquivo, data, marcação), no item novo; sem grupo (o grupo de repetidas fica só na original)
    entrada := jsonb_strip_nulls((f - 'grupo_id' - 'origem_id' - 'oculta_painel') || jsonb_build_object(
      'id', v_novo, 'vistoria_id', p_vistoria, 'item_id', v_item, 'item', v_nome, 'midia', 'foto', 'oculta', 0,
      'storage_path', f ->> 'storage_path', 'bytes', v_tam, 'origem', 'painel', 'referencia_de', v_foto, 'ia', true));
    insert into public.app_fotos (id, vistoria_id, item_id, storage_path, sha256, bytes, midia, marcacao, origem, capturada_em,
                                  confirmada, confirmada_em, vistoriador_email)
    values (v_novo, p_vistoria, v_item, f ->> 'storage_path', coalesce(f ->> 'sha256', ''), v_tam, 'foto', nullif(f ->> 'marcacao', ''),
            'painel', coalesce(nullif(f ->> 'capturada_em', '')::timestamptz, now()), true, now(), v.vistoriador_email);
    insert into public.rv_midias_ajustes (vistoria_id, foto_id, acao, item_id, dados, motivo, por)
    values (p_vistoria, v_novo, 'adicionar', v_item, entrada, v_motivo, 'IA');
    v_ligadas := v_ligadas + 1;
  end loop;

  update public.app_vistorias x set snapshot = public.rv_midias_aplicar(p_vistoria, v_snap), atualizado_em = now()
   where x.id = p_vistoria;
  return jsonb_build_object('ok', true, 'item_id', v_item, 'criado', v_criado, 'fotos_ligadas', v_ligadas,
                            'fotos_ja_ligadas', v_ja, 'fotos_puladas', v_puladas);
end $$;
revoke all on function public.rv_ia_criar_subitem(uuid, text, text, text, uuid[], text, boolean) from public, anon, authenticated;
grant execute on function public.rv_ia_criar_subitem(uuid, text, text, text, uuid[], text, boolean) to service_role;
comment on function public.rv_ia_criar_subitem(uuid, text, text, text, uuid[], text, boolean) is
  'Correção completa pela IA: cria o item da peça essencial sem item no ambiente (ambientes_painel, extra) e liga a ele, por referência, as fotos onde a peça aparece (rv_midias_ajustes + app_fotos, origem painel). As fotos originais ficam onde estão. Só service_role.';
