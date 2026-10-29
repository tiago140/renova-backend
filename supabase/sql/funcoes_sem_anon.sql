-- Funções rv_*/app_* que qualquer visitante sem login (anon) podia executar. Conferido no app
-- (app/lib), no painel (painel/src), no portal (plataforma-escolar/gestao) e nas Edge Functions: nenhuma
-- delas é chamada sem login — exceto app_email_do_usuario, que o app usa na tela de login para trocar
-- "nome.sobrenome" pelo e-mail; essa continua aberta, mas só responde para vistoriador ativo
-- (portal_membros.ativo) e com search_path vazio.
-- Também: search_path = '' nas que estavam sem (ou com 'public') e cujo corpo já usa nomes completos;
-- rv_exigir_servico, rv_personalizacao e rv_ia_politica passam a exigir role = service_role de verdade
-- (antes, JWT ausente contava como servidor). Sem JWT só vale conexão direta ao banco (pg_cron/postgres),
-- nunca a API (o PostgREST conecta como "authenticator").
-- Não aplicado: ALTER DEFAULT PRIVILEGES ... REVOKE EXECUTE FROM PUBLIC, anon — quebraria funções novas
-- do portal que precisam de anon e esquecessem o GRANT explícito.
-- As funções antigas do sistema rv_membros (rv_entrar, rv_convidar, rv_set_membro, rv_cancelar_convite,
-- rv_novo_codigo, rv_pode_escrever, rv_gestor, rv_membro) ficam com search_path = public fixo (o corpo
-- usa nomes sem esquema); só perdem o anon.
-- Aditivo: REVOKE/GRANT, ALTER FUNCTION SET e CREATE OR REPLACE. Aplicado como migração "rv_funcoes_sem_anon".

-- 1) Sem anon (e sem PUBLIC); quem já podia logado continua podendo, e a chave de serviço também.
do $$
declare f regprocedure;
begin
  foreach f in array array[
    'public.app_baixar_vistoria(uuid)',
    'public.app_buscar_entradas(text)',
    'public.app_buscar_laudos(text)',
    'public.app_contar_ao_criar()',
    'public.app_contar_fotos()',
    'public.app_eh_gestor()',
    'public.app_historico_imovel(text)',
    'public.app_listar_equipe()',
    'public.app_meu_email()',
    'public.app_pode_baixar()',
    'public.app_pode_gravar_pasta(text)',
    'public.app_pode_ler_pasta(text)',
    'public.app_sem_acento(text)',
    'public.app_usuario_de(text)',
    'public.rv_app_fotos_conferir()',
    'public.rv_app_limpeza2()',
    'public.rv_atrib_minuto(text)',
    'public.rv_atrib_periodo(text)',
    'public.rv_atrib_quando(text)',
    'public.rv_atrib_resumo(public.portal_agenda)',
    'public.rv_atrib_tipo(text)',
    'public.rv_cancelar_convite(text)',
    'public.rv_convidar(text, text, text)',
    'public.rv_docs_fill()',
    'public.rv_entrar(text, text)',
    'public.rv_gestor()',
    'public.rv_grupo_de_regiao(text)',
    'public.rv_jsonb_seguro(text)',
    'public.rv_master_email()',
    'public.rv_media_nn(numeric[])',
    'public.rv_membro()',
    'public.rv_nota_maior(numeric, numeric)',
    'public.rv_nota_menor(numeric, numeric)',
    'public.rv_novo_codigo()',
    'public.rv_num(text)',
    'public.rv_pode_escrever(text)',
    'public.rv_set_membro(uuid, text, boolean)'
  ]::regprocedure[] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end $$;

-- 2) app_email_do_usuario: continua aberta (login do app), só para vistoriador ativo.
create or replace function public.app_email_do_usuario(p_usuario text)
 returns text
 language sql
 stable security definer
 set search_path to ''
as $function$
  select m.email from public.portal_membros m
   where coalesce(m.ativo, true)
     and coalesce(m.email, '') <> ''
     and char_length(btrim(coalesce(p_usuario, ''))) >= 3
     and public.app_usuario_de(m.nome) = public.app_usuario_de(replace(p_usuario, '.', ' '))
   limit 1
$function$;
revoke execute on function public.app_email_do_usuario(text) from public;
grant execute on function public.app_email_do_usuario(text) to anon, authenticated, service_role;

-- 3) search_path vazio (corpos já usam nomes completos).
alter function public.app_usuario_de(text) set search_path = '';
alter function public.rv_master_email() set search_path = '';
alter function public.app_buscar_laudos(text) set search_path = '';
alter function public.rv_app_fotos_conferir() set search_path = '';
alter function public.rv_docs_fill() set search_path = '';

-- 4) Servidor de verdade: role = service_role no JWT, ou conexão direta ao banco sem JWT (pg_cron).
create or replace function public.rv_eh_servico()
 returns boolean
 language sql
 stable
 set search_path to ''
as $function$
  select coalesce(auth.jwt() ->> 'role', '') = 'service_role'
      or (nullif(current_setting('request.jwt.claims', true), '') is null
          and session_user not in ('authenticator', 'anon', 'authenticated'))
$function$;
revoke execute on function public.rv_eh_servico() from public, anon;
grant execute on function public.rv_eh_servico() to authenticated, service_role;

create or replace function public.rv_exigir_servico()
 returns void
 language plpgsql
 stable
 set search_path to ''
as $function$
begin
  if not public.rv_eh_servico() then
    raise exception 'Uso restrito ao servidor.' using errcode = '42501';
  end if;
end $function$;

