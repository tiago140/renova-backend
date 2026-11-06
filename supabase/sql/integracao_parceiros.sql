-- Integração com parceiros (Guess é o primeiro) — Tiago 06/11/2026. Pode rodar mais de uma vez.
-- Documentação completa: docs/INTEGRACAO_PARCEIROS.md
--
-- PARTE A · Entrada (parceiro → Renova): vistorias de outros sistemas (Guess etc.) entram como entradas no
--           servidor, com TODAS as fotos originais, e o app usa na saída como se fossem da Renova.
-- PARTE B · Saída (Renova → parceiro): avisos automáticos (webhooks assinados) quando algo acontece
--           (agendamento criado/alterado/cancelado, vistoria finalizada, laudo liberado).
-- PARTE C · API de dados para terceiros: chave por parceiro, presa às imobiliárias permitidas.
--
-- Sem as credenciais do parceiro nada roda: as rotinas só disparam quando existe fila e o segredo no Vault.
-- ANTES de rodar: criar no Vault o segredo 'parceiros_ponte_segredo' (um valor aleatório longo; o MESMO valor
-- vai na variável PONTE_SEGREDO da função integracao-parceiros). Ver docs/INTEGRACAO_PARCEIROS.md, passo 2.

-- ============================================================================ cadastro de parceiros
create table if not exists public.rv_parceiros (
  id          text primary key check (id ~ '^[a-z][a-z0-9_]{1,30}$'),   -- 'guess'
  nome        text not null,
  ativo       boolean not null default false,       -- entrada (importar vistorias) ligada?
  envia_avisos boolean not null default false,      -- saída (webhooks) ligada?
  obs         text,
  criado_em   timestamptz not null default now()
);
alter table public.rv_parceiros enable row level security;
insert into public.rv_parceiros (id, nome) values ('guess', 'Guess Tecnologia') on conflict (id) do nothing;

-- imobiliária no parceiro → imobiliária na Renova (portal_imobiliarias.id)
create table if not exists public.rv_ext_imobiliarias (
  parceiro  text not null references public.rv_parceiros (id) on delete cascade,
  imob_ext  text not null,
  imob_id   text not null,
  nome_ext  text,
  criado_em timestamptz not null default now(),
  primary key (parceiro, imob_ext)
);
alter table public.rv_ext_imobiliarias enable row level security;

-- ============================================================================ PARTE A · entrada
-- 1) Avisos recebidos do parceiro: o mesmo id_evento nunca é processado duas vezes
create table if not exists public.rv_ext_eventos (
  parceiro     text not null references public.rv_parceiros (id) on delete cascade,
  id_evento    text not null,
  evento       text not null,
  vistoria_ext text not null,
  versao       integer,
  recebido_em  timestamptz not null default now(),
  corpo        jsonb not null,
  primary key (parceiro, id_evento)
);
alter table public.rv_ext_eventos enable row level security;

-- 2) Fila e mapa: vistoria do parceiro → vistoria da Renova (app_vistorias.id)
create table if not exists public.rv_ext_vistorias (
  parceiro        text not null references public.rv_parceiros (id) on delete cascade,
  vistoria_ext    text not null,
  vistoria_id     uuid not null unique,
  imobiliaria_ext text,
  codigo_imovel   text,
  tipo            text,
  versao_ext      integer,
  situacao        text not null default 'pendente' check (situacao in ('pendente', 'processando', 'importada', 'erro', 'ignorada')),
  tentativas      integer not null default 0,
  proxima_em      timestamptz not null default now(),
  pego_em         timestamptz,
  importada_em    timestamptz,
  total_fotos     integer,
  fotos_ok        integer,
  erro            text,
  atualizado_em   timestamptz not null default now(),
  primary key (parceiro, vistoria_ext)
);
create index if not exists rv_ext_vistorias_fila on public.rv_ext_vistorias (situacao, proxima_em);
create index if not exists rv_ext_vistorias_imovel on public.rv_ext_vistorias (parceiro, imobiliaria_ext, codigo_imovel);
alter table public.rv_ext_vistorias enable row level security;

