-- Excluir item, foto e ambiente completo do laudo (Tiago, 26/11/2026). Só tiago@ e contato@ (os masters da Guess não).
-- Vale antes e depois de liberado. Nada some do banco: o que sai do laudo fica guardado em rv_exclusoes.dados e volta
-- com "Restaurar". Se o celular reenviar a vistoria, o gatilho reaplica as exclusões (roda por último).
-- Fotos: usam o "tirar do laudo" que já existe (rv_midias_ajustes), agora liberado só para esses dois.

create or replace function public.rv_pode_excluir_laudo()
returns boolean language sql stable security definer set search_path = '' as $$
  select lower(coalesce(auth.jwt() ->> 'email', '')) in ('tiago@renovavistoria.com.br', 'contato@renovavistoria.com.br')
$$;
revoke all on function public.rv_pode_excluir_laudo() from public, anon;
grant execute on function public.rv_pode_excluir_laudo() to authenticated;

create table if not exists public.rv_exclusoes (
  id bigint generated always as identity primary key,
  vistoria_id uuid not null,
  alvo text not null check (alvo in ('ambiente', 'item')),
  alvo_id text not null,
  nome text,
  dados jsonb not null,          -- {ambientes:[...], itens:[...], fotos:[...]} como estavam no snapshot
  motivo text,
  por text not null,
  em timestamptz not null default now(),
  desfeito_por text,
  desfeito_em timestamptz
);
create index if not exists rv_exclusoes_vist on public.rv_exclusoes (vistoria_id) where desfeito_em is null;
alter table public.rv_exclusoes enable row level security;
revoke all on public.rv_exclusoes from anon, authenticated;
grant select on public.rv_exclusoes to authenticated;
drop policy if exists rv_exclusoes_gestor on public.rv_exclusoes;
create policy rv_exclusoes_gestor on public.rv_exclusoes for select to authenticated using (public.app_eh_gestor());

-- tira do snapshot os ambientes e itens excluídos (com subitens e fotos)
create or replace function public.rv_exclusoes_aplicar(p_vistoria uuid, p_snap jsonb)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  amb text[]; itn text[];
  s jsonb := p_snap;
begin
  if p_snap is null or not exists (select 1 from public.rv_exclusoes e where e.vistoria_id = p_vistoria and e.desfeito_em is null) then
    return p_snap;
  end if;
  select coalesce(array_agg(e.alvo_id), '{}') into amb from public.rv_exclusoes e
   where e.vistoria_id = p_vistoria and e.desfeito_em is null and e.alvo = 'ambiente';
  -- itens: os excluídos, os subitens deles e todos os itens dos ambientes excluídos
  select coalesce(array_agg(i ->> 'id'), '{}') into itn
    from jsonb_array_elements(case when jsonb_typeof(s -> 'itens') = 'array' then s -> 'itens' else '[]'::jsonb end) i
   where i ->> 'ambiente_id' = any (amb)
      or i ->> 'id' in (select e.alvo_id from public.rv_exclusoes e where e.vistoria_id = p_vistoria and e.desfeito_em is null and e.alvo = 'item')
      or i ->> 'pai_id' in (select e.alvo_id from public.rv_exclusoes e where e.vistoria_id = p_vistoria and e.desfeito_em is null and e.alvo = 'item');
  if jsonb_typeof(s -> 'ambientes') = 'array' then
    s := jsonb_set(s, '{ambientes}', coalesce((select jsonb_agg(a order by o) from jsonb_array_elements(s -> 'ambientes') with ordinality t(a, o)
                                              where not (a ->> 'id' = any (amb))), '[]'::jsonb));
  end if;
  if jsonb_typeof(s -> 'itens') = 'array' then
    s := jsonb_set(s, '{itens}', coalesce((select jsonb_agg(i order by o) from jsonb_array_elements(s -> 'itens') with ordinality t(i, o)
                                          where not (i ->> 'id' = any (itn))), '[]'::jsonb));
  end if;
  if jsonb_typeof(s -> 'fotos') = 'array' then
    s := jsonb_set(s, '{fotos}', coalesce((select jsonb_agg(f order by o) from jsonb_array_elements(s -> 'fotos') with ordinality t(f, o)
                                          where not (coalesce(f ->> 'item_id', '') = any (itn))), '[]'::jsonb));
  end if;
  return s;
