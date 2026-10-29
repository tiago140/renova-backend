-- =====================================================================================================
-- NÃO REEXECUTAR — histórico; as versões vigentes estão no banco e nas migrações mais novas desta pasta.
-- Este arquivo é o registro de como o banco do painel foi montado. Rodar de novo VOLTARIA funções já
-- corrigidas depois para versões antigas. Funções daqui que foram redefinidas depois (vale o arquivo mais novo):
--   rv_liberar, rv_bloqueios_liberacao, rv_definir_situacao → master_sem_travas.sql e master_libera_so_concluida.sql
--   rv_correcoes_antes → ia_sem_reescrever_liberada.sql, refazer_feito_reabrir.sql, master_sem_travas.sql
--   rv_ia_iniciar, rv_ia_gravar → ia_sem_reescrever_liberada.sql, ia_uma_execucao_por_item.sql
--   rv_ia_tentar_liberar → liberacao_auto_por_imob.sql; rv_ia_situacao → ia_custos_2.sql
--   rv_bloqueios_interno → medidores_servidor.sql; rv_garantir_revisao → vistorias_painel.sql
--   rv_app_refazer_feito → refazer_correcoes.sql, refazer_feito_reabrir.sql
--   rv_app_vistorias_revisao, rv_pos_liberacao → erros_internos.sql
--   rv_criar_acesso_imob, rv_listar_acessos_imob, rv_minhas_imobs → remover_acesso_imob.sql
--   rv_imob_agendar, rv_upsert_imovel_interno → imovel_sem_mistura_entre_imobs.sql
--   rv_registrar_laudo_pdf → laudo_pdf_versao_reservada.sql; rv_publico_assinar → publico_limites.sql
--   rv_exigir_servico, rv_personalizacao → funcoes_sem_anon.sql
-- Na dúvida, a fonte da verdade é o banco: select pg_get_functiondef('public.<nome>'::regproc).
-- As 11 funções que este arquivo definia duas vezes (rv_garantir_revisao, rv_ia_situacao, rv_liberar,
-- rv_ia_tentar_liberar, rv_linha_do_tempo_base, rv_linha_do_tempo, rv_imob_linha_do_tempo,
-- rv_validar_agendamento, rv_vistorias_base, rv_vistorias, rv_imob_vistorias) ficaram só com a segunda definição.
-- rv_agendar_da_rescisao aparece duas vezes de propósito: são duas assinaturas (5 e 6 parâmetros).
-- =====================================================================================================
-- Painel Renova (novo) — banco do painel interno e dos links externos.
-- Projeto Supabase xzpgufkdhtsyfiljvosi (PRODUÇÃO, compartilhado com o painel
-- atual (portal_*) e o app de vistoria (app_*)).
--
-- Só ACRESCENTA: tabelas rv_* novas, colunas novas em portal_agenda, funções
-- rv_* novas, bucket "contestacoes" e políticas com nomes novos.
-- Nada existente é apagado, renomeado ou alterado. Pode rodar de novo
-- (idempotente). Depende de nuvem_app.sql (app_eh_gestor, app_meu_email,
-- app_sem_acento) e de revistoria_app.sql (portal_agenda.origem_id).
--
-- Atenção: já existem no banco objetos rv_docs, rv_membros, rv_config,
-- rv_convites e funções rv_gestor(), rv_membro() etc. de OUTRO sistema.
-- Não são deste painel e não são tocados aqui.
--
-- Os REVOKE/GRANT (seção 13) foram aplicados separadamente com execute_sql.
-- Regra deste projeto: nada de DELETE/DROP/TRUNCATE; remoções viram marcações (substituido_em, situacao).

-- =====================================================================
-- 1. Funções utilitárias
-- =====================================================================

-- Pedaço normalizado de endereço: sem acento, minúsculo, só letras e números,
-- com abreviações comuns unificadas (apto/apartamento → ap, bloco → bl...).
create or replace function public.rv_norm_endereco(t text)
returns text language sql immutable parallel safe set search_path = '' as $$
  select regexp_replace(
           regexp_replace(
             regexp_replace(
               regexp_replace(
                 regexp_replace(public.app_sem_acento(coalesce(t, '')),
                   '\m(apartamento|apto|apt|ap)\M\.?', 'ap', 'g'),
                 '\m(bloco|bl)\M\.?', 'bl', 'g'),
               '\m(avenida|av)\M\.?', 'av', 'g'),
             '^\s*([0-9]+\s*-\s*)?(r|rua)\M\.?', '\1rua', 'g'),
           '[^a-z0-9]+', '', 'g')
$$;

-- Chave única do imóvel (cadastro único): CEP + número + complemento, ou
-- logradouro + número + complemento + cidade quando não há CEP válido.
-- Sem número e sem logradouro → null (não deduplica).
create or replace function public.rv_chave_endereco(
  cep text, logradouro text, numero text, complemento text, cidade text)
returns text language sql immutable parallel safe set search_path = '' as $$
  with n as (
    select regexp_replace(coalesce(cep, ''), '\D', '', 'g') as cep,
           public.rv_norm_endereco(logradouro) as log,
           case when public.rv_norm_endereco(numero) in ('sn', 'snumero', 'semnumero') then 'sn'
                else public.rv_norm_endereco(numero) end as num,
           public.rv_norm_endereco(complemento) as comp,
           public.rv_norm_endereco(cidade) as cid
  )
  select case
           when length(n.cep) = 8 and n.num <> '' then 'cep:' || n.cep || '|' || n.num || '|' || n.comp
           when n.log <> '' and n.num <> '' then 'end:' || n.log || '|' || n.num || '|' || n.comp || '|' || n.cid
           else null
         end
    from n
$$;

-- Erro padrão "sem acesso" para as RPCs do painel interno.
create or replace function public.rv_exigir_gestor()
returns void language plpgsql stable security definer set search_path = '' as $$
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Sem acesso ao painel Renova.' using errcode = '42501';
  end if;
end $$;

-- Funções chamadas só pela Edge Function painel-publico (service role).
create or replace function public.rv_exigir_servico()
returns void language plpgsql stable set search_path = '' as $$
begin
  if coalesce(auth.jwt() ->> 'role', 'service_role') <> 'service_role' then
    raise exception 'Uso restrito ao servidor.' using errcode = '42501';
  end if;
end $$;

-- Token aleatório url-safe de 32 caracteres (24 bytes).
create or replace function public.rv_novo_token()
returns text language sql volatile set search_path = '' as $$
  select translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/', '-_')
$$;

-- =====================================================================
-- 2. Tabelas
-- =====================================================================

create table if not exists public.rv_imoveis (
  id uuid primary key default gen_random_uuid(),
  chave_endereco text unique,
  cep text,
  logradouro text not null default '',
  numero text not null default '',
  complemento text not null default '',
  bairro text not null default '',
  cidade text not null default '',
  uf text not null default '',
  tipo text check (tipo is null or tipo in ('casa', 'apartamento', 'sobrado', 'comercial', 'terreno', 'outro')),
  m2 numeric,
  mobilia text check (mobilia is null or mobilia in ('sem', 'semi', 'mobiliado')),
  planejados boolean,
  imob_id text,
  codigo_imobiliaria text,
  lat double precision,
  lng double precision,
  obs text not null default '',
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create index if not exists rv_imoveis_imob on public.rv_imoveis (imob_id);
create index if not exists rv_imoveis_cep on public.rv_imoveis (cep);

-- A chave é sempre recalculada (mesmo em insert/update direto pelo painel).
create or replace function public.rv_imoveis_antes()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.chave_endereco := public.rv_chave_endereco(new.cep, new.logradouro, new.numero, new.complemento, new.cidade);
  new.cep := nullif(regexp_replace(coalesce(new.cep, ''), '\D', '', 'g'), '');
  new.uf := upper(trim(coalesce(new.uf, '')));
  new.atualizado_em := now();
  return new;
end $$;
create or replace trigger rv_imoveis_antes before insert or update on public.rv_imoveis
  for each row execute function public.rv_imoveis_antes();

create table if not exists public.rv_pessoas (
  id uuid primary key default gen_random_uuid(),
  nome text not null default '',
  documento text check (documento is null or documento ~ '^([0-9]{11}|[0-9]{14})$'),
  email text,
  whats text,
  criado_em timestamptz not null default now()
);
create index if not exists rv_pessoas_documento on public.rv_pessoas (documento);

-- Documento só com dígitos; e-mail minúsculo.
create or replace function public.rv_pessoas_antes()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.documento := nullif(regexp_replace(coalesce(new.documento, ''), '\D', '', 'g'), '');
  new.email := nullif(lower(trim(coalesce(new.email, ''))), '');
  new.whats := nullif(regexp_replace(coalesce(new.whats, ''), '[^0-9+]', '', 'g'), '');
  return new;
end $$;
create or replace trigger rv_pessoas_antes before insert or update on public.rv_pessoas
  for each row execute function public.rv_pessoas_antes();

create table if not exists public.rv_locacoes (
  id uuid primary key default gen_random_uuid(),
  imovel_id uuid not null references public.rv_imoveis (id) on delete cascade,
  imob_id text,
  inquilino_id uuid references public.rv_pessoas (id) on delete set null,
  locador_id uuid references public.rv_pessoas (id) on delete set null,
  inicio date,
  fim date,
  contrato text,
  ativo boolean not null default true,
  criado_em timestamptz not null default now()
);
create index if not exists rv_locacoes_imovel on public.rv_locacoes (imovel_id);
create index if not exists rv_locacoes_inquilino on public.rv_locacoes (inquilino_id);
create index if not exists rv_locacoes_locador on public.rv_locacoes (locador_id);

-- portal_agenda (existente): só colunas novas, todas opcionais.
alter table public.portal_agenda add column if not exists imovel_id uuid;
alter table public.portal_agenda add column if not exists mobilia text;
alter table public.portal_agenda add column if not exists planejados boolean;
alter table public.portal_agenda add column if not exists chaves_local text;
alter table public.portal_agenda add column if not exists chaves_contato text;
alter table public.portal_agenda add column if not exists locacao_id uuid;
alter table public.portal_agenda add column if not exists imob_id text;
create index if not exists portal_agenda_imovel_id on public.portal_agenda (imovel_id);

create table if not exists public.rv_revisoes (
  vistoria_id uuid primary key,
  imovel_id uuid references public.rv_imoveis (id) on delete set null,
  situacao text not null default 'em_revisao'
    check (situacao in ('em_revisao', 'liberada', 'em_contestacao', 'encerrada')),
  revisor_email text,
  liberada_em timestamptz,
  obs text not null default '',
  atualizado_em timestamptz not null default now()
);
create index if not exists rv_revisoes_imovel on public.rv_revisoes (imovel_id);

create table if not exists public.rv_correcoes (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  item_id text not null,
  ambiente text not null default '',
  item text not null default '',
  texto_original text not null default '',
  texto_corrigido text not null,
  por text not null default public.app_meu_email(),
  em timestamptz not null default now()
);
create index if not exists rv_correcoes_vistoria on public.rv_correcoes (vistoria_id, item_id, em desc);

create table if not exists public.rv_refazer (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  ambiente_id text not null,
  item_id text,
  motivo text not null default '',
  situacao text not null default 'pendente' check (situacao in ('pendente', 'feito', 'cancelado')),
  por text not null default public.app_meu_email(),
  em timestamptz not null default now()
);
create index if not exists rv_refazer_vistoria on public.rv_refazer (vistoria_id);

create table if not exists public.rv_links (
  id uuid primary key default gen_random_uuid(),
  token text not null unique default public.rv_novo_token() check (char_length(token) >= 32),
  tipo text not null check (tipo in ('fotos', 'contestacao', 'assinatura')),
  papel text not null default 'outro' check (papel in ('inquilino', 'locador', 'imobiliaria', 'outro')),
  vistoria_id uuid not null,
  pessoa_id uuid references public.rv_pessoas (id) on delete set null,
  criado_em timestamptz not null default now(),
  expira_em timestamptz not null default (now() + interval '10 days'),
  cancelado_em timestamptz,
  criado_por text not null default public.app_meu_email(),
  acessos integer not null default 0,
  ultimo_acesso timestamptz,
  constraint rv_links_validade check (expira_em <= criado_em + interval '10 days' and expira_em > criado_em)
);
create index if not exists rv_links_vistoria on public.rv_links (vistoria_id);

create table if not exists public.rv_link_acessos (
  id bigserial primary key,
  link_id uuid not null references public.rv_links (id) on delete cascade,
  em timestamptz not null default now(),
  ip text,
  agente text
);
create index if not exists rv_link_acessos_link on public.rv_link_acessos (link_id, em desc);

create table if not exists public.rv_contestacoes (
  id uuid primary key default gen_random_uuid(),
  link_id uuid not null unique references public.rv_links (id) on delete cascade,
  vistoria_id uuid not null,
  papel text not null default 'outro',
  nome text not null default '',
  enviada_em timestamptz,
  situacao text not null default 'aberta' check (situacao in ('aberta', 'respondida', 'encerrada')),
  criado_em timestamptz not null default now()
);
create index if not exists rv_contestacoes_vistoria on public.rv_contestacoes (vistoria_id);

create table if not exists public.rv_apontamentos (
  id uuid primary key default gen_random_uuid(),
  contestacao_id uuid not null references public.rv_contestacoes (id) on delete cascade,
  ambiente_id text not null default '',
  ambiente text not null default '',
  item_id text not null default '',
  item text not null default '',
  texto text not null default '',
  fotos text[] not null default '{}' check (coalesce(array_length(fotos, 1), 0) <= 4),
  resposta text,
  resposta_situacao text check (resposta_situacao is null or resposta_situacao in ('mantido', 'corrigido', 'revistoria')),
  respondido_por text,
  respondido_em timestamptz,
  criado_em timestamptz not null default now()
);
create index if not exists rv_apontamentos_contestacao on public.rv_apontamentos (contestacao_id);

create table if not exists public.rv_assinaturas (
  id uuid primary key default gen_random_uuid(),
  link_id uuid not null unique references public.rv_links (id) on delete cascade,
  vistoria_id uuid not null,
  pessoa_id uuid references public.rv_pessoas (id) on delete set null,
  nome text not null,
  documento text not null check (documento ~ '^([0-9]{11}|[0-9]{14})$'),
  papel text not null default 'outro',
  aceite_em timestamptz not null default now(),
  ip text,
  agente text,
  hash_snapshot text not null
);
create index if not exists rv_assinaturas_vistoria on public.rv_assinaturas (vistoria_id);

-- =====================================================================
-- 3. RLS: gestor (app_eh_gestor) lê e escreve tudo; anon nada.
-- =====================================================================

do $$
declare t text;
begin
  foreach t in array array['rv_imoveis', 'rv_pessoas', 'rv_locacoes', 'rv_revisoes', 'rv_correcoes',
                           'rv_refazer', 'rv_links', 'rv_link_acessos', 'rv_contestacoes',
                           'rv_apontamentos', 'rv_assinaturas'] loop
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policy where polrelid = format('public.%I', t)::regclass
                   and polname = t || '_gestor') then
      execute format('create policy %I on public.%I for all to authenticated '
                     'using ((select public.app_eh_gestor())) with check ((select public.app_eh_gestor()))',
                     t || '_gestor', t);
    end if;
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;
grant usage on sequence public.rv_link_acessos_id_seq to authenticated;

-- =====================================================================
-- 4. Storage: bucket privado "contestacoes" (JPEG até 2 MB)
-- =====================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('contestacoes', 'contestacoes', false, 2097152, array['image/jpeg'])
on conflict (id) do nothing;

do $$
begin
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass
                 and polname = 'rv_contestacoes_gestor_ler') then
    create policy rv_contestacoes_gestor_ler on storage.objects for select to authenticated
      using (bucket_id = 'contestacoes' and (select public.app_eh_gestor()));
  end if;
  -- O bucket "vistorias" já é legível pelo gestor (app_vistorias_storage_ler →
  -- app_pode_ler_pasta → app_eh_gestor). Esta política só deixa isso explícito.
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass
                 and polname = 'rv_vistorias_gestor_ler') then
    create policy rv_vistorias_gestor_ler on storage.objects for select to authenticated
      using (bucket_id = 'vistorias' and (select public.app_eh_gestor()));
  end if;
end $$;
-- Uploads da contestação: só por URL assinada criada pela Edge Function.


-- =====================================================================
-- 5. Requisitos adicionais: colunas e tabelas novas (IA, liberação, multiempresa)
-- =====================================================================

alter table public.rv_revisoes add column if not exists imob_id text;
alter table public.rv_revisoes add column if not exists ia_em timestamptz;
create index if not exists rv_revisoes_imob on public.rv_revisoes (imob_id, situacao);

alter table public.rv_correcoes add column if not exists origem text not null default 'manual';
alter table public.rv_correcoes add column if not exists situacao text not null default 'aplicada';
alter table public.rv_correcoes add column if not exists tipo text not null default 'escrita';
alter table public.rv_correcoes add column if not exists alteracoes jsonb;
alter table public.rv_correcoes add column if not exists avisos jsonb;
alter table public.rv_correcoes add column if not exists decidido_por text;
alter table public.rv_correcoes add column if not exists decidido_em timestamptz;

alter table public.rv_apontamentos add column if not exists substituido_em timestamptz;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'rv_correcoes_origem_chk') then
    alter table public.rv_correcoes add constraint rv_correcoes_origem_chk check (origem in ('manual', 'ia'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'rv_correcoes_situacao_chk') then
    -- aplicada (vale no laudo) · sugerida (fato da IA, espera decisão) · aceita (sugestão aceita, vale no laudo)
    -- rejeitada · desfeita (Desfazer) · substituida (nova passada da IA trocou a sugestão)
    alter table public.rv_correcoes add constraint rv_correcoes_situacao_chk
      check (situacao in ('aplicada', 'sugerida', 'aceita', 'rejeitada', 'desfeita', 'substituida'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'rv_correcoes_tipo_chk') then
    alter table public.rv_correcoes add constraint rv_correcoes_tipo_chk check (tipo in ('escrita', 'fato'));
  end if;
end $$;
create index if not exists rv_correcoes_sugeridas on public.rv_correcoes (vistoria_id) where situacao = 'sugerida';

-- Execuções da IA: uma linha por chamada (item_id null = revisão geral da vistoria).
create table if not exists public.rv_ia_execucoes (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  item_id text,
  iniciado_em timestamptz not null default now(),
  concluido_em timestamptz,
  erro text,
  modelo text,
  por text,
  avisos jsonb,
  situacao text generated always as (
    case when erro is not null then 'erro' when concluido_em is not null then 'concluida' else 'rodando' end) stored,
  em timestamptz generated always as (coalesce(concluido_em, iniciado_em)) stored
);
create index if not exists rv_ia_execucoes_vistoria on public.rv_ia_execucoes (vistoria_id, item_id);

-- Achados da IA e das regras.
create table if not exists public.rv_ia_achados (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  execucao_id uuid references public.rv_ia_execucoes (id) on delete set null,
  escopo text not null default 'item' check (escopo in ('item', 'geral')),
  ambiente_id text,
  item_id text,
  origem text not null default 'ia' check (origem in ('ia', 'regra')),
  tipo text not null check (tipo in (
    'foto_sem_texto', 'texto_sem_foto', 'divergencia', 'faltou_descrever', 'estado', 'quantidade', 'padrao',
    'mudanca_nao_descrita', 'reparo_ausente',
    'item_faltando', 'ambiente_vazio', 'nao_verificado', 'sem_texto', 'sem_foto', 'fotos_em_x', 'medidor',
    'chaves', 'contradicao', 'outro')),
  gravidade text not null check (gravidade in ('alta', 'media', 'baixa')),
  descricao text not null,
  evidencia jsonb,
  foto_indice integer,
  situacao text not null default 'aberto' check (situacao in ('aberto', 'resolvido', 'ignorado')),
  justificativa text,
  resolvido_por text,
  resolvido_em timestamptz,
  criado_em timestamptz not null default now(),
  em timestamptz generated always as (criado_em) stored,
  constraint rv_ia_achados_justificativa check (situacao <> 'ignorado' or char_length(btrim(coalesce(justificativa, ''))) >= 3)
);
create index if not exists rv_ia_achados_vistoria on public.rv_ia_achados (vistoria_id, item_id);
create index if not exists rv_ia_achados_execucao on public.rv_ia_achados (execucao_id);

-- Ajustes do painel (chave/valor).
create table if not exists public.rv_ajustes (
  chave text primary key,
  valor jsonb not null,
  atualizado_em timestamptz not null default now(),
  atualizado_por text not null default public.app_meu_email()
);
insert into public.rv_ajustes (chave, valor, atualizado_por)
values ('liberacao_automatica', 'true'::jsonb, 'sistema')
on conflict (chave) do nothing;

do $$
declare t text;
begin
  foreach t in array array['rv_ia_execucoes', 'rv_ia_achados', 'rv_ajustes'] loop
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policy where polrelid = format('public.%I', t)::regclass
                   and polname = t || '_gestor') then
      execute format('create policy %I on public.%I for all to authenticated '
                     'using ((select public.app_eh_gestor())) with check ((select public.app_eh_gestor()))',
                     t || '_gestor', t);
    end if;
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

-- Quem decidiu (achado resolvido/ignorado; correção aceita/rejeitada/desfeita).
create or replace function public.rv_ia_achados_antes()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.situacao is distinct from old.situacao then
    if new.situacao in ('resolvido', 'ignorado') then
      new.resolvido_por := coalesce(nullif(public.app_meu_email(), ''), 'IA');
      new.resolvido_em := now();
    else
      new.resolvido_por := null;
      new.resolvido_em := null;
    end if;
  end if;
  return new;
end $$;
create or replace trigger rv_ia_achados_antes before update on public.rv_ia_achados
  for each row execute function public.rv_ia_achados_antes();

create or replace function public.rv_correcoes_antes()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    if new.por is null or new.por = '' then new.por := coalesce(nullif(public.app_meu_email(), ''), 'IA'); end if;
    return new;
  end if;
  if new.situacao is distinct from old.situacao then
    new.decidido_por := coalesce(nullif(public.app_meu_email(), ''), 'IA');
    new.decidido_em := now();
    -- Aceitar uma sugestão faz dela o texto vigente (a correção mais recente vale).
    if new.situacao = 'aceita' then new.em := now(); end if;
  end if;
  return new;
end $$;
create or replace trigger rv_correcoes_antes before insert or update on public.rv_correcoes
  for each row execute function public.rv_correcoes_antes();

-- =====================================================================
-- 6. Multiempresa: quem é imobiliária e o que ela pode LER
-- =====================================================================
-- Vínculo: portal_imob_acessos (user_id → imob_id; a chave é user_id, então
-- cada usuário tem UMA imobiliária) e, por compatibilidade com o painel atual,
-- o acesso por link antigo (imob_links → portal_minha_imob()).

create or replace function public.rv_minhas_imobs()
returns setof text language sql stable security definer set search_path = '' as $$
  select a.imob_id from public.portal_imob_acessos a where a.user_id = (select auth.uid())
  union
  select m.m from (select public.portal_minha_imob() as m) m
   where m.m is not null and (select auth.uid()) is not null
$$;

create or replace function public.rv_eh_imob()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_minhas_imobs())
$$;