-- 3) Fotos copiadas: foto do parceiro → objeto no bucket 'vistorias'
create table if not exists public.rv_ext_fotos (
  parceiro     text not null,
  vistoria_ext text not null,
  foto_ext     text not null,
  foto_id      uuid not null,
  storage_path text not null,
  sha256       text not null,
  bytes        bigint not null,
  copiada_em   timestamptz not null default now(),
  primary key (parceiro, vistoria_ext, foto_ext),
  foreign key (parceiro, vistoria_ext) references public.rv_ext_vistorias (parceiro, vistoria_ext) on delete cascade
);
alter table public.rv_ext_fotos enable row level security;

-- 4) Carga do histórico (uma janela de datas por linha; a paginação continua de onde parou)
create table if not exists public.rv_ext_carga (
  id            bigserial primary key,
  parceiro      text not null references public.rv_parceiros (id) on delete cascade,
  de            date not null,
  ate           date not null,
  cursor_ext    text,
  enfileiradas  integer not null default 0,
  concluida     boolean not null default false,
  atualizado_em timestamptz not null default now(),
  unique (parceiro, de, ate)
);
alter table public.rv_ext_carga enable row level security;

-- 5) Pega um lote da fila com trava (duas execuções ao mesmo tempo nunca pegam a mesma vistoria)
create or replace function public.rv_ext_pegar_lote(p_limite integer default 3)
 returns setof public.rv_ext_vistorias
 language sql
 security definer
 set search_path to ''
as $function$
  update public.rv_ext_vistorias g
     set situacao = 'processando', pego_em = now(), tentativas = g.tentativas + 1, atualizado_em = now()
   where (g.parceiro, g.vistoria_ext) in (
     select x.parceiro, x.vistoria_ext from public.rv_ext_vistorias x
       join public.rv_parceiros p on p.id = x.parceiro and p.ativo
      where (x.situacao = 'pendente' and x.proxima_em <= now())
         or (x.situacao = 'processando' and x.pego_em < now() - interval '15 minutes')
      order by x.proxima_em
      limit greatest(1, least(p_limite, 20))
      for update of x skip locked)
  returning g.*
$function$;

-- ============================================================================ PARTE B · saída (webhooks)
-- 6) Destinos: URL do parceiro que recebe os avisos. O segredo da assinatura fica no Vault (nunca na tabela).
create table if not exists public.rv_webhooks (
  id          uuid primary key default gen_random_uuid(),
  parceiro    text not null references public.rv_parceiros (id) on delete cascade,
  url         text not null check (url ~ '^https://[^\s/$.?#].[^\s]*$'),
  eventos     text[] not null,                       -- ver rv_eventos_validos()
  imob_ids    text[],                                -- null = todas as imobiliárias do parceiro (rv_ext_imobiliarias)
  segredo_id  uuid,                                  -- vault.secrets.id
  ativo       boolean not null default true,
  falhas_seguidas integer not null default 0,
  criado_em   timestamptz not null default now(),
  criado_por  text
);
alter table public.rv_webhooks enable row level security;

create or replace function public.rv_eventos_validos()
 returns text[] language sql immutable set search_path to '' as $function$
  select array['agendamento.criado', 'agendamento.alterado', 'agendamento.cancelado',
               'vistoria.finalizada', 'laudo.liberado']::text[]
$function$;

-- 7) Caixa de saída (outbox): um evento por acontecimento; entregas = evento × destino
create table if not exists public.rv_eventos_saida (
  id          uuid primary key default gen_random_uuid(),
  evento      text not null,
  imob_id     text,
  agenda_id   text,
  vistoria_id uuid,
  dados       jsonb not null default '{}'::jsonb,
  ocorrido_em timestamptz not null default now()
);
create index if not exists rv_eventos_saida_em on public.rv_eventos_saida (ocorrido_em desc);
alter table public.rv_eventos_saida enable row level security;