end $$;
revoke all on function public.rv_exclusoes_aplicar(uuid, jsonb) from public, anon, authenticated;

create or replace function public.rv_exclusoes_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.snapshot is distinct from old.snapshot then
    new.snapshot := public.rv_exclusoes_aplicar(new.id, new.snapshot);
  end if;
  return new;
end $$;
revoke all on function public.rv_exclusoes_reaplicar_tg() from public, anon, authenticated;
drop trigger if exists rv_zz_exclusoes_reaplicar on public.app_vistorias;
create trigger rv_zz_exclusoes_reaplicar before update of snapshot on public.app_vistorias
  for each row execute function public.rv_exclusoes_reaplicar_tg();

-- p_alvo: 'ambiente' | 'item'
create or replace function public.rv_excluir_do_laudo(p_vistoria uuid, p_alvo text, p_id text, p_motivo text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v public.app_vistorias;
  s jsonb;
  ambs jsonb; itens jsonb; fotos jsonb; ids text[]; v_nome text;
begin
  if not coalesce(public.rv_pode_excluir_laudo(), false) then
    raise exception 'Só o Tiago e a contato@ excluem itens e ambientes do laudo.' using errcode = '42501';
  end if;
  if p_alvo not in ('ambiente', 'item') then raise exception 'Escolha ambiente ou item.' using errcode = '22023'; end if;
  select x.* into v from public.app_vistorias x where x.id = p_vistoria for update;
  if not found or v.snapshot is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  s := v.snapshot;
  if exists (select 1 from public.rv_exclusoes e where e.vistoria_id = p_vistoria and e.alvo = p_alvo and e.alvo_id = p_id and e.desfeito_em is null) then
    raise exception 'Já está fora do laudo.' using errcode = '22023';
  end if;
  if p_alvo = 'ambiente' then
    select coalesce(jsonb_agg(a), '[]'::jsonb), max(btrim(coalesce(a ->> 'nome', '') || ' ' || coalesce(a ->> 'complemento', '')))
      into ambs, v_nome from jsonb_array_elements(s -> 'ambientes') a where a ->> 'id' = p_id;
    if jsonb_array_length(ambs) = 0 then raise exception 'Ambiente não encontrado nesta vistoria.' using errcode = 'P0002'; end if;
    select coalesce(array_agg(i ->> 'id'), '{}') into ids from jsonb_array_elements(s -> 'itens') i where i ->> 'ambiente_id' = p_id;
  else
    ambs := '[]'::jsonb;
    select max(i ->> 'nome') into v_nome from jsonb_array_elements(s -> 'itens') i where i ->> 'id' = p_id;
    if v_nome is null and not exists (select 1 from jsonb_array_elements(s -> 'itens') i where i ->> 'id' = p_id) then
      raise exception 'Item não encontrado nesta vistoria.' using errcode = 'P0002';
    end if;
    select coalesce(array_agg(i ->> 'id'), '{}') into ids from jsonb_array_elements(s -> 'itens') i where i ->> 'id' = p_id or i ->> 'pai_id' = p_id;
  end if;
  select coalesce(jsonb_agg(i), '[]'::jsonb) into itens from jsonb_array_elements(s -> 'itens') i where i ->> 'id' = any (ids);
  select coalesce(jsonb_agg(f), '[]'::jsonb) into fotos
    from jsonb_array_elements(case when jsonb_typeof(s -> 'fotos') = 'array' then s -> 'fotos' else '[]'::jsonb end) f
   where coalesce(f ->> 'item_id', '') = any (ids);
  insert into public.rv_exclusoes (vistoria_id, alvo, alvo_id, nome, dados, motivo, por)
  values (p_vistoria, p_alvo, p_id, nullif(btrim(coalesce(v_nome, '')), ''), jsonb_build_object('ambientes', ambs, 'itens', itens, 'fotos', fotos),
          nullif(left(btrim(coalesce(p_motivo, '')), 500), ''), me);
  update public.app_vistorias x set snapshot = public.rv_exclusoes_aplicar(p_vistoria, s), atualizado_em = now() where x.id = p_vistoria;
  return jsonb_build_object('ok', true, 'itens', jsonb_array_length(itens), 'fotos', jsonb_array_length(fotos));
end $$;
revoke all on function public.rv_excluir_do_laudo(uuid, text, text, text) from public, anon;
grant execute on function public.rv_excluir_do_laudo(uuid, text, text, text) to authenticated;

create or replace function public.rv_restaurar_exclusao(p_exclusao bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  e public.rv_exclusoes;
  s jsonb;
begin
  if not coalesce(public.rv_pode_excluir_laudo(), false) then
    raise exception 'Só o Tiago e a contato@ restauram o que foi excluído.' using errcode = '42501';
  end if;
  update public.rv_exclusoes x set desfeito_em = now(), desfeito_por = me where x.id = p_exclusao and x.desfeito_em is null returning x.* into e;
  if e.id is null then raise exception 'Nada para restaurar.' using errcode = 'P0002'; end if;
  select x.snapshot into s from public.app_vistorias x where x.id = e.vistoria_id for update;
  -- devolve o que não estiver no snapshot (o app pode ter reenviado)
  s := jsonb_set(s, '{ambientes}', coalesce(s -> 'ambientes', '[]'::jsonb) || coalesce((select jsonb_agg(a) from jsonb_array_elements(e.dados -> 'ambientes') a
          where not exists (select 1 from jsonb_array_elements(coalesce(s -> 'ambientes', '[]'::jsonb)) b where b ->> 'id' = a ->> 'id')), '[]'::jsonb));
  s := jsonb_set(s, '{itens}', coalesce(s -> 'itens', '[]'::jsonb) || coalesce((select jsonb_agg(a) from jsonb_array_elements(e.dados -> 'itens') a
          where not exists (select 1 from jsonb_array_elements(coalesce(s -> 'itens', '[]'::jsonb)) b where b ->> 'id' = a ->> 'id')), '[]'::jsonb));
  s := jsonb_set(s, '{fotos}', coalesce(s -> 'fotos', '[]'::jsonb) || coalesce((select jsonb_agg(a) from jsonb_array_elements(e.dados -> 'fotos') a
          where not exists (select 1 from jsonb_array_elements(coalesce(s -> 'fotos', '[]'::jsonb)) b where b ->> 'id' = a ->> 'id')), '[]'::jsonb));
  update public.app_vistorias x set snapshot = public.rv_midias_aplicar(e.vistoria_id, public.rv_exclusoes_aplicar(e.vistoria_id, s)), atualizado_em = now()
   where x.id = e.vistoria_id;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.rv_restaurar_exclusao(bigint) from public, anon;
grant execute on function public.rv_restaurar_exclusao(bigint) to authenticated;

create or replace function public.rv_exclusoes_listar(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'alvo', e.alvo, 'alvo_id', e.alvo_id, 'nome', e.nome, 'por', e.por, 'em', e.em,
           'itens', jsonb_array_length(e.dados -> 'itens'), 'fotos', jsonb_array_length(e.dados -> 'fotos')) order by e.em desc), '[]'::jsonb)
    from public.rv_exclusoes e
   where e.vistoria_id = p_vistoria and e.desfeito_em is null and coalesce(public.app_eh_gestor(), false)
$$;
revoke all on function public.rv_exclusoes_listar(uuid) from public, anon;
grant execute on function public.rv_exclusoes_listar(uuid) to authenticated;

-- Fotos: "tirar do laudo"/"restaurar" de foto que veio do app passa a ser só tiago@ e contato@ (antes: qualquer master).
do $$
declare d text := pg_get_functiondef('public.rv_midia_painel'::regproc);
begin
  if position('rv_pode_excluir_laudo' in d) = 0 then
    d := replace(d, 'if me = '''' or not (coalesce(public.rv_eh_master(), false)',
      'if me = '''' or not ((p_acao in (''ocultar'', ''restaurar'') and coalesce(public.rv_pode_excluir_laudo(), false))
       or (p_acao in (''adicionar'', ''excluir'') and (coalesce(public.rv_eh_master(), false) or coalesce(public.rv_pode_excluir_laudo(), false)))');
    if position('rv_pode_excluir_laudo' in d) = 0 then raise exception 'Não deu para ajustar rv_midia_painel.'; end if;
    execute d;
  end if;
end $$;
