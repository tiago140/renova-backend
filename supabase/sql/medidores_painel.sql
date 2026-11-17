-- Editar e incluir medidor pelo painel, "igual como se fosse no app" (Tiago, 17/11/2026).
-- A equipe Renova corrige situação, nº e leitura de um medidor, ou registra um que o app deixou como "não possui" /
-- nem mandou. A correção fica em rv_revisoes.medidores ({tipo: {...campos, por, em, antes}}) e é aplicada no próprio
-- snapshot (lista "medidores"), para o laudo, a página web, o link público e a contestação lerem igual, sem mudar cada
-- leitor. Um gatilho reaplica a cada regravação do snapshot (app reenviou, equipe juntada de novo), no molde de
-- rv_ordem_ambientes_reaplicar. "antes" guarda o que o app tinha mandado, para desfazer.

alter table public.rv_revisoes add column if not exists medidores jsonb;
comment on column public.rv_revisoes.medidores is
  'Medidores corrigidos/incluídos pelo painel, por tipo (energia, agua, gas). Reaplicado no snapshot a cada regravação.';

create or replace function public.rv_snapshot_com_medidores(p_snapshot jsonb, p_vistoria uuid, p_med jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  lista jsonb := case when jsonb_typeof(p_snapshot -> 'medidores') = 'array' then p_snapshot -> 'medidores' else '[]'::jsonb end;
  k text; o jsonb; novo jsonb;
begin
  if p_snapshot is null or p_med is null or jsonb_typeof(p_med) <> 'object' then return p_snapshot; end if;
  for k, o in select * from jsonb_each(p_med) loop
    novo := jsonb_build_object('tipo', k, 'vistoria_id', p_vistoria, 'ligado', o -> 'ligado',
              'numero', coalesce(o ->> 'numero', ''), 'leitura', coalesce(o ->> 'leitura', ''),
              'nao_possui', coalesce((o ->> 'nao_possui')::int, 0),
              -- criado: o app não tinha este medidor (não mandou, ou marcou "não possui"): dá para excluir pelo painel
              'painel', jsonb_build_object('por', o ->> 'por', 'em', o ->> 'em',
                                           'criado', o -> 'antes' is null or jsonb_typeof(o -> 'antes') <> 'object'
                                                     or coalesce(o -> 'antes' ->> 'nao_possui', '0') in ('1', 'true')));
    if coalesce((o ->> 'sem_acesso')::int, 0) = 1 then
      novo := novo || jsonb_build_object('sem_acesso', 1, 'motivo_sem_acesso', coalesce(o ->> 'motivo_sem_acesso', ''));
    end if;
    select coalesce(jsonb_agg(m order by n), '[]'::jsonb) into lista
      from jsonb_array_elements(lista) with ordinality t(m, n) where m ->> 'tipo' is distinct from k;
    lista := lista || jsonb_build_array(novo);
  end loop;
  return jsonb_set(p_snapshot, '{medidores}', lista);
end $$;

create or replace function public.rv_medidores_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_med jsonb;
begin
  if new.snapshot is null then return new; end if;
  select r.medidores into v_med from public.rv_revisoes r where r.vistoria_id = new.id;
  if v_med is not null then
    new.snapshot := public.rv_snapshot_com_medidores(new.snapshot, new.id, v_med);
  end if;
  return new;
end $$;
revoke all on function public.rv_medidores_reaplicar_tg() from public, anon, authenticated;

drop trigger if exists rv_medidores_reaplicar on public.app_vistorias;
create trigger rv_medidores_reaplicar
  before insert or update of snapshot on public.app_vistorias
  for each row execute function public.rv_medidores_reaplicar_tg();

-- Painel (equipe Renova). p_dados = {nao_possui, ligado, numero, leitura, sem_acesso, motivo_sem_acesso}; null = desfaz
-- (volta ao que o app mandou). Mesmas exigências do app: nº e leitura, salvo "não possui" ou "sem acesso".
create or replace function public.rv_alterar_medidor(p_vistoria uuid, p_tipo text, p_dados jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_snap jsonb; v_med jsonb; v_antes jsonb; v_atual jsonb; v_novo jsonb;
  v_np boolean; v_sa boolean; v_num text; v_lei text; v_lista jsonb;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova edita os medidores.' using errcode = '42501';
  end if;
  if p_tipo not in ('energia', 'agua', 'gas') then raise exception 'Medidor inválido.' using errcode = '22023'; end if;
  if public.rv_laudo_assinado_fechado(p_vistoria) and not coalesce(public.rv_eh_master(), false) then
    raise exception 'Este laudo já foi assinado. Para corrigir o medidor, reabra a revisão da vistoria.' using errcode = 'P0001';
  end if;
  select x.snapshot into v_snap from public.app_vistorias x where x.id = p_vistoria for update;
  if v_snap is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  select coalesce(r.medidores, '{}'::jsonb) into v_med from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not found then raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001'; end if;
  select m into v_atual from jsonb_array_elements(case when jsonb_typeof(v_snap -> 'medidores') = 'array' then v_snap -> 'medidores' else '[]'::jsonb end) m
   where m ->> 'tipo' = p_tipo limit 1;

  if p_dados is null then -- desfazer
    if not (v_med ? p_tipo) then return jsonb_build_object('ok', true, 'mudou', false); end if;
    v_antes := v_med -> p_tipo -> 'antes';
    v_med := v_med - p_tipo;
    select coalesce(jsonb_agg(m order by n), '[]'::jsonb) into v_lista
      from jsonb_array_elements(coalesce(v_snap -> 'medidores', '[]'::jsonb)) with ordinality t(m, n) where m ->> 'tipo' is distinct from p_tipo;
    if v_antes is not null and jsonb_typeof(v_antes) = 'object' then v_lista := v_lista || jsonb_build_array(v_antes); end if;
    update public.rv_revisoes set medidores = nullif(v_med, '{}'::jsonb) where vistoria_id = p_vistoria;
    v_snap := jsonb_set(v_snap, '{medidores}', v_lista);
    if v_antes is null or jsonb_typeof(v_antes) <> 'object' or coalesce(v_antes ->> 'nao_possui', '0') in ('1', 'true') then
      -- medidor criado no painel e excluído: as fotos incluídas nele pelo painel saem junto
      update public.app_fotos x set confirmada = false
       where x.origem = 'painel' and x.id in (select a.foto_id from public.rv_midias_ajustes a
              where a.vistoria_id = p_vistoria and a.acao = 'adicionar' and a.desfeito_em is null
                and a.item_id = 'medidor:' || p_vistoria::text || ':' || p_tipo);
      update public.rv_midias_ajustes a set desfeito_em = now(), desfeito_por = me
       where a.vistoria_id = p_vistoria and a.acao = 'adicionar' and a.desfeito_em is null
         and a.item_id = 'medidor:' || p_vistoria::text || ':' || p_tipo;
      v_snap := public.rv_midias_aplicar(p_vistoria, v_snap);
    end if;
    update public.app_vistorias set snapshot = v_snap, atualizado_em = now() where id = p_vistoria;
    return jsonb_build_object('ok', true, 'mudou', true);
  end if;

  v_np := coalesce((p_dados ->> 'nao_possui')::boolean, false);
  v_sa := not v_np and coalesce((p_dados ->> 'sem_acesso')::boolean, false);
  v_num := left(btrim(coalesce(p_dados ->> 'numero', '')), 60);
  v_lei := left(btrim(coalesce(p_dados ->> 'leitura', '')), 60);
  if not v_np and not v_sa and (v_num = '' or v_lei = '') then
    raise exception 'Informe o nº do medidor e a leitura (ou marque "Não possui" / "Sem acesso").' using errcode = 'P0001';
  end if;
  -- "antes": o que o app mandou, guardado só na primeira correção
  v_antes := case when v_med ? p_tipo then v_med -> p_tipo -> 'antes' else v_atual end;
  v_novo := jsonb_build_object(
    'nao_possui', case when v_np then 1 else 0 end,
    'ligado', case when v_np or p_dados -> 'ligado' is null or jsonb_typeof(p_dados -> 'ligado') = 'null' then null
                   when (p_dados ->> 'ligado')::boolean then 1 else 0 end,
    'numero', case when v_np then '' else v_num end, 'leitura', case when v_np then '' else v_lei end,
    'sem_acesso', case when v_sa then 1 else 0 end,
    'motivo_sem_acesso', case when v_sa then left(btrim(coalesce(p_dados ->> 'motivo_sem_acesso', '')), 200) else '' end,
    'por', me, 'em', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'antes', v_antes);
  v_med := v_med || jsonb_build_object(p_tipo, v_novo);
  update public.rv_revisoes set medidores = v_med where vistoria_id = p_vistoria;
  -- regrava o snapshot: o gatilho aplica (e os outros gatilhos pedem o PDF novo)
  update public.app_vistorias set snapshot = public.rv_snapshot_com_medidores(v_snap, p_vistoria, v_med), atualizado_em = now()
   where id = p_vistoria;
  return jsonb_build_object('ok', true, 'mudou', true);
end $$;
revoke all on function public.rv_alterar_medidor(uuid, text, jsonb) from public, anon;
grant execute on function public.rv_alterar_medidor(uuid, text, jsonb) to authenticated;