create table if not exists public.rv_webhook_entregas (
  id          bigserial primary key,
  evento_id   uuid not null references public.rv_eventos_saida (id) on delete cascade,
  webhook_id  uuid not null references public.rv_webhooks (id) on delete cascade,
  situacao    text not null default 'pendente' check (situacao in ('pendente', 'enviando', 'entregue', 'falhou')),
  tentativas  integer not null default 0,
  proxima_em  timestamptz not null default now(),
  pego_em     timestamptz,
  ultimo_status integer,
  ultimo_erro text,
  entregue_em timestamptz,
  unique (evento_id, webhook_id)
);
create index if not exists rv_webhook_entregas_fila on public.rv_webhook_entregas (situacao, proxima_em);
alter table public.rv_webhook_entregas enable row level security;

-- 8) Registrar um evento e criar as entregas para os destinos interessados
create or replace function public.rv_evento_emitir(p_evento text, p_imob text, p_agenda text, p_vistoria uuid, p_dados jsonb)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_id uuid; v_ev text := p_evento; c record;
begin
  -- "Salvar agenda do dia" no portal apaga o dia e grava de novo (com os mesmos ids). Para o parceiro não receber
  -- cancelado + criado à toa: o cancelamento espera 3 minutos; se o agendamento voltar nesse tempo, o cancelamento
  -- é anulado e só vai "alterado" (se algo mudou) ou nada (se ficou igual).
  if v_ev = 'agendamento.criado' and p_agenda is not null then
    select s.id, s.dados into c from public.rv_eventos_saida s
     where s.agenda_id = p_agenda and s.evento = 'agendamento.cancelado'
       and exists (select 1 from public.rv_webhook_entregas e where e.evento_id = s.id and e.situacao = 'pendente')
     order by s.ocorrido_em desc limit 1;
    if c.id is not null then
      delete from public.rv_eventos_saida where id = c.id;
      if c.dados = coalesce(p_dados, '{}'::jsonb) then return; end if;
      v_ev := 'agendamento.alterado';
    end if;
  end if;
  if not exists (select 1 from public.rv_webhooks w join public.rv_parceiros p on p.id = w.parceiro and p.envia_avisos
                  where w.ativo and v_ev = any (w.eventos)) then
    return; -- ninguém escuta: nem grava
  end if;
  insert into public.rv_eventos_saida (evento, imob_id, agenda_id, vistoria_id, dados)
  values (v_ev, p_imob, p_agenda, p_vistoria, coalesce(p_dados, '{}'::jsonb)) returning id into v_id;
  insert into public.rv_webhook_entregas (evento_id, webhook_id, proxima_em)
  select v_id, w.id, now() + case when v_ev = 'agendamento.cancelado' then interval '3 minutes' else interval '0' end
    from public.rv_webhooks w join public.rv_parceiros p on p.id = w.parceiro and p.envia_avisos
   where w.ativo and v_ev = any (w.eventos)
     and p_imob is not null
     and (case when w.imob_ids is not null then p_imob = any (w.imob_ids)
               else exists (select 1 from public.rv_ext_imobiliarias e where e.parceiro = w.parceiro and e.imob_id = p_imob) end)
  on conflict do nothing;
exception when others then
  raise warning 'rv_evento_emitir: %', sqlerrm; -- aviso nunca pode quebrar a operação de origem
end $function$;

-- 9) Gatilhos que emitem os eventos
create or replace function public.rv_eventos_agenda_tg()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare r public.portal_agenda; v_imob text; v_ev text;
begin
  r := coalesce(new, old);
  v_imob := coalesce(r.imob_id, public.rv_imob_por_nome(r.empresa));
  if tg_op = 'INSERT' then v_ev := 'agendamento.criado';
  elsif tg_op = 'DELETE' then v_ev := 'agendamento.cancelado';
  elsif (new.dia, new.inicio, new.tipo, new.imovel, new.vist_email, new.empresa, new.m2, new.mobiliado)
        is distinct from (old.dia, old.inicio, old.tipo, old.imovel, old.vist_email, old.empresa, old.m2, old.mobiliado) then
    v_ev := 'agendamento.alterado';
  else return null; end if;
  perform public.rv_evento_emitir(v_ev, v_imob, r.id, null, jsonb_build_object(
    'agendamento_id', r.id, 'dia', r.dia, 'inicio', r.inicio, 'tipo', r.tipo, 'imovel', r.imovel, 'bairro', r.bairro,
    'cidade', r.cidade, 'imobiliaria', r.empresa, 'codigo_rv', r.codigo_rv, 'id_externo', r.origem_id,
    'tem_vistoriador', r.vist_email is not null));
  return null;
