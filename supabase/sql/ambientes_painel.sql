-- Ambientes criados pelo painel (Tiago, 18/11/2026): a equipe Renova inclui um ambiente novo na vistoria pelo web,
-- com itens, texto e fotos. Um dos tipos é a "Vistoria de telhado" (imagens de drone), que aceita vídeo de até 2 min.
-- Fica em rv_revisoes.ambientes_painel ([{id, nome, tipo, itens: [{id, nome, descricao}], por, em}]) e é aplicado no
-- próprio snapshot (listas "ambientes" e "itens", marcados com origem = 'painel'), para o laudo, a página web, o link
-- público e a IA lerem igual, sem mudar cada leitor. Um gatilho reaplica a cada regravação do snapshot (app reenviou,
-- equipe juntada de novo), no molde de rv_medidores_reaplicar. As fotos e vídeos entram por rv_midia_painel.

alter table public.rv_revisoes add column if not exists ambientes_painel jsonb;
comment on column public.rv_revisoes.ambientes_painel is
  'Ambientes incluídos pelo painel (com itens e texto). Reaplicado no snapshot a cada regravação.';

create or replace function public.rv_snapshot_com_ambientes_painel(p_snapshot jsonb, p_vistoria uuid, p_lista jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  ambs jsonb := case when jsonb_typeof(p_snapshot -> 'ambientes') = 'array' then p_snapshot -> 'ambientes' else '[]'::jsonb end;
  itens jsonb := case when jsonb_typeof(p_snapshot -> 'itens') = 'array' then p_snapshot -> 'itens' else '[]'::jsonb end;
  antigos jsonb; base numeric; a jsonb; i jsonb; k int := 0; n int; v_extra boolean;
begin
  if p_snapshot is null then return p_snapshot; end if;
  -- a ordem que o ambiente do painel já tinha no snapshot (reordenado pela equipe) é mantida
  select coalesce(jsonb_object_agg(x ->> 'id', x -> 'ordem'), '{}'::jsonb) into antigos
    from jsonb_array_elements(ambs) x where x ->> 'origem' = 'painel';
  select coalesce(jsonb_agg(x order by o), '[]'::jsonb) into ambs
    from jsonb_array_elements(ambs) with ordinality t(x, o) where x ->> 'origem' is distinct from 'painel';
  select coalesce(jsonb_agg(x order by o), '[]'::jsonb) into itens
    from jsonb_array_elements(itens) with ordinality t(x, o) where x ->> 'origem' is distinct from 'painel';
  if p_lista is null or jsonb_typeof(p_lista) <> 'array' or jsonb_array_length(p_lista) = 0 then
    return jsonb_set(jsonb_set(p_snapshot, '{ambientes}', ambs), '{itens}', itens);
  end if;
  select coalesce(max(nullif(x ->> 'ordem', '')::numeric), -1) into base from jsonb_array_elements(ambs) x;
  for a in select x from jsonb_array_elements(p_lista) x loop
    -- 'extra': itens a mais num ambiente que veio do app (o ambiente continua sendo o do app)
    v_extra := a ->> 'tipo' = 'extra';
    if v_extra then
      continue when not exists (select 1 from jsonb_array_elements(ambs) x where x ->> 'id' = a ->> 'id');
      select coalesce(max(nullif(x ->> 'ordem', '')::numeric), -1) + 1 into n
        from jsonb_array_elements(itens) x where x ->> 'ambiente_id' = a ->> 'id';
    else
      k := k + 1;
      ambs := ambs || jsonb_build_array(jsonb_build_object(
        'id', a ->> 'id', 'nome', a ->> 'nome', 'vistoria_id', p_vistoria,
        'ordem', coalesce(antigos -> (a ->> 'id'), to_jsonb(base + k)),
        'observacao', '', 'complemento', '', 'faxina', null, 'faxina_texto', '',
        'origem', 'painel', 'tipo', coalesce(a ->> 'tipo', 'comum')));
      n := 0;
    end if;
    for i in select x from jsonb_array_elements(case when jsonb_typeof(a -> 'itens') = 'array' then a -> 'itens' else '[]'::jsonb end) x loop
      itens := itens || jsonb_build_array(jsonb_build_object(
        'id', i ->> 'id', 'ambiente_id', a ->> 'id', 'nome', i ->> 'nome', 'descricao', coalesce(i ->> 'descricao', ''),
        'ordem', n, 'subitem', 0, 'pai_id', null, 'quantidade', 1, 'cantos', 1, 'ficha', '{}', 'copiloto', '{}',
        'cor', '', 'estado', '', 'reparo', '', 'pintura', '', 'material', '', 'situacao', '', 'classificacao', '',
        'entrada_texto', '', 'entrada_item_id', null, 'origem', 'painel'));
      n := n + 1;
    end loop;
  end loop;
  return jsonb_set(jsonb_set(p_snapshot, '{ambientes}', ambs), '{itens}', itens);
end $$;

create or replace function public.rv_ambientes_painel_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_lista jsonb;
begin
  if new.snapshot is null then return new; end if;
  select r.ambientes_painel into v_lista from public.rv_revisoes r where r.vistoria_id = new.id;
  if v_lista is not null then
    new.snapshot := public.rv_snapshot_com_ambientes_painel(new.snapshot, new.id, v_lista);
  end if;
  return new;
end $$;
revoke all on function public.rv_ambientes_painel_reaplicar_tg() from public, anon, authenticated;

-- nome começa com "rv_ambientes": roda antes de rv_ordem_ambientes_reaplicar, que então ordena também estes
drop trigger if exists rv_ambientes_painel_reaplicar on public.app_vistorias;
create trigger rv_ambientes_painel_reaplicar
  before insert or update of snapshot on public.app_vistorias
  for each row execute function public.rv_ambientes_painel_reaplicar_tg();

-- Cria ou altera um ambiente do painel. p_ambiente = {id?, nome, tipo ('comum' | 'telhado'), itens: [{id?, nome, descricao}]}.
-- tipo 'extra' = itens a mais num ambiente que veio do app: id = o id desse ambiente; sem itens, os extras saem.
create or replace function public.rv_ambiente_painel_salvar(p_vistoria uuid, p_ambiente jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_snap jsonb; v_lista jsonb; v_id text; v_nome text; v_tipo text; v_itens jsonb := '[]'::jsonb; i jsonb; v_novo jsonb; v_in text;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova inclui ambientes pelo painel.' using errcode = '42501';
  end if;
  if public.rv_laudo_assinado_fechado(p_vistoria) and not coalesce(public.rv_eh_master(), false) then
    raise exception 'Este laudo já foi assinado. Para incluir ou mudar ambiente, reabra a revisão da vistoria.' using errcode = 'P0001';
  end if;
  v_nome := left(btrim(coalesce(p_ambiente ->> 'nome', '')), 80);
  v_tipo := case p_ambiente ->> 'tipo' when 'telhado' then 'telhado' when 'extra' then 'extra' else 'comum' end;
  if v_tipo <> 'extra' and char_length(v_nome) < 2 then raise exception 'Dê um nome ao ambiente.' using errcode = 'P0001'; end if;
  if public.app_sem_acento(lower(v_nome)) ~ '^chaves?$' then raise exception '"Chaves" não é ambiente: use o quadro de chaves.' using errcode = 'P0001'; end if;
  select x.snapshot into v_snap from public.app_vistorias x where x.id = p_vistoria for update;
  if v_snap is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  select coalesce(r.ambientes_painel, '[]'::jsonb) into v_lista from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not found then raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001'; end if;
  v_id := coalesce(nullif(p_ambiente ->> 'id', ''), 'painel-' || gen_random_uuid()::text);
  if v_tipo = 'extra' then
    if not exists (select 1 from jsonb_array_elements(coalesce(v_snap -> 'ambientes', '[]'::jsonb)) x
                    where x ->> 'id' = v_id and x ->> 'origem' is distinct from 'painel') then
      raise exception 'Ambiente não encontrado nesta vistoria.' using errcode = 'P0002';
    end if;
  elsif nullif(p_ambiente ->> 'id', '') is not null and not exists (select 1 from jsonb_array_elements(v_lista) x where x ->> 'id' = v_id and x ->> 'tipo' is distinct from 'extra') then
    raise exception 'Ambiente não encontrado (só dá para alterar ambiente criado pelo painel).' using errcode = 'P0002';
  end if;
  for i in select x from jsonb_array_elements(case when jsonb_typeof(p_ambiente -> 'itens') = 'array' then p_ambiente -> 'itens' else '[]'::jsonb end) x loop
    v_in := left(btrim(coalesce(i ->> 'nome', '')), 80);
    continue when v_in = '';
    v_itens := v_itens || jsonb_build_array(jsonb_build_object(
      'id', coalesce(nullif(i ->> 'id', ''), 'painel-' || gen_random_uuid()::text),
      'nome', v_in, 'descricao', left(btrim(coalesce(i ->> 'descricao', '')), 6000)));
  end loop;
  if jsonb_array_length(v_itens) = 0 and v_tipo <> 'extra' then raise exception 'Inclua pelo menos um item no ambiente.' using errcode = 'P0001'; end if;
  if jsonb_array_length(v_itens) > 60 then raise exception 'No máximo 60 itens por ambiente.' using errcode = 'P0001'; end if;
  v_novo := jsonb_build_object('id', v_id, 'nome', v_nome, 'tipo', v_tipo, 'itens', v_itens, 'por', me,
                               'em', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
  if v_tipo = 'extra' and jsonb_array_length(v_itens) = 0 then
    select coalesce(jsonb_agg(x order by o), '[]'::jsonb) into v_lista
      from jsonb_array_elements(v_lista) with ordinality t(x, o) where x ->> 'id' <> v_id;
  elsif exists (select 1 from jsonb_array_elements(v_lista) x where x ->> 'id' = v_id) then
    select jsonb_agg(case when x ->> 'id' = v_id then v_novo else x end order by o) into v_lista
      from jsonb_array_elements(v_lista) with ordinality t(x, o);
  else
    if jsonb_array_length(v_lista) >= 40 then raise exception 'No máximo 40 ambientes incluídos pelo painel.' using errcode = 'P0001'; end if;
    v_lista := v_lista || jsonb_build_array(v_novo);
  end if;
  update public.rv_revisoes set ambientes_painel = nullif(v_lista, '[]'::jsonb) where vistoria_id = p_vistoria;
  -- item tirado do ambiente: as fotos incluídas nele pelo painel saem junto
  update public.app_fotos x set confirmada = false
   where x.origem = 'painel' and x.id in (select a.foto_id from public.rv_midias_ajustes a
          where a.vistoria_id = p_vistoria and a.acao = 'adicionar' and a.desfeito_em is null and a.item_id like 'painel-%'
            and not exists (select 1 from jsonb_array_elements(v_lista) am, jsonb_array_elements(am -> 'itens') it where it ->> 'id' = a.item_id));
  update public.rv_midias_ajustes a set desfeito_em = now(), desfeito_por = me
   where a.vistoria_id = p_vistoria and a.acao = 'adicionar' and a.desfeito_em is null and a.item_id like 'painel-%'
     and not exists (select 1 from jsonb_array_elements(v_lista) am, jsonb_array_elements(am -> 'itens') it where it ->> 'id' = a.item_id);
  update public.app_vistorias
     set snapshot = public.rv_midias_aplicar(p_vistoria, public.rv_snapshot_com_ambientes_painel(v_snap, p_vistoria, v_lista)), atualizado_em = now()
   where id = p_vistoria;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;
revoke all on function public.rv_ambiente_painel_salvar(uuid, jsonb) from public, anon;
grant execute on function public.rv_ambiente_painel_salvar(uuid, jsonb) to authenticated;

create or replace function public.rv_ambiente_painel_excluir(p_vistoria uuid, p_id text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_snap jsonb; v_lista jsonb;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova exclui ambientes do painel.' using errcode = '42501';
  end if;
  if public.rv_laudo_assinado_fechado(p_vistoria) and not coalesce(public.rv_eh_master(), false) then
    raise exception 'Este laudo já foi assinado. Para excluir o ambiente, reabra a revisão da vistoria.' using errcode = 'P0001';
  end if;
  select x.snapshot into v_snap from public.app_vistorias x where x.id = p_vistoria for update;
  if v_snap is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  select coalesce(r.ambientes_painel, '[]'::jsonb) into v_lista from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not exists (select 1 from jsonb_array_elements(v_lista) x where x ->> 'id' = p_id and x ->> 'tipo' is distinct from 'extra') then
    raise exception 'Só dá para excluir ambiente criado pelo painel.' using errcode = 'P0002';
  end if;
  select coalesce(jsonb_agg(x order by o), '[]'::jsonb) into v_lista
    from jsonb_array_elements(v_lista) with ordinality t(x, o) where x ->> 'id' <> p_id;
  update public.rv_revisoes set ambientes_painel = nullif(v_lista, '[]'::jsonb) where vistoria_id = p_vistoria;
  update public.app_fotos x set confirmada = false
   where x.origem = 'painel' and x.id in (select a.foto_id from public.rv_midias_ajustes a
          where a.vistoria_id = p_vistoria and a.acao = 'adicionar' and a.desfeito_em is null and a.item_id like 'painel-%'
            and not exists (select 1 from jsonb_array_elements(v_lista) am, jsonb_array_elements(am -> 'itens') it where it ->> 'id' = a.item_id));
  update public.rv_midias_ajustes a set desfeito_em = now(), desfeito_por = me
   where a.vistoria_id = p_vistoria and a.acao = 'adicionar' and a.desfeito_em is null and a.item_id like 'painel-%'
     and not exists (select 1 from jsonb_array_elements(v_lista) am, jsonb_array_elements(am -> 'itens') it where it ->> 'id' = a.item_id);
  update public.app_vistorias
     set snapshot = public.rv_midias_aplicar(p_vistoria, public.rv_snapshot_com_ambientes_painel(v_snap, p_vistoria, v_lista)), atualizado_em = now()
   where id = p_vistoria;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.rv_ambiente_painel_excluir(uuid, text) from public, anon;
grant execute on function public.rv_ambiente_painel_excluir(uuid, text) to authenticated;

-- Arquivos das fotos incluídas pelo painel ({vistoria}/painel/…): a equipe Renova envia; quem decide se a foto entra
-- no item é rv_midia_painel (item do app: só o ADM master).
drop policy if exists rv_gestor_midias_painel_inserir on storage.objects;
create policy rv_gestor_midias_painel_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'vistorias' and (storage.foldername(name))[2] = 'painel' and (select public.app_eh_gestor()));
