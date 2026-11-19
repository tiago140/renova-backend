-- Nota fiscal livre (Tiago, 19/11/2026): emitir NFS-e pelo portal sem boleto, sem fechamento e sem avulsa.
-- O tomador é digitado (ou copiado do cadastro de uma imobiliária). Quem grava é a função asaas (service role);
-- o financeiro (Master, Adm, Financeiro) só lê.
create table if not exists public.portal_notas_livres (
  id bigint generated always as identity primary key,
  criado_em timestamptz not null default now(),
  atualizado timestamptz not null default now(),
  criado_por text not null,
  imob_id text references public.portal_imobiliarias(id) on delete set null,
  tomador jsonb not null,
  descricao text not null,
  valor numeric not null check (valor > 0),
  obs text,
  nota_fiscal jsonb
);
create index if not exists portal_notas_livres_nf on public.portal_notas_livres ((nota_fiscal ->> 'id'));
alter table public.portal_notas_livres enable row level security;
revoke all on public.portal_notas_livres from anon, authenticated;
grant select on public.portal_notas_livres to authenticated;
drop policy if exists pnl_ler on public.portal_notas_livres;
create policy pnl_ler on public.portal_notas_livres for select to authenticated using ((select public.portal_adm()));

-- Códigos da Reforma Tributária na nota (opcionais; quem define é o contador)
alter table public.portal_cobranca_cfg
  add column if not exists nf_nbs text,
  add column if not exists nf_cst text,
  add column if not exists nf_class_trib text,
  add column if not exists nf_ind_op text;