end $function$;
drop trigger if exists rv_eventos_agenda on public.portal_agenda;
create trigger rv_eventos_agenda after insert or update or delete on public.portal_agenda
  for each row execute function public.rv_eventos_agenda_tg();

create or replace function public.rv_eventos_vistoria_tg()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare a public.portal_agenda;
begin
  if new.status not in ('finalizadaAguardandoEnvio', 'enviada') then return null; end if;
  if tg_op = 'UPDATE' and old.status in ('finalizadaAguardandoEnvio', 'enviada') then return null; end if;
  select * into a from public.portal_agenda g where g.id = new.agenda_id;
  perform public.rv_evento_emitir('vistoria.finalizada', coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)),
    new.agenda_id, new.id, jsonb_build_object('vistoria_id', new.id, 'agendamento_id', new.agenda_id, 'tipo', new.tipo,
      'imovel', new.endereco, 'codigo_rv', a.codigo_rv, 'id_externo', a.origem_id, 'total_fotos', new.total_fotos));
  return null;
end $function$;
drop trigger if exists rv_eventos_vistoria on public.app_vistorias;
create trigger rv_eventos_vistoria after insert or update of status on public.app_vistorias
  for each row execute function public.rv_eventos_vistoria_tg();

create or replace function public.rv_eventos_revisao_tg()
 returns trigger language plpgsql security definer set search_path to '' as $function$
declare v public.app_vistorias; a public.portal_agenda;
begin
  if new.situacao <> 'liberada' or (tg_op = 'UPDATE' and old.situacao = 'liberada') then return null; end if;
  select * into v from public.app_vistorias x where x.id = new.vistoria_id;
  select * into a from public.portal_agenda g where g.id = v.agenda_id;
  perform public.rv_evento_emitir('laudo.liberado', coalesce(new.imob_id, a.imob_id, public.rv_imob_por_nome(a.empresa)),
    v.agenda_id, new.vistoria_id, jsonb_build_object('vistoria_id', new.vistoria_id, 'agendamento_id', v.agenda_id,
      'tipo', v.tipo, 'imovel', v.endereco, 'codigo_rv', new.codigo_rv, 'id_externo', a.origem_id, 'liberada_em', new.liberada_em));
  return null;
end $function$;
drop trigger if exists rv_eventos_revisao on public.rv_revisoes;
create trigger rv_eventos_revisao after insert or update of situacao on public.rv_revisoes
  for each row execute function public.rv_eventos_revisao_tg();

-- 10) Pega entregas pendentes com trava
create or replace function public.rv_webhook_pegar_lote(p_limite integer default 50)
 returns table (entrega_id bigint, tentativas integer, url text, segredo_id uuid, webhook_id uuid, parceiro text,
                evento_id uuid, evento text, imob_id text, dados jsonb, ocorrido_em timestamptz)
 language sql security definer set search_path to '' as $function$
  with pegas as (
    update public.rv_webhook_entregas e set situacao = 'enviando', pego_em = now(), tentativas = e.tentativas + 1
     where e.id in (select x.id from public.rv_webhook_entregas x
                     where (x.situacao = 'pendente' and x.proxima_em <= now())
                        or (x.situacao = 'enviando' and x.pego_em < now() - interval '5 minutes')
                     order by x.proxima_em limit greatest(1, least(p_limite, 200)) for update skip locked)
    returning e.*)
  select p.id, p.tentativas, w.url, w.segredo_id, w.id, w.parceiro, s.id, s.evento, s.imob_id, s.dados, s.ocorrido_em
    from pegas p join public.rv_webhooks w on w.id = p.webhook_id join public.rv_eventos_saida s on s.id = p.evento_id
$function$;

-- 11) Segredo da assinatura (só o servidor lê)
create or replace function public.rv_webhook_segredo(p_segredo uuid)
 returns text language sql stable security definer set search_path to '' as $function$
  select decrypted_secret from vault.decrypted_secrets where id = p_segredo
