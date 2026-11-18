-- Fotos e vídeos ajustados no painel (28/10/2026). Só o ADM master.
--
-- rv_midias_ajustes: cada remoção/inclusão feita no painel (quem, quando, motivo, desfeita?). O laudo, o PDF, o link
--   externo e a IA leem as fotos de app_vistorias.snapshot.fotos; os ajustes ativos são aplicados ali:
--   - ocultar   → a foto fica com oculta = 1 e oculta_painel = true (some do laudo; dá para restaurar);
--   - adicionar → entra uma foto/vídeo com origem 'painel' no item (arquivo em vistorias/<vistoria>/painel/<id>.jpg|.mp4).
--   Se o celular reenviar a vistoria (pedido de refazer), o gatilho rv_midias_reaplicar aplica os ajustes de novo.
-- Limites (iguais ao app): vídeo mp4 de até 15 s e 60 MB, no máximo 3 vídeos visíveis por item; foto JPG de até 15 MB;
--   até 60 fotos/vídeos visíveis por item.
-- app_fotos da inclusão fica com o e-mail do vistoriador da vistoria (não do master), para não travar a pasta do app.

create table if not exists public.rv_midias_ajustes (
  id bigint generated always as identity primary key,
  vistoria_id uuid not null,
  foto_id uuid not null,
  acao text not null check (acao in ('ocultar', 'adicionar')),
  item_id text,
  dados jsonb,
  motivo text,
  por text not null,
  em timestamptz not null default now(),
  desfeito_por text,
  desfeito_em timestamptz
);
create index if not exists rv_midias_ajustes_vistoria on public.rv_midias_ajustes (vistoria_id) where desfeito_em is null;
create unique index if not exists rv_midias_ajustes_ativo on public.rv_midias_ajustes (foto_id, acao) where desfeito_em is null;
alter table public.rv_midias_ajustes enable row level security;
revoke all on public.rv_midias_ajustes from anon, authenticated;
grant select on public.rv_midias_ajustes to authenticated;
drop policy if exists rv_midias_ajustes_gestor on public.rv_midias_ajustes;
create policy rv_midias_ajustes_gestor on public.rv_midias_ajustes for select to authenticated using (public.app_eh_gestor());

-- upload do master na pasta painel/ da vistoria
drop policy if exists rv_master_midias_inserir on storage.objects;
create policy rv_master_midias_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'vistorias' and (storage.foldername(name))[2] = 'painel' and coalesce(public.rv_eh_master(), false));

create or replace function public.rv_midias_aplicar(p_vistoria uuid, p_snap jsonb)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  fotos jsonb := case when jsonb_typeof(p_snap -> 'fotos') = 'array' then p_snap -> 'fotos' else '[]'::jsonb end;
begin
  if p_snap is null or not exists (select 1 from public.rv_midias_ajustes a where a.vistoria_id = p_vistoria) then
    return p_snap;
  end if;
  -- inclusões desfeitas saem; ocultações ativas valem
  select coalesce(jsonb_agg(
           case when exists (select 1 from public.rv_midias_ajustes a where a.vistoria_id = p_vistoria and a.acao = 'ocultar'
                              and a.desfeito_em is null and a.foto_id::text = f ->> 'id')
                then f || '{"oculta": 1, "oculta_painel": true}'::jsonb else f end order by o), '[]'::jsonb)
    into fotos
    from jsonb_array_elements(fotos) with ordinality t(f, o)
   where not (coalesce(f ->> 'origem', '') = 'painel'
              and not exists (select 1 from public.rv_midias_ajustes a where a.vistoria_id = p_vistoria and a.acao = 'adicionar'
                               and a.desfeito_em is null and a.foto_id::text = f ->> 'id'));
  -- inclusões ativas que ainda não estão no snapshot
  fotos := fotos || coalesce((select jsonb_agg(a.dados order by a.em) from public.rv_midias_ajustes a
                               where a.vistoria_id = p_vistoria and a.acao = 'adicionar' and a.desfeito_em is null
                                 and not exists (select 1 from jsonb_array_elements(fotos) f where f ->> 'id' = a.foto_id::text)),
                              '[]'::jsonb);
  return jsonb_set(p_snap, '{fotos}', fotos);
end $$;
revoke all on function public.rv_midias_aplicar(uuid, jsonb) from public, anon, authenticated;

create or replace function public.rv_midias_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.snapshot is distinct from old.snapshot then
    new.snapshot := public.rv_midias_aplicar(new.id, new.snapshot);
  end if;
  return new;
end $$;
revoke all on function public.rv_midias_reaplicar_tg() from public, anon, authenticated;
drop trigger if exists rv_midias_reaplicar on public.app_vistorias;
create trigger rv_midias_reaplicar before update of snapshot on public.app_vistorias
  for each row execute function public.rv_midias_reaplicar_tg();

