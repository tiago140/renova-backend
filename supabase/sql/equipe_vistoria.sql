-- Vistoria em equipe (até 3 vistoriadores na mesma vistoria). Ver painel/EQUIPE_VISTORIA.md.
-- Aditivo: tabelas, funções e políticas novas; nada existente é alterado.
-- Aplicado como migrações rv_equipe_vistoria (parte 1) e rv_equipe_vistoria_permissoes (parte 2).

-- ======================= Parte 1: objetos =======================

create table if not exists public.rv_equipe_vistoria (
  vistoria_id uuid primary key default gen_random_uuid(),
  agenda_id text not null unique,
  lider_email text not null,
  membros text[] not null,
  estrutura jsonb not null default '[]'::jsonb,
  situacao text not null default 'ativa',
  relatorio jsonb,
  juntada_em timestamptz,
  criada_em timestamptz not null default now(),
  criada_por text default public.app_meu_email(),
  atualizado_em timestamptz not null default now(),
  constraint rv_equipe_situacao check (situacao in ('ativa', 'cancelada')),
  constraint rv_equipe_membros_qtd check (cardinality(membros) between 1 and 3),
  constraint rv_equipe_lider_membro check (lider_email = any (membros))
);
create index if not exists rv_equipe_vistoria_membros on public.rv_equipe_vistoria using gin (membros);

create table if not exists public.rv_equipe_divisao (
  vistoria_id uuid not null references public.rv_equipe_vistoria (vistoria_id),
  ambiente_chave text not null,
  responsavel_email text,
  situacao text not null default 'livre',
  pego_em timestamptz,
  atualizado_em timestamptz not null default now(),
  primary key (vistoria_id, ambiente_chave),
  constraint rv_equipe_divisao_situacao check (situacao in ('livre', 'em_andamento', 'concluido'))
);

create table if not exists public.app_vistorias_partes (
  vistoria_id uuid not null,
  membro_email text not null default public.app_meu_email(),
  snapshot_parcial jsonb not null,
  hash text not null default '',
  concluida boolean not null default false,
  total_fotos integer not null default 0,
  atualizado_em timestamptz not null default now(),
  criado_em timestamptz not null default now(),
  primary key (vistoria_id, membro_email)
);

alter table public.rv_equipe_vistoria enable row level security;
alter table public.rv_equipe_divisao enable row level security;
alter table public.app_vistorias_partes enable row level security;

-- Sou membro da equipe desta vistoria?
create or replace function public.rv_equipe_sou_membro(p_vistoria uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_equipe_vistoria e
                  where e.vistoria_id = p_vistoria and public.app_meu_email() = any (e.membros))
$$;

-- Storage: a pasta {vistoria_id} é de uma equipe e eu sou membro (ou gestor).
-- Usada só pelas políticas NOVAS; app_pode_gravar_pasta continua igual.
create or replace function public.rv_pode_gravar_pasta_equipe(p_pasta text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_equipe_vistoria e
                  where e.vistoria_id::text = p_pasta
                    and (public.app_meu_email() = any (e.membros) or public.app_eh_gestor()))
$$;

create policy rv_equipe_ler on public.rv_equipe_vistoria for select to authenticated
  using (public.app_meu_email() = any (membros) or (select public.app_eh_gestor()));
create policy rv_equipe_divisao_ler on public.rv_equipe_divisao for select to authenticated
  using (public.rv_equipe_sou_membro(vistoria_id) or (select public.app_eh_gestor()));
create policy app_partes_ler on public.app_vistorias_partes for select to authenticated
  using (membro_email = (select public.app_meu_email()) or public.rv_equipe_sou_membro(vistoria_id)
         or (select public.app_eh_gestor()));
create policy app_partes_inserir on public.app_vistorias_partes for insert to authenticated
  with check (membro_email = (select public.app_meu_email()) and public.rv_equipe_sou_membro(vistoria_id));