$function$;

-- 12) Cadastrar destino (gestor). Devolve o segredo UMA vez: passe ao parceiro para conferir a assinatura.
create or replace function public.rv_criar_webhook(p_parceiro text, p_url text, p_eventos text[], p_imob_ids text[] default null)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare v_seg text := 'whsec_' || translate(encode(extensions.gen_random_bytes(30), 'base64'), '+/', '-_'); v_sid uuid; v_id uuid;
begin
  if auth.jwt() is not null and coalesce(auth.jwt() ->> 'role', '') <> 'service_role' then perform public.rv_exigir_gestor(); end if;
  if not exists (select 1 from public.rv_parceiros where id = p_parceiro) then raise exception 'Parceiro % não cadastrado.', p_parceiro; end if;
  if p_url !~ '^https://' then raise exception 'A URL precisa ser https://'; end if;
  if cardinality(p_eventos) = 0 or not (p_eventos <@ public.rv_eventos_validos()) then
    raise exception 'Eventos válidos: %', array_to_string(public.rv_eventos_validos(), ', ');
  end if;
  v_id := gen_random_uuid();
  v_sid := vault.create_secret(v_seg, 'webhook_' || v_id::text, 'Assinatura dos avisos para ' || p_parceiro);
  insert into public.rv_webhooks (id, parceiro, url, eventos, imob_ids, segredo_id, criado_por)
  values (v_id, p_parceiro, p_url, p_eventos, p_imob_ids, v_sid, nullif(public.app_meu_email(), ''));
  return jsonb_build_object('id', v_id, 'url', p_url, 'eventos', to_jsonb(p_eventos), 'segredo', v_seg);
end $function$;

-- ============================================================================ disparo pelo cron
-- Mesmo padrão de rv_geo_disparar: só chama a função quando há trabalho.
create or replace function public.rv_parceiros_disparar()
 returns void language plpgsql security definer set search_path to '' as $function$
declare s text; v_entrada boolean; v_saida boolean;
begin
  v_entrada := exists (select 1 from public.rv_ext_vistorias x join public.rv_parceiros p on p.id = x.parceiro and p.ativo
                        where (x.situacao = 'pendente' and x.proxima_em <= now())
                           or (x.situacao = 'processando' and x.pego_em < now() - interval '15 minutes'))
               or exists (select 1 from public.rv_ext_carga c join public.rv_parceiros p on p.id = c.parceiro and p.ativo where not c.concluida);
  v_saida := exists (select 1 from public.rv_webhook_entregas e
                      where (e.situacao = 'pendente' and e.proxima_em <= now())
                         or (e.situacao = 'enviando' and e.pego_em < now() - interval '5 minutes'));
  if not v_entrada and not v_saida then return; end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'parceiros_ponte_segredo';
  if s is null then return; end if;
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/integracao-parceiros/interno',
    body := jsonb_build_object('acao', 'processar', 'entrada', v_entrada, 'saida', v_saida),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-ponte-segredo', s),
    timeout_milliseconds := 150000);
end $function$;

do $$ begin
  if exists (select 1 from cron.job where jobname = 'renova-guess-ponte') then perform cron.unschedule('renova-guess-ponte'); end if;
  if not exists (select 1 from cron.job where jobname = 'renova-parceiros') then
    perform cron.schedule('renova-parceiros', '* * * * *', 'select public.rv_parceiros_disparar()');
  end if;
end $$;

-- ============================================================================ PARTE C · chaves da API de dados
alter table public.rv_api_chaves add column if not exists parceiro text references public.rv_parceiros (id);
alter table public.rv_api_chaves add column if not exists imob_ids text[];     -- imobiliárias que a chave enxerga

-- escopos novos (os da Nova continuam iguais)
create or replace function public.rv_api_escopos()
 returns text[] language sql immutable set search_path to '' as $function$
  select array['descrever', 'corrigir', 'comparar', 'ler-laudo', 'conhecimento',
               'agenda:ler', 'agenda:escrever', 'vistorias:ler', 'fotos:ler', 'laudos:ler', 'webhooks']::text[]
