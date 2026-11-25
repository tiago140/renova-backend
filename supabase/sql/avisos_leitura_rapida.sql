-- Leitura dos avisos sem checar linha por linha (25/11/2026). A regra antiga (portal_meu_destino_ok(para)) rodava a
-- função em cada uma das ~3.000 notificações a cada consulta do sino (20 s por tela aberta): ~3,7 s por consulta e
-- "statement timeout" em cascata na manhã de 25/11. Agora os destinos do usuário são calculados UMA vez por consulta
-- e a busca usa o índice (para, criado_em): ~7 ms. Mesmas regras de portal_meu_destino_ok — manter as duas em sincronia.
create or replace function public.portal_meus_destinos() returns text[]
 language sql stable security definer set search_path to 'public' as $f$
  select array_remove(array[
    case when public.portal_gestor() then 'equipe' end,
    case when public.portal_crm() then 'crm' end,
    case when public.portal_gestor() then 'g:' || public.portal_email() end,
    case when public.portal_imob_admin() and public.portal_minha_imob() is not null then 'imob:' || public.portal_minha_imob() end,
    case when not public.portal_gestor() and public.portal_minha_imob() is not null then 'imobt:' || public.portal_minha_imob() end,
    case when public.portal_email() is not null then 'vist:' || public.portal_email() end
  ], null)
$f$;
revoke all on function public.portal_meus_destinos() from public, anon;
grant execute on function public.portal_meus_destinos() to authenticated, service_role;
drop policy if exists portal_notif_ler on public.portal_notificacoes;
create policy portal_notif_ler on public.portal_notificacoes for select using (para = any ((select public.portal_meus_destinos())::text[]));
