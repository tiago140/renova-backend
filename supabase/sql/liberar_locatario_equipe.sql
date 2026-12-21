-- Liberar locatário (vistoria toda): vale para toda a equipe Renova, não só três contas (Tiago, 21/12/2026). Aplicado em 21/12/2026.
-- rv_liberar_locatario: a primeira checagem passou a ser `if not coalesce(public.app_eh_gestor(), false) then raise ...`
-- (o resto da função ficou igual; trocado no banco por replace sobre a definição em vigor).
create or replace function public.rv_pode_liberar_locatario() returns boolean language sql stable security definer set search_path to ''
as $f$ select coalesce(public.app_eh_gestor(), false) $f$;