$function$;

-- Chave de dados para um parceiro (gestor). A chave só enxerga as imobiliárias de p_imob_ids
-- (ou, se null, as ligadas ao parceiro em rv_ext_imobiliarias). Devolve a chave UMA vez.
create or replace function public.rv_criar_chave_parceiro(p_nome text, p_parceiro text, p_escopos text[],
                                                          p_imob_ids text[] default null, p_limite_dia integer default 5000)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare v_chave text; v_linha public.rv_api_chaves; v_escopos text[];
begin
  -- Pelo painel/portal: só gestor. Pelo SQL Editor do Supabase (sem login) ou pelo servidor: liberado.
  if auth.jwt() is not null and coalesce(auth.jwt() ->> 'role', '') <> 'service_role' then perform public.rv_exigir_gestor(); end if;
  if not exists (select 1 from public.rv_parceiros where id = p_parceiro) then raise exception 'Parceiro % não cadastrado.', p_parceiro; end if;
  if char_length(btrim(coalesce(p_nome, ''))) not between 1 and 80 then raise exception 'Dê um nome à chave (até 80 caracteres).'; end if;
  if coalesce(p_limite_dia, 0) not between 1 and 100000 then raise exception 'Limite por dia entre 1 e 100.000.'; end if;
  select coalesce(array_agg(distinct e order by e), '{}') into v_escopos from unnest(p_escopos) e where nullif(btrim(e), '') is not null;
  if cardinality(v_escopos) = 0 or not (v_escopos <@ public.rv_api_escopos()) then
    raise exception 'Escopos válidos: %', array_to_string(public.rv_api_escopos(), ', ');
  end if;
  if p_imob_ids is not null and exists (select 1 from unnest(p_imob_ids) i where not exists (select 1 from public.portal_imobiliarias m where m.id = i)) then
    raise exception 'Imobiliária inexistente na lista.';
  end if;
  v_chave := 'nova_' || translate(encode(extensions.gen_random_bytes(30), 'base64'), '+/', '-_');
  insert into public.rv_api_chaves (nome, prefixo, hash, criada_por, limite_dia, escopos, parceiro, imob_ids)
  values (btrim(p_nome), left(v_chave, 8), encode(extensions.digest(v_chave, 'sha256'), 'hex'),
          coalesce(nullif(public.app_meu_email(), ''), 'sql-editor'), p_limite_dia, v_escopos, p_parceiro, p_imob_ids)
  returning * into v_linha;
  return jsonb_build_object('id', v_linha.id, 'nome', v_linha.nome, 'prefixo', v_linha.prefixo, 'chave', v_chave,
    'parceiro', p_parceiro, 'imob_ids', to_jsonb(p_imob_ids), 'escopos', to_jsonb(v_escopos), 'limite_dia', v_linha.limite_dia,
    'aviso', 'Guarde a chave: ela não é mostrada de novo.');
end $function$;