-- rv_personalizacao: sem JWT de serviço, confere a imobiliária (ou gestor) como sempre.
CREATE OR REPLACE FUNCTION public.rv_personalizacao(p_imob_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  p jsonb := public.rv_personalizacao_padrao();
  r public.rv_personalizacao;
  v_nome text;
begin
  if not public.rv_eh_servico() then
    perform public.rv_exigir_imob(p_imob_id);
  end if;
  select i.nome into v_nome from public.portal_imobiliarias i where i.id = p_imob_id;
  if not found then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  select * into r from public.rv_personalizacao x where x.imob_id = p_imob_id;
  return jsonb_build_object(
    'imob_id', p_imob_id,
    'nome_cadastro', v_nome,
    'versao', coalesce(r.versao, 0),
    'personalizada', r.imob_id is not null,
    'nome_exibicao', coalesce(nullif(btrim(r.nome_exibicao), ''), v_nome),
    'nome_exibicao_proprio', nullif(btrim(r.nome_exibicao), ''),
    'logo_path', r.logo_path,
    'cor_primaria', coalesce(r.cor_primaria, p ->> 'cor_primaria'),
    'cor_destaque', coalesce(r.cor_destaque, p ->> 'cor_destaque'),
    'consideracoes_iniciais', (p -> 'consideracoes_iniciais')
                              || jsonb_strip_nulls(coalesce(r.consideracoes_iniciais, '{}'::jsonb)),
    'consideracoes_finais', (p -> 'consideracoes_finais')
                            || jsonb_strip_nulls(coalesce(r.consideracoes_finais, '{}'::jsonb)),
    'mostrar_sugestao_reparos', coalesce(r.mostrar_sugestao_reparos, true),
    'rodape', coalesce(r.rodape, ''),
    'atualizado_em', r.atualizado_em,
    'atualizado_por', r.atualizado_por,
    'padrao', p);
end $function$;

-- rv_ia_politica: mesmo critério de servidor.
CREATE OR REPLACE FUNCTION public.rv_ia_politica()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_papel text := case when public.rv_eh_servico() then 'service_role' else 'usuario' end;
  v_modo text := coalesce(public.rv_ajuste_json('ia_modo', '"economico"'::jsonb) #>> '{}', 'economico');
  v_mods jsonb := public.rv_ajuste_json('ia_modelos', '{}'::jsonb);
  o jsonb := public.rv_ajuste_json('ia_orcamento', '{}'::jsonb);
  v_agora_br timestamp := now() at time zone 'America/Sao_Paulo';
  v_ini_mes timestamptz := date_trunc('month', v_agora_br) at time zone 'America/Sao_Paulo';
  v_ini_dia timestamptz := date_trunc('day', v_agora_br) at time zone 'America/Sao_Paulo';
  v_mes numeric := public.rv_ia_gasto_brl(date_trunc('month', v_agora_br) at time zone 'America/Sao_Paulo');
  v_dia numeric := public.rv_ia_gasto_brl(date_trunc('day', v_agora_br) at time zone 'America/Sao_Paulo');
  v_lim_mes numeric := nullif(public.rv_num(o ->> 'mensal_brl'), 0);
  v_lim_dia numeric := nullif(public.rv_num(o ->> 'diario_brl'), 0);
  v_alerta numeric := coalesce(public.rv_num(o ->> 'alerta_pct'), 80);
  v_forcar_ate timestamptz;
  v_forcado boolean;
  v_estourou text := null;
  v_efetivo text;
begin
  if v_papel <> 'service_role' then perform public.rv_exigir_gestor(); end if;
  if v_modo not in ('economico', 'completo') then v_modo := 'economico'; end if;
  begin
    v_forcar_ate := nullif(o ->> 'forcar_ate', '')::timestamptz;
  exception when others then v_forcar_ate := null;
  end;
  v_forcado := v_forcar_ate is not null and v_forcar_ate > now();
  if v_lim_mes is not null and v_mes >= v_lim_mes then v_estourou := 'mensal';
  elsif v_lim_dia is not null and v_dia >= v_lim_dia then v_estourou := 'diario';
  end if;
  v_efetivo := case when v_estourou is not null and not v_forcado then 'minimo' else v_modo end;
  return jsonb_build_object(
    'modo', v_modo,
    'modo_efetivo', v_efetivo,
    'motivo', case when v_efetivo = 'minimo' then 'Orçamento ' || case v_estourou when 'mensal' then 'do mês' else 'do dia' end ||
                     ' da IA atingido: só regras e correção de texto (Haiku), sem IA nas fotos, até o próximo período.'
                   when v_estourou is not null then 'Orçamento atingido, mas um gestor liberou o uso até ' ||
                     to_char(v_forcar_ate at time zone 'America/Sao_Paulo', 'DD/MM HH24:MI') || '.'
                   else null end,
    'modelos', coalesce(v_mods -> v_modo, '{}'::jsonb),
    'limiares', public.rv_ajuste_json('ia_foto_limiares', '{"nitidez_min": 12, "brilho_min": 35, "brilho_max": 240}'::jsonb),
    'lote', public.rv_ia_lote_config(),
    'orcamento', jsonb_build_object(
      'mensal_brl', v_lim_mes, 'diario_brl', v_lim_dia, 'alerta_pct', v_alerta,
      'mes_brl', round(v_mes, 2), 'dia_brl', round(v_dia, 2),
      'pct_mes', case when v_lim_mes is null then null else round(100 * v_mes / v_lim_mes, 1) end,
      'pct_dia', case when v_lim_dia is null then null else round(100 * v_dia / v_lim_dia, 1) end,
      'inicio_mes', v_ini_mes, 'inicio_dia', v_ini_dia,
      'estourou', v_estourou, 'forcado', v_forcado, 'forcar_ate', v_forcar_ate, 'forcado_por', o ->> 'forcado_por'));
end $function$;