-- Para a tela: [{imob_id, nome}].
create or replace function public.rv_minhas_imobiliarias()
returns table (imob_id text, nome text, cidade text)
language sql stable security definer set search_path = '' as $$
  select i.id, i.nome, i.cidade from public.portal_imobiliarias i
   where i.id in (select public.rv_minhas_imobs()) order by i.nome
$$;

-- Imobiliária a partir do nome escrito (portal_agenda.empresa, solicitante do app).
create or replace function public.rv_imob_por_nome(p_nome text)
returns text language sql stable security definer set search_path = '' as $$
  select i.id from public.portal_imobiliarias i
   where btrim(coalesce(p_nome, '')) <> ''
     and (public.app_sem_acento(btrim(i.nome)) = public.app_sem_acento(btrim(p_nome))
          or exists (select 1 from unnest(i.aliases) a
                      where public.app_sem_acento(btrim(a)) = public.app_sem_acento(btrim(p_nome))))
   order by (public.app_sem_acento(btrim(i.nome)) = public.app_sem_acento(btrim(p_nome))) desc, i.id
   limit 1
$$;

-- Nomes (nome + apelidos) das minhas imobiliárias, para casar portal_agenda.empresa.
create or replace function public.rv_nomes_minhas_imobs()
returns setof text language sql stable security definer set search_path = '' as $$
  select i.nome from public.portal_imobiliarias i where i.id in (select public.rv_minhas_imobs())
  union
  select a from public.portal_imobiliarias i, unnest(i.aliases) a where i.id in (select public.rv_minhas_imobs())
$$;

-- Agendamento é da imobiliária p_imob (imob_id ou, nos antigos, pelo nome da empresa).
create or replace function public.rv_agenda_da_imob(p_imob_id text, p_agenda_imob text, p_empresa text)
returns boolean language sql stable security definer set search_path = '' as $$
  select case when p_agenda_imob is not null then p_agenda_imob = p_imob_id
              else public.rv_imob_por_nome(p_empresa) = p_imob_id end
$$;

-- Vistorias liberadas (ou depois) das minhas imobiliárias.
create or replace function public.rv_vistorias_liberadas_minhas()
returns setof uuid language sql stable security definer set search_path = '' as $$
  select r.vistoria_id from public.rv_revisoes r
   where r.situacao in ('liberada', 'em_contestacao', 'encerrada')
     and r.imob_id in (select public.rv_minhas_imobs())
$$;

-- Imóvel ligado à imobiliária (cadastro, locação, agendamento ou vistoria liberada).
create or replace function public.rv_imovel_da_imob(p_imovel_id uuid, p_imob_id text)
returns boolean language sql stable security definer set search_path = '' as $$
  select p_imob_id is not null and (
       exists (select 1 from public.rv_imoveis i where i.id = p_imovel_id and i.imob_id = p_imob_id)
    or exists (select 1 from public.rv_locacoes l where l.imovel_id = p_imovel_id and l.imob_id = p_imob_id)
    or exists (select 1 from public.portal_agenda a where a.imovel_id = p_imovel_id
                and public.rv_agenda_da_imob(p_imob_id, a.imob_id, a.empresa))
    or exists (select 1 from public.rv_revisoes r where r.imovel_id = p_imovel_id and r.imob_id = p_imob_id
                and r.situacao in ('liberada', 'em_contestacao', 'encerrada')))
$$;

create or replace function public.rv_imoveis_minhas_imobs()
returns setof uuid language sql stable security definer set search_path = '' as $$
  select i.id from public.rv_imoveis i where i.imob_id in (select public.rv_minhas_imobs())
  union select l.imovel_id from public.rv_locacoes l where l.imob_id in (select public.rv_minhas_imobs())
  union select a.imovel_id from public.portal_agenda a
         where a.imovel_id is not null
           and (a.imob_id in (select public.rv_minhas_imobs())
                or (a.imob_id is null and a.empresa in (select public.rv_nomes_minhas_imobs())))
  union select r.imovel_id from public.rv_revisoes r
         where r.imovel_id is not null and r.vistoria_id in (select public.rv_vistorias_liberadas_minhas())
$$;

create or replace function public.rv_pessoas_minhas_imobs()
returns setof uuid language sql stable security definer set search_path = '' as $$
  select l.inquilino_id from public.rv_locacoes l
   where l.inquilino_id is not null and l.imob_id in (select public.rv_minhas_imobs())
  union
  select l.locador_id from public.rv_locacoes l
   where l.locador_id is not null and l.imob_id in (select public.rv_minhas_imobs())
$$;