-- Confere a chave e devolve o alcance (parceiro + imobiliárias). Usado só pela função api-integracao.
create or replace function public.rv_api_alcance(p_hash text, p_escopo text)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare a jsonb; c public.rv_api_chaves; v_imobs text[];
begin
  a := public.rv_api_autenticar(p_hash, p_escopo);  -- revogação, escopo e (nas rotas de IA) limites
  if not coalesce((a ->> 'ok')::boolean, false) then return a; end if;
  select * into c from public.rv_api_chaves k where k.id = (a ->> 'chave_id')::uuid;
  if c.parceiro is null then return jsonb_build_object('ok', false, 'codigo', 'chave_sem_parceiro', 'chave_id', c.id); end if;
  v_imobs := coalesce(c.imob_ids, (select array_agg(distinct e.imob_id) from public.rv_ext_imobiliarias e where e.parceiro = c.parceiro), '{}');
  -- limite diário também para as rotas de dados
  if (select count(*) from public.rv_api_uso u where u.chave_id = c.id
        and u.em >= date_trunc('day', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo') >= c.limite_dia then
    return jsonb_build_object('ok', false, 'codigo', 'limite_diario', 'chave_id', c.id, 'limite_dia', c.limite_dia);
  end if;
  return a || jsonb_build_object('parceiro', c.parceiro, 'imob_ids', to_jsonb(v_imobs));
end $function$;

-- Pedido repetido (Idempotency-Key): a mesma chave + o mesmo valor devolve a mesma resposta
create table if not exists public.rv_api_idempotencia (
  chave_id   uuid not null,
  valor      text not null,
  rota       text not null,
  status     integer not null,
  resposta   jsonb not null,
  criado_em  timestamptz not null default now(),
  primary key (chave_id, valor)
);
alter table public.rv_api_idempotencia enable row level security;

-- ============================================================================ acompanhamento (gestor)
create or replace function public.rv_parceiros_situacao()
 returns jsonb language sql stable security definer set search_path to '' as $function$
  select case when not (auth.jwt() is null or coalesce(public.app_eh_gestor(), false)) then null else jsonb_build_object(
    'parceiros', (select coalesce(jsonb_agg(to_jsonb(p) order by p.id), '[]'::jsonb) from public.rv_parceiros p),
    'entrada', (select coalesce(jsonb_object_agg(s.situacao, s.n), '{}'::jsonb)
                  from (select situacao, count(*) n from public.rv_ext_vistorias group by situacao) s),
    'entrada_erros', (select coalesce(jsonb_agg(jsonb_build_object('parceiro', e.parceiro, 'vistoria', e.vistoria_ext, 'erro', e.erro, 'em', e.atualizado_em)), '[]'::jsonb)
                        from (select * from public.rv_ext_vistorias where situacao = 'erro' order by atualizado_em desc limit 20) e),
    'avisos', (select coalesce(jsonb_object_agg(s.situacao, s.n), '{}'::jsonb)
                 from (select situacao, count(*) n from public.rv_webhook_entregas where proxima_em > now() - interval '7 days' group by situacao) s),
    'destinos', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'parceiro', w.parceiro, 'url', w.url, 'eventos', w.eventos,
                   'ativo', w.ativo, 'falhas_seguidas', w.falhas_seguidas)), '[]'::jsonb) from public.rv_webhooks w),
    'carga', (select coalesce(jsonb_agg(jsonb_build_object('parceiro', c.parceiro, 'de', c.de, 'ate', c.ate,
                'enfileiradas', c.enfileiradas, 'concluida', c.concluida) order by c.de), '[]'::jsonb) from public.rv_ext_carga c)) end
$function$;

-- ============================================================================ permissões
-- Tabelas: só o servidor (service_role). Nenhuma política = ninguém mais lê nem grava.
revoke all on public.rv_parceiros, public.rv_ext_imobiliarias, public.rv_ext_eventos, public.rv_ext_vistorias,
  public.rv_ext_fotos, public.rv_ext_carga, public.rv_webhooks, public.rv_eventos_saida, public.rv_webhook_entregas,
  public.rv_api_idempotencia from public, anon, authenticated;
revoke execute on function public.rv_ext_pegar_lote(integer), public.rv_webhook_pegar_lote(integer),
  public.rv_webhook_segredo(uuid), public.rv_parceiros_disparar(), public.rv_api_alcance(text, text),
  public.rv_evento_emitir(text, text, text, uuid, jsonb), public.rv_eventos_agenda_tg(), public.rv_eventos_vistoria_tg(),
  public.rv_eventos_revisao_tg() from public, anon, authenticated;
grant execute on function public.rv_ext_pegar_lote(integer), public.rv_webhook_pegar_lote(integer),
  public.rv_webhook_segredo(uuid), public.rv_api_alcance(text, text), public.rv_criar_webhook(text, text, text[], text[]),
  public.rv_eventos_validos() to service_role;
revoke execute on function public.rv_criar_webhook(text, text, text[], text[]), public.rv_criar_chave_parceiro(text, text, text[], text[], integer),
  public.rv_parceiros_situacao() from public, anon;
grant execute on function public.rv_criar_webhook(text, text, text[], text[]), public.rv_criar_chave_parceiro(text, text, text[], text[], integer),
  public.rv_parceiros_situacao() to authenticated;
