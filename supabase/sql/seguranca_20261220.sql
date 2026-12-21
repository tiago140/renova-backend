-- Rede de segurança do teste de intrusão de 20/12/2026 (banco). Só tira permissão que não é usada; não apaga dado.
-- Aplicado inteiro em 20/12/2026 (migração seguranca_20261220), com o "pode aplicar" do Tiago; o item (c) do storage entrou
-- junto e só os default privileges de supabase_admin ficaram como estavam (sem permissão). Roda inteiro numa transação (se uma linha falhar, nada muda).
--
-- a) TRUNCATE, REFERENCES e TRIGGER saem de anon e authenticated em todas as tabelas do public (e nas futuras).
--    TRUNCATE ignora o RLS: hoje quem tem só a chave pública consegue esvaziar 106 tabelas. Nenhum código
--    (portal, painel, app, funções) usa TRUNCATE com essas contas; as funções do banco não usam TRUNCATE.
-- a2) anon perde INSERT/UPDATE/DELETE nas tabelas do public, menos INSERT em app_erros (erros do app antes do login).
--    Prova de que não é usado: toda política de escrita que vale para anon depende de auth.uid() ou do e-mail do
--    login (vazios para anon), então o RLS já recusa hoje; a única exceção legítima é app_erros_inserir. As
--    escritas do portal sem login passam por funções (rpc) com SECURITY DEFINER ou por Edge Functions, que não
--    dependem da permissão de anon na tabela. Fecha também a brecha de rv_nova_anexos (anon gravava com e-mail '').
-- b) portal_vistorias_vid passa a respeitar o RLS de quem consulta (security_invoker) e anon perde o acesso.
--    Hoje anon lê as 6.767 linhas (uid -> vistoria_id). Quem usa: o portal no modo equipe (gestao/app.js, para
--    o endereço do fechamento virar link) e as funções rv_ia_mobilia_lote (exige equipe) e
--    rv_ia_mobilia_pendentes (SECURITY DEFINER, não muda). Conferido como master: 225 = 225 linhas antes e depois.
-- c) Leitura do bucket "treinamento": só a equipe Renova ou quem pode ver o treino que usa o arquivo (mesma
--    regra de portal_treinos: publicado e público-alvo). Hoje qualquer conta logada lê os 173 arquivos.
-- d) search_path fixo nas funções de gatilho portal_frustrada_sem_moveis e portal_vist_marcar_edicao.
--
-- Atenção: storage.objects pertence a supabase_storage_admin. Se o projeto recusar o ALTER POLICY de (c), a transação
-- inteira volta e nada muda; nesse caso rode (c) separado pelo painel do Supabase (Storage > Policies).

begin;

-- a) ------------------------------------------------------------------------------------------------------------
revoke truncate, references, trigger on all tables in schema public from anon, authenticated;
alter default privileges for role postgres in schema public revoke truncate, references, trigger on tables from anon, authenticated;
do $$ begin
  -- tabelas criadas pela própria plataforma (supabase_admin); se o projeto não deixar mexer, só avisa
  alter default privileges for role supabase_admin in schema public revoke truncate, references, trigger on tables from anon, authenticated;
exception when insufficient_privilege then raise notice 'default privileges de supabase_admin não alterados (sem permissão)';
end $$;

-- a2) -----------------------------------------------------------------------------------------------------------
revoke insert, update, delete on all tables in schema public from anon;
grant insert on public.app_erros to anon;
alter default privileges for role postgres in schema public revoke insert, update, delete on tables from anon;

-- b) ------------------------------------------------------------------------------------------------------------
alter view public.portal_vistorias_vid set (security_invoker = true);
revoke all on public.portal_vistorias_vid from anon;
revoke insert, update, delete on public.portal_vistorias_vid from authenticated;

-- c) ------------------------------------------------------------------------------------------------------------
alter policy treino_img_ler on storage.objects to authenticated using (
  bucket_id = 'treinamento' and (
    (select public.portal_gestor())
    or exists (
      select 1 from public.portal_treinos t, jsonb_array_elements(coalesce(t.passos, '[]'::jsonb)) p
      where storage.objects.name in (p->>'img', p->>'video', p->>'pdf')
    )
  )
);

-- d) ------------------------------------------------------------------------------------------------------------
alter function public.portal_frustrada_sem_moveis() set search_path = '';
alter function public.portal_vist_marcar_edicao() set search_path = '';

commit;

-- Conferência depois de aplicar (só leitura):
-- select count(*) filter (where has_table_privilege('anon', c.oid, 'TRUNCATE')) anon_trunc,
--        count(*) filter (where has_table_privilege('authenticated', c.oid, 'TRUNCATE')) auth_trunc,
--        count(*) filter (where has_table_privilege('anon', c.oid, 'INSERT')) anon_ins       -- esperado 0, 0, 1
--   from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind in ('r','v','m','p','f');
-- select reloptions from pg_class where oid = 'public.portal_vistorias_vid'::regclass;   -- {security_invoker=true}
-- select proname, proconfig from pg_proc where proname in ('portal_frustrada_sem_moveis','portal_vist_marcar_edicao');
-- Como desfazer cada parte, se preciso: grant truncate, references, trigger on all tables in schema public to anon, authenticated;
--   grant insert, update, delete on all tables in schema public to anon; alter view public.portal_vistorias_vid reset (security_invoker);
--   grant select on public.portal_vistorias_vid to anon; alter policy treino_img_ler on storage.objects using (bucket_id = 'treinamento');
--   alter function ... reset search_path;