-- Políticas de LEITURA da imobiliária (nenhuma de escrita). Gestor continua com *_gestor.
do $$
begin
  if not exists (select 1 from pg_policy where polname = 'rv_imoveis_imob_ler') then
    create policy rv_imoveis_imob_ler on public.rv_imoveis for select to authenticated
      using (id in (select public.rv_imoveis_minhas_imobs()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_locacoes_imob_ler') then
    create policy rv_locacoes_imob_ler on public.rv_locacoes for select to authenticated
      using (imob_id in (select public.rv_minhas_imobs()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_pessoas_imob_ler') then
    create policy rv_pessoas_imob_ler on public.rv_pessoas for select to authenticated
      using (id in (select public.rv_pessoas_minhas_imobs()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_revisoes_imob_ler') then
    create policy rv_revisoes_imob_ler on public.rv_revisoes for select to authenticated
      using (vistoria_id in (select public.rv_vistorias_liberadas_minhas()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_correcoes_imob_ler') then
    create policy rv_correcoes_imob_ler on public.rv_correcoes for select to authenticated
      using (situacao in ('aplicada', 'aceita') and vistoria_id in (select public.rv_vistorias_liberadas_minhas()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_contestacoes_imob_ler') then
    create policy rv_contestacoes_imob_ler on public.rv_contestacoes for select to authenticated
      using (vistoria_id in (select public.rv_vistorias_liberadas_minhas()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_apontamentos_imob_ler') then
    create policy rv_apontamentos_imob_ler on public.rv_apontamentos for select to authenticated
      using (contestacao_id in (select c.id from public.rv_contestacoes c
                                 where c.vistoria_id in (select public.rv_vistorias_liberadas_minhas())));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_assinaturas_imob_ler') then
    create policy rv_assinaturas_imob_ler on public.rv_assinaturas for select to authenticated
      using (vistoria_id in (select public.rv_vistorias_liberadas_minhas()));
  end if;
  -- rv_links: a imobiliária NÃO lê a tabela (o token daria acesso ao link);
  -- usa rv_imob_links(), sem o token.

  -- Tabelas existentes: só políticas NOVAS de leitura (somam às atuais).
  if not exists (select 1 from pg_policy where polname = 'rv_app_vistorias_imob_ler') then
    create policy rv_app_vistorias_imob_ler on public.app_vistorias for select to authenticated
      using (id in (select public.rv_vistorias_liberadas_minhas()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_app_fotos_imob_ler') then
    create policy rv_app_fotos_imob_ler on public.app_fotos for select to authenticated
      using (vistoria_id in (select public.rv_vistorias_liberadas_minhas()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_portal_agenda_imob_ler') then
    create policy rv_portal_agenda_imob_ler on public.portal_agenda for select to authenticated
      using (imob_id in (select public.rv_minhas_imobs())
             or (imob_id is null and empresa in (select public.rv_nomes_minhas_imobs())));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_portal_imobiliarias_imob_ler') then
    create policy rv_portal_imobiliarias_imob_ler on public.portal_imobiliarias for select to authenticated
      using (id in (select public.rv_minhas_imobs()));
  end if;
  -- Fotos das vistorias liberadas (URL assinada pelo próprio navegador da imobiliária).
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass
                 and polname = 'rv_vistorias_imob_ler') then
    create policy rv_vistorias_imob_ler on storage.objects for select to authenticated
      using (bucket_id = 'vistorias'
             and (storage.foldername(name))[1] in (select x::text from public.rv_vistorias_liberadas_minhas() x));
  end if;
end $$;


-- =====================================================================
-- 7. Revisão: entrada automática, bloqueios, liberação (manual e pela IA)
-- =====================================================================

-- Achados substituídos por uma passada nova ficam marcados (nunca apagados).
alter table public.rv_ia_achados add column if not exists substituido_em timestamptz;
create index if not exists rv_ia_achados_vigentes on public.rv_ia_achados (vistoria_id) where substituido_em is null;

-- Texto → timestamptz sem erro (snapshot do app pode ter formatos variados).
create or replace function public.rv_ts(p text)
returns timestamptz language plpgsql stable set search_path = '' as $$
begin
  if p is null or btrim(p) = '' then return null; end if;
  return p::timestamptz;
exception when others then
  return null;
end $$;

-- Cria (ou completa) a linha de rv_revisoes de uma vistoria concluída no app.
-- (primeira versão de public.rv_garantir_revisao retirada deste arquivo: a definição que vale está mais abaixo)

-- Gatilho em app_vistorias: NUNCA pode quebrar a gravação do app.
-- (o "create trigger" e o backfill foram aplicados numa migração separada: painel_rv_7c)
create or replace function public.rv_app_vistorias_revisao()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  begin
    perform public.rv_garantir_revisao(new.id);
  exception when others then
    raise warning 'rv_app_vistorias_revisao: %', sqlerrm;
  end;
  return null;
end $$;

create or replace trigger rv_app_vistorias_revisao
  after insert or update on public.app_vistorias
  for each row when (new.status in ('finalizadaAguardandoEnvio', 'enviada'))
  execute function public.rv_app_vistorias_revisao();

-- Backfill das já concluídas.
select public.rv_garantir_revisao(v.id) from public.app_vistorias v
 where v.status in ('finalizadaAguardandoEnvio', 'enviada');

-- Itens do snapshot (os que a IA precisa revisar).
create or replace function public.rv_itens_da_vistoria(p_vistoria_id uuid)
returns setof text language sql stable security definer set search_path = '' as $$
  select e ->> 'id' from public.app_vistorias v, jsonb_array_elements(coalesce(v.snapshot -> 'itens', '[]'::jsonb)) e
   where v.id = p_vistoria_id and coalesce(e ->> 'id', '') <> ''
$$;

-- Situação da IA na vistoria: {itens_total, itens_pendentes:[ids], rodando:[ids], geral_concluida, ia_em}.
-- (primeira versão de public.rv_ia_situacao retirada deste arquivo: a definição que vale está mais abaixo)

-- Bloqueios da liberação: {pode, bloqueios:[{codigo, quantidade, mensagem}]}.
create or replace function public.rv_bloqueios_interno(p_vistoria_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  b jsonb := '[]'::jsonb;
  n integer;
  s jsonb;
  v_status text;
begin
  select v.status into v_status from public.app_vistorias v where v.id = p_vistoria_id;
  if v_status is null then
    return jsonb_build_object('pode', false, 'bloqueios', jsonb_build_array(jsonb_build_object(
      'codigo', 'inexistente', 'quantidade', 1, 'mensagem', 'Vistoria não encontrada.')));
  end if;
  if v_status not in ('finalizadaAguardandoEnvio', 'enviada') then
    b := b || jsonb_build_object('codigo', 'nao_concluida', 'quantidade', 1,
                                 'mensagem', 'A vistoria ainda não foi concluída no app.');
  end if;
  select count(*) into n from public.rv_ia_achados a
   where a.vistoria_id = p_vistoria_id and a.substituido_em is null and a.situacao = 'aberto'
     and a.gravidade in ('alta', 'media');
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'achados', 'quantidade', n,
                                 'mensagem', n || ' achado(s) de gravidade alta/média em aberto (resolva ou ignore com justificativa).');
  end if;
  s := public.rv_ia_situacao(p_vistoria_id);
  n := jsonb_array_length(s -> 'itens_pendentes');
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'ia_pendente', 'quantidade', n, 'itens', s -> 'itens_pendentes',
                                 'mensagem', n || ' item(ns) ainda sem revisão da IA concluída.');
  end if;
  if not (s ->> 'geral_concluida')::boolean then
    b := b || jsonb_build_object('codigo', 'ia_geral_pendente', 'quantidade', 1,
                                 'mensagem', 'Falta a revisão geral da IA (regras da vistoria inteira).');
  end if;
  select count(*) into n from public.rv_correcoes c where c.vistoria_id = p_vistoria_id and c.situacao = 'sugerida';
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'sugestoes', 'quantidade', n,
                                 'mensagem', n || ' sugestão(ões) de fato da IA esperando aceitar ou rejeitar.');
  end if;
  select count(*) into n from public.rv_refazer r where r.vistoria_id = p_vistoria_id and r.situacao = 'pendente';
  if n > 0 then
    b := b || jsonb_build_object('codigo', 'refazer', 'quantidade', n,
                                 'mensagem', n || ' pedido(s) para refazer ainda pendente(s).');
  end if;
  return jsonb_build_object('pode', jsonb_array_length(b) = 0, 'bloqueios', b);
end $$;

create or replace function public.rv_bloqueios_liberacao(vistoria_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return public.rv_bloqueios_interno(rv_bloqueios_liberacao.vistoria_id);
end $$;

create or replace function public.rv_ia_pendentes(vistoria_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return public.rv_ia_situacao(rv_ia_pendentes.vistoria_id);
end $$;

-- Libera (gestor). Recusa com a lista de bloqueios.
-- (primeira versão de public.rv_liberar retirada deste arquivo: a definição que vale está mais abaixo)

-- Muda a situação (gestor): liberada (passa por rv_liberar quando em revisão),
-- em_revisao (reabre: links param de funcionar), encerrada, em_contestacao.
create or replace function public.rv_definir_situacao(vistoria_id uuid, situacao text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid := rv_definir_situacao.vistoria_id;
  v_nova text := rv_definir_situacao.situacao;
  v_atual text;
begin
  perform public.rv_exigir_gestor();
  if v_nova not in ('em_revisao', 'liberada', 'em_contestacao', 'encerrada') then
    raise exception 'Situação inválida.' using errcode = '22023';
  end if;
  select x.situacao into v_atual from public.rv_revisoes x where x.vistoria_id = v_id for update;
  if v_atual is null then
    raise exception 'Esta vistoria ainda não entrou em revisão (não foi concluída no app).' using errcode = 'P0001';
  end if;
  if v_nova = 'liberada' and v_atual = 'em_revisao' then
    return public.rv_liberar(v_id);
  end if;
  if v_nova in ('em_contestacao', 'encerrada') and v_atual = 'em_revisao' then
    raise exception 'Libere a vistoria antes.' using errcode = 'P0001';
  end if;
  update public.rv_revisoes x
     set situacao = v_nova, atualizado_em = now(),
         liberada_em = case when v_nova = 'em_revisao' then null else x.liberada_em end
   where x.vistoria_id = v_id;
  return jsonb_build_object('ok', true, 'situacao', v_nova);
end $$;

create or replace function public.rv_ajuste_bool(p_chave text, p_padrao boolean)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((select case jsonb_typeof(a.valor)
                            when 'boolean' then (a.valor)::text::boolean
                            when 'string' then (a.valor #>> '{}') in ('true', '1', 'sim')
                            else null end
                     from public.rv_ajustes a where a.chave = p_chave), p_padrao)
$$;

-- Liberação automática pela IA: chamada ao fim de cada execução concluída.
-- (primeira versão de public.rv_ia_tentar_liberar retirada deste arquivo: a definição que vale está mais abaixo)

-- ---------------------------------------------------------------------
-- Gravação da IA (só a Edge Function painel-ia, com service role)

create or replace function public.rv_ia_iniciar(p_vistoria_id uuid, p_item_id text, p_modelo text, p_por text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  perform public.rv_exigir_servico();
  insert into public.rv_ia_execucoes (vistoria_id, item_id, modelo, por)
  values (p_vistoria_id, nullif(p_item_id, ''), p_modelo, p_por) returning id into v;
  return v;
end $$;

create or replace function public.rv_ia_falhar(p_execucao_id uuid, p_erro text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_exigir_servico();
  update public.rv_ia_execucoes e set erro = left(coalesce(nullif(p_erro, ''), 'erro'), 1000), concluido_em = now()
   where e.id = p_execucao_id and e.concluido_em is null;
end $$;

-- p_resultado: {ambiente_id, ambiente, item, texto_original, texto, alteracoes:[{de,para,motivo,tipo}],
--               avisos:[text], achados:[{origem,tipo,gravidade,descricao,evidencia,foto_indice,item_id,ambiente_id}]}
create or replace function public.rv_ia_gravar(p_execucao_id uuid, p_resultado jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  e record;
  v_escopo text;
  v_original text := coalesce(p_resultado ->> 'texto_original', '');
  v_texto text := btrim(coalesce(p_resultado ->> 'texto', ''));
  v_base text;
  v_corr uuid;
  v_sug integer := 0;
  v_ach integer := 0;
  a jsonb;
  v_de text;
  v_para text;
  v_pos integer;
  v_lib boolean;
begin
  perform public.rv_exigir_servico();
  select x.* into e from public.rv_ia_execucoes x where x.id = p_execucao_id for update;
  if not found then raise exception 'Execução da IA não encontrada.' using errcode = 'P0002'; end if;
  if e.concluido_em is not null then raise exception 'Execução da IA já encerrada.' using errcode = 'P0001'; end if;
  v_escopo := case when e.item_id is null then 'geral' else 'item' end;

  -- Nova passada substitui (marca) os achados ainda em aberto da passada anterior.
  update public.rv_ia_achados x set substituido_em = now()
   where x.vistoria_id = e.vistoria_id and x.substituido_em is null and x.situacao = 'aberto'
     and x.escopo = v_escopo and (v_escopo = 'geral' or x.item_id = e.item_id);

  for a in select * from jsonb_array_elements(coalesce(p_resultado -> 'achados', '[]'::jsonb)) loop
    -- Não repete o que o revisor já resolveu/ignorou.
    if exists (select 1 from public.rv_ia_achados x
                where x.vistoria_id = e.vistoria_id and x.substituido_em is null
                  and x.situacao in ('resolvido', 'ignorado')
                  and x.item_id is not distinct from coalesce(a ->> 'item_id', e.item_id)
                  and x.tipo = a ->> 'tipo' and x.descricao = a ->> 'descricao') then
      continue;
    end if;
    insert into public.rv_ia_achados (vistoria_id, execucao_id, escopo, ambiente_id, item_id, origem, tipo,
                                      gravidade, descricao, evidencia, foto_indice)
    values (e.vistoria_id, e.id, v_escopo,
            coalesce(a ->> 'ambiente_id', p_resultado ->> 'ambiente_id'),
            coalesce(a ->> 'item_id', e.item_id),
            coalesce(a ->> 'origem', 'ia'), a ->> 'tipo', a ->> 'gravidade', left(a ->> 'descricao', 2000),
            a -> 'evidencia', (a ->> 'foto_indice')::integer);
    v_ach := v_ach + 1;
  end loop;

  if v_escopo = 'item' then
    update public.rv_correcoes c set situacao = 'substituida'
     where c.vistoria_id = e.vistoria_id and c.item_id = e.item_id and c.origem = 'ia' and c.situacao = 'sugerida';
    v_base := v_original;
    if v_texto <> '' and v_texto <> btrim(v_original) then
      insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido, por,
                                       origem, situacao, tipo, alteracoes, avisos)
      values (e.vistoria_id, e.item_id, coalesce(p_resultado ->> 'ambiente', ''), coalesce(p_resultado ->> 'item', ''),
              v_original, v_texto, 'IA', 'ia', 'aplicada', 'escrita',
              (select coalesce(jsonb_agg(x), '[]'::jsonb) from jsonb_array_elements(coalesce(p_resultado -> 'alteracoes', '[]'::jsonb)) x
                where x ->> 'tipo' = 'escrita'),
              p_resultado -> 'avisos')
      returning id into v_corr;
      v_base := v_texto;
    end if;
    -- Fatos: uma sugestão por troca (texto inteiro com a troca aplicada).
    for a in select * from jsonb_array_elements(coalesce(p_resultado -> 'alteracoes', '[]'::jsonb)) x
              where x ->> 'tipo' = 'fato' loop
      v_de := coalesce(a ->> 'de', '');
      v_para := coalesce(a ->> 'para', '');
      v_pos := case when v_de = '' then 0 else position(v_de in v_base) end;
      if v_pos > 0 then
        insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido, por,
                                         origem, situacao, tipo, alteracoes)
        values (e.vistoria_id, e.item_id, coalesce(p_resultado ->> 'ambiente', ''), coalesce(p_resultado ->> 'item', ''),
                v_base, overlay(v_base placing v_para from v_pos for char_length(v_de)), 'IA', 'ia', 'sugerida', 'fato',
                jsonb_build_array(a));
        v_sug := v_sug + 1;
      else
        insert into public.rv_ia_achados (vistoria_id, execucao_id, escopo, ambiente_id, item_id, origem, tipo,
                                          gravidade, descricao, evidencia)
        values (e.vistoria_id, e.id, 'item', p_resultado ->> 'ambiente_id', e.item_id, 'ia', 'divergencia', 'media',
                'A IA sugere trocar "' || v_de || '" por "' || v_para || '" (' || coalesce(a ->> 'motivo', '') || ').',
                jsonb_build_object('alteracao', a));
        v_ach := v_ach + 1;
      end if;
    end loop;
  end if;

  update public.rv_ia_execucoes x
     set concluido_em = now(), avisos = p_resultado -> 'avisos',
         modelo = coalesce(p_resultado ->> 'modelo', x.modelo)
   where x.id = e.id;
  if v_escopo = 'geral' then
    update public.rv_revisoes r set ia_em = now(), atualizado_em = now() where r.vistoria_id = e.vistoria_id;
  end if;
  v_lib := public.rv_ia_tentar_liberar(e.vistoria_id);
  return jsonb_build_object('execucao_id', e.id, 'achados', v_ach, 'correcao_id', v_corr,
                            'sugestoes', v_sug, 'liberada', v_lib);
end $$;


-- =====================================================================
-- 8. RPCs do painel (gestor) e da imobiliária
-- =====================================================================

create or replace function public.rv_exigir_imob(p_imob_id text)
returns void language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(public.app_eh_gestor(), false) then return; end if;
  if p_imob_id is null or p_imob_id not in (select public.rv_minhas_imobs()) then
    raise exception 'Sem acesso a esta imobiliária.' using errcode = '42501';
  end if;
end $$;

create or replace function public.rv_vistoriadores()
returns table (email text, nome text, regiao text)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return query select lower(m.email), m.nome, m.regiao from public.portal_membros m where m.ativo order by m.nome;
end $$;

create or replace function public.rv_imobiliarias()
returns table (id text, nome text, cidade text, regiao text)
language sql stable security definer set search_path = '' as $$
  select i.id, i.nome, i.cidade, i.regiao from public.portal_imobiliarias i
   where (select public.app_eh_gestor()) or i.id in (select public.rv_minhas_imobs())
   order by i.nome
$$;

-- Grupo (região) do painel atual a partir da região da imobiliária.
create or replace function public.rv_grupo_da_imob(p_imob_id text)
returns text language sql stable security definer set search_path = '' as $$
  select case
           when x.r like 'SOROCABA%' or x.r like '%CAPIVARI%' then 'SOROCABA'
           when x.r like 'LIMEIRA%' or x.r like 'PAULINIA%' or x.r like '%CAMPINAS%' then 'LIMEIRAPAULINIA'
           when x.r like 'CERQUILHO%' or x.r like 'TIETE%' then 'CERQUILHO E TIETÊ'
           else 'PIRACICABA' end
    from (select upper(public.app_sem_acento(coalesce(
            (select i.regiao from public.portal_imobiliarias i where i.id = p_imob_id), ''))) as r) x
$$;

create or replace function public.rv_endereco_texto(p_imovel_id uuid)
returns text language sql stable security definer set search_path = '' as $$
  select btrim(i.logradouro
               || case when i.numero <> '' then ', ' || i.numero else '' end
               || case when i.complemento <> '' then ' - ' || i.complemento else '' end)
    from public.rv_imoveis i where i.id = p_imovel_id
$$;

-- Escolha de valor no upsert: sobrescrever (chave presente vale, até vazia) · mesclar (só valores
-- não vazios) · preencher (só onde o atual está vazio).
create or replace function public.rv_escolher(p_modo text, p_tem boolean, p_novo text, p_atual text)
returns text language sql immutable set search_path = '' as $$
  select case when not p_tem then p_atual
              when p_modo = 'sobrescrever' then p_novo
              when nullif(btrim(coalesce(p_novo, '')), '') is null then p_atual
              when p_modo = 'mesclar' then p_novo
              when nullif(btrim(coalesce(p_atual, '')), '') is null then p_novo
              else p_atual end
$$;

create or replace function public.rv_upsert_imovel_interno(p jsonb, p_modo text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid;
  v_chave text;
  v_modo text := p_modo;
begin
  if p ? 'mobilia' and nullif(p ->> 'mobilia', '') is not null and p ->> 'mobilia' not in ('sem', 'semi', 'mobiliado') then
    raise exception 'Mobília inválida (sem, semi ou mobiliado).' using errcode = '22023';
  end if;
  if p ? 'tipo' and nullif(p ->> 'tipo', '') is not null
     and p ->> 'tipo' not in ('casa', 'apartamento', 'sobrado', 'comercial', 'terreno', 'outro') then
    raise exception 'Tipo de imóvel inválido.' using errcode = '22023';
  end if;
  if nullif(p ->> 'id', '') is not null then
    v_id := (p ->> 'id')::uuid;
    if not exists (select 1 from public.rv_imoveis i where i.id = v_id) then
      raise exception 'Imóvel não encontrado.' using errcode = 'P0002';
    end if;
  else
    v_chave := public.rv_chave_endereco(p ->> 'cep', p ->> 'logradouro', p ->> 'numero', p ->> 'complemento', p ->> 'cidade');
    if v_chave is not null then
      select i.id into v_id from public.rv_imoveis i where i.chave_endereco = v_chave;
    end if;
    if v_id is null then
      if btrim(coalesce(p ->> 'logradouro', '')) = '' then
        raise exception 'Informe o logradouro do imóvel.' using errcode = '22023';
      end if;
      insert into public.rv_imoveis (cep, logradouro, numero, complemento, bairro, cidade, uf, tipo, m2, mobilia,
                                     planejados, imob_id, codigo_imobiliaria, lat, lng, obs)
      values (p ->> 'cep', btrim(p ->> 'logradouro'), btrim(coalesce(p ->> 'numero', '')),
              btrim(coalesce(p ->> 'complemento', '')), btrim(coalesce(p ->> 'bairro', '')),
              btrim(coalesce(p ->> 'cidade', '')), coalesce(p ->> 'uf', ''), nullif(p ->> 'tipo', ''),
              nullif(p ->> 'm2', '')::numeric, nullif(p ->> 'mobilia', ''), nullif(p ->> 'planejados', '')::boolean,
              nullif(p ->> 'imob_id', ''), nullif(btrim(coalesce(p ->> 'codigo_imobiliaria', '')), ''),
              nullif(p ->> 'lat', '')::double precision, nullif(p ->> 'lng', '')::double precision,
              coalesce(p ->> 'obs', ''))
      returning id into v_id;
      return v_id;
    end if;
    if v_modo = 'sobrescrever' then v_modo := 'mesclar'; end if;
  end if;
  update public.rv_imoveis i set
    cep = public.rv_escolher(v_modo, p ? 'cep', p ->> 'cep', i.cep),
    logradouro = coalesce(public.rv_escolher(v_modo, p ? 'logradouro', btrim(p ->> 'logradouro'), i.logradouro), ''),
    numero = coalesce(public.rv_escolher(v_modo, p ? 'numero', btrim(p ->> 'numero'), i.numero), ''),
    complemento = coalesce(public.rv_escolher(v_modo, p ? 'complemento', btrim(p ->> 'complemento'), i.complemento), ''),
    bairro = coalesce(public.rv_escolher(v_modo, p ? 'bairro', btrim(p ->> 'bairro'), i.bairro), ''),
    cidade = coalesce(public.rv_escolher(v_modo, p ? 'cidade', btrim(p ->> 'cidade'), i.cidade), ''),
    uf = coalesce(public.rv_escolher(v_modo, p ? 'uf', p ->> 'uf', i.uf), ''),
    tipo = nullif(public.rv_escolher(v_modo, p ? 'tipo', p ->> 'tipo', i.tipo), ''),
    m2 = nullif(public.rv_escolher(v_modo, p ? 'm2', p ->> 'm2', i.m2::text), '')::numeric,
    mobilia = nullif(public.rv_escolher(v_modo, p ? 'mobilia', p ->> 'mobilia', i.mobilia), ''),
    planejados = nullif(public.rv_escolher(v_modo, p ? 'planejados', p ->> 'planejados', i.planejados::text), '')::boolean,
    imob_id = nullif(public.rv_escolher(v_modo, p ? 'imob_id', p ->> 'imob_id', i.imob_id), ''),
    codigo_imobiliaria = nullif(public.rv_escolher(v_modo, p ? 'codigo_imobiliaria', btrim(p ->> 'codigo_imobiliaria'), i.codigo_imobiliaria), ''),
    lat = nullif(public.rv_escolher(v_modo, p ? 'lat', p ->> 'lat', i.lat::text), '')::double precision,
    lng = nullif(public.rv_escolher(v_modo, p ? 'lng', p ->> 'lng', i.lng::text), '')::double precision,
    obs = coalesce(public.rv_escolher(v_modo, p ? 'obs', p ->> 'obs', i.obs), '')
  where i.id = v_id;
  return v_id;
exception
  when unique_violation then
    raise exception 'Já existe outro imóvel com este endereço.' using errcode = 'P0001';
  when invalid_text_representation or numeric_value_out_of_range then
    raise exception 'Dados do imóvel inválidos (metragem, coordenadas ou planejados).' using errcode = '22023';
end $$;

create or replace function public.rv_upsert_imovel(dados jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return public.rv_upsert_imovel_interno(rv_upsert_imovel.dados,
           case when nullif(rv_upsert_imovel.dados ->> 'id', '') is not null then 'sobrescrever' else 'mesclar' end);
end $$;

create or replace function public.rv_buscar_imoveis_base(p_busca text, p_imob_id text)
returns setof public.rv_imoveis language sql stable security definer set search_path = '' as $$
  with t as (
    select array_remove(array(select public.rv_norm_endereco(w)
                                from regexp_split_to_table(btrim(coalesce(p_busca, '')), '\s+') w), '') as ws,
           regexp_replace(coalesce(p_busca, ''), '\D', '', 'g') as dig)
  select i.* from public.rv_imoveis i, t
   where (p_imob_id is null or public.rv_imovel_da_imob(i.id, p_imob_id))
     and (cardinality(t.ws) = 0
          or (length(t.dig) >= 5 and i.cep like t.dig || '%')
          or (select bool_and(public.rv_norm_endereco(concat_ws(' ', i.logradouro, i.numero, i.complemento, i.bairro,
                                                                i.cidade, i.codigo_imobiliaria)) like '%' || w || '%')
                from unnest(t.ws) w))
   order by i.atualizado_em desc
   limit 50
$$;

create or replace function public.rv_buscar_imoveis(busca text)
returns setof public.rv_imoveis language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return query select * from public.rv_buscar_imoveis_base(rv_buscar_imoveis.busca, null);
end $$;

create or replace function public.rv_imob_imoveis(p_imob_id text, busca text default '')
returns setof public.rv_imoveis language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_imob(p_imob_id);
  return query select * from public.rv_buscar_imoveis_base(rv_imob_imoveis.busca, p_imob_id);
end $$;

-- Linha do tempo do imóvel: agendamentos + vistorias do app (pelo imovel_id ou pelo endereço).
-- (primeira versão de public.rv_linha_do_tempo_base retirada deste arquivo: a definição que vale está mais abaixo)

-- (primeira versão de public.rv_linha_do_tempo retirada deste arquivo: a definição que vale está mais abaixo)

-- (primeira versão de public.rv_imob_linha_do_tempo retirada deste arquivo: a definição que vale está mais abaixo)

-- Agenda (portal_agenda): gestor tudo; imobiliária só a dela. Período máximo 92 dias.
create or replace function public.rv_agenda(de date, ate date)
returns setof public.portal_agenda language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  if de is null or ate is null or ate < de or ate - de > 92 then
    raise exception 'Período inválido (máximo de 92 dias).' using errcode = '22023';
  end if;
  return query select a.* from public.portal_agenda a
                where a.dia between rv_agenda.de and rv_agenda.ate order by a.dia, a.inicio;
end $$;

create or replace function public.rv_imob_agenda(p_imob_id text, de date, ate date)
returns setof public.portal_agenda language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_imob(p_imob_id);
  if de is null or ate is null or ate < de or ate - de > 92 then
    raise exception 'Período inválido (máximo de 92 dias).' using errcode = '22023';
  end if;
  return query select a.* from public.portal_agenda a
                where a.dia between rv_imob_agenda.de and rv_imob_agenda.ate
                  and public.rv_agenda_da_imob(p_imob_id, a.imob_id, a.empresa)
                order by a.dia, a.inicio;
end $$;

-- Validações comuns do agendamento. Devolve {tipo, dia, hora}.
-- (primeira versão de public.rv_validar_agendamento retirada deste arquivo: a definição que vale está mais abaixo)

-- Lista de vistorias. situacao null = ainda não concluída no app.
-- (primeira versão de public.rv_vistorias_base retirada deste arquivo: a definição que vale está mais abaixo)

-- (primeira versão de public.rv_vistorias retirada deste arquivo: a definição que vale está mais abaixo)

-- (primeira versão de public.rv_imob_vistorias retirada deste arquivo: a definição que vale está mais abaixo)


-- ---------------------------------------------------------------------
-- 8b. Links externos, contestação, acessos da imobiliária, rotas públicas

create or replace function public.rv_criar_link_interno(p_tipo text, p_papel text, p_vistoria_id uuid,
                                                        p_pessoa_id uuid, p_dias integer)
returns public.rv_links language plpgsql security definer set search_path = '' as $$
declare
  v_sit text;
  v public.rv_links;
begin
  if p_tipo is null or p_tipo not in ('fotos', 'contestacao', 'assinatura') then
    raise exception 'Tipo de link inválido (fotos, contestacao ou assinatura).' using errcode = '22023';
  end if;
  if coalesce(p_papel, 'outro') not in ('inquilino', 'locador', 'imobiliaria', 'outro') then
    raise exception 'Papel inválido (inquilino, locador, imobiliaria ou outro).' using errcode = '22023';
  end if;
  if p_dias is null or p_dias < 1 or p_dias > 10 then
    raise exception 'A validade do link vai de 1 a 10 dias.' using errcode = '22023';
  end if;
  select r.situacao into v_sit from public.rv_revisoes r where r.vistoria_id = p_vistoria_id;
  if v_sit is null or v_sit = 'em_revisao' then
    raise exception 'A vistoria precisa estar liberada para gerar links.' using errcode = 'P0001';
  end if;
  if p_tipo = 'contestacao' and v_sit = 'encerrada' then
    raise exception 'Vistoria encerrada: não aceita mais contestação.' using errcode = 'P0001';
  end if;
  if p_pessoa_id is not null and not exists (select 1 from public.rv_pessoas x where x.id = p_pessoa_id) then
    raise exception 'Pessoa não encontrada.' using errcode = '22023';
  end if;
  insert into public.rv_links (tipo, papel, vistoria_id, pessoa_id, expira_em, criado_por)
  values (p_tipo, coalesce(p_papel, 'outro'), p_vistoria_id, p_pessoa_id, now() + make_interval(days => p_dias),
          coalesce(nullif(public.app_meu_email(), ''), 'sistema'))
  returning * into v;
  return v;
end $$;

create or replace function public.rv_criar_link(tipo text, papel text, vistoria_id uuid, pessoa_id uuid default null,
                                                dias integer default 10)
returns public.rv_links language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return public.rv_criar_link_interno(rv_criar_link.tipo, rv_criar_link.papel, rv_criar_link.vistoria_id,
                                      rv_criar_link.pessoa_id, rv_criar_link.dias);
end $$;

create or replace function public.rv_cancelar_link(link_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  if not exists (select 1 from public.rv_links l where l.id = rv_cancelar_link.link_id) then
    raise exception 'Link não encontrado.' using errcode = 'P0002';
  end if;
  update public.rv_links l set cancelado_em = now()
   where l.id = rv_cancelar_link.link_id and l.cancelado_em is null;
end $$;

create or replace function public.rv_refazer_link(link_id uuid, dias integer default 10)
returns public.rv_links language plpgsql security definer set search_path = '' as $$
declare
  o public.rv_links;
begin
  perform public.rv_exigir_gestor();
  select l.* into o from public.rv_links l where l.id = rv_refazer_link.link_id for update;
  if not found then raise exception 'Link não encontrado.' using errcode = 'P0002'; end if;
  update public.rv_links l set cancelado_em = now() where l.id = o.id and l.cancelado_em is null;
  return public.rv_criar_link_interno(o.tipo, o.papel, o.vistoria_id, o.pessoa_id, rv_refazer_link.dias);
end $$;

-- Links sem o token (gestor ou imobiliária dona da vistoria liberada).
create or replace function public.rv_imob_links(vistoria_id uuid)
returns table (id uuid, tipo text, papel text, criado_em timestamptz, expira_em timestamptz, cancelado_em timestamptz,
               acessos integer, ultimo_acesso timestamptz, ativo boolean)
language sql stable security definer set search_path = '' as $$
  select l.id, l.tipo, l.papel, l.criado_em, l.expira_em, l.cancelado_em, l.acessos, l.ultimo_acesso,
         l.cancelado_em is null and now() < l.expira_em
    from public.rv_links l
   where l.vistoria_id = rv_imob_links.vistoria_id
     and ((select public.app_eh_gestor()) or l.vistoria_id in (select public.rv_vistorias_liberadas_minhas()))
   order by l.criado_em desc
$$;

create or replace function public.rv_responder_apontamento(apontamento_id uuid, resposta_situacao text, resposta text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_c uuid;
  v_vist uuid;
begin
  perform public.rv_exigir_gestor();
  if rv_responder_apontamento.resposta_situacao is null
     or rv_responder_apontamento.resposta_situacao not in ('mantido', 'corrigido', 'revistoria') then
    raise exception 'Resposta inválida (mantido, corrigido ou revistoria).' using errcode = '22023';
  end if;
  update public.rv_apontamentos a
     set resposta = nullif(btrim(coalesce(rv_responder_apontamento.resposta, '')), ''),
         resposta_situacao = rv_responder_apontamento.resposta_situacao,
         respondido_por = public.app_meu_email(), respondido_em = now()
   where a.id = rv_responder_apontamento.apontamento_id and a.substituido_em is null
  returning a.contestacao_id into v_c;
  if v_c is null then raise exception 'Apontamento não encontrado.' using errcode = 'P0002'; end if;
  if not exists (select 1 from public.rv_apontamentos a
                  where a.contestacao_id = v_c and a.substituido_em is null and a.resposta_situacao is null) then
    update public.rv_contestacoes c set situacao = 'respondida'
     where c.id = v_c and c.situacao = 'aberta' returning c.vistoria_id into v_vist;
    if v_vist is not null and not exists (select 1 from public.rv_contestacoes c
                                           where c.vistoria_id = v_vist and c.situacao = 'aberta' and c.enviada_em is not null) then
      update public.rv_revisoes r set situacao = 'liberada', atualizado_em = now()
       where r.vistoria_id = v_vist and r.situacao = 'em_contestacao';
    end if;
  end if;
end $$;

-- Acesso de uma imobiliária (gestor). Cria o usuário como app_definir_acesso faz, ou troca a senha
-- (só de conta já ligada a esta imobiliária ou criada por este painel); conta de outro sistema só é ligada.
create or replace function public.rv_criar_acesso_imob(p_imob_id text, p_email text, p_nome text, p_senha text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_id uuid;
  v_meta jsonb;
  v_atual text;
  v_res text;
begin
  perform public.rv_exigir_gestor();
  if not exists (select 1 from public.portal_imobiliarias i where i.id = p_imob_id) then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  if v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'E-mail inválido.' using errcode = '22023';
  end if;
  if char_length(coalesce(p_senha, '')) < 8 then
    raise exception 'A senha precisa ter pelo menos 8 caracteres.' using errcode = '22023';
  end if;
  if v_email like '%@renovavistoria.com.br' or exists (select 1 from public.gestores g where lower(g.email) = v_email) then
    raise exception 'Este e-mail é da equipe Renova; use outro e-mail para a imobiliária.' using errcode = 'P0001';
  end if;
  select u.id, u.raw_user_meta_data into v_id, v_meta from auth.users u where lower(u.email) = v_email limit 1;
  if v_id is not null then
    select a.imob_id into v_atual from public.portal_imob_acessos a where a.user_id = v_id;
    if v_atual is not null and v_atual <> p_imob_id then
      raise exception 'Este e-mail já está ligado a outra imobiliária (%). Remova esse acesso antes.',
        coalesce((select i.nome from public.portal_imobiliarias i where i.id = v_atual), v_atual) using errcode = 'P0001';
    end if;
    if v_atual = p_imob_id or coalesce(v_meta ->> 'origem', '') = 'painel_rv_imob' then
      update auth.users u set encrypted_password = extensions.crypt(p_senha, extensions.gen_salt('bf')), updated_at = now()
       where u.id = v_id;
      v_res := 'senha trocada';
    else
      v_res := 'vinculado';
    end if;
  else
    v_id := gen_random_uuid();
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                            raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                            confirmation_token, email_change, email_change_token_new, recovery_token)
    values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', v_email,
            extensions.crypt(p_senha, extensions.gen_salt('bf')), now(),
            '{"provider":"email","providers":["email"]}'::jsonb,
            jsonb_build_object('nome', coalesce(p_nome, ''), 'origem', 'painel_rv_imob', 'imob_id', p_imob_id),
            now(), now(), '', '', '', '');
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), v_id, v_id::text,
            jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true),
            'email', null, now(), now());
    v_res := 'criado';
  end if;
  insert into public.portal_imob_acessos (user_id, imob_id, papel) values (v_id, p_imob_id, 'admin')
  on conflict (user_id) do nothing;
  return jsonb_build_object('user_id', v_id, 'email', v_email, 'resultado', v_res);
end $$;

create or replace function public.rv_listar_acessos_imob(p_imob_id text)
returns table (user_id uuid, email text, nome text, papel text, criado_em timestamptz, ultimo_login timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return query select a.user_id, u.email::text, coalesce(u.raw_user_meta_data ->> 'nome', '')::text, a.papel,
                      a.criado_em, u.last_sign_in_at
                 from public.portal_imob_acessos a join auth.users u on u.id = a.user_id
                where a.imob_id = p_imob_id order by u.email;
end $$;

-- Hash do laudo assinado: snapshot do app + correções vigentes.
create or replace function public.rv_hash_laudo(p_vistoria_id uuid)
returns text language sql stable security definer set search_path = '' as $$
  select encode(extensions.digest(convert_to(jsonb_build_object(
           'snapshot', v.snapshot,
           'correcoes', coalesce((select jsonb_agg(jsonb_build_object('item_id', c.item_id, 'texto', c.texto_corrigido,
                                                                      'em', c.em) order by c.em, c.id)
                                    from public.rv_correcoes c
                                   where c.vistoria_id = v.id and c.situacao in ('aplicada', 'aceita')), '[]'::jsonb)
         )::text, 'UTF8'), 'sha256'), 'hex')
    from public.app_vistorias v where v.id = p_vistoria_id
$$;

-- Rotas públicas (só a Edge Function painel-publico, com service role).
create or replace function public.rv_publico_abrir(p_token text, p_ip text, p_agente text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  l public.rv_links;
  v_sit text;
  v_cod text;
begin
  perform public.rv_exigir_servico();
  select x.* into l from public.rv_links x where x.token = p_token;
  if not found then return jsonb_build_object('estado', 'inexistente'); end if;
  insert into public.rv_link_acessos (link_id, ip, agente) values (l.id, left(p_ip, 100), left(p_agente, 500));
  update public.rv_links x set acessos = x.acessos + 1, ultimo_acesso = now() where x.id = l.id;
  if l.cancelado_em is not null then return jsonb_build_object('estado', 'cancelado'); end if;
  if now() >= l.expira_em then return jsonb_build_object('estado', 'expirado'); end if;
  select r.situacao, r.codigo_rv into v_sit, v_cod from public.rv_revisoes r where r.vistoria_id = l.vistoria_id;
  if v_sit is null or v_sit = 'em_revisao' then return jsonb_build_object('estado', 'em_revisao'); end if;
  return jsonb_build_object('estado', 'ok', 'situacao', v_sit, 'codigo_rv', v_cod,
    'link', jsonb_build_object('id', l.id, 'tipo', l.tipo, 'papel', l.papel, 'vistoria_id', l.vistoria_id,
                               'pessoa_id', l.pessoa_id, 'expira_em', l.expira_em));
end $$;

create or replace function public.rv_publico_contestacao(p_link_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_exigir_servico();
  insert into public.rv_contestacoes (link_id, vistoria_id, papel)
  select l.id, l.vistoria_id, l.papel from public.rv_links l where l.id = p_link_id and l.tipo = 'contestacao'
  on conflict (link_id) do nothing;
  return (select jsonb_build_object('id', c.id, 'situacao', c.situacao)
            from public.rv_contestacoes c where c.link_id = p_link_id);
end $$;

-- p_apontamentos: [{ambiente_id, ambiente, item_id, item, texto, fotos:[caminhos]}] (já validados pela função).
create or replace function public.rv_publico_contestar(p_link_id uuid, p_nome text, p_apontamentos jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  c record;
begin
  perform public.rv_exigir_servico();
  select x.* into c from public.rv_contestacoes x where x.link_id = p_link_id for update;
  if not found then raise exception 'Contestação não encontrada.' using errcode = '22023'; end if;
  if c.situacao <> 'aberta' then
    raise exception 'Esta contestação já foi respondida e não pode mais ser alterada.' using errcode = '22023';
  end if;
  if jsonb_typeof(p_apontamentos) is distinct from 'array' or jsonb_array_length(p_apontamentos) = 0 then
    raise exception 'Inclua pelo menos um item contestado.' using errcode = '22023';
  end if;
  -- Reenvio substitui os apontamentos ainda sem resposta (ficam marcados, não somem).
  update public.rv_apontamentos a set substituido_em = now()
   where a.contestacao_id = c.id and a.substituido_em is null and a.resposta_situacao is null;
  begin
    insert into public.rv_apontamentos (contestacao_id, ambiente_id, ambiente, item_id, item, texto, fotos)
    select c.id, coalesce(x ->> 'ambiente_id', ''), coalesce(x ->> 'ambiente', ''), coalesce(x ->> 'item_id', ''),
           coalesce(x ->> 'item', ''), left(coalesce(x ->> 'texto', ''), 2000),
           coalesce(array(select jsonb_array_elements_text(coalesce(x -> 'fotos', '[]'::jsonb))), '{}')
      from jsonb_array_elements(p_apontamentos) x;
  exception when check_violation then
    raise exception 'No máximo 4 fotos por item contestado.' using errcode = '22023';
  end;
  update public.rv_contestacoes x set nome = left(btrim(coalesce(p_nome, '')), 120), enviada_em = now()
   where x.id = c.id;
  update public.rv_revisoes r set situacao = 'em_contestacao', atualizado_em = now()
   where r.vistoria_id = c.vistoria_id and r.situacao = 'liberada';
  return jsonb_build_object('id', c.id, 'enviada_em', now());
end $$;

create or replace function public.rv_publico_assinar(p_link_id uuid, p_nome text, p_documento text, p_ip text, p_agente text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  l public.rv_links;
  a public.rv_assinaturas;
begin
  perform public.rv_exigir_servico();
  select x.* into l from public.rv_links x where x.id = p_link_id;
  if not found or l.tipo <> 'assinatura' then
    raise exception 'Este link não é de assinatura.' using errcode = '22023';
  end if;
  select x.* into a from public.rv_assinaturas x where x.link_id = p_link_id;
  if found then
    return jsonb_build_object('ja_assinado', true, 'assinatura',
      jsonb_build_object('aceite_em', a.aceite_em, 'nome', a.nome, 'hash_snapshot', a.hash_snapshot));
  end if;
  begin
    insert into public.rv_assinaturas (link_id, vistoria_id, pessoa_id, nome, documento, papel, ip, agente, hash_snapshot)
    values (l.id, l.vistoria_id, l.pessoa_id, left(btrim(p_nome), 120), regexp_replace(coalesce(p_documento, ''), '\D', '', 'g'),
            l.papel, left(p_ip, 100), left(p_agente, 500), public.rv_hash_laudo(l.vistoria_id))
    returning * into a;
  exception
    when unique_violation then
      select x.* into a from public.rv_assinaturas x where x.link_id = p_link_id;
      return jsonb_build_object('ja_assinado', true, 'assinatura',
        jsonb_build_object('aceite_em', a.aceite_em, 'nome', a.nome, 'hash_snapshot', a.hash_snapshot));
    when check_violation then
      raise exception 'CPF ou CNPJ inválido.' using errcode = '22023';
  end;
  return jsonb_build_object('ja_assinado', false, 'assinatura',
    jsonb_build_object('aceite_em', a.aceite_em, 'nome', a.nome, 'hash_snapshot', a.hash_snapshot));
end $$;


-- =====================================================================
-- 9. Agendamento: acompanhada × não acompanhada, capacidade por região,
--    código de acompanhamento (RV-AAAA-NNNNN), rescisão e retorno da liberação
-- =====================================================================

alter table public.portal_agenda add column if not exists acompanhada boolean;
alter table public.portal_agenda add column if not exists origem_painel text;
alter table public.portal_agenda add column if not exists codigo_rv text;
-- Garantia locatícia do contrato (agendamento e locação): fianca | caucao | fiador | titulo | sem (null = não informada).
alter table public.portal_agenda add column if not exists garantia text;
alter table public.rv_locacoes add column if not exists garantia text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'portal_agenda_garantia_codigo') then
    alter table public.portal_agenda add constraint portal_agenda_garantia_codigo
      check (garantia is null or garantia in ('fianca', 'caucao', 'fiador', 'titulo', 'sem'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'rv_locacoes_garantia_codigo') then
    alter table public.rv_locacoes add constraint rv_locacoes_garantia_codigo
      check (garantia is null or garantia in ('fianca', 'caucao', 'fiador', 'titulo', 'sem'));
  end if;
end $$;

-- '' / null → null; código válido → igual; outro → erro amigável.
create or replace function public.rv_garantia_codigo(p text)
returns text language plpgsql immutable set search_path = '' as $$
declare v text := nullif(lower(btrim(coalesce(p, ''))), '');
begin
  if v is null or v in ('fianca', 'caucao', 'fiador', 'titulo', 'sem') then return v; end if;
  raise exception 'Garantia inválida (use fianca, caucao, fiador, titulo ou sem).' using errcode = '22023';
end $$;
create unique index if not exists portal_agenda_codigo_rv on public.portal_agenda (codigo_rv) where codigo_rv is not null;
create index if not exists portal_agenda_dia_grupo on public.portal_agenda (dia, grupo);
alter table public.rv_revisoes add column if not exists codigo_rv text;
create sequence if not exists public.rv_codigo_seq;

insert into public.rv_ajustes (chave, valor, atualizado_por) values
  ('limite_por_horario', '5'::jsonb, 'sistema'),
  ('limite_por_periodo', 'null'::jsonb, 'sistema'),
  ('painel_url', '"https://portal.renovavistoria.com.br/painel"'::jsonb, 'sistema')
on conflict (chave) do nothing;

create or replace function public.rv_ajuste_int(p_chave text)
returns integer language sql stable security definer set search_path = '' as $$
  select case when jsonb_typeof(a.valor) = 'number' then (a.valor)::text::integer
              when jsonb_typeof(a.valor) = 'string' and (a.valor #>> '{}') ~ '^\d+$' then (a.valor #>> '{}')::integer
              else null end
    from public.rv_ajustes a where a.chave = p_chave
$$;

create or replace function public.rv_ajuste_txt(p_chave text, p_padrao text)
returns text language sql stable security definer set search_path = '' as $$
  select coalesce((select a.valor #>> '{}' from public.rv_ajustes a where a.chave = p_chave), p_padrao)
$$;

-- Horários fixos (acompanhada) e períodos (não acompanhada).
create or replace function public.rv_horarios()
returns text[] language sql immutable set search_path = '' as $$
  select array['09:00', '10:30', '12:00', '13:00', '14:30', '16:00']
$$;

-- "2026-11-12T10:30" → "10:30"; "Manhã"/"Tarde" → igual; outro → null.
create or replace function public.rv_slot_de(p_inicio text)
returns text language sql immutable set search_path = '' as $$
  select case
           when p_inicio ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}' then substr(p_inicio, 12, 5)
           when public.app_sem_acento(btrim(coalesce(p_inicio, ''))) in ('manha') then 'Manhã'
           when public.app_sem_acento(btrim(coalesce(p_inicio, ''))) in ('tarde') then 'Tarde'
           else null end
$$;

-- Regra do horário: acompanhada (saída sempre) → um dos horários fixos, inicio "AAAA-MM-DDTHH:MM";
-- não acompanhada → período, inicio "Manhã" ou "Tarde" (texto que o app já mostra como está).
create or replace function public.rv_inicio_agendamento(p_dia date, p_hora text, p_acompanhada boolean)
returns text language plpgsql immutable set search_path = '' as $$
declare h text := btrim(coalesce(p_hora, ''));
begin
  if p_acompanhada then
    if h ~ '^\d:\d\d$' then h := '0' || h; end if;
    if not (h = any (public.rv_horarios())) then
      raise exception 'Vistoria acompanhada: escolha um dos horários 09:00, 10:30, 12:00, 13:00, 14:30 ou 16:00.'
        using errcode = '22023';
    end if;
    return to_char(p_dia, 'YYYY-MM-DD') || 'T' || h;
  end if;
  case public.app_sem_acento(h)
    when 'manha' then return 'Manhã';
    when 'tarde' then return 'Tarde';
    else raise exception 'Vistoria não acompanhada: escolha o período Manhã (9:00–11:30) ou Tarde (13:00–16:00).'
           using errcode = '22023';
  end case;
end $$;

-- Hora aproximada do início (para vistoria_em da rescisão): período → 09:00 / 13:00.
create or replace function public.rv_inicio_ts(p_dia date, p_inicio text)
returns timestamptz language sql stable set search_path = '' as $$
  select (p_dia + (case public.rv_slot_de(p_inicio) when 'Manhã' then '09:00' when 'Tarde' then '13:00'
                     else coalesce(public.rv_slot_de(p_inicio), '09:00') end)::time)
         at time zone 'America/Sao_Paulo'
$$;

-- Capacidade: no máximo N (rv_ajustes.limite_por_horario, padrão 5) por horário, por dia e região
-- (portal_agenda.grupo — a região usada pelo painel atual), somando TODAS as imobiliárias e os dois painéis.
-- Períodos: rv_ajustes.limite_por_periodo (null = sem limite). Trava (advisory lock) evita corrida.
create or replace function public.rv_conferir_capacidade(p_dia date, p_grupo text, p_inicio text, p_ignorar_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_slot text := public.rv_slot_de(p_inicio);
  v_lim integer;
  v_n integer;
begin
  if v_slot is null or p_dia is null then return; end if;
  v_lim := case when v_slot in ('Manhã', 'Tarde') then public.rv_ajuste_int('limite_por_periodo')
                else coalesce(public.rv_ajuste_int('limite_por_horario'), 5) end;
  if v_lim is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended('rv_agenda|' || p_dia || '|' || coalesce(p_grupo, '') || '|' || v_slot, 0));
  select count(*) into v_n from public.portal_agenda a
   where a.dia = p_dia and a.grupo is not distinct from p_grupo and public.rv_slot_de(a.inicio) = v_slot
     and a.id is distinct from p_ignorar_id;
  if v_n >= v_lim then
    if v_slot in ('Manhã', 'Tarde') then
      raise exception 'Período % de % já tem % vistorias na região %. Escolha outro período ou dia.',
        v_slot, to_char(p_dia, 'DD/MM'), v_n, coalesce(p_grupo, '?') using errcode = 'P0001';
    end if;
    raise exception 'Horário % de % já tem % vistorias na região %. Escolha outro horário.',
      v_slot, to_char(p_dia, 'DD/MM'), v_n, coalesce(p_grupo, '?') using errcode = 'P0001';
  end if;
end $$;

create or replace function public.rv_gerar_codigo_rv(p_dia date)
returns text language sql volatile security definer set search_path = '' as $$
  select 'RV-' || to_char(coalesce(p_dia, current_date), 'YYYY') || '-' || lpad(nextval('public.rv_codigo_seq')::text, 5, '0')
$$;

-- Gatilho em portal_agenda: só age nas linhas do painel novo (origem_painel = 'rv'); o painel atual nunca é bloqueado.
create or replace function public.rv_portal_agenda_antes()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.origem_painel is distinct from 'rv' then return new; end if;
  if new.codigo_rv is null then new.codigo_rv := public.rv_gerar_codigo_rv(new.dia); end if;
  if tg_op = 'INSERT' or new.dia is distinct from old.dia or new.inicio is distinct from old.inicio
     or new.grupo is distinct from old.grupo then
    perform public.rv_conferir_capacidade(new.dia, new.grupo, new.inicio, new.id);
  end if;
  return new;
end $$;

-- Vagas do dia/região: os 6 horários + Manhã/Tarde (conta as linhas dos dois painéis).
create or replace function public.rv_vagas(p_dia date, p_regiao text)
returns table (slot text, tipo text, ocupadas integer, limite integer, livre integer)
language plpgsql stable security definer set search_path = '' as $$
declare v_lh integer := coalesce(public.rv_ajuste_int('limite_por_horario'), 5);
        v_lp integer := public.rv_ajuste_int('limite_por_periodo');
begin
  if not (coalesce(public.app_eh_gestor(), false) or public.rv_eh_imob()) then
    raise exception 'Sem acesso ao painel Renova.' using errcode = '42501';
  end if;
  return query
  with s as (
    select h as slot, 'horario'::text as tipo, o as ordem from unnest(public.rv_horarios()) with ordinality x(h, o)
    union all select 'Manhã', 'periodo', 7 union all select 'Tarde', 'periodo', 8),
  c as (select public.rv_slot_de(a.inicio) as slot, count(*)::integer as n from public.portal_agenda a
         where a.dia = p_dia and a.grupo is not distinct from p_regiao group by 1)
  select s.slot, s.tipo, coalesce(c.n, 0),
         case when s.tipo = 'horario' then v_lh else v_lp end,
         case when (case when s.tipo = 'horario' then v_lh else v_lp end) is null then null
              else greatest(0, (case when s.tipo = 'horario' then v_lh else v_lp end) - coalesce(c.n, 0)) end
    from s left join c on c.slot = s.slot order by s.ordem;
end $$;

-- Regiões (grupos) existentes, para o seletor.
create or replace function public.rv_regioes()
returns table (regiao text) language sql stable security definer set search_path = '' as $$
  select distinct a.grupo from public.portal_agenda a where a.grupo is not null
  union select 'PIRACICABA' union select 'SOROCABA' union select 'LIMEIRAPAULINIA' union select 'CERQUILHO E TIETÊ'
  order by 1
$$;

-- Validações comuns do agendamento → {tipo, dia, inicio, acompanhada}.
create or replace function public.rv_validar_agendamento(p jsonb)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_tipo text := upper(public.app_sem_acento(btrim(coalesce(p ->> 'tipo', ''))));
  v_dia date;
  v_acomp boolean;
begin
  if v_tipo not in ('ENTRADA', 'SAIDA', 'REVISTORIA', 'CONSTATACAO') then
    raise exception 'Tipo inválido (ENTRADA, SAIDA, REVISTORIA ou CONSTATACAO).' using errcode = '22023';
  end if;
  begin
    v_dia := (p ->> 'dia')::date;
  exception when others then
    v_dia := null;
  end;
  if v_dia is null then raise exception 'Data inválida.' using errcode = '22023'; end if;
  v_acomp := v_tipo = 'SAIDA' or coalesce(nullif(p ->> 'acompanhada', '')::boolean, false);
  if nullif(p ->> 'mobilia', '') is not null and p ->> 'mobilia' not in ('sem', 'semi', 'mobiliado') then
    raise exception 'Mobília inválida (sem, semi ou mobiliado).' using errcode = '22023';
  end if;
  if nullif(p ->> 'chaves_local', '') is not null
     and p ->> 'chaves_local' not in ('imobiliaria', 'portaria', 'inquilino', 'cofre', 'outro') then
    raise exception 'Local das chaves inválido.' using errcode = '22023';
  end if;
  return jsonb_build_object('tipo', v_tipo, 'dia', v_dia, 'acompanhada', v_acomp,
                            'inicio', public.rv_inicio_agendamento(v_dia, p ->> 'hora', v_acomp));
end $$;

-- Cria/edita agendamento (gestor).
create or replace function public.rv_salvar_agendamento(dados jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  p jsonb := rv_salvar_agendamento.dados;
  val jsonb;
  v_id text := nullif(p ->> 'id', '');
  im record;
  v_imob text := nullif(p ->> 'imob_id', '');
  v_empresa text;
  v_vist text := nullif(lower(btrim(coalesce(p ->> 'vist_email', ''))), '');
  v_vnome text;
  v_mob text := nullif(p ->> 'mobilia', '');
  v_end text;
  v_m2 numeric;
  v_grupo text;
  v_gar text := public.rv_garantia_codigo(p ->> 'garantia');
  v_locacao uuid;
begin
  perform public.rv_exigir_gestor();
  val := public.rv_validar_agendamento(p);
  begin
    v_locacao := nullif(p ->> 'locacao_id', '')::uuid;
  exception when others then
    raise exception 'Locação inválida.' using errcode = '22023';
  end;
  begin
    select i.* into im from public.rv_imoveis i where i.id = nullif(p ->> 'imovel_id', '')::uuid;
  exception when others then
    raise exception 'Imóvel inválido.' using errcode = '22023';
  end;
  if im.id is null then raise exception 'Escolha o imóvel do agendamento.' using errcode = '22023'; end if;
  if v_imob is not null then
    select i.nome into v_empresa from public.portal_imobiliarias i where i.id = v_imob;
    if v_empresa is null then raise exception 'Imobiliária não encontrada.' using errcode = '22023'; end if;
  end if;
  if v_vist is not null then
    select m.nome into v_vnome from public.portal_membros m where lower(m.email) = v_vist limit 1;
    if v_vnome is null then raise exception 'Vistoriador não encontrado.' using errcode = '22023'; end if;
  end if;
  begin
    v_m2 := coalesce(nullif(p ->> 'm2', '')::numeric, im.m2);
  exception when others then
    raise exception 'Metragem inválida.' using errcode = '22023';
  end;
  v_mob := coalesce(v_mob, im.mobilia);
  v_end := public.rv_endereco_texto(im.id);
  if v_id is null then
    v_grupo := coalesce(nullif(p ->> 'grupo', ''), public.rv_grupo_da_imob(v_imob));
    perform public.rv_conferir_capacidade((val ->> 'dia')::date, v_grupo, val ->> 'inicio', null);
    v_id := 'rv-' || encode(extensions.gen_random_bytes(12), 'hex');
    insert into public.portal_agenda (id, dia, grupo, empresa, imovel, tipo, inicio, bairro, cidade, vist_email, vist_nome,
                                      obs, m2, mobiliado, geo_lat, geo_lng, origem_id, imovel_id, mobilia, planejados,
                                      chaves_local, chaves_contato, locacao_id, imob_id, acompanhada, origem_painel, codigo_rv,
                                      garantia)
    values (v_id, (val ->> 'dia')::date, v_grupo, v_empresa, v_end, val ->> 'tipo', val ->> 'inicio',
            nullif(im.bairro, ''), nullif(im.cidade, ''), v_vist, v_vnome,
            nullif(btrim(coalesce(p ->> 'obs', '')), ''), v_m2,
            case when v_mob is null then null else v_mob <> 'sem' end, im.lat, im.lng,
            nullif(p ->> 'origem_id', ''), im.id, v_mob,
            coalesce(nullif(p ->> 'planejados', '')::boolean, im.planejados),
            nullif(p ->> 'chaves_local', ''), nullif(btrim(coalesce(p ->> 'chaves_contato', '')), ''),
            v_locacao, v_imob, (val ->> 'acompanhada')::boolean, 'rv',
            public.rv_gerar_codigo_rv((val ->> 'dia')::date),
            coalesce(v_gar, (select l.garantia from public.rv_locacoes l where l.id = v_locacao)));
  else
    select coalesce(nullif(p ->> 'grupo', ''), case when a.imob_id is distinct from v_imob
                                                    then public.rv_grupo_da_imob(v_imob) else a.grupo end)
      into v_grupo from public.portal_agenda a where a.id = v_id;
    if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
    perform public.rv_conferir_capacidade((val ->> 'dia')::date, v_grupo, val ->> 'inicio', v_id);
    update public.portal_agenda a set
      dia = (val ->> 'dia')::date, grupo = v_grupo,
      empresa = v_empresa, imovel = v_end, tipo = val ->> 'tipo', inicio = val ->> 'inicio',
      bairro = nullif(im.bairro, ''), cidade = nullif(im.cidade, ''), vist_email = v_vist, vist_nome = v_vnome,
      obs = nullif(btrim(coalesce(p ->> 'obs', '')), ''), m2 = v_m2,
      mobiliado = case when v_mob is null then null else v_mob <> 'sem' end,
      geo_lat = case when a.imovel is distinct from v_end then im.lat else coalesce(a.geo_lat, im.lat) end,
      geo_lng = case when a.imovel is distinct from v_end then im.lng else coalesce(a.geo_lng, im.lng) end,
      geo_tentado = case when a.imovel is distinct from v_end then false else a.geo_tentado end,
      origem_id = case when p ? 'origem_id' then nullif(p ->> 'origem_id', '') else a.origem_id end,
      imovel_id = im.id, mobilia = v_mob,
      planejados = coalesce(nullif(p ->> 'planejados', '')::boolean, im.planejados),
      chaves_local = nullif(p ->> 'chaves_local', ''),
      chaves_contato = nullif(btrim(coalesce(p ->> 'chaves_contato', '')), ''),
      locacao_id = v_locacao,
      garantia = case when p ? 'garantia' then v_gar else a.garantia end,
      imob_id = v_imob, acompanhada = (val ->> 'acompanhada')::boolean,
      origem_painel = coalesce(a.origem_painel, 'rv'),
      codigo_rv = coalesce(a.codigo_rv, public.rv_gerar_codigo_rv((val ->> 'dia')::date)),
      atualizado = now()
     where a.id = v_id;
  end if;
  -- a garantia é do contrato: replica na locação ligada (só quando veio no pedido)
  if p ? 'garantia' and v_locacao is not null then
    update public.rv_locacoes l set garantia = v_gar where l.id = v_locacao;
  end if;
  return v_id;
end $$;

-- Pedido da imobiliária (única escrita dela). Sem vistoriador (a Renova distribui).
create or replace function public.rv_imob_agendar(p_imob_id text, p_dados jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  val jsonb;
  v_im uuid;
  im record;
  v_empresa text;
  v_id text;
  v_mob text;
  v_obs text;
  v_grupo text;
begin
  perform public.rv_exigir_imob(p_imob_id);
  select i.nome into v_empresa from public.portal_imobiliarias i where i.id = p_imob_id;
  if v_empresa is null then raise exception 'Imobiliária não encontrada.' using errcode = 'P0002'; end if;
  val := public.rv_validar_agendamento(p_dados);
  if (val ->> 'dia')::date < (now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'A data do agendamento já passou.' using errcode = '22023';
  end if;
  if nullif(p_dados ->> 'imovel_id', '') is not null then
    begin
      v_im := (p_dados ->> 'imovel_id')::uuid;
    exception when others then
      raise exception 'Imóvel inválido.' using errcode = '22023';
    end;
    if not public.rv_imovel_da_imob(v_im, p_imob_id) then
      raise exception 'Imóvel não encontrado.' using errcode = 'P0002';
    end if;
  else
    if jsonb_typeof(p_dados -> 'imovel') is distinct from 'object' then
      raise exception 'Informe o endereço do imóvel.' using errcode = '22023';
    end if;
    v_im := public.rv_upsert_imovel_interno((p_dados -> 'imovel') - 'id' || jsonb_build_object('imob_id', p_imob_id), 'preencher');
  end if;
  perform public.rv_upsert_imovel_interno(jsonb_strip_nulls(jsonb_build_object(
            'id', v_im, 'imob_id', p_imob_id, 'm2', p_dados -> 'm2', 'mobilia', p_dados -> 'mobilia',
            'planejados', p_dados -> 'planejados')), 'preencher');
  select i.* into im from public.rv_imoveis i where i.id = v_im;
  v_mob := coalesce(nullif(p_dados ->> 'mobilia', ''), im.mobilia);
  v_obs := concat_ws(' · ',
             nullif(btrim(coalesce(p_dados ->> 'obs', '')), ''),
             'Inquilino: ' || nullif(btrim(coalesce(p_dados ->> 'inquilino', '')), ''),
             'Locador: ' || nullif(btrim(coalesce(p_dados ->> 'locador', '')), ''),
             'Pedido pela imobiliária (' || public.app_meu_email() || ')');
  v_grupo := public.rv_grupo_da_imob(p_imob_id);
  perform public.rv_conferir_capacidade((val ->> 'dia')::date, v_grupo, val ->> 'inicio', null);
  v_id := 'rv-' || encode(extensions.gen_random_bytes(12), 'hex');
  insert into public.portal_agenda (id, dia, grupo, empresa, imovel, tipo, inicio, bairro, cidade, vist_email, vist_nome,
                                    obs, m2, mobiliado, geo_lat, geo_lng, imovel_id, mobilia, planejados,
                                    chaves_local, chaves_contato, imob_id, acompanhada, origem_painel, codigo_rv, garantia)
  values (v_id, (val ->> 'dia')::date, v_grupo, v_empresa, public.rv_endereco_texto(im.id),
          val ->> 'tipo', val ->> 'inicio', nullif(im.bairro, ''), nullif(im.cidade, ''),
          null, null, v_obs, coalesce(nullif(p_dados ->> 'm2', '')::numeric, im.m2),
          case when v_mob is null then null else v_mob <> 'sem' end, im.lat, im.lng, im.id, v_mob,
          coalesce(nullif(p_dados ->> 'planejados', '')::boolean, im.planejados),
          nullif(p_dados ->> 'chaves_local', ''), nullif(btrim(coalesce(p_dados ->> 'chaves_contato', '')), ''),
          p_imob_id, (val ->> 'acompanhada')::boolean, 'rv', public.rv_gerar_codigo_rv((val ->> 'dia')::date),
          public.rv_garantia_codigo(p_dados ->> 'garantia'));
  return v_id;
end $$;

-- Atribuir (ou tirar, com email null) o vistoriador de um agendamento (gestor).
create or replace function public.rv_atribuir_vistoriador(agenda_id text, email text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_email text := nullif(lower(btrim(coalesce(rv_atribuir_vistoriador.email, ''))), '');
  v_nome text;
begin
  perform public.rv_exigir_gestor();
  if v_email is not null then
    select m.nome into v_nome from public.portal_membros m where lower(m.email) = v_email and m.ativo limit 1;
    if v_nome is null then raise exception 'Vistoriador não encontrado.' using errcode = '22023'; end if;
  end if;
  update public.portal_agenda a set vist_email = v_email, vist_nome = v_nome, atualizado = now()
   where a.id = rv_atribuir_vistoriador.agenda_id;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
end $$;

-- Código para um agendamento antigo (painel atual), sob demanda (gestor).
create or replace function public.rv_codigo_para_agenda(agenda_id text)
returns text language plpgsql security definer set search_path = '' as $$
declare v text;
begin
  perform public.rv_exigir_gestor();
  update public.portal_agenda a set codigo_rv = coalesce(a.codigo_rv, public.rv_gerar_codigo_rv(a.dia))
   where a.id = rv_codigo_para_agenda.agenda_id returning a.codigo_rv into v;
  if v is null then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  update public.rv_revisoes r set codigo_rv = v
    from public.app_vistorias x where x.id = r.vistoria_id and x.agenda_id = rv_codigo_para_agenda.agenda_id
     and r.codigo_rv is null;
  return v;
end $$;

-- rv_revisoes ganha o código do agendamento.
create or replace function public.rv_garantir_revisao(p_vistoria_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v record;
  a record;
  v_imovel uuid;
  v_imob text;
  v_codigo text;
begin
  select x.id, x.agenda_id, x.snapshot into v from public.app_vistorias x where x.id = p_vistoria_id;
  if not found then return; end if;
  if v.agenda_id is not null then
    select g.imovel_id, g.imob_id, g.empresa, g.codigo_rv into a from public.portal_agenda g where g.id = v.agenda_id;
    if found then
      v_imovel := a.imovel_id;
      v_imob := coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa));
      v_codigo := a.codigo_rv;
    end if;
  end if;
  if v_imob is null and v_imovel is not null then
    select i.imob_id into v_imob from public.rv_imoveis i where i.id = v_imovel;
  end if;
  if v_imob is null then
    v_imob := public.rv_imob_por_nome(v.snapshot -> 'vistoria' ->> 'solicitante');
  end if;
  insert into public.rv_revisoes as r (vistoria_id, imovel_id, imob_id, codigo_rv)
  values (p_vistoria_id, v_imovel, v_imob, v_codigo)
  on conflict on constraint rv_revisoes_pkey do update
    set imovel_id = coalesce(r.imovel_id, excluded.imovel_id),
        imob_id = coalesce(r.imob_id, excluded.imob_id),
        codigo_rv = coalesce(r.codigo_rv, excluded.codigo_rv);
end $$;


-- 9c. Rescisão (portal_rescisoes) → agendamento de saída; retorno da liberação.

-- "Rua X, 123 - Apto 4" → {logradouro, numero, complemento}.
create or replace function public.rv_partes_endereco(p text)
returns jsonb language sql immutable set search_path = '' as $$
  with m as (select regexp_match(btrim(coalesce(p, '')),
                    '^(.+?)\s*,\s*(?:n[º°o.]*\s*)?([0-9]+[a-zA-Z]?|s/?n)\s*(?:[-–,/]\s*(.*))?$', 'i') as g)
  select case when m.g is null then jsonb_build_object('logradouro', btrim(coalesce(p, '')), 'numero', '', 'complemento', '')
              else jsonb_build_object('logradouro', btrim(m.g[1]), 'numero', btrim(m.g[2]),
                                      'complemento', btrim(coalesce(m.g[3], ''))) end
    from m
$$;

-- Pessoa do cadastro único (por CPF/CNPJ válido em dígitos; senão por e-mail; senão nova).
create or replace function public.rv_pessoa_upsert(p_nome text, p_doc text, p_email text, p_whats text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_doc text := regexp_replace(coalesce(p_doc, ''), '\D', '', 'g');
  v_email text := nullif(lower(btrim(coalesce(p_email, ''))), '');
  v_id uuid;
begin
  if btrim(coalesce(p_nome, '')) = '' then return null; end if;
  if length(v_doc) not in (11, 14) then v_doc := null; end if;
  if v_doc is not null then select x.id into v_id from public.rv_pessoas x where x.documento = v_doc limit 1; end if;
  if v_id is null and v_email is not null then
    select x.id into v_id from public.rv_pessoas x where x.email = v_email limit 1;
  end if;
  if v_id is null then
    insert into public.rv_pessoas (nome, documento, email, whats) values (btrim(p_nome), v_doc, v_email, p_whats)
    returning id into v_id;
  else
    update public.rv_pessoas x set documento = coalesce(x.documento, v_doc), email = coalesce(x.email, v_email),
                                   whats = coalesce(x.whats, nullif(regexp_replace(coalesce(p_whats, ''), '[^0-9+]', '', 'g'), ''))
     where x.id = v_id;
  end if;
  return v_id;
end $$;

-- Agenda a vistoria de SAÍDA de uma rescisão (gestor ou a imobiliária dona). Acompanhada: horário fixo.
create or replace function public.rv_agendar_da_rescisao(p_rescisao_id uuid, p_dia date, p_inicio text,
                                                         p_vistoriador_email text default null, p_obs text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r record;
  v_gestor boolean := coalesce(public.app_eh_gestor(), false);
  e jsonb;
  v_im uuid;
  im record;
  v_inq uuid;
  v_loc uuid;
  v_locacao uuid;
  v_inicio text;
  v_grupo text;
  v_id text;
  v_cod text;
  v_vist text := nullif(lower(btrim(coalesce(p_vistoriador_email, ''))), '');
  v_vnome text;
  v_empresa text;
begin
  select x.* into r from public.portal_rescisoes x where x.id = p_rescisao_id for update;
  if not found then raise exception 'Rescisão não encontrada.' using errcode = 'P0002'; end if;
  if not v_gestor and not coalesce(r.imob_id in (select public.rv_minhas_imobs()), false) then
    raise exception 'Sem acesso a esta rescisão.' using errcode = '42501';
  end if;
  if r.status = 'cancelada' then raise exception 'Esta rescisão está cancelada.' using errcode = 'P0001'; end if;
  if r.agenda_id is not null and exists (select 1 from public.portal_agenda a where a.id = r.agenda_id) then
    raise exception 'Esta rescisão já tem vistoria agendada (%).',
      coalesce((select a.codigo_rv from public.portal_agenda a where a.id = r.agenda_id), r.agenda_id) using errcode = 'P0001';
  end if;
  if p_dia is null or p_dia < (now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'Data inválida ou já passou.' using errcode = '22023';
  end if;
  v_inicio := public.rv_inicio_agendamento(p_dia, p_inicio, true);
  if v_vist is not null then
    if not v_gestor then raise exception 'Só a Renova escolhe o vistoriador.' using errcode = '42501'; end if;
    select m.nome into v_vnome from public.portal_membros m where lower(m.email) = v_vist and m.ativo limit 1;
    if v_vnome is null then raise exception 'Vistoriador não encontrado.' using errcode = '22023'; end if;
  end if;
  e := public.rv_partes_endereco(r.imovel);
  v_im := public.rv_upsert_imovel_interno(jsonb_build_object(
            'logradouro', e ->> 'logradouro', 'numero', e ->> 'numero', 'complemento', e ->> 'complemento',
            'cidade', coalesce(r.cidade, ''), 'imob_id', r.imob_id), 'preencher');
  v_inq := public.rv_pessoa_upsert(r.inq_nome, r.inq_cpf, r.inq_email, r.inq_whats);
  v_loc := public.rv_pessoa_upsert(r.loc_nome, r.loc_cpf, r.loc_email, r.loc_whats);
  select l.id into v_locacao from public.rv_locacoes l
   where l.imovel_id = v_im and l.inquilino_id is not distinct from v_inq and l.ativo limit 1;
  if v_locacao is null then
    insert into public.rv_locacoes (imovel_id, imob_id, inquilino_id, locador_id, contrato, ativo)
    values (v_im, r.imob_id, v_inq, v_loc, r.contrato, true) returning id into v_locacao;
  end if;
  select i.nome into v_empresa from public.portal_imobiliarias i where i.id = r.imob_id;
  v_grupo := public.rv_grupo_da_imob(r.imob_id);
  perform public.rv_conferir_capacidade(p_dia, v_grupo, v_inicio, null);
  select i.* into im from public.rv_imoveis i where i.id = v_im;
  v_id := 'rv-' || encode(extensions.gen_random_bytes(12), 'hex');
  v_cod := public.rv_gerar_codigo_rv(p_dia);
  insert into public.portal_agenda (id, dia, grupo, empresa, imovel, tipo, inicio, bairro, cidade, vist_email, vist_nome,
                                    obs, m2, mobiliado, geo_lat, geo_lng, imovel_id, mobilia, planejados, locacao_id,
                                    imob_id, acompanhada, origem_painel, codigo_rv)
  values (v_id, p_dia, v_grupo, v_empresa, public.rv_endereco_texto(v_im), 'SAIDA', v_inicio,
          nullif(im.bairro, ''), coalesce(nullif(im.cidade, ''), r.cidade), v_vist, v_vnome,
          concat_ws(' · ', nullif(btrim(coalesce(p_obs, '')), ''), 'Rescisão nº ' || r.numero),
          im.m2, case when im.mobilia is null then null else im.mobilia <> 'sem' end, im.lat, im.lng, v_im,
          im.mobilia, im.planejados, v_locacao, r.imob_id, true, 'rv', v_cod);
  -- Volta para a rescisão: só agenda_id e vistoria_em.
  update public.portal_rescisoes x set agenda_id = v_id, vistoria_em = public.rv_inicio_ts(p_dia, v_inicio)
   where x.id = r.id;
  insert into public.portal_rescisao_eventos (rescisao_id, tipo, autor_tipo, autor_nome, texto)
  values (r.id, 'etapa', case when v_gestor then 'renova' else 'imobiliaria' end,
          coalesce(nullif(public.app_meu_email(), ''), 'Renova'),
          'Vistoria de saída agendada para ' || to_char(p_dia, 'DD/MM/YYYY') || ', ' || substr(v_inicio, 12, 5)
          || coalesce('. Vistoriador: ' || v_vnome, '') || '. Código ' || v_cod || '.');
  return jsonb_build_object('agenda_id', v_id, 'codigo_rv', v_cod, 'imovel_id', v_im, 'locacao_id', v_locacao,
                            'inicio', v_inicio);
end $$;
-- Mesma coisa + garantia locatícia (fianca | caucao | fiador | titulo | sem). Sobrecarga com p_garantia OBRIGATÓRIO
-- (sem default, para não ficar ambígua com a de 5 parâmetros): agenda pela original e grava a garantia na agenda
-- e na locação criada/encontrada.
create or replace function public.rv_agendar_da_rescisao(p_rescisao_id uuid, p_dia date, p_inicio text,
                                                         p_vistoriador_email text, p_obs text, p_garantia text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_gar text := public.rv_garantia_codigo(p_garantia);
  r jsonb;
begin
  r := public.rv_agendar_da_rescisao(p_rescisao_id, p_dia, p_inicio, p_vistoriador_email, p_obs);
  if v_gar is not null then
    update public.portal_agenda a set garantia = v_gar where a.id = r ->> 'agenda_id';
    update public.rv_locacoes l set garantia = v_gar where l.id = (r ->> 'locacao_id')::uuid;
  end if;
  return r || jsonb_build_object('garantia', v_gar);
end $$;

create or replace function public.rv_listar_rescisoes(p_situacao text default null)
returns table (id uuid, numero bigint, imob_id text, imobiliaria text, imovel text, cidade text, contrato text,
               inq_nome text, inq_whats text, inq_email text, loc_nome text, loc_whats text, loc_email text,
               data_aviso date, data_limite date, data_desocupacao date, vistoria_em timestamptz, agenda_id text,
               codigo_rv text, vist_email text, etapa text, status text, laudo_liberado_em timestamptz,
               laudo_url text, criado_em timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not (coalesce(public.app_eh_gestor(), false) or public.rv_eh_imob()) then
    raise exception 'Sem acesso ao painel Renova.' using errcode = '42501';
  end if;
  return query
  select r.id, r.numero, r.imob_id, i.nome, r.imovel, r.cidade, r.contrato, r.inq_nome, r.inq_whats, r.inq_email,
         r.loc_nome, r.loc_whats, r.loc_email, r.data_aviso, r.data_limite, r.data_desocupacao, r.vistoria_em,
         r.agenda_id, a.codigo_rv, coalesce(a.vist_email, r.vist_email), r.etapa, r.status, r.laudo_liberado_em,
         r.laudo_url, r.criado_em
    from public.portal_rescisoes r
    left join public.portal_imobiliarias i on i.id = r.imob_id
    left join public.portal_agenda a on a.id = r.agenda_id
   where (coalesce(public.app_eh_gestor(), false) or r.imob_id in (select public.rv_minhas_imobs()))
     and (p_situacao is null or p_situacao = '' or r.status = p_situacao)
   order by r.criado_em desc;
end $$;

-- Depois de liberar (manual ou IA): se o agendamento veio de uma rescisão, avisa a rescisão.
create or replace function public.rv_pos_liberacao(p_vistoria_id uuid, p_autor text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_agenda text;
  v_cod text;
  v_url text;
  rid uuid;
begin
  begin
    select x.agenda_id into v_agenda from public.app_vistorias x where x.id = p_vistoria_id;
    if v_agenda is null then return; end if;
    select coalesce(rv.codigo_rv, (select a.codigo_rv from public.portal_agenda a where a.id = v_agenda))
      into v_cod from public.rv_revisoes rv where rv.vistoria_id = p_vistoria_id;
    v_url := rtrim(public.rv_ajuste_txt('painel_url', 'https://portal.renovavistoria.com.br/painel'), '/')
             || '/vistorias/' || p_vistoria_id || '/laudo';
    for rid in select pr.id from public.portal_rescisoes pr where pr.agenda_id = v_agenda loop
      update public.portal_rescisoes x set laudo_liberado_em = now(), laudo_url = v_url where x.id = rid;
      insert into public.portal_rescisao_eventos (rescisao_id, tipo, autor_tipo, autor_nome, texto)
      values (rid, 'vistoria', 'renova', coalesce(nullif(p_autor, ''), 'Renova'),
              'Laudo de saída liberado · ' || coalesce(v_cod, 'sem código') || '. A cópia está disponível no painel Renova.');
    end loop;
  exception when others then
    raise warning 'rv_pos_liberacao: %', sqlerrm;
  end;
end $$;

create or replace function public.rv_liberar(vistoria_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid := rv_liberar.vistoria_id;
  r record;
  b jsonb;
begin
  perform public.rv_exigir_gestor();
  perform public.rv_garantir_revisao(v_id);
  select x.* into r from public.rv_revisoes x where x.vistoria_id = v_id for update;
  if not found then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0002';
  end if;
  if r.situacao <> 'em_revisao' then
    return jsonb_build_object('ok', true, 'ja_liberada', true, 'situacao', r.situacao, 'codigo_rv', r.codigo_rv,
                              'liberada_em', r.liberada_em, 'revisor_email', r.revisor_email);
  end if;
  b := public.rv_bloqueios_interno(v_id);
  if not (b ->> 'pode')::boolean then
    raise exception 'Não é possível liberar: %',
      (select string_agg(x ->> 'mensagem', ' ') from jsonb_array_elements(b -> 'bloqueios') x)
      using errcode = 'P0001', detail = (b -> 'bloqueios')::text;
  end if;
  update public.rv_revisoes x
     set situacao = 'liberada', revisor_email = public.app_meu_email(), liberada_em = now(), atualizado_em = now()
   where x.vistoria_id = v_id;
  perform public.rv_pos_liberacao(v_id, public.app_meu_email());
  return jsonb_build_object('ok', true, 'ja_liberada', false, 'situacao', 'liberada', 'codigo_rv', r.codigo_rv,
                            'liberada_em', now(), 'revisor_email', public.app_meu_email());
end $$;

create or replace function public.rv_ia_tentar_liberar(p_vistoria_id uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  v_sit text;
  s jsonb;
begin
  if not public.rv_ajuste_bool('liberacao_automatica', true) then return false; end if;
  select x.situacao into v_sit from public.rv_revisoes x where x.vistoria_id = p_vistoria_id for update;
  if v_sit is distinct from 'em_revisao' then return false; end if;
  s := public.rv_ia_situacao(p_vistoria_id);
  if jsonb_array_length(s -> 'rodando') > 0 then return false; end if;
  if not (public.rv_bloqueios_interno(p_vistoria_id) ->> 'pode')::boolean then return false; end if;
  update public.rv_revisoes x
     set situacao = 'liberada', revisor_email = 'IA', liberada_em = now(), atualizado_em = now()
   where x.vistoria_id = p_vistoria_id;
  perform public.rv_pos_liberacao(p_vistoria_id, 'IA');
  return true;
end $$;


-- 9b. Gatilho em portal_agenda (só linhas do painel novo: origem_painel = 'rv').
create or replace trigger rv_portal_agenda_antes
  before insert or update on public.portal_agenda
  for each row execute function public.rv_portal_agenda_antes();

-- 9d. As primeiras versões das listas (sem codigo_rv) foram renomeadas para *_obsoleto_*_v1
-- (mudar o tipo de retorno exigiria DROP). Ficam sem permissão para ninguém além do dono.
-- alter function public.rv_vistorias_base(text, text, text, text, integer) rename to rv_obsoleto_vistorias_base_v1;
-- alter function public.rv_vistorias(text, text, text, integer) rename to rv_obsoleto_vistorias_v1;
-- alter function public.rv_imob_vistorias(text, text, integer) rename to rv_obsoleto_imob_vistorias_v1;
-- alter function public.rv_linha_do_tempo_base(uuid) rename to rv_obsoleto_linha_do_tempo_base_v1;
-- alter function public.rv_linha_do_tempo(uuid) rename to rv_obsoleto_linha_do_tempo_v1;
-- alter function public.rv_imob_linha_do_tempo(text, uuid) rename to rv_obsoleto_imob_linha_do_tempo_v1;
-- (num banco novo, aplique só as versões abaixo; as de 8a acima ficam substituídas.)

-- 9e. Listas com o código de acompanhamento.
create or replace function public.rv_linha_do_tempo_base(p_imovel_id uuid)
returns table (quando timestamptz, fonte text, id text, tipo text, situacao text, vistoriador text, endereco text,
               imobiliaria text, vistoria_id uuid, codigo_rv text, imob_id text, liberada boolean)
language sql stable security definer set search_path = '' as $$
  with im as (
    select i.id, public.rv_norm_endereco(i.logradouro) || public.rv_norm_endereco(i.numero) as base,
           public.rv_norm_endereco(i.complemento) as comp
      from public.rv_imoveis i where i.id = p_imovel_id),
  ag as (
    select a.* from public.portal_agenda a, im
     where a.imovel_id = im.id
        or (a.imovel_id is null and length(im.base) >= 4
            and public.rv_norm_endereco(a.imovel) like im.base || '%'
            and (im.comp = '' or public.rv_norm_endereco(a.imovel) like '%' || im.comp || '%'))),
  vs as (
    select v.id, v.tipo, v.endereco, v.agenda_id, v.vistoriador_email, v.criado_em, v.snapshot,
           r.situacao as rsit, r.imob_id as rimob, r.codigo_rv as rcod
      from public.app_vistorias v
      left join public.rv_revisoes r on r.vistoria_id = v.id
      cross join im
     where r.imovel_id = im.id
        or v.agenda_id in (select ag.id from ag)
        or (length(im.base) >= 4 and public.rv_norm_endereco(v.endereco) like im.base || '%'
            and (im.comp = '' or public.rv_norm_endereco(v.endereco) like '%' || im.comp || '%')))
  select coalesce(case when ag.inicio ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}'
                       then (left(ag.inicio, 16)::timestamp at time zone 'America/Sao_Paulo') end,
                  ag.dia::timestamp at time zone 'America/Sao_Paulo'),
         'agenda', ag.id, ag.tipo,
         case when exists (select 1 from vs where vs.agenda_id = ag.id) then 'realizada' else 'agendada' end,
         ag.vist_nome, ag.imovel, ag.empresa,
         (select vs.id from vs where vs.agenda_id = ag.id limit 1), ag.codigo_rv,
         coalesce(ag.imob_id, public.rv_imob_por_nome(ag.empresa)), null::boolean
    from ag
  union all
  select coalesce(public.rv_ts(vs.snapshot -> 'vistoria' ->> 'inicio'),
                  public.rv_ts(vs.snapshot -> 'vistoria' ->> 'agendada_para'), vs.criado_em),
         'vistoria', vs.id::text, vs.tipo, coalesce(vs.rsit, 'em_andamento'),
         coalesce((select m.nome from public.portal_membros m where lower(m.email) = lower(vs.vistoriador_email) limit 1),
                  nullif(vs.snapshot -> 'vistoria' ->> 'vistoriador', ''), vs.vistoriador_email),
         vs.endereco, (select i.nome from public.portal_imobiliarias i where i.id = vs.rimob),
         vs.id, vs.rcod, vs.rimob, coalesce(vs.rsit in ('liberada', 'em_contestacao', 'encerrada'), false)
    from vs
   order by 1 desc
$$;

create or replace function public.rv_linha_do_tempo(imovel_id uuid)
returns table (quando timestamptz, fonte text, id text, tipo text, situacao text, vistoriador text, endereco text,
               imobiliaria text, vistoria_id uuid, codigo_rv text)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return query select b.quando, b.fonte, b.id, b.tipo, b.situacao, b.vistoriador, b.endereco, b.imobiliaria,
                      b.vistoria_id, b.codigo_rv
                 from public.rv_linha_do_tempo_base(rv_linha_do_tempo.imovel_id) b;
end $$;

create or replace function public.rv_imob_linha_do_tempo(p_imob_id text, imovel_id uuid)
returns table (quando timestamptz, fonte text, id text, tipo text, situacao text, vistoriador text, endereco text,
               imobiliaria text, vistoria_id uuid, codigo_rv text)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_imob(p_imob_id);
  if not public.rv_imovel_da_imob(rv_imob_linha_do_tempo.imovel_id, p_imob_id) then
    raise exception 'Imóvel não encontrado.' using errcode = 'P0002';
  end if;
  return query select b.quando, b.fonte, b.id, b.tipo, b.situacao, b.vistoriador, b.endereco, b.imobiliaria,
                      case when b.fonte = 'vistoria' then b.vistoria_id else null end, b.codigo_rv
                 from public.rv_linha_do_tempo_base(rv_imob_linha_do_tempo.imovel_id) b
                where b.imob_id = p_imob_id and (b.fonte = 'agenda' or b.liberada);
end $$;

create or replace function public.rv_vistorias_base(p_imob_id text, p_busca text, p_tipo text, p_situacao text, p_limite integer)
returns table (id uuid, codigo_rv text, tipo text, status text, endereco text, data timestamptz, vistoriador text,
               vistoriador_email text, total_fotos integer, fotos_confirmadas integer, situacao text, concluida boolean,
               imovel_id uuid, agenda_id text, imob_id text, imobiliaria text, revisor_email text, liberada_em timestamptz,
               liberada_pela_ia boolean, ia_em timestamptz, contestacoes_abertas integer, achados_abertos integer,
               atualizado_em timestamptz)
language sql stable security definer set search_path = '' as $$
  select v.id, coalesce(r.codigo_rv, ag.codigo_rv), v.tipo, v.status, v.endereco,
         coalesce(public.rv_ts(v.snapshot -> 'vistoria' ->> 'inicio'),
                  public.rv_ts(v.snapshot -> 'vistoria' ->> 'agendada_para'), v.criado_em),
         coalesce(m.nome, nullif(v.snapshot -> 'vistoria' ->> 'vistoriador', ''), v.vistoriador_email),
         v.vistoriador_email, v.total_fotos, v.fotos_confirmadas, r.situacao,
         v.status in ('finalizadaAguardandoEnvio', 'enviada'), r.imovel_id, v.agenda_id, r.imob_id, i.nome,
         r.revisor_email, r.liberada_em, coalesce(r.revisor_email = 'IA' and r.situacao <> 'em_revisao', false), r.ia_em,
         (select count(*)::integer from public.rv_contestacoes c
           where c.vistoria_id = v.id and c.situacao = 'aberta' and c.enviada_em is not null),
         case when p_imob_id is null then
           (select count(*)::integer from public.rv_ia_achados a
             where a.vistoria_id = v.id and a.substituido_em is null and a.situacao = 'aberto') else 0 end,
         v.atualizado_em
    from public.app_vistorias v
    left join public.rv_revisoes r on r.vistoria_id = v.id
    left join public.portal_agenda ag on ag.id = v.agenda_id
    left join lateral (select pm.nome from public.portal_membros pm
                        where lower(pm.email) = lower(v.vistoriador_email) limit 1) m on true
    left join public.portal_imobiliarias i on i.id = r.imob_id
   where (p_imob_id is null or (r.imob_id = p_imob_id and r.situacao in ('liberada', 'em_contestacao', 'encerrada')))
     and (nullif(p_tipo, '') is null or v.tipo = lower(public.app_sem_acento(p_tipo)))
     and (nullif(p_situacao, '') is null or coalesce(r.situacao, 'em_andamento') = p_situacao)
     and (nullif(btrim(coalesce(p_busca, '')), '') is null
          or public.app_sem_acento(concat_ws(' ', v.endereco, m.nome, i.nome, v.vistoriador_email,
                                             coalesce(r.codigo_rv, ag.codigo_rv)))
             like '%' || public.app_sem_acento(btrim(p_busca)) || '%')
   order by 6 desc nulls last
   limit greatest(1, least(coalesce(p_limite, 300), 2000))
$$;

create or replace function public.rv_vistorias(busca text default '', filtro_tipo text default null,
                                               filtro_situacao text default null, limite integer default 300)
returns table (id uuid, codigo_rv text, tipo text, status text, endereco text, data timestamptz, vistoriador text,
               vistoriador_email text, total_fotos integer, fotos_confirmadas integer, situacao text, concluida boolean,
               imovel_id uuid, agenda_id text, imob_id text, imobiliaria text, revisor_email text, liberada_em timestamptz,
               liberada_pela_ia boolean, ia_em timestamptz, contestacoes_abertas integer, achados_abertos integer,
               atualizado_em timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return query select * from public.rv_vistorias_base(null, rv_vistorias.busca, rv_vistorias.filtro_tipo,
                                                       rv_vistorias.filtro_situacao, rv_vistorias.limite);
end $$;

create or replace function public.rv_imob_vistorias(p_imob_id text, busca text default '', limite integer default 300)
returns table (id uuid, codigo_rv text, tipo text, status text, endereco text, data timestamptz, vistoriador text,
               vistoriador_email text, total_fotos integer, fotos_confirmadas integer, situacao text, concluida boolean,
               imovel_id uuid, agenda_id text, imob_id text, imobiliaria text, revisor_email text, liberada_em timestamptz,
               liberada_pela_ia boolean, ia_em timestamptz, contestacoes_abertas integer, achados_abertos integer,
               atualizado_em timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_imob(p_imob_id);
  return query select * from public.rv_vistorias_base(p_imob_id, rv_imob_vistorias.busca, null, null, rv_imob_vistorias.limite);
end $$;

-- =====================================================================
-- 10. App do vistoriador e PDF do laudo
-- =====================================================================

alter table public.rv_ia_execucoes add column if not exists substituido_em timestamptz;

create or replace function public.rv_ia_situacao(p_vistoria_id uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  with itens as (select i from public.rv_itens_da_vistoria(p_vistoria_id) i),
  ok as (select distinct e.item_id from public.rv_ia_execucoes e
          where e.vistoria_id = p_vistoria_id and e.concluido_em is not null and e.erro is null
            and e.substituido_em is null),
  rodando as (select distinct coalesce(e.item_id, '') as item_id from public.rv_ia_execucoes e
               where e.vistoria_id = p_vistoria_id and e.concluido_em is null and e.erro is null
                 and e.substituido_em is null and e.iniciado_em > now() - interval '10 minutes')
  select jsonb_build_object(
    'itens_total', (select count(*) from itens),
    'itens_pendentes', coalesce((select jsonb_agg(i) from itens where i not in (select item_id from ok where item_id is not null)), '[]'::jsonb),
    'rodando', coalesce((select jsonb_agg(item_id) from rodando), '[]'::jsonb),
    'geral_concluida', exists (select 1 from ok where item_id is null),
    'ia_em', (select r.ia_em from public.rv_revisoes r where r.vistoria_id = p_vistoria_id))
$$;

create or replace function public.rv_app_situacoes(p_ids uuid[])
returns table (vistoria_id uuid, codigo_rv text, situacao text, liberada_em timestamptz, liberada_pela_ia boolean,
               refazer_pendentes integer)
language sql stable security definer set search_path = '' as $$
  select v.id, coalesce(r.codigo_rv, a.codigo_rv), r.situacao, r.liberada_em,
         coalesce(r.revisor_email = 'IA' and r.situacao <> 'em_revisao', false),
         (select count(*)::integer from public.rv_refazer f where f.vistoria_id = v.id and f.situacao = 'pendente')
    from public.app_vistorias v
    left join public.rv_revisoes r on r.vistoria_id = v.id
    left join public.portal_agenda a on a.id = v.agenda_id
   where v.id = any (p_ids) and lower(v.vistoriador_email) = public.app_meu_email() and public.app_meu_email() <> ''
$$;

create or replace function public.rv_app_refazer(p_vistoria_id uuid)
returns table (id uuid, ambiente_id text, item_id text, motivo text, em timestamptz)
language sql stable security definer set search_path = '' as $$
  select f.id, f.ambiente_id, f.item_id, f.motivo, f.em
    from public.rv_refazer f join public.app_vistorias v on v.id = f.vistoria_id
   where f.vistoria_id = p_vistoria_id and f.situacao = 'pendente'
     and lower(v.vistoriador_email) = public.app_meu_email() and public.app_meu_email() <> ''
   order by f.em
$$;

create or replace function public.rv_app_refazer_feito(p_refazer_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  f record;
  v_pend integer;
begin
  select x.*, v.vistoriador_email, v.snapshot into f
    from public.rv_refazer x join public.app_vistorias v on v.id = x.vistoria_id
   where x.id = p_refazer_id for update of x;
  if not found or lower(coalesce(f.vistoriador_email, '')) <> public.app_meu_email() or public.app_meu_email() = '' then
    raise exception 'Pedido para refazer não encontrado.' using errcode = 'P0002';
  end if;
  if f.situacao = 'pendente' then
    update public.rv_refazer x set situacao = 'feito' where x.id = p_refazer_id;
    update public.rv_ia_execucoes e set substituido_em = now()
     where e.vistoria_id = f.vistoria_id and e.substituido_em is null
       and (e.item_id is null
            or e.item_id = f.item_id
            or (f.item_id is null and e.item_id in (
                  select i ->> 'id' from jsonb_array_elements(coalesce(f.snapshot -> 'itens', '[]'::jsonb)) i
                   where i ->> 'ambiente_id' = f.ambiente_id)));
  end if;
  select count(*) into v_pend from public.rv_refazer x where x.vistoria_id = f.vistoria_id and x.situacao = 'pendente';
  if v_pend = 0 then
    update public.rv_revisoes r set situacao = 'em_revisao', liberada_em = null, atualizado_em = now()
     where r.vistoria_id = f.vistoria_id and r.situacao <> 'em_revisao';
  end if;
  return jsonb_build_object('ok', true, 'pendentes', v_pend);
end $$;

create table if not exists public.rv_laudos_pdf (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  versao integer not null,
  caminho text not null,
  gerado_em timestamptz not null default now(),
  gerado_por text,
  bytes bigint,
  hash text,
  constraint rv_laudos_pdf_versao unique (vistoria_id, versao)
);
alter table public.rv_laudos_pdf enable row level security;
do $$
begin
  if not exists (select 1 from pg_policy where polname = 'rv_laudos_pdf_gestor') then
    create policy rv_laudos_pdf_gestor on public.rv_laudos_pdf for all to authenticated
      using ((select public.app_eh_gestor())) with check ((select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_laudos_pdf_imob_ler') then
    create policy rv_laudos_pdf_imob_ler on public.rv_laudos_pdf for select to authenticated
      using (vistoria_id in (select public.rv_vistorias_liberadas_minhas()));
  end if;
end $$;
grant select, insert, update on public.rv_laudos_pdf to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('laudos', 'laudos', false, 62914560, array['application/pdf'])
on conflict (id) do nothing;

do $$
begin
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_laudos_gestor_ler') then
    create policy rv_laudos_gestor_ler on storage.objects for select to authenticated
      using (bucket_id = 'laudos' and (select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_laudos_gestor_gravar') then
    create policy rv_laudos_gestor_gravar on storage.objects for insert to authenticated
      with check (bucket_id = 'laudos' and (select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_laudos_gestor_alterar') then
    create policy rv_laudos_gestor_alterar on storage.objects for update to authenticated
      using (bucket_id = 'laudos' and (select public.app_eh_gestor()))
      with check (bucket_id = 'laudos' and (select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_laudos_imob_ler') then
    create policy rv_laudos_imob_ler on storage.objects for select to authenticated
      using (bucket_id = 'laudos'
             and (storage.foldername(name))[1] in (select x::text from public.rv_vistorias_liberadas_minhas() x));
  end if;
end $$;

create or replace function public.rv_registrar_laudo_pdf(p_vistoria_id uuid, p_caminho text, p_bytes bigint,
                                                         p_hash text, p_gerado_por text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_versao integer;
  v_id uuid;
begin
  perform public.rv_exigir_servico();
  if not exists (select 1 from public.app_vistorias v where v.id = p_vistoria_id) then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0002';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('rv_laudo|' || p_vistoria_id, 0));
  select coalesce(max(l.versao), 0) + 1 into v_versao from public.rv_laudos_pdf l where l.vistoria_id = p_vistoria_id;
  insert into public.rv_laudos_pdf (vistoria_id, versao, caminho, gerado_por, bytes, hash)
  values (p_vistoria_id, v_versao, p_caminho, coalesce(nullif(p_gerado_por, ''), 'sistema'), p_bytes, p_hash)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'versao', v_versao, 'caminho', p_caminho);
end $$;

-- =====================================================================
-- 11. Leitura de um agendamento (gestor por app_eh_gestor não lê portal_agenda direto:
--     a política antiga usa portal_gestor())
-- =====================================================================
create or replace function public.rv_agendamento(agenda_id text)
returns setof public.portal_agenda language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(public.app_eh_gestor(), false) then
    return query select a.* from public.portal_agenda a where a.id = rv_agendamento.agenda_id;
  elsif public.rv_eh_imob() then
    return query select a.* from public.portal_agenda a
                  where a.id = rv_agendamento.agenda_id
                    and (a.imob_id in (select public.rv_minhas_imobs())
                         or (a.imob_id is null and a.empresa in (select public.rv_nomes_minhas_imobs())));
  else
    raise exception 'Sem acesso ao painel Renova.' using errcode = '42501';
  end if;
end $$;

-- =====================================================================
-- 12. PENDENTE (precisa da aprovação do dono: o servidor pede confirmação por causa do DELETE).
--     Remove só a linha de vínculo em portal_imob_acessos.
-- =====================================================================
-- create or replace function public.rv_remover_acesso_imob(p_user_id uuid, p_imob_id text)
-- returns void language plpgsql security definer set search_path = '' as $$
-- begin
--   perform public.rv_exigir_gestor();
--   delete from public.portal_imob_acessos a where a.user_id = p_user_id and a.imob_id = p_imob_id;
--   if not found then raise exception 'Acesso não encontrado.' using errcode = 'P0002'; end if;
-- end $$;
-- revoke all on function public.rv_remover_acesso_imob(uuid, text) from public, anon;
-- grant execute on function public.rv_remover_acesso_imob(uuid, text) to authenticated, service_role;

-- =====================================================================
-- 13. Permissões (aplicadas separadamente com execute_sql, fora das migrações)
-- =====================================================================
-- Todas as funções rv_* deste painel: revoke all from public, anon; grant execute to service_role.
-- authenticated pode executar: as RPCs públicas (BACKEND.md), os auxiliares de RLS
-- (rv_minhas_imobs, rv_nomes_minhas_imobs, rv_vistorias_liberadas_minhas, rv_imoveis_minhas_imobs,
-- rv_pessoas_minhas_imobs), os usados em default/gatilho (rv_novo_token, rv_chave_endereco, rv_norm_endereco)
-- e utilitárias puras. As internas (rv_ia_*, rv_publico_*, *_interno, *_base, rv_pos_liberacao,
-- rv_registrar_laudo_pdf, rv_obsoleto_* …) só service_role.
-- Tabelas rv_* deste painel: revoke all from anon. Sequências: rv_link_acessos_id_seq sem anon;
-- rv_codigo_seq só dono/service.
-- Exemplo (o laço usado):
-- do $$ declare f record; begin
--   for f in select p.oid::regprocedure sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--             where n.nspname = 'public' and p.proname like 'rv\_%' and not (p.proname = any (<funções do outro sistema>)) loop
--     execute format('revoke all on function %s from public, anon', f.sig); ... end loop; end $$;

-- =====================================================================
-- 14. Personalização do laudo (white-label) por imobiliária — docs/WHITE_LABEL.md
--     Só aditivo: tabela, histórico, coluna nova em rv_laudos_pdf, bucket `marcas`, políticas e RPCs.
--     Os mesmos padrões/validações estão em tools/personalizacao_laudo.py e painel/src/dados/personalizacao.ts
--     (tools/test_personalizacao_laudo.py confere que os textos-padrão batem).
-- =====================================================================

-- Contraste WCAG 2.x (luminância relativa). Funções puras (imutáveis): usadas também nas CHECKs da tabela.
create or replace function public.rv_luminancia(p_cor text)
returns numeric language plpgsql immutable set search_path = '' as $$
declare
  v numeric;
  c numeric[] := '{}';
begin
  if p_cor is null or p_cor !~ '^#[0-9A-Fa-f]{6}$' then return null; end if;
  for i in 0..2 loop
    v := ('x' || substr(p_cor, 2 + i * 2, 2))::bit(8)::int / 255.0;
    v := case when v <= 0.04045 then v / 12.92 else power((v + 0.055) / 1.055, 2.4) end;
    c := c || v;
  end loop;
  return 0.2126 * c[1] + 0.7152 * c[2] + 0.0722 * c[3];
end $$;

create or replace function public.rv_contraste(p_a text, p_b text default '#FFFFFF')
returns numeric language sql immutable set search_path = '' as $$
  select (greatest(public.rv_luminancia(p_a), public.rv_luminancia(p_b)) + 0.05)
       / (least(public.rv_luminancia(p_a), public.rv_luminancia(p_b)) + 0.05)
$$;

create table if not exists public.rv_personalizacao (
  imob_id text primary key,                      -- portal_imobiliarias.id (vínculo lógico, sem FK: tabela do portal)
  versao integer not null default 1,
  nome_exibicao text check (nome_exibicao is null or char_length(nome_exibicao) <= 60),
  logo_path text,                                -- bucket `marcas`: {imob_id}/logo-<data>.png
  cor_primaria text check (cor_primaria is null or (cor_primaria ~ '^#[0-9A-Fa-f]{6}$'
                                                    and public.rv_contraste(cor_primaria) >= 4.5)),
  cor_destaque text check (cor_destaque is null or (cor_destaque ~ '^#[0-9A-Fa-f]{6}$'
                                                    and public.rv_contraste(cor_destaque) >= 4.5)),
  consideracoes_iniciais jsonb not null default '{}'::jsonb,   -- {entrada, saida, constatacao, revistoria}
  consideracoes_finais jsonb not null default '{}'::jsonb,
  mostrar_sugestao_reparos boolean not null default true,
  rodape text check (rodape is null or char_length(rodape) <= 140),
  atualizado_em timestamptz not null default now(),
  atualizado_por text
);

-- Histórico: cada versão gravada (o PDF registra a versão usada em rv_laudos_pdf.personalizacao_versao).
create table if not exists public.rv_personalizacao_versoes (
  id uuid primary key default gen_random_uuid(),
  imob_id text not null,
  versao integer not null,
  dados jsonb not null,
  salvo_em timestamptz not null default now(),
  salvo_por text,
  constraint rv_personalizacao_versoes_unica unique (imob_id, versao)
);

alter table public.rv_laudos_pdf add column if not exists personalizacao_versao integer;

alter table public.rv_personalizacao enable row level security;
alter table public.rv_personalizacao_versoes enable row level security;
do $$
begin
  if not exists (select 1 from pg_policy where polname = 'rv_personalizacao_gestor') then
    create policy rv_personalizacao_gestor on public.rv_personalizacao for all to authenticated
      using ((select public.app_eh_gestor())) with check ((select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_personalizacao_imob_ler') then
    create policy rv_personalizacao_imob_ler on public.rv_personalizacao for select to authenticated
      using (imob_id in (select public.rv_minhas_imobs()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_personalizacao_versoes_gestor') then
    create policy rv_personalizacao_versoes_gestor on public.rv_personalizacao_versoes for all to authenticated
      using ((select public.app_eh_gestor())) with check ((select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_personalizacao_versoes_imob_ler') then
    create policy rv_personalizacao_versoes_imob_ler on public.rv_personalizacao_versoes for select to authenticated
      using (imob_id in (select public.rv_minhas_imobs()));
  end if;
end $$;
grant select, insert, update on public.rv_personalizacao to authenticated;
grant select, insert on public.rv_personalizacao_versoes to authenticated;

-- Bucket privado `marcas` (logos): PNG/JPEG até 1 MB. O painel converte SVG para PNG (≤ 600 px) antes de enviar.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('marcas', 'marcas', false, 1048576, array['image/png', 'image/jpeg'])
on conflict (id) do nothing;

do $$
begin
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_marcas_gestor_ler') then
    create policy rv_marcas_gestor_ler on storage.objects for select to authenticated
      using (bucket_id = 'marcas' and (select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_marcas_gestor_gravar') then
    create policy rv_marcas_gestor_gravar on storage.objects for insert to authenticated
      with check (bucket_id = 'marcas' and (select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_marcas_gestor_alterar') then
    create policy rv_marcas_gestor_alterar on storage.objects for update to authenticated
      using (bucket_id = 'marcas' and (select public.app_eh_gestor()))
      with check (bucket_id = 'marcas' and (select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'rv_marcas_imob_ler') then
    create policy rv_marcas_imob_ler on storage.objects for select to authenticated
      using (bucket_id = 'marcas'
             and (storage.foldername(name))[1] in (select public.rv_minhas_imobs()));
  end if;
end $$;

-- Padrão Renova (versão 0): cores, textos editáveis, parágrafos legais fixos, limites e marcadores.
create or replace function public.rv_personalizacao_padrao()
returns jsonb language sql immutable set search_path = '' as $padrao$
  select jsonb_build_object(
    'cor_primaria', '#212226',
    'cor_destaque', '#255EC9',
    'consideracoes_iniciais', jsonb_build_object(
      'entrada', $t$O locatário é responsável por testar todas as tomadas do imóvel antes de ligar qualquer aparelho elétrico, eximindo o locador e a administradora de qualquer responsabilidade por danos causados pelo uso indevido da eletricidade. Também cabe ao locatário trocar os segredos das fechaduras principais, para maior segurança, eximindo o locador e a administradora de qualquer responsabilidade.$t$,
      'saida', $t$Este laudo registra as condições do imóvel na devolução, comparadas item a item com a vistoria de entrada. Constam apenas os itens com alteração e as faxinas necessárias; os demais foram devolvidos conforme a entrada. Os reparos devem usar materiais de boa qualidade, mantendo as cores e os acabamentos do início da locação. Devem ser devolvidas as mesmas chaves recebidas na entrada, inclusive as cópias. A rescisão do contrato e a entrega das chaves só ocorrem após a conclusão dos reparos descritos neste laudo, se houver.$t$,
      'constatacao', $t$O locatário é responsável por testar todas as tomadas do imóvel antes de ligar qualquer aparelho elétrico, eximindo o locador e a administradora de qualquer responsabilidade por danos causados pelo uso indevido da eletricidade. Também cabe ao locatário trocar os segredos das fechaduras principais, para maior segurança, eximindo o locador e a administradora de qualquer responsabilidade.$t$,
      'revistoria', $t$Esta revistoria confere, item a item, os reparos pedidos na vistoria de saída. Cada item recebe **APROVADO** (reparo concluído conforme o pedido, com materiais de boa qualidade e as mesmas cores e acabamentos do início da locação) ou **REPROVADO** (reparo não feito ou fora do padrão, com o que ainda falta). Os apontamentos da saída só são liberados quando todos os itens estiverem aprovados.$t$),
    'consideracoes_finais', jsonb_build_object(
      'entrada', $t$$t$,
      'saida', $t$$t$,
      'constatacao', $t$$t$,
      'revistoria', $t$$t$),
    'legal_iniciais', jsonb_build_object(
      'entrada', $t$O locatário terá **{prazo_contestacao} corridos**, a contar da posse do imóvel, para contestar este laudo; somente será aceita a contestação feita pelo link disponibilizado neste documento. Não havendo manifestação do locatário nesse prazo, fica caracterizada sua concordância com os itens descritos neste relatório, sem possibilidade de contestação na rescisão do contrato.$t$,
      'saida', $t$$t$,
      'constatacao', $t$O locatário terá **{prazo_contestacao} corridos**, a contar da posse do imóvel, para contestar este laudo; somente será aceita a contestação feita pelo link disponibilizado neste documento. Não havendo manifestação do locatário nesse prazo, fica caracterizada sua concordância com os itens descritos neste relatório, sem possibilidade de contestação na rescisão do contrato.$t$,
      'revistoria', $t$$t$),
    'legal_finais', jsonb_build_object(
      'entrada', $t$Este laudo foi elaborado nos termos da Lei nº 8.245/91 (Lei do Inquilinato), art. 22, inciso V, e art. 23, inciso III. Tem caráter estético e de acabamento: registra o estado aparente do imóvel no momento da vistoria, sem avaliar estrutura, fundações, instalações embutidas ou vícios ocultos.$t$,
      'saida', $t$Em caso de desacordo com os itens apontados, locador e locatário terão **{prazo_contestacao} {prazo_obs}**, para se manifestar, somente pelo link de contestação deste documento. O laudo demonstra o estado e o funcionamento geral do imóvel no momento da vistoria, nos termos da Lei nº 8.245/91 (Lei do Inquilinato), art. 22, inciso V, e art. 23, inciso III; tem caráter estético e de acabamento, sem avaliar estrutura, fundações, instalações embutidas ou vícios ocultos.

Os apontamentos só serão liberados após revistoria feita por um vistoriador da Renova, que confirma os reparos em relação à vistoria de entrada; a Renova não se responsabiliza por liberação feita sem essa análise.$t$,
      'constatacao', $t$Este laudo foi elaborado nos termos da Lei nº 8.245/91 (Lei do Inquilinato), art. 22, inciso V, e art. 23, inciso III. Tem caráter estético e de acabamento: registra o estado aparente do imóvel no momento da vistoria, sem avaliar estrutura, fundações, instalações embutidas ou vícios ocultos.$t$,
      'revistoria', $t$Em caso de desacordo com os itens apontados, locador e locatário terão **{prazo_contestacao} {prazo_obs}**, para se manifestar, somente pelo link de contestação deste documento. O laudo demonstra o estado e o funcionamento geral do imóvel no momento da vistoria, nos termos da Lei nº 8.245/91 (Lei do Inquilinato), art. 22, inciso V, e art. 23, inciso III; tem caráter estético e de acabamento, sem avaliar estrutura, fundações, instalações embutidas ou vícios ocultos.$t$),
    'mostrar_sugestao_reparos', true,
    'rodape', '',
    'limites', jsonb_build_object('nome_exibicao', 60, 'texto', 2000, 'rodape', 140, 'logo_bytes', 1048576,
                                  'logo_lado_max', 600, 'logo_lado_min', 120, 'contraste_minimo', 4.5),
    'placeholders', jsonb_build_array('imobiliaria', 'prazo_contestacao', 'tipo', 'endereco', 'codigo'),
    'cores_tipo', jsonb_build_object('entrada', '#137A45', 'saida', '#B42318', 'constatacao', '#255EC9',
                                     'revistoria', '#F26B1D'))
$padrao$;

-- Personalização vigente MESCLADA com o padrão. Gestor: qualquer imobiliária; imobiliária: só a sua (leitura);
-- service_role (função do laudo): qualquer uma. versao 0 = nunca personalizada (laudo no padrão Renova).
create or replace function public.rv_personalizacao(p_imob_id text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  p jsonb := public.rv_personalizacao_padrao();
  r public.rv_personalizacao;
  v_nome text;
begin
  if coalesce(auth.jwt() ->> 'role', 'service_role') <> 'service_role' then
    perform public.rv_exigir_imob(p_imob_id);
  end if;
  select i.nome into v_nome from public.portal_imobiliarias i where i.id = p_imob_id;
  if not found then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  select * into r from public.rv_personalizacao x where x.imob_id = p_imob_id;
  return jsonb_build_object(
    'imob_id', p_imob_id,
    'nome_cadastro', v_nome,
    'versao', coalesce(r.versao, 0),
    'personalizada', r.imob_id is not null,
    'nome_exibicao', coalesce(nullif(btrim(r.nome_exibicao), ''), v_nome),
    'nome_exibicao_proprio', nullif(btrim(r.nome_exibicao), ''),
    'logo_path', r.logo_path,
    'cor_primaria', coalesce(r.cor_primaria, p ->> 'cor_primaria'),
    'cor_destaque', coalesce(r.cor_destaque, p ->> 'cor_destaque'),
    'consideracoes_iniciais', (p -> 'consideracoes_iniciais')
                              || jsonb_strip_nulls(coalesce(r.consideracoes_iniciais, '{}'::jsonb)),
    'consideracoes_finais', (p -> 'consideracoes_finais')
                            || jsonb_strip_nulls(coalesce(r.consideracoes_finais, '{}'::jsonb)),
    'mostrar_sugestao_reparos', coalesce(r.mostrar_sugestao_reparos, true),
    'rodape', coalesce(r.rodape, ''),
    'atualizado_em', r.atualizado_em,
    'atualizado_por', r.atualizado_por,
    'padrao', p);
end $$;

-- Grava (só gestor), valida tamanhos, cores (#RRGGBB e contraste AA ≥ 4,5:1 com branco), tipos e marcadores;
-- incrementa a versão e guarda o histórico. p_dados substitui a personalização inteira:
-- {nome_exibicao, logo_path, cor_primaria, cor_destaque, consideracoes_iniciais{tipo: texto|null},
--  consideracoes_finais{...}, mostrar_sugestao_reparos, rodape}. null/"" = padrão. -> rv_personalizacao(p_imob_id)
create or replace function public.rv_salvar_personalizacao(p_imob_id text, p_dados jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_err text[] := '{}';
  v_campo text;
  v_rot text;
  v_cor text;
  v_k text;
  v_v jsonb;
  v_txt text;
  v_ph text;
  v_versao integer;
  v_por text;
  v_tipos text[] := array['entrada', 'saida', 'constatacao', 'revistoria'];
  v_phs text[] := array['imobiliaria', 'prazo_contestacao', 'tipo', 'endereco', 'codigo'];
  v_logo text := nullif(btrim(coalesce(p_dados ->> 'logo_path', '')), '');
  v_ini jsonb := '{}'::jsonb;
  v_fin jsonb := '{}'::jsonb;
  r public.rv_personalizacao;
begin
  perform public.rv_exigir_gestor();
  if not exists (select 1 from public.portal_imobiliarias i where i.id = p_imob_id) then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  if p_dados is null or jsonb_typeof(p_dados) <> 'object' then
    raise exception 'Dados da personalização inválidos.' using errcode = '22023';
  end if;
  if char_length(btrim(coalesce(p_dados ->> 'nome_exibicao', ''))) > 60 then
    v_err := v_err || 'Nome de exibição: no máximo 60 caracteres.'::text;
  end if;
  foreach v_campo in array array['cor_primaria', 'cor_destaque'] loop
    v_rot := case v_campo when 'cor_primaria' then 'Cor principal' else 'Cor de destaque' end;
    v_cor := nullif(btrim(coalesce(p_dados ->> v_campo, '')), '');
    if v_cor is not null then
      if v_cor !~ '^#[0-9A-Fa-f]{6}$' then
        v_err := v_err || (v_rot || ': use o formato #RRGGBB.');
      elsif public.rv_contraste(v_cor) < 4.5 then
        v_err := v_err || format('%s: contraste %s:1 com o branco é baixo (mínimo 4.5:1).', v_rot,
                                 round(public.rv_contraste(v_cor), 1));
      end if;
    end if;
  end loop;
  foreach v_campo in array array['consideracoes_iniciais', 'consideracoes_finais'] loop
    v_rot := case v_campo when 'consideracoes_iniciais' then 'Considerações iniciais' else 'Considerações finais' end;
    if jsonb_typeof(p_dados -> v_campo) = 'object' then
      for v_k, v_v in select e.key, e.value from jsonb_each(p_dados -> v_campo) e loop
        if not (v_k = any (v_tipos)) then
          v_err := v_err || format('%s: tipo de vistoria desconhecido (%s).', v_rot, v_k);
        elsif jsonb_typeof(v_v) = 'null' then
          continue;
        elsif jsonb_typeof(v_v) <> 'string' then
          v_err := v_err || format('%s (%s): formato inválido.', v_rot, v_k);
        else
          v_txt := v_v #>> '{}';
          if char_length(v_txt) > 2000 then
            v_err := v_err || format('%s (%s): no máximo 2000 caracteres.', v_rot, v_k);
          end if;
          for v_ph in select distinct m[1] from regexp_matches(v_txt, '\{([^{}]*)\}', 'g') m loop
            if not (v_ph = any (v_phs)) then
              v_err := v_err || format('%s (%s): marcador desconhecido {%s}.', v_rot, v_k, v_ph);
            end if;
          end loop;
          if v_campo = 'consideracoes_iniciais' then v_ini := v_ini || jsonb_build_object(v_k, v_txt);
          else v_fin := v_fin || jsonb_build_object(v_k, v_txt); end if;
        end if;
      end loop;
    elsif p_dados ? v_campo and jsonb_typeof(p_dados -> v_campo) <> 'null' then
      v_err := v_err || (v_rot || ': formato inválido.');
    end if;
  end loop;
  if char_length(btrim(coalesce(p_dados ->> 'rodape', ''))) > 140 then
    v_err := v_err || 'Rodapé: no máximo 140 caracteres.'::text;
  end if;
  if p_dados ? 'mostrar_sugestao_reparos'
     and jsonb_typeof(p_dados -> 'mostrar_sugestao_reparos') not in ('boolean', 'null') then
    v_err := v_err || 'Mostrar sugestão de reparos: use sim ou não.'::text;
  end if;
  if v_logo is not null and (v_logo not like p_imob_id || '/%' or v_logo like '%..%') then
    v_err := v_err || 'Logo: caminho inválido (envie o arquivo pela tela de personalização).'::text;
  end if;
  if coalesce(array_length(v_err, 1), 0) > 0 then
    raise exception '%', array_to_string(v_err, ' ') using errcode = '22023';
  end if;

  v_por := coalesce(nullif(auth.jwt() ->> 'email', ''), (select auth.uid())::text, 'gestor');
  insert into public.rv_personalizacao as x (imob_id, versao, nome_exibicao, logo_path, cor_primaria, cor_destaque,
                                             consideracoes_iniciais, consideracoes_finais, mostrar_sugestao_reparos,
                                             rodape, atualizado_em, atualizado_por)
  values (p_imob_id, 1, nullif(btrim(coalesce(p_dados ->> 'nome_exibicao', '')), ''), v_logo,
          upper(nullif(btrim(coalesce(p_dados ->> 'cor_primaria', '')), '')),
          upper(nullif(btrim(coalesce(p_dados ->> 'cor_destaque', '')), '')),
          v_ini, v_fin, coalesce((p_dados ->> 'mostrar_sugestao_reparos')::boolean, true),
          nullif(btrim(coalesce(p_dados ->> 'rodape', '')), ''), now(), v_por)
  on conflict (imob_id) do update set
    versao = x.versao + 1, nome_exibicao = excluded.nome_exibicao, logo_path = excluded.logo_path,
    cor_primaria = excluded.cor_primaria, cor_destaque = excluded.cor_destaque,
    consideracoes_iniciais = excluded.consideracoes_iniciais, consideracoes_finais = excluded.consideracoes_finais,
    mostrar_sugestao_reparos = excluded.mostrar_sugestao_reparos, rodape = excluded.rodape,
    atualizado_em = now(), atualizado_por = v_por
  returning * into r;
  insert into public.rv_personalizacao_versoes (imob_id, versao, dados, salvo_por)
  values (p_imob_id, r.versao, to_jsonb(r), v_por)
  on conflict (imob_id, versao) do nothing;
  return public.rv_personalizacao(p_imob_id);
end $$;

grant execute on function public.rv_luminancia(text) to authenticated, service_role;
grant execute on function public.rv_contraste(text, text) to authenticated, service_role;
grant execute on function public.rv_personalizacao_padrao() to authenticated, service_role;
grant execute on function public.rv_personalizacao(text) to authenticated, service_role;
grant execute on function public.rv_salvar_personalizacao(text, jsonb) to authenticated, service_role;

-- =====================================================================
-- 15. Segredo compartilhado da função do PDF (Vercel) com a Edge Function painel-laudo-dados
--     A Vercel NÃO tem a service role: chama painel-laudo-dados com `x-laudo-segredo` (env LAUDO_SEGREDO na Vercel).
--     A Edge Function confere o segredo pela env LAUDO_SEGREDO (se existir) ou pelo SHA-256 guardado aqui
--     (schema `privado`, fora da API; só service_role, via rv_segredo_servico_confere). O hash é gravado à parte:
--       insert into privado.rv_segredos_servico (nome, hash_sha256) values ('laudo', '<sha256 hex do segredo>')
--       on conflict (nome) do update set hash_sha256 = excluded.hash_sha256, atualizado_em = now();
--     Trocar o segredo = novo valor na env LAUDO_SEGREDO da Vercel + novo hash aqui (nunca o valor em claro).
-- =====================================================================
create schema if not exists privado;
revoke all on schema privado from public, anon, authenticated;
create table if not exists privado.rv_segredos_servico (
  nome text primary key,
  hash_sha256 text not null check (hash_sha256 ~ '^[0-9a-f]{64}$'),
  atualizado_em timestamptz not null default now()
);
revoke all on privado.rv_segredos_servico from public, anon, authenticated;
create or replace function public.rv_segredo_servico_confere(p_nome text, p_hash_sha256 text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from privado.rv_segredos_servico s
                 where s.nome = p_nome and s.hash_sha256 = lower(p_hash_sha256));
$$;
revoke all on function public.rv_segredo_servico_confere(text, text) from public, anon, authenticated;
grant execute on function public.rv_segredo_servico_confere(text, text) to service_role;

-- =====================================================================
-- 16. API pública da Nova (copiloto de IA) — docs/API_NOVA.md
--     Chaves de API criadas pelo gestor no painel (Ajustes → API da Nova). A chave em claro
--     ('nova_' + 40 caracteres url-safe) só aparece UMA vez, na criação; o banco guarda só o
--     SHA-256 (hex) e o prefixo (8 primeiros caracteres) para a tela. A Edge Function nova-api
--     (verify_jwt desligado) confere a chave por rv_api_autenticar e registra cada chamada em
--     rv_api_uso por rv_api_registrar_uso — SÓ metadados (rota, status, tempo, tokens), nunca o
--     conteúdo (textos, fotos, PDFs). Só aditivo. Permissões no fim da seção (aplicar à parte).
-- =====================================================================

-- Escopos (rotas) que uma chave pode usar. Puras: usadas no default e nas validações.
create or replace function public.rv_api_escopos()
returns text[] language sql immutable set search_path = '' as $$
  select array['descrever', 'corrigir', 'comparar', 'ler-laudo', 'conhecimento']::text[]
$$;

-- Rotas que chamam a IA (contam no limite diário e no limite por minuto).
create or replace function public.rv_api_rotas_ia()
returns text[] language sql immutable set search_path = '' as $$
  select array['descrever', 'corrigir', 'comparar', 'ler-laudo']::text[]
$$;

create table if not exists public.rv_api_chaves (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (char_length(btrim(nome)) between 1 and 80),
  prefixo text not null,                                  -- 8 primeiros caracteres (ex.: "nova_Ab3")
  hash text not null unique check (hash ~ '^[0-9a-f]{64}$'),   -- SHA-256 (hex) da chave inteira
  criada_por text,
  criada_em timestamptz not null default now(),
  revogada_em timestamptz,
  limite_dia integer not null default 500 check (limite_dia between 1 and 100000),
  escopos text[] not null default public.rv_api_escopos()
    check (cardinality(escopos) >= 1 and escopos <@ public.rv_api_escopos()),
  ultimo_uso timestamptz
);

create table if not exists public.rv_api_uso (
  id bigserial primary key,
  chave_id uuid not null references public.rv_api_chaves (id),
  em timestamptz not null default now(),
  rota text not null,
  status integer not null,
  ms integer,
  tokens_entrada integer,
  tokens_saida integer
);
create index if not exists rv_api_uso_chave_em on public.rv_api_uso (chave_id, em desc);
create index if not exists rv_api_uso_em on public.rv_api_uso (em desc);

alter table public.rv_api_chaves enable row level security;
alter table public.rv_api_uso enable row level security;
do $$
begin
  if not exists (select 1 from pg_policy where polname = 'rv_api_chaves_gestor_ler') then
    create policy rv_api_chaves_gestor_ler on public.rv_api_chaves for select to authenticated
      using ((select public.app_eh_gestor()));
  end if;
  if not exists (select 1 from pg_policy where polname = 'rv_api_uso_gestor_ler') then
    create policy rv_api_uso_gestor_ler on public.rv_api_uso for select to authenticated
      using ((select public.app_eh_gestor()));
  end if;
end $$;

-- Cria a chave (só gestor). Devolve a chave em claro UMA vez; o banco guarda só o hash.
create or replace function public.rv_criar_chave_api(p_nome text, p_limite_dia integer default 500,
                                                     p_escopos text[] default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_nome text := btrim(coalesce(p_nome, ''));
  v_limite integer := coalesce(p_limite_dia, 500);
  v_escopos text[];
  v_chave text;
  v_linha public.rv_api_chaves;
begin
  perform public.rv_exigir_gestor();
  if char_length(v_nome) not between 1 and 80 then
    raise exception 'Dê um nome à chave (até 80 caracteres), ex.: "Integração CRM".' using errcode = '22023';
  end if;
  if v_limite not between 1 and 100000 then
    raise exception 'O limite por dia deve ficar entre 1 e 100.000 chamadas.' using errcode = '22023';
  end if;
  select coalesce(array_agg(distinct e order by e), '{}') into v_escopos
    from unnest(coalesce(p_escopos, public.rv_api_escopos())) e
   where nullif(btrim(e), '') is not null;
  if cardinality(v_escopos) = 0 then
    raise exception 'Escolha pelo menos um escopo.' using errcode = '22023';
  end if;
  if not (v_escopos <@ public.rv_api_escopos()) then
    raise exception 'Escopo inválido. Use: %.', array_to_string(public.rv_api_escopos(), ', ') using errcode = '22023';
  end if;
  if (select count(*) from public.rv_api_chaves c where c.revogada_em is null) >= 50 then
    raise exception 'Já existem 50 chaves ativas. Revogue as que não usa antes de criar outra.' using errcode = '22023';
  end if;
  -- 30 bytes aleatórios → 40 caracteres base64 url-safe (sem "=").
  v_chave := 'nova_' || translate(encode(extensions.gen_random_bytes(30), 'base64'), '+/', '-_');
  insert into public.rv_api_chaves (nome, prefixo, hash, criada_por, limite_dia, escopos)
  values (v_nome, left(v_chave, 8), encode(extensions.digest(v_chave, 'sha256'), 'hex'),
          nullif(public.app_meu_email(), ''), v_limite, v_escopos)
  returning * into v_linha;
  return jsonb_build_object('id', v_linha.id, 'nome', v_linha.nome, 'prefixo', v_linha.prefixo,
                            'chave', v_chave, 'limite_dia', v_linha.limite_dia, 'escopos', to_jsonb(v_linha.escopos),
                            'criada_em', v_linha.criada_em, 'criada_por', v_linha.criada_por);
end $$;

-- Lista as chaves (sem o hash), ativas primeiro.
create or replace function public.rv_listar_chaves_api()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_hoje timestamptz := date_trunc('day', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo';
begin
  perform public.rv_exigir_gestor();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', c.id, 'nome', c.nome, 'prefixo', c.prefixo, 'criada_por', c.criada_por,
             'criada_em', c.criada_em, 'revogada_em', c.revogada_em, 'ativa', c.revogada_em is null,
             'limite_dia', c.limite_dia, 'escopos', to_jsonb(c.escopos), 'ultimo_uso', c.ultimo_uso,
             'usos_hoje', (select count(*) from public.rv_api_uso u
                            where u.chave_id = c.id and u.em >= v_hoje and u.rota = any (public.rv_api_rotas_ia())
                              and u.status not between 400 and 499),
             'usos_30d', (select count(*) from public.rv_api_uso u
                           where u.chave_id = c.id and u.em >= now() - interval '30 days'))
           order by (c.revogada_em is null) desc, c.criada_em desc)
      from public.rv_api_chaves c), '[]'::jsonb);
end $$;

-- Revoga (não apaga: o histórico de uso continua).
create or replace function public.rv_revogar_chave_api(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_linha public.rv_api_chaves;
begin
  perform public.rv_exigir_gestor();
  update public.rv_api_chaves c set revogada_em = now()
   where c.id = p_id and c.revogada_em is null
  returning * into v_linha;
  if v_linha.id is null then
    select * into v_linha from public.rv_api_chaves c where c.id = p_id;
    if v_linha.id is null then
      raise exception 'Chave não encontrada.' using errcode = 'P0002';
    end if;
  end if;
  return jsonb_build_object('id', v_linha.id, 'nome', v_linha.nome, 'prefixo', v_linha.prefixo,
                            'revogada_em', v_linha.revogada_em);
end $$;

-- Uso nos últimos p_dias (1–365; dias no fuso de Brasília): por dia, por chave e por rota.
create or replace function public.rv_uso_api(p_dias integer default 30)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_dias integer := least(greatest(coalesce(p_dias, 30), 1), 365);
  v_ini date := (now() at time zone 'America/Sao_Paulo')::date - (v_dias - 1);
  v_desde timestamptz := v_ini::timestamp at time zone 'America/Sao_Paulo';
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object(
    'dias', v_dias,
    'desde', v_ini,
    'por_dia', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'dia', d.dia, 'chamadas', coalesce(x.chamadas, 0), 'erros', coalesce(x.erros, 0),
               'ms_medio', x.ms_medio, 'tokens_entrada', coalesce(x.te, 0), 'tokens_saida', coalesce(x.ts, 0))
             order by d.dia), '[]'::jsonb)
        from generate_series(v_ini, (now() at time zone 'America/Sao_Paulo')::date, interval '1 day') g
        cross join lateral (select g::date as dia) d
        left join (
          select (u.em at time zone 'America/Sao_Paulo')::date as dia, count(*) as chamadas,
                 count(*) filter (where u.status >= 400) as erros, round(avg(u.ms))::integer as ms_medio,
                 sum(coalesce(u.tokens_entrada, 0)) as te, sum(coalesce(u.tokens_saida, 0)) as ts
            from public.rv_api_uso u where u.em >= v_desde group by 1) x on x.dia = d.dia),
    'por_chave', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'chave_id', c.id, 'nome', c.nome, 'prefixo', c.prefixo, 'ativa', c.revogada_em is null,
               'chamadas', x.chamadas, 'erros', x.erros, 'tokens_entrada', x.te, 'tokens_saida', x.ts,
               'ultimo', x.ultimo) order by x.chamadas desc), '[]'::jsonb)
        from (select u.chave_id, count(*) as chamadas, count(*) filter (where u.status >= 400) as erros,
                     sum(coalesce(u.tokens_entrada, 0)) as te, sum(coalesce(u.tokens_saida, 0)) as ts, max(u.em) as ultimo
                from public.rv_api_uso u where u.em >= v_desde group by u.chave_id) x
        join public.rv_api_chaves c on c.id = x.chave_id),
    'por_rota', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'rota', x.rota, 'chamadas', x.chamadas, 'erros', x.erros, 'ms_medio', x.ms_medio,
               'tokens_entrada', x.te, 'tokens_saida', x.ts) order by x.chamadas desc), '[]'::jsonb)
        from (select u.rota, count(*) as chamadas, count(*) filter (where u.status >= 400) as erros,
                     round(avg(u.ms))::integer as ms_medio,
                     sum(coalesce(u.tokens_entrada, 0)) as te, sum(coalesce(u.tokens_saida, 0)) as ts
                from public.rv_api_uso u where u.em >= v_desde group by u.rota) x)
  );
end $$;

-- Só a Edge Function nova-api (service role): confere a chave pelo hash, o escopo e os limites.
-- Os limites contam as chamadas às rotas de IA que chegaram a usar a IA (status fora de 4xx).
create or replace function public.rv_api_autenticar(p_hash text, p_escopo text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  c public.rv_api_chaves;
  v_hoje timestamptz := date_trunc('day', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo';
  v_usados integer := 0;
  v_minuto integer := 0;
  v_por_minuto constant integer := 30;
begin
  perform public.rv_exigir_servico();
  select * into c from public.rv_api_chaves k where k.hash = lower(coalesce(p_hash, ''));
  if c.id is null then
    return jsonb_build_object('ok', false, 'codigo', 'chave_invalida');
  end if;
  if c.revogada_em is not null then
    return jsonb_build_object('ok', false, 'codigo', 'chave_revogada', 'chave_id', c.id);
  end if;
  if p_escopo is not null and not (p_escopo = any (c.escopos)) then
    return jsonb_build_object('ok', false, 'codigo', 'escopo_negado', 'chave_id', c.id, 'escopos', to_jsonb(c.escopos));
  end if;
  if p_escopo = any (public.rv_api_rotas_ia()) then
    select count(*) filter (where u.em >= v_hoje),
           count(*) filter (where u.em >= now() - interval '60 seconds')
      into v_usados, v_minuto
      from public.rv_api_uso u
     where u.chave_id = c.id and u.em >= least(v_hoje, now() - interval '60 seconds')
       and u.rota = any (public.rv_api_rotas_ia()) and u.status not between 400 and 499;
    if v_usados >= c.limite_dia then
      return jsonb_build_object('ok', false, 'codigo', 'limite_diario', 'chave_id', c.id,
                                'limite_dia', c.limite_dia, 'usados_hoje', v_usados);
    end if;
    if v_minuto >= v_por_minuto then
      return jsonb_build_object('ok', false, 'codigo', 'limite_minuto', 'chave_id', c.id, 'por_minuto', v_por_minuto);
    end if;
  end if;
  return jsonb_build_object('ok', true, 'chave_id', c.id, 'nome', c.nome, 'limite_dia', c.limite_dia,
                            'usados_hoje', v_usados, 'escopos', to_jsonb(c.escopos));
end $$;

-- Só a Edge Function nova-api: registra o uso (metadados) e o último uso da chave.
create or replace function public.rv_api_registrar_uso(p_chave_id uuid, p_rota text, p_status integer, p_ms integer,
                                                       p_tokens_entrada integer default null,
                                                       p_tokens_saida integer default null)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform public.rv_exigir_servico();
  insert into public.rv_api_uso (chave_id, rota, status, ms, tokens_entrada, tokens_saida)
  values (p_chave_id, left(coalesce(p_rota, ''), 40), coalesce(p_status, 0), p_ms, p_tokens_entrada, p_tokens_saida);
  update public.rv_api_chaves c set ultimo_uso = now() where c.id = p_chave_id;
end $$;

-- Permissões da seção 16 (aplicadas à parte com execute_sql, fora da migração):
--   revoke all on public.rv_api_chaves, public.rv_api_uso from anon, authenticated;
--   grant select (id, nome, prefixo, criada_por, criada_em, revogada_em, limite_dia, escopos, ultimo_uso)
--     on public.rv_api_chaves to authenticated;              -- o hash nunca sai do banco
--   grant select on public.rv_api_uso to authenticated;      -- RLS: só gestor lê
--   revoke all on sequence public.rv_api_uso_id_seq from anon, authenticated;
--   revoke all on function public.rv_criar_chave_api(text, integer, text[]), public.rv_listar_chaves_api(),
--     public.rv_revogar_chave_api(uuid), public.rv_uso_api(integer),
--     public.rv_api_autenticar(text, text), public.rv_api_registrar_uso(uuid, text, integer, integer, integer, integer)
--     from public, anon;
--   grant execute on function public.rv_criar_chave_api(text, integer, text[]), public.rv_listar_chaves_api(),
--     public.rv_revogar_chave_api(uuid), public.rv_uso_api(integer) to authenticated, service_role;
--   revoke all on function public.rv_api_autenticar(text, text),
--     public.rv_api_registrar_uso(uuid, text, integer, integer, integer, integer) from authenticated;
--   grant execute on function public.rv_api_autenticar(text, text),
--     public.rv_api_registrar_uso(uuid, text, integer, integer, integer, integer) to service_role;
--   revoke all on function public.rv_api_escopos(), public.rv_api_rotas_ia() from public, anon;
--   grant execute on function public.rv_api_escopos(), public.rv_api_rotas_ia() to authenticated, service_role;

-- Recursos da nova-api (núcleo JS empacotado de _compartilhado + conhecimento.json), por SHA-256.
-- Gravados por tools/publicar_recursos_nova.py (gera o SQL em partes); a função lê com a chave de
-- serviço e confere o hash de nova-api/recursos.ts antes de usar. Só aditivo: versões novas entram
-- com outro sha256 e as antigas ficam.
create table if not exists public.rv_api_recursos (
  nome text not null check (nome in ('nucleo.js', 'conhecimento.json')),
  sha256 text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  parte integer not null check (parte between 0 and 999),
  conteudo text not null,
  criado_em timestamptz not null default now(),
  primary key (nome, sha256, parte)
);
alter table public.rv_api_recursos enable row level security;
-- Permissões (aplicadas à parte):
--   revoke all on public.rv_api_recursos from public, anon, authenticated;
--   grant select, insert on public.rv_api_recursos to service_role;
