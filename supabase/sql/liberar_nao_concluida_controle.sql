-- Tiago, Luiz e Junno (rv_pode_controle_vistoria) liberam mesmo a vistoria não concluída no app (27/11/2026).
-- rv_bloqueios_duros_meus substitui rv_bloqueios_duros em rv_liberar e rv_bloqueios_liberacao (aplicado pela migração
-- liberar_nao_concluida_controle). "inexistente" continua impedindo para todos; o resto fica registrado (liberar_forcado).
create or replace function public.rv_bloqueios_duros_meus(b jsonb)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(x), '[]'::jsonb)
    from jsonb_array_elements(coalesce(b -> 'bloqueios', '[]'::jsonb)) x
   where x ->> 'codigo' = 'inexistente'
      or (x ->> 'codigo' = 'nao_concluida' and not public.rv_pode_controle_vistoria())
$$;
