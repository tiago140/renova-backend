-- Importar vistoria feita na Facilita Vistoria (Tiago, 21/12/2026: "Transforme em botão").
-- Fila própria e permanente da Edge Function `importar-vistoria-facilita`. A tela do painel manda o JSON da
-- Facilita e a vistoria de destino; a função converte, guarda aqui o que vai entrar e baixa as fotos em lotes.
-- Se cair no meio, "continuar" segue de onde parou, sem duplicar.
--
-- SÓ ADITIVO: duas tabelas novas e cinco funções novas. Não altera, não apaga e não renomeia nada que já existe.
-- As tabelas provisórias de 21/12 (rv_import_facilita, rv_import_controle, rv_import_snap, rv_import_meta3) não são
-- usadas nem tocadas por este script.
--
-- Acesso: anon e authenticated não leem nem gravam as tabelas (RLS ligado, sem política). Quem grava é a função,
-- com a chave de serviço. O gestor lê o andamento por rv_importacao_progresso().
--
-- Regras gravadas no banco (valem mesmo que a função erre):
--   - só importa em vistoria VAZIA: 0 ambientes, 0 itens, 0 fotos no snapshot e 0 linhas em app_fotos;
--   - a gravação final é uma transação só: app_fotos, snapshot, total de fotos e status; ou entra tudo, ou nada;
--   - nada é sobrescrito: medidor que já existe na vistoria fica como está; foto que já existe não é trocada;
--   - não libera a vistoria, não gera PDF e não cria link. O status vira 'finalizadaAguardandoEnvio', o mesmo de
--     quando o app termina de enviar; a revisão nasce pelo gatilho que já existe (rv_app_vistorias_revisao).
--   - ATENÇÃO: este script não cria aviso nenhum, mas também não desliga os gatilhos que já existem em app_vistorias
--     para a troca de status: rv_avisos_vistoria (aviso "Vistoria enviada" no portal da equipe e e-mail na fila para
--     os masters) e rv_eventos_vistoria (evento `vistoria.finalizada` para parceiro integrado que escuta a
--     imobiliária). Eles disparam como em qualquer vistoria que chega do app.

create table if not exists public.rv_importacoes (
  id            uuid primary key default gen_random_uuid(),
  vistoria_id   uuid not null,
  origem        text not null default 'facilita' check (origem in ('facilita')),
  id_origem     text not null,
  situacao      text not null default 'baixando' check (situacao in ('baixando', 'concluida', 'cancelada')),
  -- o que vai entrar: {inicio, fim, ambientes, itens, medidores}; as fotos ficam em rv_importacao_fotos
  dados         jsonb not null,
  -- o que a conversão achou (contagens, avisos, fotos que ficaram de fora)
  resumo        jsonb not null default '{}'::jsonb,
  -- lida de volta do banco depois de gravar
  conferencia   jsonb,
  criado_por    text not null,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  concluida_em  timestamptz
);
comment on table public.rv_importacoes is 'Importações de vistoria vindas de outro sistema (Facilita). Uma em andamento ou concluída por vistoria.';

-- uma importação viva por vistoria (a cancelada não conta)
create unique index if not exists rv_importacoes_vistoria_uq
  on public.rv_importacoes (vistoria_id) where situacao <> 'cancelada';

create table if not exists public.rv_importacao_fotos (
  importacao_id uuid not null references public.rv_importacoes (id),
  foto_id       uuid not null,
  id_origem     text not null,
  url           text not null,
  destino       text not null,
  item_id       text not null,
  ambiente      text not null default '',
  item          text not null default '',
  capturada_em  timestamptz,
  situacao      text not null default 'pendente' check (situacao in ('pendente', 'baixando', 'pronto', 'erro')),
  tentativas    integer not null default 0,
  erro          text,
  bytes         bigint,
  sha256        text,
  em            timestamptz,
  primary key (importacao_id, foto_id)
);
comment on table public.rv_importacao_fotos is 'Fila das fotos de cada importação: de onde baixar, onde gravar no bucket vistorias e como ficou.';
create index if not exists rv_importacao_fotos_fila on public.rv_importacao_fotos (importacao_id, situacao);

