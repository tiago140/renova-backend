-- Mais autonomia para as imobiliárias (Tiago, 25/11/2026).
-- 1) Corretoras e sinistro liberados para TODAS as imobiliárias, mesmo sem corretora cadastrada (o portal também passa a
--    tratar "sem marcação" como liberado; a Renova ainda pode ocultar de uma imobiliária em Cadastros › Corretoras).
-- 2) O ADM de cada imobiliária cria e edita os usuários da própria imobiliária, com nome e foto (função "imob-usuarios").
--    Excluir é permitido com aviso grande na tela; toda ação fica registrada aqui e a exclusão avisa a Renova.

update public.portal_imobiliarias
   set extra = coalesce(extra, '{}'::jsonb) || '{"corretoras_on": true}'::jsonb
 where coalesce(extra->>'corretoras_on', '') <> 'true';

alter table public.portal_imob_acessos
  add column if not exists nome text,
  add column if not exists foto_path text,
  add column if not exists criado_por text;

create table if not exists public.portal_imob_usuarios_log (
  id bigint generated always as identity primary key,
  imob_id text not null,
  quem text not null,
  acao text not null check (acao in ('criar', 'editar', 'senha', 'excluir')),
  alvo_user uuid,
  alvo_email text,
  dados jsonb not null default '{}'::jsonb,
  em timestamptz not null default now()
);
create index if not exists portal_imob_usuarios_log_imob_idx on public.portal_imob_usuarios_log (imob_id, em desc);
alter table public.portal_imob_usuarios_log enable row level security;
-- só a Renova (Master e Administrativo) lê o registro; quem grava é a função do servidor
drop policy if exists piul_gestor on public.portal_imob_usuarios_log;
create policy piul_gestor on public.portal_imob_usuarios_log for select
  using ((select public.portal_nivel_em(array['master', 'adm', 'administrativo'])));
revoke all on public.portal_imob_usuarios_log from anon;

-- fotos dos usuários: balde privado, só JPG pequeno; leitura e gravação só pela função (links assinados de 1 hora)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('usuarios', 'usuarios', false, 524288, array['image/jpeg'])
on conflict (id) do nothing;
