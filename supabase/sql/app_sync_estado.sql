-- APP_SYNC_ESTADO: resumo de sincronização de cada celular (Android e iPhone) para a gerência (pedido do Tiago, 11/12/2026).
-- O app grava, no máximo 1x por minuto, uma linha por usuário e aparelho (upsert por id). Melhor esforço: sem a tabela o app ignora o erro.
-- Só números e nomes técnicos (nenhum dado de cliente, endereço ou foto). Formato: renova-app/docs/SYNC_ESTADO.md.
-- Aditivo: tabela nova e políticas novas. Nada existente muda. APLICADO em 11/12/2026 (com o "pode aplicar" do Tiago), projeto Painel Gestão.

create table if not exists public.app_sync_estado (
  id text primary key,
  user_id uuid not null default auth.uid(),
  email text not null default '',
  aparelho_id text not null,
  versao_app text not null default '',
  fotos_pendentes integer not null default 0,
  dados_pendentes integer not null default 0,
  ultima_sync_em timestamptz,
  kbps_medio numeric not null default 0,
  kbps_ultima numeric not null default 0,
  rede text not null default 'desconhecida' check (rede in ('wifi', 'movel', 'desconhecida')),
  fotos_enviadas_total integer not null default 0,
  bytes_enviados_total bigint not null default 0,
  falhas_total integer not null default 0,
  erro_recente text,
  erro_em timestamptz,
  plataforma text not null default 'android' check (plataforma in ('android', 'iphone')),
  atualizado_em timestamptz not null default now()
);

create index if not exists app_sync_estado_atualizado on public.app_sync_estado (atualizado_em desc);

alter table public.app_sync_estado enable row level security;
revoke all on table public.app_sync_estado from anon;

-- O vistoriador só grava a própria linha (insert e update, pois o app faz upsert).
drop policy if exists app_sync_estado_insert on public.app_sync_estado;
create policy app_sync_estado_insert on public.app_sync_estado
  for insert to authenticated
  with check (user_id = auth.uid() and id like auth.uid()::text || ':%');

drop policy if exists app_sync_estado_update on public.app_sync_estado;
create policy app_sync_estado_update on public.app_sync_estado
  for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and id like auth.uid()::text || ':%');

-- O escritório lê tudo. Ajuste a função ao jeito que o projeto já identifica o escritório
-- (ex.: a mesma checagem usada nas políticas de app_vistorias).
drop policy if exists app_sync_estado_escritorio_le on public.app_sync_estado;
create policy app_sync_estado_escritorio_le on public.app_sync_estado
  for select to authenticated
  using ((select public.app_eh_gestor()));

-- O vistoriador também pode ler a própria linha (opcional).
drop policy if exists app_sync_estado_le_propria on public.app_sync_estado;
create policy app_sync_estado_le_propria on public.app_sync_estado
  for select to authenticated
  using (user_id = auth.uid());