alter table public.rv_importacoes enable row level security;
alter table public.rv_importacao_fotos enable row level security;
revoke all on public.rv_importacoes from public, anon, authenticated;
revoke all on public.rv_importacao_fotos from public, anon, authenticated;
grant select, insert, update on public.rv_importacoes to service_role;
grant select, insert, update on public.rv_importacao_fotos to service_role;

-- ---------------------------------------------------------------------------------------------------------------
-- Por que a vistoria não pode receber importação (ou null se está vazia).
create or replace function public.rv_importacao_recusa(p_vistoria uuid)
returns text
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  v_snap jsonb;
  v_amb integer; v_itens integer; v_fotos integer; v_enviadas integer;
  n text;
begin
  select a.snapshot into v_snap from public.app_vistorias a where a.id = p_vistoria;
  if not found then
    return 'Vistoria não encontrada.';
  end if;
  if v_snap is null or jsonb_typeof(v_snap -> 'vistoria') is distinct from 'object' then
    return 'Esta vistoria ainda não tem os dados básicos no servidor (o app precisa ter aberto a vistoria).';
  end if;
  v_amb := case when jsonb_typeof(v_snap -> 'ambientes') = 'array' then jsonb_array_length(v_snap -> 'ambientes') else 0 end;
  v_itens := case when jsonb_typeof(v_snap -> 'itens') = 'array' then jsonb_array_length(v_snap -> 'itens') else 0 end;
  v_fotos := case when jsonb_typeof(v_snap -> 'fotos') = 'array' then jsonb_array_length(v_snap -> 'fotos') else 0 end;
  select count(*) into v_enviadas from public.app_fotos f where f.vistoria_id = p_vistoria;
  if v_amb + v_itens + v_fotos + v_enviadas = 0 then
    return null;
  end if;
  n := concat_ws(', ',
    case when v_amb > 0 then v_amb || ' ambiente(s)' end,
    case when v_itens > 0 then v_itens || ' item(ns)' end,
    case when greatest(v_fotos, v_enviadas) > 0 then greatest(v_fotos, v_enviadas) || ' foto(s)' end);
  return 'Esta vistoria já tem conteúdo (' || n || '). A importação só entra em vistoria vazia e nunca sobrescreve.';
end $$;

-- ---------------------------------------------------------------------------------------------------------------
-- Abre a importação e monta a fila. Chamar de novo com a mesma origem devolve a que já está aberta (retomada).
create or replace function public.rv_importacao_criar(
  p_vistoria uuid, p_id_origem text, p_por text, p_dados jsonb, p_resumo jsonb, p_fotos jsonb)
returns uuid
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_id uuid;
  i public.rv_importacoes;
  v_recusa text;