create policy app_partes_alterar on public.app_vistorias_partes for update to authenticated
  using (membro_email = (select public.app_meu_email()))
  with check (membro_email = (select public.app_meu_email()) and public.rv_equipe_sou_membro(vistoria_id));

create policy rv_equipe_storage_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'vistorias' and public.rv_pode_gravar_pasta_equipe((storage.foldername(name))[1]));
create policy rv_equipe_storage_alterar on storage.objects for update to authenticated
  using (bucket_id = 'vistorias' and owner_id = ((select auth.uid()))::text
         and public.rv_pode_gravar_pasta_equipe((storage.foldername(name))[1]))
  with check (bucket_id = 'vistorias' and public.rv_pode_gravar_pasta_equipe((storage.foldername(name))[1]));
create policy rv_equipe_storage_ler on storage.objects for select to authenticated
  using (bucket_id = 'vistorias' and public.rv_pode_gravar_pasta_equipe((storage.foldername(name))[1]));

-- Estado completo da equipe (app e painel): membros com nome, estrutura, divisão,
-- progresso de cada parte por ambiente e o último relatório da junção.
create or replace function public.rv_equipe_estado_json(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'vistoria_id', e.vistoria_id,
    'agenda_id', e.agenda_id,
    'lider', e.lider_email,
    'situacao', e.situacao,
    'membros', (select coalesce(jsonb_agg(jsonb_build_object(
                  'email', m.email,
                  'nome', coalesce((select pm.nome from public.portal_membros pm where lower(pm.email) = m.email limit 1), m.email)
                ) order by m.ord), '[]'::jsonb)
                from unnest(e.membros) with ordinality as m(email, ord)),
    'estrutura', e.estrutura,
    'divisao', (select coalesce(jsonb_agg(jsonb_build_object(
                  'chave', d.ambiente_chave, 'responsavel', d.responsavel_email,
                  'situacao', d.situacao, 'atualizado_em', d.atualizado_em)), '[]'::jsonb)
                from public.rv_equipe_divisao d where d.vistoria_id = e.vistoria_id),
    'partes', (select coalesce(jsonb_agg(jsonb_build_object(
                  'membro', p.membro_email, 'atualizado_em', p.atualizado_em, 'concluida', p.concluida,
                  'status', p.snapshot_parcial -> 'vistoria' ->> 'status',
                  'fotos', p.total_fotos,
                  'ambientes', (
                    select coalesce(jsonb_object_agg(a ->> 'id', jsonb_build_object(
                      'itens', (select count(*) from jsonb_array_elements(p.snapshot_parcial -> 'itens') i
                                 where i ->> 'ambiente_id' = a ->> 'id'),
                      'prontos', (select count(*) from jsonb_array_elements(p.snapshot_parcial -> 'itens') i
                                   where i ->> 'ambiente_id' = a ->> 'id'
                                     and (coalesce(i ->> 'descricao', '') <> '' or coalesce(i ->> 'situacao', '') <> '')),
                      'fotos', (select count(*) from jsonb_array_elements(p.snapshot_parcial -> 'fotos') f
                                 where f ->> 'item_id' in (select i ->> 'id' from jsonb_array_elements(p.snapshot_parcial -> 'itens') i
                                                            where i ->> 'ambiente_id' = a ->> 'id'))
                    )), '{}'::jsonb)
                    from jsonb_array_elements(coalesce(p.snapshot_parcial -> 'ambientes', '[]'::jsonb)) a)
                ) order by p.membro_email), '[]'::jsonb)
                from public.app_vistorias_partes p where p.vistoria_id = e.vistoria_id),
    'juntada_em', e.juntada_em,
    'relatorio', e.relatorio
  )
  from public.rv_equipe_vistoria e where e.vistoria_id = p_vistoria
$$;

