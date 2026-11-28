-- Ciclo de qualidade (Tiago, 28/11/2026): toda liberação feita por uma pessoa exige a nota do vistoriador (1 a 5) da
-- equipe Renova nesta vistoria (rv_avaliacoes_vistoriador, papel 'renova'). A liberação automática da IA não pede.
-- Por enquanto a nota NÃO entra no pagamento (só registro, meta e score).
do $mig$
declare d text;
begin
d := pg_get_functiondef('public.rv_liberar(uuid)'::regprocedure);
if position('rv_avaliacoes_vistoriador' in d) = 0 then
  d := replace(d, $x$  b := public.rv_bloqueios_interno(v_id);$x$, $x$  if public.app_meu_email() is not null
     and not exists (select 1 from public.rv_avaliacoes_vistoriador a where a.vistoria_id = v_id and a.papel = 'renova') then
    raise exception 'Dê a nota do vistoriador (1 a 5) para liberar.' using errcode = 'P0001';
  end if;
  b := public.rv_bloqueios_interno(v_id);$x$);
  if position('rv_avaliacoes_vistoriador' in d) = 0 then raise exception 'trecho do rv_liberar nao encontrado'; end if;
  execute d;
end if;
end $mig$;
