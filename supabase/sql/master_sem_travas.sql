-- Regra do dono (28/10): "o meu login pode liberar e editar e imprimir qualquer vistoria, sem amarra sem trava".
-- Vale só para o ADM master ativo de public.rv_masters (rv_eh_master(); hoje: tiago@renovavistoria.com.br e as contas
-- provisórias junno.campos@, luiz.gustavo@ e reginaldo@pendente.local). Gestor comum continua com as travas.
--   * rv_bloqueios_liberacao: para o master devolve pode = true (os bloqueios continuam na lista, só informando),
--     mais master = true e pode_sem_master (o que valeria para um gestor comum).
--   * rv_liberar: o master libera mesmo com bloqueios (vistoria não concluída, achados abertos, IA pendente,
--     sugestões, refazer, medidores); fica registrado em rv_master_acoes (acao 'liberar_forcado' + os bloqueios).
--   * rv_definir_situacao: o master pode levar direto de em_revisao a em_contestacao/encerrada (libera antes, forçado).
--   * rv_correcoes_antes: a trava de laudo assinado (ia_sem_reescrever_liberada.sql) não vale para o master; a
--     correção entra e fica registrada em rv_master_acoes (acao 'corrigir_laudo_assinado').
--   * PDF/página do laudo (painel-laudo-dados + laudo_pdf.py): o master gera em qualquer situação (sem marca d'água).
-- rv_master_acoes: só leitura para gestor (RLS); grava só pela função rv_master_registrar (que só grava para master).
-- O painel já sabe se é master por rv_eh_master() (ou rv_app_perfil().master).
-- Aditivo: tabela e funções novas, CREATE OR REPLACE. Aplicado como migração "rv_master_sem_travas".

create table if not exists public.rv_master_acoes (
  id          bigint generated always as identity primary key,
  em          timestamptz not null default now(),
  email       text not null,
  acao        text not null,
  vistoria_id uuid,
  detalhe     jsonb
);
create index if not exists rv_master_acoes_vistoria on public.rv_master_acoes (vistoria_id, em desc);
alter table public.rv_master_acoes enable row level security;
revoke all on table public.rv_master_acoes from anon, authenticated;
grant select on table public.rv_master_acoes to authenticated;
do $$ begin
  if not exists (select 1 from pg_policy where polname = 'rv_master_acoes_gestor_ler'
                  and polrelid = 'public.rv_master_acoes'::regclass) then
    create policy rv_master_acoes_gestor_ler on public.rv_master_acoes for select to authenticated
      using ((select public.app_eh_gestor()));
  end if;
end $$;

create or replace function public.rv_master_registrar(p_acao text, p_vistoria_id uuid, p_detalhe jsonb default null)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  if not coalesce(public.rv_eh_master(), false) then return; end if;
  insert into public.rv_master_acoes (email, acao, vistoria_id, detalhe)
  values (public.app_meu_email(), left(coalesce(p_acao, ''), 80), p_vistoria_id, p_detalhe);
exception when others then
  raise warning 'rv_master_registrar: %', sqlerrm;
end $function$;
revoke execute on function public.rv_master_registrar(text, uuid, jsonb) from public, anon;
grant execute on function public.rv_master_registrar(text, uuid, jsonb) to authenticated, service_role;

create or replace function public.rv_bloqueios_liberacao(vistoria_id uuid)
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare b jsonb;
begin
  perform public.rv_exigir_gestor();
  b := public.rv_bloqueios_interno(rv_bloqueios_liberacao.vistoria_id);
  if coalesce(public.rv_eh_master(), false) then
    -- Master libera sem trava: os bloqueios só informam.
    return b || jsonb_build_object('pode', true, 'master', true, 'pode_sem_master', b -> 'pode');
  end if;
  return b;
end $function$;

create or replace function public.rv_liberar(vistoria_id uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_id uuid := rv_liberar.vistoria_id;
  r record;
  b jsonb;
  v_forcado boolean := false;
begin
  perform public.rv_exigir_gestor();
  perform public.rv_garantir_revisao(v_id);
  select x.* into r from public.rv_revisoes x where x.vistoria_id = v_id for update;
  if not found then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0002';
  end if;
  if r.situacao <> 'em_revisao' then
    return jsonb_build_object('ok', true, 'ja_liberada', true, 'situacao', r.situacao, 'codigo_rv', r.codigo_rv,
                              'liberada_em', r.liberada_em, 'revisor_email', r.revisor_email);
  end if;
  b := public.rv_bloqueios_interno(v_id);
  if not (b ->> 'pode')::boolean then
    if coalesce(public.rv_eh_master(), false) then
      -- ADM master: libera sem trava; só registra o que estava pendente.
      v_forcado := true;
      perform public.rv_master_registrar('liberar_forcado', v_id, jsonb_build_object('bloqueios', b -> 'bloqueios'));
    else
      raise exception 'Não é possível liberar: %',
        (select string_agg(x ->> 'mensagem', ' ') from jsonb_array_elements(b -> 'bloqueios') x)
        using errcode = 'P0001', detail = (b -> 'bloqueios')::text;
    end if;
  end if;
  update public.rv_revisoes x
     set situacao = 'liberada', revisor_email = public.app_meu_email(), liberada_em = now(), atualizado_em = now()
   where x.vistoria_id = v_id;
  perform public.rv_pos_liberacao(v_id, public.app_meu_email());
  return jsonb_build_object('ok', true, 'ja_liberada', false, 'situacao', 'liberada', 'codigo_rv', r.codigo_rv,
                            'liberada_em', now(), 'revisor_email', public.app_meu_email(),
                            'forcado_master', v_forcado,
                            'bloqueios_ignorados', case when v_forcado then b -> 'bloqueios' else '[]'::jsonb end);
end $function$;

create or replace function public.rv_definir_situacao(vistoria_id uuid, situacao text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_id uuid := rv_definir_situacao.vistoria_id;
  v_nova text := rv_definir_situacao.situacao;
  v_atual text;
  v_master boolean := coalesce(public.rv_eh_master(), false);
begin
  perform public.rv_exigir_gestor();
  if v_nova not in ('em_revisao', 'liberada', 'em_contestacao', 'encerrada') then
    raise exception 'Situação inválida.' using errcode = '22023';
  end if;
  if v_master then perform public.rv_garantir_revisao(v_id); end if;
  select x.situacao into v_atual from public.rv_revisoes x where x.vistoria_id = v_id for update;
  if v_atual is null then
    raise exception 'Esta vistoria ainda não entrou em revisão (não foi concluída no app).' using errcode = 'P0001';
  end if;
  if v_nova = 'liberada' and v_atual = 'em_revisao' then
    return public.rv_liberar(v_id);
  end if;
  if v_nova in ('em_contestacao', 'encerrada') and v_atual = 'em_revisao' then
    if not v_master then
      raise exception 'Libere a vistoria antes.' using errcode = 'P0001';
    end if;
    perform public.rv_liberar(v_id); -- master: libera (forçado se preciso) e segue para a situação pedida
  end if;
  update public.rv_revisoes x
     set situacao = v_nova, atualizado_em = now(),
         liberada_em = case when v_nova = 'em_revisao' then null else x.liberada_em end
   where x.vistoria_id = v_id;
  return jsonb_build_object('ok', true, 'situacao', v_nova);
end $function$;

create or replace function public.rv_correcoes_antes()
 returns trigger
 language plpgsql
 set search_path to ''
as $function$
begin
  -- Laudo assinado: o texto que a pessoa assinou não muda sem reabrir a revisão (exceto chave de serviço, as
  -- funções do banco que marcam rv.correcoes_sistema, como o "Refeito" do app, e o ADM master — registrado).
  if not public.rv_eh_servico() and coalesce(current_setting('rv.correcoes_sistema', true), '') <> 'on'
     and public.rv_laudo_assinado_fechado(new.vistoria_id)
     and (tg_op = 'INSERT' and new.situacao in ('aplicada', 'aceita')
          or tg_op = 'UPDATE' and new.situacao is distinct from old.situacao
             and (new.situacao in ('aplicada', 'aceita') or old.situacao in ('aplicada', 'aceita'))) then
    if coalesce(public.rv_eh_master(), false) then
      perform public.rv_master_registrar('corrigir_laudo_assinado', new.vistoria_id,
        jsonb_build_object('operacao', tg_op, 'item_id', new.item_id, 'situacao', new.situacao,
                           'situacao_anterior', to_jsonb(old) ->> 'situacao'));
    else
      raise exception 'Este laudo já foi assinado. Para corrigir o texto, reabra a revisão da vistoria (situação "Em revisão") e corrija de novo; as assinaturas continuam registradas com o texto que foi assinado.'
        using errcode = 'P0001';
    end if;
  end if;
  if tg_op = 'INSERT' then
    if new.por is null or new.por = '' then new.por := coalesce(nullif(public.app_meu_email(), ''), 'IA'); end if;
    return new;
  end if;
  if new.situacao is distinct from old.situacao then
    new.decidido_por := coalesce(nullif(public.app_meu_email(), ''), 'IA');
    new.decidido_em := now();
    if new.situacao = 'aceita' then new.em := now(); end if;
  end if;
  return new;
end $function$;