begin
  -- uma importação por vez na mesma vistoria
  perform 1 from public.app_vistorias a where a.id = p_vistoria for update;
  if not found then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0001';
  end if;
  select * into i from public.rv_importacoes x where x.vistoria_id = p_vistoria and x.situacao <> 'cancelada';
  if found then
    if i.situacao = 'concluida' then
      raise exception 'Esta vistoria já recebeu uma importação.' using errcode = 'P0001';
    end if;
    if i.id_origem is distinct from p_id_origem then
      raise exception 'Já existe uma importação em andamento nesta vistoria, de outra vistoria da Facilita.' using errcode = 'P0001';
    end if;
    return i.id;
  end if;
  v_recusa := public.rv_importacao_recusa(p_vistoria);
  if v_recusa is not null then
    raise exception '%', v_recusa using errcode = 'P0001';
  end if;
  if coalesce(btrim(p_id_origem), '') = '' or coalesce(btrim(p_por), '') = '' then
    raise exception 'Importação sem origem ou sem responsável.' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_dados -> 'ambientes') is distinct from 'array' or jsonb_array_length(p_dados -> 'ambientes') = 0 then
    raise exception 'Importação sem ambientes.' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_fotos) is distinct from 'array' then
    raise exception 'Lista de fotos inválida.' using errcode = 'P0001';
  end if;

  insert into public.rv_importacoes (vistoria_id, id_origem, dados, resumo, criado_por)
  values (p_vistoria, btrim(p_id_origem), p_dados, coalesce(p_resumo, '{}'::jsonb), lower(btrim(p_por)))
  returning id into v_id;

  insert into public.rv_importacao_fotos (importacao_id, foto_id, id_origem, url, destino, item_id, ambiente, item, capturada_em)
  select v_id, (f ->> 'id')::uuid, f ->> 'id_origem', f ->> 'url',
         p_vistoria::text || '/' || (f ->> 'id') || '.jpg',   -- o caminho é sempre dentro da pasta da vistoria
         f ->> 'item_id', coalesce(f ->> 'ambiente', ''), coalesce(f ->> 'item', ''),
         (f ->> 'capturada_em')::timestamptz
    from jsonb_array_elements(p_fotos) f;
  return v_id;
end $$;

-- ---------------------------------------------------------------------------------------------------------------
-- Entrega o próximo lote de fotos por baixar. Duas chamadas ao mesmo tempo nunca recebem a mesma foto; a que ficou
-- "baixando" há mais de 3 minutos (chamada que caiu) volta para a fila.
create or replace function public.rv_importacao_pegar_lote(p_importacao uuid, p_quantidade integer)
returns table (foto_id uuid, url text, destino text, tentativas integer)
language plpgsql
security definer
set search_path to ''
as $$
begin
  return query
  update public.rv_importacao_fotos f
     set situacao = 'baixando', tentativas = f.tentativas + 1, em = now()
   where f.importacao_id = p_importacao
     and f.foto_id in (
       select x.foto_id from public.rv_importacao_fotos x
        where x.importacao_id = p_importacao
          and (x.situacao = 'pendente' or (x.situacao = 'baixando' and x.em < now() - interval '3 minutes'))
        order by x.capturada_em nulls first, x.foto_id
        limit greatest(1, least(coalesce(p_quantidade, 1), 50))
        for update skip locked)
  returning f.foto_id, f.url, f.destino, f.tentativas;
end $$;

