-- Vistoria em equipe: segurança da junção (28/10/2026). Aditivo: 1 tabela nova + reescrita de
-- rv_equipe_juntar_interno e rv_equipe_partes_apos (mesmas assinaturas, mesmos grants).
--
-- 1) Laudo já liberado (mesma regra da trava de app_vistorias): a junção automática não altera a
--    vistoria; o motivo aparece como aviso no relatório. Gestor continua podendo juntar.
-- 2) Junção que substitui uma versão já gravada guarda a versão anterior em rv_equipe_juntadas
--    e avisa no relatório. Nada se perde em silêncio.
-- 3) Erro na junção automática deixa de ser engolido: vira aviso no relatório da equipe
--    (o painel já mostra os avisos). O envio da parte continua não falhando.

create table if not exists public.rv_equipe_juntadas (
  id bigint generated always as identity primary key,
  vistoria_id uuid not null,
  criada_em timestamptz not null default now(),
  criada_por text,
  snapshot_anterior jsonb not null
);
create index if not exists rv_equipe_juntadas_vistoria_idx on public.rv_equipe_juntadas (vistoria_id, criada_em desc);
alter table public.rv_equipe_juntadas enable row level security;
revoke all on public.rv_equipe_juntadas from anon, authenticated;
grant select on public.rv_equipe_juntadas to authenticated;
drop policy if exists rv_equipe_juntadas_gestor on public.rv_equipe_juntadas;
create policy rv_equipe_juntadas_gestor on public.rv_equipe_juntadas for select to authenticated
  using (public.app_eh_gestor());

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
  anterior jsonb;
  vist jsonb;
  rel jsonb;
  padrao jsonb;
  pos int;
begin
  select * into e from public.rv_equipe_vistoria where vistoria_id = p_vistoria for update;
  if not found then raise exception 'Equipe não encontrada.'; end if;

  padrao := jsonb_build_object('ok', false, 'juntada_em', null, 'ambientes', 0, 'itens', 0, 'fotos', 0,
                               'conflitos', '[]'::jsonb, 'avisos', '[]'::jsonb, 'faltam', '[]'::jsonb, 'partes', '[]'::jsonb);

  -- Laudo já liberado: a junção automática não mexe na vistoria. Só o gestor junta.
  if not public.app_eh_gestor()
     and exists (select 1 from public.rv_revisoes r where r.vistoria_id = p_vistoria
                  and r.situacao in ('liberada', 'em_contestacao', 'encerrada'))
     and not exists (select 1 from public.rv_refazer f where f.vistoria_id = p_vistoria and f.situacao = 'pendente') then
    rel := coalesce(e.relatorio, padrao);
    rel := jsonb_set(rel, '{avisos}',
      coalesce((select jsonb_agg(x) from jsonb_array_elements(coalesce(rel -> 'avisos', '[]'::jsonb)) x
                 where (x #>> '{}') not like 'Laudo já liberado%'), '[]'::jsonb)
      || jsonb_build_array('Laudo já liberado: a junção automática não alterou a vistoria. Um gestor pode juntar de novo.'));
    update public.rv_equipe_vistoria set relatorio = rel, atualizado_em = now() where vistoria_id = p_vistoria;
    return jsonb_build_object('ok', false, 'bloqueada', true,
      'mensagem', 'Laudo já liberado: a vistoria não foi alterada. Um gestor pode juntar de novo.');
  end if;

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

  -- Versão anterior: se a junção vai substituir conteúdo já gravado, guarda no histórico e avisa.
  select a.snapshot into anterior from public.app_vistorias a where a.id = p_vistoria;
  if anterior is not null and md5(anterior::text) <> md5(snap::text) then
    insert into public.rv_equipe_juntadas (vistoria_id, criada_por, snapshot_anterior)
    values (p_vistoria, nullif(public.app_meu_email(), ''), anterior);
    avisos := avisos || to_jsonb('Esta junção substituiu uma versão anterior da vistoria. A versão anterior ficou guardada no histórico da equipe.'::text);
  end if;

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

-- Gatilho: junta sozinho quando o líder concluiu, quando todos concluíram as partes, ou se já foi
-- juntada (parte que chega depois entra). Nunca falha o envio da parte; se a junção falhar, o
-- relatório da equipe mostra o erro como aviso (e "Juntar agora" tenta de novo).
create or replace function public.rv_equipe_partes_apos()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  e public.rv_equipe_vistoria;
  lider_concluiu boolean;
  todas boolean;
  padrao jsonb;
  base jsonb;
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
      padrao := jsonb_build_object('ok', false, 'juntada_em', null, 'ambientes', 0, 'itens', 0, 'fotos', 0,
                                   'conflitos', '[]'::jsonb, 'avisos', '[]'::jsonb, 'faltam', '[]'::jsonb, 'partes', '[]'::jsonb);
      base := coalesce(e.relatorio, padrao);
      base := jsonb_set(base, '{avisos}',
        coalesce((select jsonb_agg(x) from jsonb_array_elements(coalesce(base -> 'avisos', '[]'::jsonb)) x
                   where (x #>> '{}') not like 'A junção automática falhou%'), '[]'::jsonb)
        || jsonb_build_array('A junção automática falhou (' || left(sqlerrm, 200) || '). Use "Juntar agora" para tentar de novo.'));
      update public.rv_equipe_vistoria set relatorio = base, atualizado_em = now() where vistoria_id = new.vistoria_id;
    end;
  end if;
  return null;
end $$;

create or replace trigger rv_equipe_partes_juntar after insert or update on public.app_vistorias_partes
  for each row execute function public.rv_equipe_partes_apos();

revoke execute on function public.rv_equipe_juntar_interno(uuid), public.rv_equipe_partes_apos() from public, anon, authenticated;
