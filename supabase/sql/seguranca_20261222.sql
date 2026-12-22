-- Segurança, segunda rodada (Tiago, 22/12/2026). APLICADO em 22/12/2026.
-- 1) Funções internas que não precisavam responder a quem está fora do banco (só a rotina e um gatilho as usam).
revoke all on function public.rv_alerta_sem_localizacao() from public, anon, authenticated;
revoke all on function public.rv_saida_da_revistoria(text, uuid, text) from public, anon, authenticated;
grant execute on function public.rv_alerta_sem_localizacao() to service_role;
grant execute on function public.rv_saida_da_revistoria(text, uuid, text) to service_role;
-- 2) Cópias antigas: RLS ligado e nenhum privilégio para quem usa o portal ou o app. Nada foi apagado.
do $$
declare r record;
begin
  for r in select c.relname from pg_class c where c.relnamespace='public'::regnamespace and c.relkind='r'
             and c.relname ~ '(^bkp_|_bkp|backup|^rv_import_(controle|facilita|meta3|snap)$)'
  loop
    execute format('alter table public.%I enable row level security', r.relname);
    execute format('revoke all on public.%I from public, anon, authenticated', r.relname);
  end loop;
end $$;