-- ---------------------------------------------------------------------------------------------------------------
-- Grava a vistoria, numa transação só, e devolve a conferência lida de volta. Só roda com todas as fotos prontas.
create or replace function public.rv_importacao_finalizar(p_importacao uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  i public.rv_importacoes;
  v public.app_vistorias;
  v_recusa text;
  v_email text;
  v_fotos jsonb;
  v_medidores jsonb;
  v_snap jsonb;
  v_total integer;
  v_fim text;
  v_conf jsonb;
begin
  select * into i from public.rv_importacoes x where x.id = p_importacao for update;
  if not found then
    raise exception 'Importação não encontrada.' using errcode = 'P0001';
  end if;
  if i.situacao = 'concluida' then
    return i.conferencia;
  end if;
  if i.situacao <> 'baixando' then
    raise exception 'Esta importação foi cancelada.' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.rv_importacao_fotos f where f.importacao_id = i.id and f.situacao <> 'pronto') then
    raise exception 'Ainda há fotos por baixar: a vistoria só é gravada com todas as fotos no servidor.' using errcode = 'P0001';
  end if;

  select * into v from public.app_vistorias a where a.id = i.vistoria_id for update;
  if not found then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0001';
  end if;
  v_recusa := public.rv_importacao_recusa(i.vistoria_id);
  if v_recusa is not null then
    raise exception '%', v_recusa using errcode = 'P0001';
  end if;

  -- as fotos são do vistoriador do agendamento; sem agendamento, de quem é a vistoria no app
  select nullif(lower(btrim(g.vist_email)), '') into v_email from public.portal_agenda g where g.id = v.agenda_id;
  v_email := coalesce(v_email, nullif(lower(btrim(v.vistoriador_email)), ''));
  if v_email is null then
    raise exception 'A vistoria não tem vistoriador definido.' using errcode = 'P0001';
  end if;

  select count(*) into v_total from public.rv_importacao_fotos f where f.importacao_id = i.id;

  -- 1) app_fotos (o gatilho rv_app_fotos_conferir confere cada arquivo no Storage: existe, não está vazio, tamanho igual)
  insert into public.app_fotos (id, vistoria_id, item_id, storage_path, sha256, bytes, midia,
                                capturada_em, confirmada, confirmada_em, vistoriador_email, origem)
  select f.foto_id, i.vistoria_id, f.item_id, f.destino, f.sha256, f.bytes, 'foto',
         f.capturada_em, true, coalesce(f.capturada_em, now()), v_email, 'galeria'
    from public.rv_importacao_fotos f
   where f.importacao_id = i.id
  on conflict (id) do nothing;

  -- 2) snapshot: o bloco "vistoria" que já está no servidor fica como está (agenda, tipo, código RV); só status e fim mudam
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', f.foto_id, 'vistoria_id', i.vistoria_id, 'item_id', f.item_id,
           'ambiente', f.ambiente, 'item', f.item, 'midia', 'foto', 'oculta', 0, 'origem', 'galeria', 'lente', '',
           'marcacao', null, 'nitidez', null, 'sha256', f.sha256, 'bytes', f.bytes,
           'capturada_em', to_char(f.capturada_em at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS".000Z"'),
           'storage_path', f.destino)
           order by f.capturada_em nulls first, f.foto_id), '[]'::jsonb)
    into v_fotos
    from public.rv_importacao_fotos f where f.importacao_id = i.id;

  -- medidor que a vistoria já tem não é trocado: só entram os tipos que faltam
  select coalesce(case when jsonb_typeof(v.snapshot -> 'medidores') = 'array' then v.snapshot -> 'medidores' end, '[]'::jsonb)
         || coalesce((select jsonb_agg(m order by ord)
                        from jsonb_array_elements(coalesce(i.dados -> 'medidores', '[]'::jsonb)) with ordinality as t(m, ord)
                       where not exists (
                         select 1 from jsonb_array_elements(
                                  case when jsonb_typeof(v.snapshot -> 'medidores') = 'array' then v.snapshot -> 'medidores' else '[]'::jsonb end) e
                          where e ->> 'tipo' = m ->> 'tipo')), '[]'::jsonb)
    into v_medidores;

  v_fim := coalesce(i.dados ->> 'fim', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS".000Z"'));
  v_snap := v.snapshot
    || jsonb_build_object(
         'versao', coalesce(v.snapshot -> 'versao', '1'::jsonb),
         'vistoria', (v.snapshot -> 'vistoria') || jsonb_build_object('status', 'finalizadaAguardandoEnvio', 'fim', v_fim),
         'ambientes', i.dados -> 'ambientes',
         'itens', i.dados -> 'itens',
         'medidores', v_medidores,
         'fotos', v_fotos);

  update public.app_vistorias a
     set snapshot = v_snap, total_fotos = v_total, fotos_confirmadas = v_total,
         status = 'finalizadaAguardandoEnvio', atualizado_em = now()
   where a.id = i.vistoria_id;

  -- 3) conferência: lê de volta o que ficou gravado
  select jsonb_build_object(
           'vistoria_id', a.id,
           'status', a.status,
           'ambientes', jsonb_array_length(a.snapshot -> 'ambientes'),
           'itens', jsonb_array_length(a.snapshot -> 'itens'),
           'itens_sem_descricao', (select count(*) from jsonb_array_elements(a.snapshot -> 'itens') e where btrim(coalesce(e ->> 'descricao', '')) = ''),
           'medidores', jsonb_array_length(a.snapshot -> 'medidores'),
           'fotos_no_snapshot', jsonb_array_length(a.snapshot -> 'fotos'),
           'fotos_confirmadas', (select count(*) from public.app_fotos f where f.vistoria_id = a.id and f.confirmada),
           'fotos_no_storage', (select count(*) from storage.objects o
                                 where o.bucket_id = 'vistorias'
                                   and o.name in (select f.storage_path from public.app_fotos f where f.vistoria_id = a.id)),
           'fotos_esperadas', v_total,
           'total_fotos', a.total_fotos,
           'revisao', (select r.situacao from public.rv_revisoes r where r.vistoria_id = a.id),
           'codigo_rv', (select r.codigo_rv from public.rv_revisoes r where r.vistoria_id = a.id),
           'conferido_em', now())
    into v_conf
    from public.app_vistorias a where a.id = i.vistoria_id;

  if (v_conf ->> 'ambientes')::int <> jsonb_array_length(i.dados -> 'ambientes')
     or (v_conf ->> 'itens')::int <> jsonb_array_length(i.dados -> 'itens')
     or (v_conf ->> 'fotos_no_snapshot')::int <> v_total
     or (v_conf ->> 'fotos_confirmadas')::int <> v_total
     or (v_conf ->> 'fotos_no_storage')::int <> v_total then
    -- desfaz tudo o que esta função gravou (a exceção desfaz a transação)
    raise exception 'A conferência não bateu (%). Nada foi gravado.', v_conf::text using errcode = 'P0001';
  end if;

  update public.rv_importacoes x
     set situacao = 'concluida', conferencia = v_conf, concluida_em = now(), atualizado_em = now()
   where x.id = i.id;
  return v_conf;
