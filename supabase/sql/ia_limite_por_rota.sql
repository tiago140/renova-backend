-- Limite diário de IA por pessoa E por rota (achado da auditoria: ler-laudo, PDF de até ~15 MB, não tinha teto; o
-- painel-ia não contava as chamadas do gestor). Mesma tabela de ia_limite_usuario.sql (rv_ia_uso_usuario), com o
-- e-mail prefixado pela rota ("ler_laudo:fulano@…"), para não misturar com o contador do descrever-item.
--   rv_ia_contar_uso_rota(p_email, p_rota, p_padrao) → {ok, chamadas, limite}
--   teto em rv_ajustes 'ia_limite_dia_<rota>' (número); sem o ajuste vale p_padrao.
--   Padrões usados pelas Edge Functions: ler_laudo 40/dia, painel_ia 3000/dia (itens revisados pelo gestor).
-- Só chave de serviço. Aditivo: função nova. Aplicado como migração "rv_ia_limite_por_rota".

create or replace function public.rv_ia_contar_uso_rota(p_email text, p_rota text, p_padrao integer)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_rota text := lower(regexp_replace(coalesce(p_rota, ''), '[^a-zA-Z0-9_]', '', 'g'));
  v_dia date := (now() at time zone 'America/Sao_Paulo')::date;
  v_limite integer := greatest(coalesce(p_padrao, 100), 1);
  v_n integer;
begin
  perform public.rv_exigir_servico();
  if v_email = '' or v_rota = '' then
    return jsonb_build_object('ok', true, 'chamadas', 0, 'limite', v_limite);
  end if;
  begin
    select coalesce(nullif(a.valor #>> '{}', '')::integer, v_limite) into v_limite
      from public.rv_ajustes a where a.chave = 'ia_limite_dia_' || v_rota;
  exception when others then null;
  end;
  v_limite := coalesce(v_limite, greatest(coalesce(p_padrao, 100), 1));
  insert into public.rv_ia_uso_usuario as u (email, dia, chamadas)
  values (v_rota || ':' || v_email, v_dia, 1)
  on conflict (email, dia) do update set chamadas = u.chamadas + 1, atualizado_em = now()
  returning chamadas into v_n;
  return jsonb_build_object('ok', v_n <= v_limite, 'chamadas', v_n, 'limite', v_limite);
end $function$;
revoke execute on function public.rv_ia_contar_uso_rota(text, text, integer) from public, anon, authenticated;
grant execute on function public.rv_ia_contar_uso_rota(text, text, integer) to service_role;
