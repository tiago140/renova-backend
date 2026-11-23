-- Correção de texto e liberação para toda a equipe Renova (Tiago, 23/11/2026: "Libera tudo que tiver de correção de
-- texto e liberação para todos os usuários (somente minha equipe)").
-- O que era só do ADM master passa para quem é da equipe (app_eh_gestor = tabela gestores ou master):
--   - liberar com pendências que não são duras (rv_liberar, rv_bloqueios_liberacao);
--   - corrigir o texto de laudo já assinado (gatilho rv_correcoes_antes);
--   - levar direto para contestação/encerrada a partir de "em revisão" (rv_definir_situacao).
-- Continua valendo para todos: vistoria não concluída no app não é liberada. Mídias (fotos) seguem só com o master.
-- O registro (rv_master_acoes, função rv_master_registrar) passa a guardar a ação de qualquer pessoa da equipe.
do $$
declare f text; d text;
begin
  foreach f in array array['public.rv_liberar(uuid)', 'public.rv_bloqueios_liberacao(uuid)', 'public.rv_correcoes_antes()',
                           'public.rv_definir_situacao(uuid,text)', 'public.rv_master_registrar(text,uuid,jsonb)'] loop
    d := pg_get_functiondef(f::regprocedure);
    if position('public.rv_eh_master()' in d) = 0 then raise exception 'esperava rv_eh_master em %', f; end if;
    execute replace(d, 'public.rv_eh_master()', 'public.app_eh_gestor()');
  end loop;
end $$;