end $$;

-- ---------------------------------------------------------------------------------------------------------------
-- Andamento da importação de uma vistoria, para a tela do painel. Só gestor.
create or replace function public.rv_importacao_progresso(p_vistoria uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  i public.rv_importacoes;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova vê a importação.' using errcode = '42501';
  end if;
  select * into i from public.rv_importacoes x
   where x.vistoria_id = p_vistoria and x.situacao <> 'cancelada';
  if not found then
    return null;
  end if;
  return jsonb_build_object(
    'importacao_id', i.id,
    'situacao', i.situacao,
    'origem', i.origem,
    'criado_por', i.criado_por,
    'criado_em', i.criado_em,
    'concluida_em', i.concluida_em,
    'resumo', i.resumo,
    'conferencia', i.conferencia,
    'total', (select count(*) from public.rv_importacao_fotos f where f.importacao_id = i.id),
    'prontas', (select count(*) from public.rv_importacao_fotos f where f.importacao_id = i.id and f.situacao = 'pronto'),
    'com_erro', (select count(*) from public.rv_importacao_fotos f where f.importacao_id = i.id and f.situacao = 'erro'),
    'erros', (select coalesce(jsonb_agg(jsonb_build_object('foto', f.ambiente || ' / ' || f.item, 'erro', f.erro) order by f.capturada_em), '[]'::jsonb)
                from (select * from public.rv_importacao_fotos y where y.importacao_id = i.id and y.situacao = 'erro' limit 20) f));
end $$;

revoke all on function public.rv_importacao_recusa(uuid) from public, anon, authenticated;
revoke all on function public.rv_importacao_criar(uuid, text, text, jsonb, jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.rv_importacao_pegar_lote(uuid, integer) from public, anon, authenticated;
revoke all on function public.rv_importacao_finalizar(uuid) from public, anon, authenticated;
revoke all on function public.rv_importacao_progresso(uuid) from public, anon;
grant execute on function public.rv_importacao_recusa(uuid) to service_role;
grant execute on function public.rv_importacao_criar(uuid, text, text, jsonb, jsonb, jsonb) to service_role;
grant execute on function public.rv_importacao_pegar_lote(uuid, integer) to service_role;
grant execute on function public.rv_importacao_finalizar(uuid) to service_role;
grant execute on function public.rv_importacao_progresso(uuid) to authenticated, service_role;