-- p_acao: 'ocultar' | 'restaurar' (desfaz ocultar) | 'adicionar' | 'excluir' (desfaz adicionar)
create or replace function public.rv_midia_painel(
  p_vistoria uuid, p_acao text, p_foto uuid, p_item text default null, p_midia text default 'foto',
  p_caminho text default null, p_sha256 text default null, p_duracao_ms integer default null, p_motivo text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v public.app_vistorias;
  snap jsonb;
  f jsonb;
  obj record;
  n_vis integer;
  n_vid integer;
  v_telhado boolean := false;
  entrada jsonb;
begin
  -- Item que veio do app: só o ADM master. Item incluído pelo painel (id 'painel-…', ambientes_painel.sql): toda a
  -- equipe Renova inclui e exclui as fotos dele (vistoria feita pelo web, Tiago 18/11/2026).
  if me = '' or not (coalesce(public.rv_eh_master(), false)
       or (coalesce(public.app_eh_gestor(), false) and p_acao in ('adicionar', 'excluir')
           and coalesce(p_item, (select a.item_id from public.rv_midias_ajustes a
                                  where a.vistoria_id = p_vistoria and a.foto_id = p_foto and a.acao = 'adicionar' limit 1), '') like 'painel-%')) then
    raise exception 'Só o ADM master pode remover ou incluir fotos e vídeos em item que veio do app.' using errcode = '42501';
  end if;
  if p_acao not in ('ocultar', 'restaurar', 'adicionar', 'excluir') then
    raise exception 'Ação inválida.' using errcode = '22023';
  end if;
  select x.* into v from public.app_vistorias x where x.id = p_vistoria for update;
  if not found or v.snapshot is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  snap := v.snapshot;
  select e into f from jsonb_array_elements(case when jsonb_typeof(snap -> 'fotos') = 'array' then snap -> 'fotos' else '[]'::jsonb end) e
   where e ->> 'id' = p_foto::text limit 1;

  if p_acao = 'ocultar' then
    if f is null then raise exception 'Foto não encontrada nesta vistoria.' using errcode = 'P0002'; end if;
    if coalesce(f ->> 'origem', '') = 'painel' then
      raise exception 'Foto incluída pelo painel: use Excluir.' using errcode = '22023';
    end if;
    if f ->> 'oculta' in ('1', 'true') then
      raise exception 'Esta foto já está fora do laudo.' using errcode = '22023';
    end if;
    insert into public.rv_midias_ajustes (vistoria_id, foto_id, acao, item_id, motivo, por)
    values (p_vistoria, p_foto, 'ocultar', f ->> 'item_id', nullif(left(btrim(coalesce(p_motivo, '')), 500), ''), me);

  elsif p_acao = 'restaurar' then
    update public.rv_midias_ajustes a set desfeito_em = now(), desfeito_por = me
     where a.vistoria_id = p_vistoria and a.foto_id = p_foto and a.acao = 'ocultar' and a.desfeito_em is null;
    if not found then raise exception 'Esta foto não foi removida pelo painel.' using errcode = 'P0002'; end if;
    -- volta ao que o app mandou
    select coalesce(jsonb_agg(case when e ->> 'id' = p_foto::text
                                   then (e - 'oculta_painel') || '{"oculta": 0}'::jsonb else e end order by o), '[]'::jsonb)
      into entrada from jsonb_array_elements(snap -> 'fotos') with ordinality t(e, o);
    snap := jsonb_set(snap, '{fotos}', entrada);

  elsif p_acao = 'excluir' then
    update public.rv_midias_ajustes a set desfeito_em = now(), desfeito_por = me
     where a.vistoria_id = p_vistoria and a.foto_id = p_foto and a.acao = 'adicionar' and a.desfeito_em is null;
    if not found then raise exception 'Só dá para excluir foto ou vídeo incluído pelo painel.' using errcode = 'P0002'; end if;
    update public.app_fotos x set confirmada = false where x.id = p_foto and x.origem = 'painel';

  else -- adicionar
    if f is not null then raise exception 'Esta foto já está na vistoria.' using errcode = '22023'; end if;
    if p_midia not in ('foto', 'video') then raise exception 'Envie foto ou vídeo.' using errcode = '22023'; end if;
    -- item da vistoria ou medidor registrado no app (`medidor:{vistoria}:{tipo}`, o mesmo id das fotos do app)
    if p_item is null or not (
         exists (select 1 from jsonb_array_elements(snap -> 'itens') i where i ->> 'id' = p_item)
         or exists (select 1 from jsonb_array_elements(case when jsonb_typeof(snap -> 'medidores') = 'array' then snap -> 'medidores' else '[]'::jsonb end) m
                     where p_item = 'medidor:' || p_vistoria::text || ':' || (m ->> 'tipo')
                       and coalesce(m ->> 'nao_possui', '0') not in ('1', 'true'))) then
      raise exception 'Item não encontrado nesta vistoria.' using errcode = 'P0002';
    end if;
    v_telhado := exists (select 1 from jsonb_array_elements(snap -> 'itens') i
                           join jsonb_array_elements(snap -> 'ambientes') a on a ->> 'id' = i ->> 'ambiente_id'
                          where i ->> 'id' = p_item and a ->> 'tipo' = 'telhado');
    if p_caminho is distinct from (p_vistoria::text || '/painel/' || p_foto::text || case when p_midia = 'video' then '.mp4' else '.jpg' end) then
      raise exception 'Caminho do arquivo inválido.' using errcode = '22023';
    end if;
    select o.metadata ->> 'mimetype' as tipo, coalesce((o.metadata ->> 'size')::bigint, 0) as tam into obj
      from storage.objects o where o.bucket_id = 'vistorias' and o.name = p_caminho;
    if not found then raise exception 'O arquivo não chegou ao servidor. Tente enviar de novo.' using errcode = 'P0002'; end if;
    if p_midia = 'foto' and (obj.tipo <> 'image/jpeg' or obj.tam > 15 * 1024 * 1024) then
      raise exception 'Foto inválida: JPG de até 15 MB.' using errcode = '22023';
    end if;
    if p_midia = 'video' then
      if obj.tipo <> 'video/mp4' or obj.tam > 60 * 1024 * 1024 then
        raise exception 'Vídeo inválido: MP4 de até 60 MB.' using errcode = '22023';
      end if;
      -- item de ambiente "Vistoria de telhado" (drone, ambientes_painel.sql): vídeo de até 2 minutos
      if p_duracao_ms is null or p_duracao_ms <= 0 or p_duracao_ms > (case when v_telhado then 120500 else 15500 end) then
        raise exception '%', case when v_telhado then 'Vídeo de no máximo 2 minutos.' else 'Vídeo de no máximo 15 segundos (igual ao app).' end using errcode = '22023';
      end if;
    end if;
    select count(*), count(*) filter (where e ->> 'midia' = 'video') into n_vis, n_vid
      from jsonb_array_elements(snap -> 'fotos') e
     where e ->> 'item_id' = p_item and coalesce(e ->> 'oculta', '0') not in ('1', 'true');
    if p_midia = 'video' and not v_telhado and n_vid >= 3 then
      raise exception 'Limite de 3 vídeos por item (igual ao app). Remova um para incluir outro.' using errcode = '22023';
    end if;
    if p_midia = 'video' and v_telhado and n_vid >= 10 then
      raise exception 'Limite de 10 vídeos na vistoria de telhado.' using errcode = '22023';
    end if;
    if n_vis >= (case when v_telhado then 200 else 60 end) then raise exception 'Limite de % fotos e vídeos por item.', case when v_telhado then 200 else 60 end using errcode = '22023'; end if;
    entrada := jsonb_strip_nulls(jsonb_build_object(
      'id', p_foto, 'vistoria_id', p_vistoria, 'item_id', p_item, 'midia', p_midia, 'oculta', 0,
      'storage_path', p_caminho, 'bytes', obj.tam, 'sha256', p_sha256, 'duracao_ms', p_duracao_ms,
      'capturada_em', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'origem', 'painel'));
    insert into public.app_fotos (id, vistoria_id, item_id, storage_path, sha256, bytes, midia, origem, capturada_em,
                                  confirmada, confirmada_em, vistoriador_email)
    values (p_foto, p_vistoria, p_item, p_caminho, coalesce(p_sha256, ''), obj.tam, p_midia, 'painel', now(),
            true, now(), v.vistoriador_email)
    on conflict (id) do update set confirmada = true, confirmada_em = now();
    insert into public.rv_midias_ajustes (vistoria_id, foto_id, acao, item_id, dados, motivo, por)
    values (p_vistoria, p_foto, 'adicionar', p_item, entrada, nullif(left(btrim(coalesce(p_motivo, '')), 500), ''), me);
  end if;

  update public.app_vistorias x set snapshot = public.rv_midias_aplicar(p_vistoria, snap), atualizado_em = now()
   where x.id = p_vistoria;
  return jsonb_build_object('ok', true, 'acao', p_acao, 'foto_id', p_foto);
end $$;
revoke all on function public.rv_midia_painel(uuid, text, uuid, text, text, text, text, integer, text) from public, anon;
grant execute on function public.rv_midia_painel(uuid, text, uuid, text, text, text, text, integer, text) to authenticated;
