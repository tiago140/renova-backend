-- NOVA faz tudo (Tiago, 19/12/2026): feedback, sugestões e pedidos ao suporte, anexos por 30 dias.
-- SÓ ADITIVO. Escrito e NÃO aplicado: aguarda "pode aplicar" do Tiago. Nenhum DROP nem TRUNCATE.
-- Há um DELETE em rv_nova_anexos_limpar(): é a rotina de apagar anexos com mais de 30 dias que o Tiago pediu ("guardar 30 dias");
-- só roda quando alguém a chamar, e só na tabela e no bucket novos da NOVA.

-- ---------- 1) Quem pode ver o retorno (feedback): lista própria, preenchida pelo NOME na hora de aplicar (sem e-mail no git) ----------
create table if not exists public.rv_nova_feedback_leitores (
  email text primary key,
  nome text,
  criado_em timestamptz not null default now()
);
alter table public.rv_nova_feedback_leitores enable row level security;
-- sem policy: ninguém lê pela API; só a função abaixo (security definer) consulta.
-- Tiago pediu "Tiago Luiz e Junno". Na lista de gestores há "Junno Campos". "Tiago Luiz" não existe com esse nome
-- (há "Tiago Lima" e "Luiz Lima"): NÃO foi escolhido. Depois da resposta do Tiago, incluir a pessoa certa com:
--   insert into public.rv_nova_feedback_leitores (email, nome) select lower(btrim(email)), nome from public.gestores where nome = '<nome exato>' on conflict do nothing;
insert into public.rv_nova_feedback_leitores (email, nome)
select lower(btrim(g.email)), g.nome from public.gestores g where g.nome = 'Junno Campos'
on conflict do nothing;

-- ---------- 2) Feedback das respostas (botões Ajudou / Não ajudou) ----------
create table if not exists public.rv_nova_feedback (
  id uuid primary key default gen_random_uuid(),
  email text not null,
  valor text not null check (valor in ('util', 'nao_util')),
  comentario text check (comentario is null or char_length(comentario) <= 500),
  tela text, perfil text,
  criado_em timestamptz not null default now()
);
create index if not exists rv_nova_feedback_em on public.rv_nova_feedback (criado_em desc);
alter table public.rv_nova_feedback enable row level security;
-- a gravação é da Edge Function (chave de serviço). Leitura: só pela função rv_nova_feedback_resumo, que confere o leitor.

create or replace function public.rv_nova_feedback_leitor() returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.rv_nova_feedback_leitores l where l.email = lower(coalesce(public.app_meu_email(), '')))
$$;

-- Gráfico (por dia), texto (comentários) e lista (últimas respostas avaliadas). Sem e-mail de ninguém.
create or replace function public.rv_nova_feedback_resumo(p_dias integer default 30)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare v_de timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_dias, 30), 180)));
begin
  if not public.rv_nova_feedback_leitor() then
    raise exception 'Sem acesso ao retorno da NOVA.' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'de', v_de,
    'total', (select count(*) from public.rv_nova_feedback f where f.criado_em >= v_de),
    'uteis', (select count(*) from public.rv_nova_feedback f where f.criado_em >= v_de and f.valor = 'util'),
    'nao_uteis', (select count(*) from public.rv_nova_feedback f where f.criado_em >= v_de and f.valor = 'nao_util'),
    'por_dia', coalesce((select jsonb_agg(x order by x.dia) from (
        select (f.criado_em at time zone 'America/Sao_Paulo')::date as dia,
               count(*) filter (where f.valor = 'util') as util, count(*) filter (where f.valor = 'nao_util') as nao_util
          from public.rv_nova_feedback f where f.criado_em >= v_de group by 1) x), '[]'::jsonb),
    'lista', coalesce((select jsonb_agg(y) from (
        select f.criado_em, f.valor, f.comentario, f.tela, f.perfil
          from public.rv_nova_feedback f where f.criado_em >= v_de order by f.criado_em desc limit 200) y), '[]'::jsonb));
end $$;
revoke all on function public.rv_nova_feedback_resumo(integer) from public, anon;
grant execute on function public.rv_nova_feedback_resumo(integer) to authenticated;
revoke all on function public.rv_nova_feedback_leitor() from public, anon;
grant execute on function public.rv_nova_feedback_leitor() to authenticated;

