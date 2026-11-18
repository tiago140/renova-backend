-- Níveis do usuário da imobiliária (Tiago, 18/11/2026):
--   admin       = ADM: vê tudo (operação e financeiro)
--   operacional = vistorias, agendamentos, imóveis, laudos, contestações e rescisões; nada de valores
--   financeiro  = só o financeiro (fechamentos, pendências, boletos e notas); não abre vistoria, laudo nem imóvel
-- O menu do portal segue o nível; aqui fica a trava de verdade (políticas e funções).
alter table public.portal_imob_acessos drop constraint if exists portal_imob_acessos_papel_chk;
alter table public.portal_imob_acessos add constraint portal_imob_acessos_papel_chk
  check (papel is null or papel in ('admin', 'operacional', 'financeiro'));

create or replace function public.portal_imob_papel()
returns text language sql stable security definer set search_path = '' as $$
  select a.papel from public.portal_imob_acessos a where a.user_id = (select auth.uid())
$$;
revoke all on function public.portal_imob_papel() from public, anon;
grant execute on function public.portal_imob_papel() to authenticated;

-- "admin" aqui sempre quis dizer "vê o financeiro da imobiliária" (fechamentos, pendências, créditos, preços):
-- passa a valer para o ADM e para o Financeiro.
create or replace function public.portal_imob_admin()
returns boolean language sql stable security definer set search_path to 'public' as $$
  select exists(select 1 from portal_imob_acessos where user_id = auth.uid() and papel in ('admin', 'financeiro'))
$$;

-- A imobiliária do usuário para a OPERAÇÃO (rescisões, sinistros, avaliações, documentos): vazia para o Financeiro.
create or replace function public.portal_minha_imob_oper()
returns text language sql stable security definer set search_path = '' as $$
  select case when public.portal_imob_papel() = 'financeiro' then null else public.portal_minha_imob() end
$$;
revoke all on function public.portal_minha_imob_oper() from public, anon;
grant execute on function public.portal_minha_imob_oper() to authenticated;

-- Painel de vistorias (laudos, agenda, imóveis, locações, frustradas): o Financeiro não entra.
create or replace function public.rv_minhas_imobs()
returns setof text language sql stable security definer set search_path = '' as $$
  select x.m from (
    select a.imob_id as m from public.portal_imob_acessos a where a.user_id = (select auth.uid())
    union
    select m.m from (select public.portal_minha_imob() as m) m
     where m.m is not null and (select auth.uid()) is not null
  ) x
  where not public.rv_acesso_imob_removido((select auth.uid()), x.m)
    and public.portal_imob_papel() is distinct from 'financeiro'
$$;

-- Avisos por e-mail da imobiliária ("fechamento disponível", "Pix disponível"): ADM e Financeiro.
create or replace function public.portal_emails_de(p_para text)
returns setof text language sql stable security definer set search_path to 'public', 'auth' as $$
  select e from (
    select distinct lower(u.email)::text e from portal_imob_acessos a join auth.users u on u.id = a.user_id
     where p_para like 'imob:%' and a.imob_id = substr(p_para, 6) and coalesce(a.papel, 'admin') in ('admin', 'financeiro') and u.email is not null
    union
    select lower(substr(p_para, 6)) where p_para like 'vist:%' and position('@' in p_para) > 0
  ) x where e !~ '\.local$' and e !~ '@(pendente|exemplo|example)\.'
$$;

create or replace function public.portal_eu()
returns json language sql stable security definer set search_path to 'public' as $$
  select json_build_object('email', public.portal_email(), 'gestor', public.is_gestor(), 'gpapel', public.portal_gpapel(),
    'membro', (select row_to_json(m) from portal_membros m where m.email = public.portal_email() and m.ativo),
    'imob', (select json_build_object('id', i.id, 'nome', i.nome, 'regiao', i.regiao,
               'papel', case public.portal_imob_papel() when 'admin' then 'admin' when 'financeiro' then 'financeiro' else 'operacional' end)
               from portal_imobiliarias i where i.id = public.portal_minha_imob()))
$$;

-- Políticas da operação que olhavam só "a minha imobiliária": passam a usar a versão que exclui o Financeiro.
-- (As do financeiro já exigem portal_imob_admin() e ficam como estão.)
do $$
declare p record; n int := 0;
begin
  for p in select schemaname, tablename, policyname, qual, with_check from pg_policies
            where (coalesce(qual, '') like '%portal_minha_imob()%' or coalesce(with_check, '') like '%portal_minha_imob()%')
              and coalesce(qual, '') || coalesce(with_check, '') not like '%portal_imob_admin%' loop
    execute format('alter policy %I on %I.%I %s %s', p.policyname, p.schemaname, p.tablename,
      case when p.qual is not null then 'using (' || regexp_replace(p.qual, '(public\.)?portal_minha_imob\(\)', 'public.portal_minha_imob_oper()', 'g') || ')' else '' end,
      case when p.with_check is not null then 'with check (' || regexp_replace(p.with_check, '(public\.)?portal_minha_imob\(\)', 'public.portal_minha_imob_oper()', 'g') || ')' else '' end);
    n := n + 1;
  end loop;
  raise notice 'políticas ajustadas: %', n;
end $$;

-- Dados pessoais das rescisões: operação, não financeiro.
do $$
declare f record;
begin
  for f in select p.oid, pg_get_functiondef(p.oid) d from pg_proc p
            where p.pronamespace = 'public'::regnamespace and p.proname in ('portal_pii_ler', 'portal_pii_salvar') loop
    if f.d like '%portal_minha_imob()%' then
      execute regexp_replace(f.d, '(public\.)?portal_minha_imob\(\)', 'public.portal_minha_imob_oper()', 'g');
    end if;
  end loop;
end $$;