create or replace function public.rv_equipe_estado(p_vistoria uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not (public.rv_equipe_sou_membro(p_vistoria) or public.app_eh_gestor()) then
    raise exception 'Sem acesso a esta equipe.' using errcode = '42501';
  end if;
  return public.rv_equipe_estado_json(p_vistoria);
end $$;

-- Painel: equipe pelo agendamento ou pela vistoria (null = sem equipe).
create or replace function public.rv_equipe_painel(p_agenda_id text default null, p_vistoria uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v uuid;
begin
  if not public.app_eh_gestor() then raise exception 'Só gestores.' using errcode = '42501'; end if;
  select e.vistoria_id into v from public.rv_equipe_vistoria e
   where (p_agenda_id is not null and e.agenda_id = p_agenda_id) or (p_vistoria is not null and e.vistoria_id = p_vistoria)
   limit 1;
  if v is null then return null; end if;
  return public.rv_equipe_estado_json(v);
end $$;

-- Gestor define a equipe do agendamento: o vistoriador do agendamento é o líder,
-- [p_ajudantes] são os outros (até 2). Lista vazia = equipe cancelada (nada é apagado).
create or replace function public.rv_equipe_definir(p_agenda_id text, p_ajudantes text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_lider text;
  v_ajud text[];
  v_id uuid;
begin
  if not public.app_eh_gestor() then raise exception 'Só gestores definem a equipe.' using errcode = '42501'; end if;
  select lower(trim(a.vist_email)) into v_lider from public.portal_agenda a where a.id = p_agenda_id;
  if not found then raise exception 'Agendamento não encontrado.'; end if;
  if coalesce(v_lider, '') = '' then raise exception 'Defina o vistoriador do agendamento antes da equipe.'; end if;
  select coalesce(array_agg(distinct x), '{}') into v_ajud
    from (select lower(trim(u)) x from unnest(coalesce(p_ajudantes, '{}')) u) s
   where x <> '' and x <> v_lider;
  if cardinality(v_ajud) > 2 then raise exception 'A equipe tem no máximo 3 vistoriadores (o do agendamento + 2).'; end if;

  if cardinality(v_ajud) = 0 then
    update public.rv_equipe_vistoria set situacao = 'cancelada', atualizado_em = now() where agenda_id = p_agenda_id;
    return public.rv_equipe_estado_json((select vistoria_id from public.rv_equipe_vistoria where agenda_id = p_agenda_id));
  end if;

  insert into public.rv_equipe_vistoria (vistoria_id, agenda_id, lider_email, membros)
  values (coalesce((select v.id from public.app_vistorias v where v.agenda_id = p_agenda_id order by v.criado_em limit 1),
                   gen_random_uuid()),
          p_agenda_id, v_lider, array[v_lider] || v_ajud)
  on conflict (agenda_id) do update
     set lider_email = excluded.lider_email, membros = excluded.membros, situacao = 'ativa', atualizado_em = now()
  returning vistoria_id into v_id;
  return public.rv_equipe_estado_json(v_id);
end $$;

-- Acrescenta ambientes à estrutura combinada (união; nunca apaga). O líder também
-- manda na ordem e nos nomes. [p_ambientes] = [{chave, nome, complemento, tipo, ordem}].
create or replace function public.rv_equipe_publicar_estrutura(p_vistoria uuid, p_ambientes jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  e public.rv_equipe_vistoria;
  me text := public.app_meu_email();
  a jsonb;
  est jsonb;
  n int;
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria for update;
  if not found or not (me = any (e.membros)) then raise exception 'Sem acesso a esta equipe.' using errcode = '42501'; end if;
  est := e.estrutura;
  for a in select * from jsonb_array_elements(coalesce(p_ambientes, '[]'::jsonb)) loop
    if coalesce(a ->> 'chave', '') = '' then continue; end if;
    if exists (select 1 from jsonb_array_elements(est) x where x ->> 'chave' = a ->> 'chave') then
      if me = e.lider_email then
        select jsonb_agg(case when x ->> 'chave' = a ->> 'chave'
                              then x || jsonb_strip_nulls(jsonb_build_object('nome', a -> 'nome', 'complemento', a -> 'complemento',
                                                                             'ordem', a -> 'ordem'))
                              else x end)
          into est from jsonb_array_elements(est) x;
      end if;
    else
      n := jsonb_array_length(est);
      est := est || jsonb_build_array(jsonb_build_object(
        'chave', a ->> 'chave', 'nome', coalesce(a ->> 'nome', 'Ambiente'), 'complemento', coalesce(a ->> 'complemento', ''),
        'tipo', coalesce(a ->> 'tipo', a ->> 'nome', ''),
        'ordem', case when me = e.lider_email then coalesce((a ->> 'ordem')::int, n) else 1000 + n end,
        'criado_por', me));
    end if;
  end loop;
  select coalesce(jsonb_agg(x order by (x ->> 'ordem')::int, x ->> 'chave'), '[]'::jsonb) into est from jsonb_array_elements(est) x;
  update public.rv_equipe_vistoria set estrutura = est, atualizado_em = now() where vistoria_id = p_vistoria;
  return est;
end $$;

-- Pegar um ambiente. Conflito: o primeiro leva (linha travada). Pode pegar se
-- livre, se já é seu, se abandonado (90 min sem sinal) ou, com p_forcar, líder/gestor.
create or replace function public.rv_equipe_pegar(p_vistoria uuid, p_chave text, p_forcar boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  e public.rv_equipe_vistoria;
  d public.rv_equipe_divisao;
  me text := public.app_meu_email();
  manda boolean;
  abandonado boolean;
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria;
  if not found or not (me = any (e.membros) or public.app_eh_gestor()) then
    raise exception 'Sem acesso a esta equipe.' using errcode = '42501';
  end if;
  manda := me = e.lider_email or public.app_eh_gestor();
  insert into public.rv_equipe_divisao (vistoria_id, ambiente_chave) values (p_vistoria, p_chave) on conflict do nothing;
  select * into d from public.rv_equipe_divisao where vistoria_id = p_vistoria and ambiente_chave = p_chave for update;
  abandonado := d.responsavel_email is not null and d.situacao = 'em_andamento'
    and d.atualizado_em < now() - interval '90 minutes'
    and coalesce((select p.atualizado_em from public.app_vistorias_partes p
                   where p.vistoria_id = p_vistoria and p.membro_email = d.responsavel_email), '-infinity') < now() - interval '90 minutes';
  if d.responsavel_email is null or d.responsavel_email = me or d.situacao = 'livre' or abandonado
     or (p_forcar and manda) then
    update public.rv_equipe_divisao
       set responsavel_email = me,
           situacao = case when d.responsavel_email = me and d.situacao = 'concluido' then 'concluido' else 'em_andamento' end,
           pego_em = case when d.responsavel_email = me then coalesce(d.pego_em, now()) else now() end,
           atualizado_em = now()
     where vistoria_id = p_vistoria and ambiente_chave = p_chave;
    return jsonb_build_object('ok', true, 'responsavel', me,
                              'de', case when d.responsavel_email is distinct from me then d.responsavel_email end);
  end if;
  return jsonb_build_object('ok', false, 'responsavel', d.responsavel_email, 'situacao', d.situacao,
                            'mensagem', 'Este ambiente já está com outro vistoriador.');
end $$;

create or replace function public.rv_equipe_liberar(p_vistoria uuid, p_chave text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  e public.rv_equipe_vistoria;
  d public.rv_equipe_divisao;
  me text := public.app_meu_email();
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria;
  if not found or not (me = any (e.membros) or public.app_eh_gestor()) then
    raise exception 'Sem acesso a esta equipe.' using errcode = '42501';
  end if;
  select * into d from public.rv_equipe_divisao where vistoria_id = p_vistoria and ambiente_chave = p_chave for update;
  if not found or d.responsavel_email is null then return jsonb_build_object('ok', true); end if;
  if d.responsavel_email <> me and me <> e.lider_email and not public.app_eh_gestor() then
    return jsonb_build_object('ok', false, 'responsavel', d.responsavel_email, 'mensagem', 'Só quem pegou (ou o líder) libera.');
  end if;
  update public.rv_equipe_divisao set responsavel_email = null, situacao = 'livre', pego_em = null, atualizado_em = now()
   where vistoria_id = p_vistoria and ambiente_chave = p_chave;
  return jsonb_build_object('ok', true);
end $$;

-- Responsável marca o ambiente como em andamento/concluído.
create or replace function public.rv_equipe_situacao_ambiente(p_vistoria uuid, p_chave text, p_situacao text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  if p_situacao not in ('em_andamento', 'concluido') then raise exception 'Situação inválida.'; end if;
  update public.rv_equipe_divisao set situacao = p_situacao, atualizado_em = now()
   where vistoria_id = p_vistoria and ambiente_chave = p_chave and responsavel_email = public.app_meu_email();
  get diagnostics n = row_count;
  return jsonb_build_object('ok', n > 0);
end $$;

-- Parte do membro: grava o snapshot dele (e renova o sinal de vida dos ambientes dele).
create or replace function public.rv_equipe_enviar_parte(p_vistoria uuid, p_snapshot jsonb, p_hash text, p_concluida boolean default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := public.app_meu_email();
  e public.rv_equipe_vistoria;
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria;
  if not found or not (me = any (e.membros)) then raise exception 'Você não está na equipe desta vistoria.' using errcode = '42501'; end if;
  if p_snapshot is null or p_snapshot -> 'vistoria' ->> 'id' is distinct from p_vistoria::text then
    raise exception 'Parte de outra vistoria.';
  end if;
  insert into public.app_vistorias_partes as p (vistoria_id, membro_email, snapshot_parcial, hash, concluida, total_fotos, atualizado_em)
  values (p_vistoria, me, p_snapshot, coalesce(p_hash, ''), coalesce(p_concluida, false),
          coalesce(jsonb_array_length(p_snapshot -> 'fotos'), 0), now())
  on conflict (vistoria_id, membro_email) do update
     set snapshot_parcial = excluded.snapshot_parcial, hash = excluded.hash,
         concluida = coalesce(p_concluida, p.concluida), total_fotos = excluded.total_fotos, atualizado_em = now();
  update public.rv_equipe_divisao set atualizado_em = now()
   where vistoria_id = p_vistoria and responsavel_email = me and situacao = 'em_andamento';
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria;
  return jsonb_build_object('ok', true, 'juntada_em', e.juntada_em);
end $$;

-- Junção (sem checagem de quem chama; só para o gatilho e para rv_juntar_vistoria).
create or replace function public.rv_equipe_juntar_interno(p_vistoria uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  e public.rv_equipe_vistoria;
  base jsonb;
  base_membro text;
  avisos jsonb := '[]'::jsonb;
  conflitos jsonb := '[]'::jsonb;
  amb_out jsonb := '[]'::jsonb;
  itens_out jsonb := '[]'::jsonb;
  fotos_out jsonb := '[]'::jsonb;
  incluidos text[] := '{}';
  todos_itens text[];
  chaves text[];
  ch text;
  ordem int := 0;
  dono text;
  usado text;
  v record;
  versoes jsonb;
  escolhida record;
  snap jsonb;
  vist jsonb;
  rel jsonb;
  pos int;
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria for update;
  if not found then raise exception 'Equipe não encontrada.'; end if;

  select p.snapshot_parcial, p.membro_email into base, base_membro
    from public.app_vistorias_partes p where p.vistoria_id = p_vistoria and p.membro_email = e.lider_email;
  if base is null then
    select p.snapshot_parcial, p.membro_email into base, base_membro
      from public.app_vistorias_partes p where p.vistoria_id = p_vistoria order by p.atualizado_em desc limit 1;
    if base is null then return jsonb_build_object('ok', false, 'mensagem', 'Nenhuma parte enviada ainda.'); end if;
    avisos := avisos || to_jsonb('A parte do líder ainda não chegou: os dados gerais vieram de ' || base_membro || '.');
  end if;

  -- Versões de cada ambiente em cada parte (com o "peso" do conteúdo).
  select coalesce(jsonb_agg(jsonb_build_object(
           'membro', p.membro_email, 'chave', a ->> 'id', 'amb', a,
           'itens', coalesce((select jsonb_agg(i order by (i ->> 'ordem')::int, i ->> 'id') from jsonb_array_elements(p.snapshot_parcial -> 'itens') i
                               where i ->> 'ambiente_id' = a ->> 'id'), '[]'::jsonb),
           'n_texto', (select count(*) from jsonb_array_elements(p.snapshot_parcial -> 'itens') i where i ->> 'ambiente_id' = a ->> 'id'
                         and (coalesce(i ->> 'descricao', '') <> '' or coalesce(i ->> 'situacao', '') <> '')),
           'n_fotos', (select count(*) from jsonb_array_elements(p.snapshot_parcial -> 'fotos') f
                        where f ->> 'item_id' in (select i ->> 'id' from jsonb_array_elements(p.snapshot_parcial -> 'itens') i
                                                   where i ->> 'ambiente_id' = a ->> 'id')))), '[]'::jsonb)
    into versoes
    from public.app_vistorias_partes p
    cross join lateral jsonb_array_elements(coalesce(p.snapshot_parcial -> 'ambientes', '[]'::jsonb)) a
   where p.vistoria_id = p_vistoria;

  -- Ordem: estrutura combinada, depois os que só existem nas partes.
  select coalesce(array_agg(x ->> 'chave' order by (x ->> 'ordem')::int, x ->> 'chave'), '{}') into chaves
    from jsonb_array_elements(e.estrutura) x;
  chaves := chaves || coalesce((select array_agg(distinct v2.chave) from jsonb_to_recordset(versoes) v2(chave text)
                                 where not (v2.chave = any (chaves))), '{}');

  foreach ch in array chaves loop
    if not exists (select 1 from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch) then continue; end if;
    select d.responsavel_email into dono from public.rv_equipe_divisao d where d.vistoria_id = p_vistoria and d.ambiente_chave = ch;
    usado := null;
    if dono is not null and exists (select 1 from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch and membro = dono) then
      if exists (select 1 from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch and membro = dono and (n_texto + n_fotos) > 0)
         or not exists (select 1 from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch and membro <> dono and (n_texto + n_fotos) > 0) then
        usado := dono;
      end if;
    end if;
    if usado is null then
      select membro into usado from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch
       order by (n_texto + n_fotos) desc, (membro = e.lider_email) desc, membro limit 1;
      if dono is not null and usado <> dono then
        avisos := avisos || to_jsonb(format('%s: o responsável (%s) não tem conteúdo; usada a versão de %s.',
                                            coalesce((select amb ->> 'nome' from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch and membro = usado), ch), dono, usado));
      end if;
    end if;
    select * into escolhida from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch and membro = usado;
    pos := ordem;
    ordem := ordem + 1;
    amb_out := amb_out || jsonb_build_array(escolhida.amb || jsonb_build_object('ordem', pos, 'responsavel_email', usado));
    select coalesce(jsonb_agg(i || jsonb_build_object('autor_email', usado)), '[]'::jsonb) into snap
      from jsonb_array_elements(escolhida.itens) i;
    itens_out := itens_out || snap;
    incluidos := incluidos || coalesce((select array_agg(i ->> 'id') from jsonb_array_elements(escolhida.itens) i), '{}');
    -- Outras versões com conteúdo: conflito (fica tudo guardado na parte de quem fez).
    for v in select * from jsonb_to_recordset(versoes) as r(membro text, chave text, amb jsonb, itens jsonb, n_texto int, n_fotos int) where chave = ch and membro <> usado and (n_texto + n_fotos) > 0 loop
      conflitos := conflitos || jsonb_build_array(jsonb_build_object(
        'ambiente_chave', ch, 'ambiente', v.amb ->> 'nome', 'usado', usado, 'membro', v.membro,
        'itens', (select coalesce(jsonb_agg(jsonb_build_object('id', i ->> 'id', 'nome', i ->> 'nome',
                                                               'descricao', i ->> 'descricao', 'situacao', i ->> 'situacao')), '[]'::jsonb)
                    from jsonb_array_elements(v.itens) i
                   where coalesce(i ->> 'descricao', '') <> '' or coalesce(i ->> 'situacao', '') <> ''),
        'fotos', v.n_fotos));
    end loop;
  end loop;

  -- Fotos: as dos itens escolhidos; e as fora de item (medidores, chaves) de todos.
  select coalesce(array_agg(i ->> 'id'), '{}') into todos_itens
    from public.app_vistorias_partes p, jsonb_array_elements(p.snapshot_parcial -> 'itens') i where p.vistoria_id = p_vistoria;
  select coalesce(jsonb_agg(x.f order by x.f ->> 'capturada_em', x.f ->> 'id'), '[]'::jsonb) into fotos_out
    from (select distinct on (f ->> 'id') f || jsonb_build_object('autor_email', p.membro_email) as f
            from public.app_vistorias_partes p, jsonb_array_elements(coalesce(p.snapshot_parcial -> 'fotos', '[]'::jsonb)) f
           where p.vistoria_id = p_vistoria
             and ((f ->> 'item_id') = any (incluidos) or not ((f ->> 'item_id') = any (todos_itens)))
           order by f ->> 'id', (p.membro_email = e.lider_email) desc) x;

  vist := base -> 'vistoria';
  snap := jsonb_build_object(
    'versao', coalesce(base -> 'versao', '1'::jsonb),
    'vistoria', vist,
    'ambientes', amb_out,
    'itens', itens_out,
    'medidores', coalesce(base -> 'medidores', '[]'::jsonb),
    'fotos', fotos_out,
    'equipe', jsonb_build_object('lider', e.lider_email, 'membros', to_jsonb(e.membros), 'juntada_em', now(),
                                 'conflitos', jsonb_array_length(conflitos)));

  insert into public.app_vistorias as t (id, tipo, status, endereco, vistoriador_email, agenda_id, entrada_id,
                                         snapshot, snapshot_hash, total_fotos, atualizado_em)
  values (p_vistoria, coalesce(vist ->> 'tipo', 'entrada'), coalesce(vist ->> 'status', ''), coalesce(vist ->> 'endereco', ''),
          e.lider_email, coalesce(vist ->> 'agenda_id', e.agenda_id), vist ->> 'entrada_id',
          snap, md5(snap::text), jsonb_array_length(fotos_out), now())
  on conflict (id) do update
     set tipo = excluded.tipo, status = excluded.status, endereco = excluded.endereco,
         vistoriador_email = excluded.vistoriador_email, agenda_id = excluded.agenda_id, entrada_id = excluded.entrada_id,
         snapshot = excluded.snapshot, snapshot_hash = excluded.snapshot_hash, total_fotos = excluded.total_fotos,
         atualizado_em = now();

  rel := jsonb_build_object(
    'ok', true, 'juntada_em', now(), 'status', vist ->> 'status',
    'ambientes', jsonb_array_length(amb_out), 'itens', jsonb_array_length(itens_out), 'fotos', jsonb_array_length(fotos_out),
    'conflitos', conflitos, 'avisos', avisos,
    'partes', (select coalesce(jsonb_agg(jsonb_build_object('membro', p.membro_email, 'concluida', p.concluida,
                                                             'atualizado_em', p.atualizado_em) order by p.membro_email), '[]'::jsonb)
                 from public.app_vistorias_partes p where p.vistoria_id = p_vistoria),
    'faltam', (select coalesce(jsonb_agg(m), '[]'::jsonb) from unnest(e.membros) m
                where not exists (select 1 from public.app_vistorias_partes p where p.vistoria_id = p_vistoria and p.membro_email = m)));
  update public.rv_equipe_vistoria set relatorio = rel, juntada_em = now(), atualizado_em = now() where vistoria_id = p_vistoria;
  return rel;
end $$;

-- "Juntar agora": líder ou gestor.
create or replace function public.rv_juntar_vistoria(p_vistoria uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e public.rv_equipe_vistoria;
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria;
  if not found then raise exception 'Esta vistoria não é de equipe.'; end if;
  if public.app_meu_email() <> e.lider_email and not public.app_eh_gestor() then
    raise exception 'Só o líder da equipe ou um gestor junta a vistoria.' using errcode = '42501';
  end if;
  return public.rv_equipe_juntar_interno(p_vistoria);
end $$;

-- Gatilho: junta sozinho quando o líder concluiu, quando todos concluíram as
-- partes, ou se já foi juntada (parte que chega depois entra). Nunca falha o envio.
create or replace function public.rv_equipe_partes_apos()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  e public.rv_equipe_vistoria;
  lider_concluiu boolean;
  todas boolean;
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = new.vistoria_id;
  if not found then return null; end if;
  lider_concluiu := exists (select 1 from public.app_vistorias_partes p
                             where p.vistoria_id = new.vistoria_id and p.membro_email = e.lider_email
                               and (p.concluida or p.snapshot_parcial -> 'vistoria' ->> 'status' in ('finalizadaAguardandoEnvio', 'enviada')));
  todas := (select count(*) from public.app_vistorias_partes p
             where p.vistoria_id = new.vistoria_id and p.concluida and p.membro_email = any (e.membros)) >= cardinality(e.membros);
  if lider_concluiu or todas or e.juntada_em is not null then
    begin
      perform public.rv_equipe_juntar_interno(new.vistoria_id);
    exception when others then
      raise warning 'rv_equipe_partes_apos: %', sqlerrm;
    end;
  end if;
  return null;
end $$;

create or replace trigger rv_equipe_partes_juntar after insert or update on public.app_vistorias_partes
  for each row execute function public.rv_equipe_partes_apos();

-- ======================= Parte 2: permissões (migração separada) =======================

revoke all on public.rv_equipe_vistoria, public.rv_equipe_divisao, public.app_vistorias_partes from anon;
revoke insert, update, delete, truncate on public.rv_equipe_vistoria, public.rv_equipe_divisao from authenticated;
revoke delete, truncate on public.app_vistorias_partes from authenticated;

revoke execute on function
  public.rv_equipe_sou_membro(uuid), public.rv_pode_gravar_pasta_equipe(text), public.rv_equipe_estado_json(uuid),
  public.rv_equipe_estado(uuid), public.rv_equipe_painel(text, uuid), public.rv_equipe_definir(text, text[]),
  public.rv_equipe_publicar_estrutura(uuid, jsonb), public.rv_equipe_pegar(uuid, text, boolean),
  public.rv_equipe_liberar(uuid, text), public.rv_equipe_situacao_ambiente(uuid, text, text),
  public.rv_equipe_enviar_parte(uuid, jsonb, text, boolean), public.rv_equipe_juntar_interno(uuid),
  public.rv_juntar_vistoria(uuid), public.rv_equipe_partes_apos()
from public, anon;
revoke execute on function public.rv_equipe_juntar_interno(uuid), public.rv_equipe_estado_json(uuid),
  public.rv_equipe_partes_apos() from authenticated;

grant execute on function
  public.rv_equipe_sou_membro(uuid), public.rv_pode_gravar_pasta_equipe(text),
  public.rv_equipe_estado(uuid), public.rv_equipe_painel(text, uuid), public.rv_equipe_definir(text, text[]),
  public.rv_equipe_publicar_estrutura(uuid, jsonb), public.rv_equipe_pegar(uuid, text, boolean),
  public.rv_equipe_liberar(uuid, text), public.rv_equipe_situacao_ambiente(uuid, text, text),
  public.rv_equipe_enviar_parte(uuid, jsonb, text, boolean), public.rv_juntar_vistoria(uuid)
to authenticated;