-- ---------- 3) Sugestões de melhoria e pedidos ao suporte (a NOVA nunca muda regra sozinha: a direção aprova) ----------
create table if not exists public.rv_nova_sugestoes (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('sugestao', 'suporte')),
  texto text not null check (char_length(texto) between 8 and 600),
  email text not null, perfil text, tela text,
  status text not null default 'pendente' check (status in ('pendente', 'aprovada', 'recusada', 'feita', 'respondida')),
  decidido_por text, decidido_em timestamptz,
  criado_em timestamptz not null default now()
);
create index if not exists rv_nova_sugestoes_status on public.rv_nova_sugestoes (status, criado_em desc);
-- Tela de aprovação (Ajustes): a direção responde o pedido ao suporte. A resposta fica aqui; se a decisão N9 (politicas.ts)
-- for "na_proxima_conversa", a NOVA conta a resposta à pessoa e marca resposta_vista_em. Só colunas novas (aditivo).
alter table public.rv_nova_sugestoes add column if not exists resposta text check (resposta is null or char_length(resposta) <= 1500);
alter table public.rv_nova_sugestoes add column if not exists resposta_vista_em timestamptz;
alter table public.rv_nova_sugestoes enable row level security;
create policy rv_nova_sugestoes_gestor on public.rv_nova_sugestoes for all using ((select app_eh_gestor())) with check ((select app_eh_gestor()));

-- ---------- 4) Anexos da conversa: ZIP de fotos, JSON e PDF, guardados por 30 dias ----------
create table if not exists public.rv_nova_anexos (
  id uuid primary key default gen_random_uuid(),
  email text not null,
  caminho text not null unique,
  nome text, tipo text, tamanho bigint,
  criado_em timestamptz not null default now(),
  expira_em timestamptz not null default now() + interval '30 days'
);
create index if not exists rv_nova_anexos_expira on public.rv_nova_anexos (expira_em);
alter table public.rv_nova_anexos enable row level security;
create policy rv_nova_anexos_proprio on public.rv_nova_anexos for select using (lower(email) = lower(coalesce(public.app_meu_email(), '')) or (select app_eh_gestor()));
create policy rv_nova_anexos_incluir on public.rv_nova_anexos for insert with check (lower(email) = lower(coalesce(public.app_meu_email(), '')));

insert into storage.buckets (id, name, public) values ('nova-anexos', 'nova-anexos', false) on conflict (id) do nothing;
-- cada pessoa sobe e lê só na própria pasta (a primeira parte do caminho é o e-mail em minúsculas); a equipe lê tudo
create policy nova_anexos_subir on storage.objects for insert to authenticated
  with check (bucket_id = 'nova-anexos' and (storage.foldername(name))[1] = lower(coalesce(public.app_meu_email(), '')));
create policy nova_anexos_ler on storage.objects for select to authenticated
  using (bucket_id = 'nova-anexos' and ((storage.foldername(name))[1] = lower(coalesce(public.app_meu_email(), '')) or (select app_eh_gestor())));

-- Vencidos (mais de 30 dias): a Edge Function nova-anexos-limpeza apaga o arquivo pela API de Storage e, só então, chama
-- a função abaixo para tirar a linha. (Apagar só a linha do storage.objects por SQL deixaria o arquivo no depósito.)
create or replace view public.rv_nova_anexos_vencidos as
  select id, caminho from public.rv_nova_anexos where expira_em < now();
revoke all on public.rv_nova_anexos_vencidos from public, anon, authenticated;

create or replace function public.rv_nova_anexos_limpar(p_ids uuid[]) returns integer
language plpgsql security definer set search_path to '' as $$
declare n integer;
begin
  delete from public.rv_nova_anexos where id = any(coalesce(p_ids, '{}')) and expira_em < now();
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.rv_nova_anexos_limpar(uuid[]) from public, anon, authenticated;
grant execute on function public.rv_nova_anexos_limpar(uuid[]) to service_role;

-- Agendamento da limpeza (todo dia às 04:00, horário de Brasília = 07:00 UTC). Só depois de publicar a função e do "pode aplicar":
-- select cron.schedule('nova-anexos-limpeza', '0 7 * * *', $$ select net.http_post(url := '<URL da função>/nova-anexos-limpeza', headers := jsonb_build_object('Authorization', 'Bearer ' || '<chave de serviço do cofre>')) $$);
