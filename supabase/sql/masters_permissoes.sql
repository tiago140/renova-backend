-- Regras do dono (permissões web × app) — aplicado como migração rv_masters_permissoes.
--
--   "O sistema web tem poder e manda todas as informações; não tem como editar sem ser o
--    vistoriador master ou equipe interna; app só faz vistoria."
--   "O vistoriador padrão não pode criar a própria vistoria, somente o adm master; o sistema
--    tem sobreposição ao app; ele quem envia a vistoria sempre."
--
-- Na prática:
--   * rv_masters: lista dos adm master (Tiago, Junno, Luiz Gustavo, Reginaldo). Só o banco edita.
--   * rv_eh_master(): o usuário logado é master ativo?
--   * app_eh_gestor() passa a aceitar os masters: o painel inteiro (todas as RPCs rv_* de escrita
--     conferem app_eh_gestor via rv_exigir_gestor) fica com equipe interna + masters.
--   * rv_app_perfil(): o app pergunta {master, gestor, pode_criar_vistoria}. Vistoriador padrão não
--     vê "Nova vistoria": as vistorias chegam só pela agenda do sistema.
-- Aditivo: tabela e funções novas; app_eh_gestor() só ganha um "or".

create table if not exists public.rv_masters (
  email      text primary key check (email = lower(btrim(email)) and email like '%@%'),
  nome       text not null,
  ativo      boolean not null default true,
  criado_em  timestamptz not null default now()
);
alter table public.rv_masters enable row level security;
revoke all on table public.rv_masters from anon, authenticated;

insert into public.rv_masters (email, nome) values
  ('tiago@renovavistoria.com.br', 'Tiago'),
  ('junno.campos@pendente.local', 'Junno Campos'),
  ('luiz.gustavo@pendente.local', 'Luiz Gustavo'),
  ('reginaldo@pendente.local', 'Reginaldo Ferraz')
on conflict (email) do nothing;

create or replace function public.rv_eh_master()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_masters m
                  where m.ativo and m.email = lower(btrim(coalesce(public.app_meu_email(), ''))))
$$;

-- Equipe interna (@renovavistoria.com.br), gestores cadastrados e os masters.
create or replace function public.app_eh_gestor()
returns boolean language sql stable security definer set search_path = '' as $$
  select public.app_meu_email() like '%@renovavistoria.com.br'
      or exists (select 1 from public.gestores g where lower(g.email) = public.app_meu_email())
      or public.rv_eh_master()
$$;

-- Perfil para o app: o que pode fazer.
create or replace function public.rv_app_perfil()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'email', nullif(public.app_meu_email(), ''),
    'master', public.rv_eh_master(),
    'gestor', coalesce(public.app_eh_gestor(), false),
    'pode_criar_vistoria', public.rv_eh_master())
$$;

-- Permissões (migração separada rv_masters_permissoes_grants):
-- revoke execute on function public.rv_eh_master(), public.rv_app_perfil() from public, anon;
-- grant execute on function public.rv_eh_master(), public.rv_app_perfil() to authenticated;
