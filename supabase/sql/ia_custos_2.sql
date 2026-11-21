-- Custo da IA, parte 2: "tudo se reduz sem perder qualidade" (painel/CUSTO_IA.md, seções 1, 2 e 4).
-- ADITIVO: 2 tabelas novas (rv_ia_lote, rv_ia_comparar_cache), linhas/chaves novas em rv_ajustes, funções novas rv_ia_lote_*
-- e rv_ia_comparar_cache_*, e novas versões de rv_ia_situacao / rv_ia_salvar_config / rv_ia_custo_painel / rv_ia_politica
-- (só acrescentam chaves ao JSON devolvido). Nada de DROP/DELETE/TRUNCATE. Permissões no fim, aplicadas à parte.
--
-- O que muda:
--   1. Rota nova "comparar_texto" (copiloto da saída SEM fotos, Haiku): o app compara primeiro pelos textos e só manda
--      fotos quando precisa (alteração/reparo, item crítico, texto diferente da entrada, suspeita na passada por texto).
--   2. "Descrever pelas fotos" passa a Haiku no modo econômico (4 fotos a ~768 px); Sonnet continua no modo completo.
--   3. rv_ia_comparar_cache: a "Revisão da Nova" ao concluir não paga de novo um item já comparado e sem mudança
--      (chave = SHA-256 que o app calcula dos textos + ids das fotos + decisão; o servidor junta versão e modelo).
--   4. rv_ia_lote: fila da revisão do painel pela Message Batches API (50% de desconto). pg_cron a cada 10 min chama a
--      Edge Function painel-ia (acao "lote_rodar" = colher + enviar) via pg_net com o segredo do Vault (rv_ia_segredo).
--      Os resultados caem exatamente onde a revisão síncrona grava (rv_ia_achados, rv_correcoes, caches, rv_ia_custos
--      com lote = true). O gestor pode sempre clicar "Revisar agora" no painel (caminho síncrono de sempre).

-- ===========================================================================
-- 1. Tabelas
-- ===========================================================================
-- Fila da revisão em lote: uma linha por item (item_id null = revisão geral). `pedido` guarda SÓ metadados:
-- {rodada, chamadas:[{id (custom_id), tipo texto|foto, chave (cache), sha256, nivel, modelo, rota, entrada}]}.
create table if not exists public.rv_ia_lote (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  item_id text,
  pedido jsonb not null default '{}'::jsonb,
  batch_id text,
  situacao text not null default 'fila' check (situacao in ('fila', 'enviado', 'concluido', 'erro', 'cancelado')),
  erro text,
  criado_em timestamptz not null default now(),
  enviado_em timestamptz,
  concluido_em timestamptz,
  execucao_id uuid
);
create index if not exists rv_ia_lote_vistoria on public.rv_ia_lote (vistoria_id, item_id);
create index if not exists rv_ia_lote_abertos on public.rv_ia_lote (situacao, criado_em) where situacao in ('fila', 'enviado');
create index if not exists rv_ia_lote_batch on public.rv_ia_lote (batch_id) where batch_id is not null;
alter table public.rv_ia_lote enable row level security;
do $$ begin
  if not exists (select 1 from pg_policy where polrelid = 'public.rv_ia_lote'::regclass and polname = 'rv_ia_lote_gestor_ler') then
    create policy rv_ia_lote_gestor_ler on public.rv_ia_lote for select to authenticated using ((select public.app_eh_gestor()));
  end if;
end $$;

-- Cache da comparação do app (Revisão da Nova ao concluir a saída). chave = SHA-256(versão | modelo | com/sem fotos |
-- chave do app). A resposta é o JSON {texto, pendencias, avisos} — o mesmo conteúdo que o app já manda ao servidor no
-- snapshot (item.copiloto) e que o painel grava em rv_ia_achados. Só o servidor escreve; gestor lê.
create table if not exists public.rv_ia_comparar_cache (
  chave text primary key,
  modelo text not null,
  resposta jsonb not null,
  em timestamptz not null default now(),
  usos integer not null default 1
);
alter table public.rv_ia_comparar_cache enable row level security;
do $$ begin
  if not exists (select 1 from pg_policy where polrelid = 'public.rv_ia_comparar_cache'::regclass and polname = 'rv_ia_comparar_cache_gestor_ler') then
    create policy rv_ia_comparar_cache_gestor_ler on public.rv_ia_comparar_cache for select to authenticated using ((select public.app_eh_gestor()));
  end if;
end $$;

-- ===========================================================================
-- 2. Ajustes: rota nova nos dois modos, descrever → Haiku no econômico (decisão do dono), configuração do lote.
-- ===========================================================================
update public.rv_ajustes
   set valor = jsonb_set(jsonb_set(jsonb_set(valor,
                 '{economico,comparar_texto}', to_jsonb('claude-haiku-5-5'::text), true),
                 '{completo,comparar_texto}', to_jsonb('claude-sonnet-5-5'::text), true),
                 '{economico,descrever}', to_jsonb('claude-haiku-5-5'::text), true),
       atualizado_em = now(), atualizado_por = 'sistema'
 where chave = 'ia_modelos';

-- ativo: a revisão do painel vai pelo lote (o gestor pode sempre "Revisar agora"); dias: só vistorias concluídas nos
-- últimos N dias entram na fila; espera_fotos_min: vistoria com fotos ainda chegando espera até N minutos depois de
-- concluída antes de entrar.
insert into public.rv_ajustes (chave, valor, atualizado_por) values
  ('ia_lote', '{"ativo": true, "dias": 14, "espera_fotos_min": 30}'::jsonb, 'sistema')
on conflict (chave) do nothing;

-- ===========================================================================
-- 3. Cache da comparação (servidor)
-- ===========================================================================
create or replace function public.rv_ia_comparar_cache_ler(p_chave text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare r record;
begin
  perform public.rv_exigir_servico();
  select c.modelo, c.resposta into r from public.rv_ia_comparar_cache c where c.chave = p_chave;
  if not found then return null; end if;
  update public.rv_ia_comparar_cache c set usos = c.usos + 1 where c.chave = p_chave;
  return jsonb_build_object('modelo', r.modelo, 'resposta', r.resposta);
end $$;

create or replace function public.rv_ia_comparar_cache_gravar(p_chave text, p_modelo text, p_resposta jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform public.rv_exigir_servico();
  if coalesce(p_chave, '') = '' or p_resposta is null then return; end if;
  insert into public.rv_ia_comparar_cache (chave, modelo, resposta) values (p_chave, left(coalesce(p_modelo, '?'), 80), p_resposta)
  on conflict (chave) do update set modelo = excluded.modelo, resposta = excluded.resposta, em = now();
end $$;

-- ===========================================================================
-- 4. Lote (Message Batches)
-- ===========================================================================
create or replace function public.rv_ia_lote_config()
returns jsonb language sql stable security definer set search_path = '' as $$
  select '{"ativo": true, "dias": 14, "espera_fotos_min": 30}'::jsonb || public.rv_ajuste_json('ia_lote', '{}'::jsonb)
$$;

-- Vistorias concluídas, em revisão, recentes e com as fotos já no servidor (ou concluídas há mais de espera_fotos_min).
create or replace function public.rv_ia_lote_candidatas()
returns setof uuid language sql stable security definer set search_path = '' as $$
  with c as (select public.rv_ia_lote_config() as cfg)
  select v.id
    from public.app_vistorias v
    join public.rv_revisoes r on r.vistoria_id = v.id, c
   where v.status in ('finalizadaAguardandoEnvio', 'enviada')
     and r.situacao = 'em_revisao'
     and v.atualizado_em > now() - make_interval(days => greatest(1, coalesce((c.cfg ->> 'dias')::integer, 14)))
     and (coalesce(v.fotos_confirmadas, 0) >= coalesce(v.total_fotos, 0)
          or coalesce(public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim'), v.atualizado_em)
             < now() - make_interval(mins => greatest(0, coalesce((c.cfg ->> 'espera_fotos_min')::integer, 30))))
$$;

-- Põe na fila o que falta a IA revisar nas vistorias candidatas (item a item + a revisão geral). Devolve quantas linhas
-- entraram. Não repete: linha aberta (fila/enviado), concluída há menos de 24 h ou com erro há menos de 6 h não volta;
-- item que o gestor está revisando agora (execução rodando) também não.
create or replace function public.rv_ia_lote_enfileirar()
returns integer language plpgsql volatile security definer set search_path = '' as $$
declare
  v uuid;
  s jsonb;
  it text;
  n integer := 0;
  alvos text[];
begin
  perform public.rv_exigir_servico();
  if not coalesce((public.rv_ia_lote_config() ->> 'ativo')::boolean, true) then return 0; end if;
  for v in select * from public.rv_ia_lote_candidatas() loop
    s := public.rv_ia_situacao(v);
    alvos := array(select jsonb_array_elements_text(coalesce(s -> 'itens_pendentes', '[]'::jsonb)));
    if not coalesce((s ->> 'geral_concluida')::boolean, false) then alvos := array_append(alvos, ''::text); -- '' = a revisão geral (20/11/2026: "alvos || ''" quebrava: '' não é array) end if;
    foreach it in array alvos loop
      continue when exists (select 1 from jsonb_array_elements_text(coalesce(s -> 'rodando', '[]'::jsonb)) r where r = it);
      continue when exists (select 1 from public.rv_ia_lote l
                             where l.vistoria_id = v and l.item_id is not distinct from nullif(it, '')
                               and (l.situacao in ('fila', 'enviado')
                                    or (l.situacao = 'concluido' and l.concluido_em > now() - interval '24 hours')
                                    or (l.situacao = 'erro' and coalesce(l.concluido_em, l.criado_em) > now() - interval '6 hours')));
      insert into public.rv_ia_lote (vistoria_id, item_id) values (v, nullif(it, ''));
      n := n + 1;
    end loop;
  end loop;
  return n;
end $$;

-- Há algo para o lote fazer? (linhas abertas, ou vistoria candidata com pendência) — evita chamar a função à toa.
create or replace function public.rv_ia_lote_ha_trabalho()
returns boolean language plpgsql stable security definer set search_path = '' as $$
declare v uuid; s jsonb;
begin
  if not coalesce((public.rv_ia_lote_config() ->> 'ativo')::boolean, true) then return false; end if;
  if exists (select 1 from public.rv_ia_lote l where l.situacao in ('fila', 'enviado')) then return true; end if;
  for v in select * from public.rv_ia_lote_candidatas() loop
    s := public.rv_ia_situacao(v);
    if jsonb_array_length(coalesce(s -> 'itens_pendentes', '[]'::jsonb)) > 0 or not coalesce((s ->> 'geral_concluida')::boolean, false) then
      return true;
    end if;
  end loop;
  return false;
end $$;

-- Disparo pelo pg_cron (a cada 10 min): colhe lotes prontos e envia o próximo. Mesmo padrão da geocodificação:
-- header x-ia-segredo com o segredo do Vault (rv_ia_segredo), conferido pela função pelo SHA-256 (privado.rv_segredos_servico).
create or replace function public.rv_ia_lote_disparar()
returns void language plpgsql security definer set search_path = '' as $$
declare s text;
begin
  if not public.rv_ia_lote_ha_trabalho() then return; end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_ia_segredo';
  if s is null then return; end if;
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/painel-ia',
    body := jsonb_build_object('acao', 'lote_rodar', 'origem', 'cron'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-ia-segredo', s),
    timeout_milliseconds := 150000);
end $$;

-- Situação da IA na vistoria: igual à anterior + 'lote' {ativo, fila, enviado, desde, ultimo_erro} (o painel mostra
-- "Revisão da Nova em andamento (lote)" e o botão "Revisar agora").
create or replace function public.rv_ia_situacao(p_vistoria_id uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  with itens as (select i from public.rv_itens_da_vistoria(p_vistoria_id) i),
  ok as (select distinct e.item_id from public.rv_ia_execucoes e
          where e.vistoria_id = p_vistoria_id and e.concluido_em is not null and e.erro is null
            and e.substituido_em is null),
  rodando as (select distinct coalesce(e.item_id, '') as item_id from public.rv_ia_execucoes e
               where e.vistoria_id = p_vistoria_id and e.concluido_em is null and e.erro is null
                 and e.substituido_em is null and e.iniciado_em > now() - interval '10 minutes'),
  lote as (select count(*) filter (where l.situacao = 'fila') as fila,
                  count(*) filter (where l.situacao = 'enviado') as enviado,
                  min(l.criado_em) filter (where l.situacao in ('fila', 'enviado')) as desde,
                  max(l.erro) filter (where l.situacao = 'erro' and coalesce(l.concluido_em, l.criado_em) > now() - interval '6 hours') as ultimo_erro
             from public.rv_ia_lote l where l.vistoria_id = p_vistoria_id)
  select jsonb_build_object(
    'itens_total', (select count(*) from itens),
    'itens_pendentes', coalesce((select jsonb_agg(i) from itens where i not in (select item_id from ok where item_id is not null)), '[]'::jsonb),
    'rodando', coalesce((select jsonb_agg(item_id) from rodando), '[]'::jsonb),
    'geral_concluida', exists (select 1 from ok where item_id is null),
    'ia_em', (select r.ia_em from public.rv_revisoes r where r.vistoria_id = p_vistoria_id),
    'lote', (select jsonb_build_object('ativo', coalesce((public.rv_ia_lote_config() ->> 'ativo')::boolean, true),
                                       'fila', l.fila, 'enviado', l.enviado, 'desde', l.desde, 'ultimo_erro', l.ultimo_erro) from lote l))
$$;

-- ===========================================================================
-- 5. Política, configuração e painel de custo: chaves novas
-- ===========================================================================
-- rv_ia_politica ganha 'lote' (config); o resto é idêntico a ia_custos.sql.
create or replace function public.rv_ia_politica()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_papel text := coalesce(auth.jwt() ->> 'role', 'service_role');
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
end $$;

-- rv_ia_salvar_config: aceita a rota 'comparar_texto' e {lote_ativo: boolean}.
create or replace function public.rv_ia_salvar_config(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_email text := public.app_meu_email();
  v_permitidos text[] := array['claude-haiku-5-5', 'claude-sonnet-5-5', 'claude-opus-5-5'];
  v_rotas text[] := array['corrigir', 'descrever', 'comparar', 'comparar_texto', 'ler_laudo', 'painel_texto', 'painel_foto', 'painel_critico', 'painel_geral'];
  o jsonb;
  m jsonb;
  k text;
  r text;
  n numeric;
begin
  perform public.rv_exigir_gestor();
  if p ? 'modo' then
    if p ->> 'modo' not in ('economico', 'completo') then raise exception 'Modo inválido (use econômico ou completo).' using errcode = '22023'; end if;
    insert into public.rv_ajustes (chave, valor, atualizado_por) values ('ia_modo', to_jsonb(p ->> 'modo'), v_email)
      on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  end if;
  if p ? 'modelos' then
    m := public.rv_ajuste_json('ia_modelos', '{}'::jsonb);
    for k in select jsonb_object_keys(p -> 'modelos') loop
      if k not in ('economico', 'completo') then raise exception 'Modo inválido: %.', k using errcode = '22023'; end if;
      for r in select jsonb_object_keys(p -> 'modelos' -> k) loop
        if not (r = any (v_rotas)) then raise exception 'Rota inválida: %.', r using errcode = '22023'; end if;
        if not ((p -> 'modelos' -> k ->> r) = any (v_permitidos)) then
          raise exception 'Modelo inválido para %: %.', r, p -> 'modelos' -> k ->> r using errcode = '22023';
        end if;
        m := jsonb_set(m, array[k], coalesce(m -> k, '{}'::jsonb) || jsonb_build_object(r, p -> 'modelos' -> k ->> r));
      end loop;
    end loop;
    insert into public.rv_ajustes (chave, valor, atualizado_por) values ('ia_modelos', m, v_email)
      on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  end if;
  o := public.rv_ajuste_json('ia_orcamento', '{}'::jsonb);
  if p ? 'mensal_brl' then
    n := public.rv_num(p ->> 'mensal_brl');
    if n is null or n < 0 or n > 1000000 then raise exception 'Orçamento mensal inválido.' using errcode = '22023'; end if;
    o := o || jsonb_build_object('mensal_brl', n);
  end if;
  if p ? 'diario_brl' then
    n := public.rv_num(p ->> 'diario_brl');
    if n is null or n < 0 or n > 100000 then raise exception 'Orçamento diário inválido.' using errcode = '22023'; end if;
    o := o || jsonb_build_object('diario_brl', n);
  end if;
  if p ? 'alerta_pct' then
    n := public.rv_num(p ->> 'alerta_pct');
    if n is null or n < 10 or n > 100 then raise exception 'Alerta deve ficar entre 10%% e 100%%.' using errcode = '22023'; end if;
    o := o || jsonb_build_object('alerta_pct', n);
  end if;
  if p ? 'forcar_horas' then
    n := public.rv_num(p ->> 'forcar_horas');
    if n is null or n < 0 or n > 72 then raise exception 'Liberação de 0 a 72 horas.' using errcode = '22023'; end if;
    o := o || case when n = 0 then jsonb_build_object('forcar_ate', null, 'forcado_por', null)
                   else jsonb_build_object('forcar_ate', now() + make_interval(secs => (n * 3600)::double precision), 'forcado_por', v_email) end;
  end if;
  if p ?| array['mensal_brl', 'diario_brl', 'alerta_pct', 'forcar_horas'] then
    insert into public.rv_ajustes (chave, valor, atualizado_por) values ('ia_orcamento', o, v_email)
      on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  end if;
  if p ? 'usd_brl' then
    n := public.rv_num(p ->> 'usd_brl');
    if n is null or n < 1 or n > 50 then raise exception 'Câmbio inválido.' using errcode = '22023'; end if;
    update public.rv_ajustes set valor = jsonb_set(valor, '{usd_brl}', to_jsonb(n)), atualizado_em = now(), atualizado_por = v_email
     where chave = 'ia_precos';
  end if;
  if p ? 'lote_ativo' then
    if jsonb_typeof(p -> 'lote_ativo') <> 'boolean' then raise exception 'lote_ativo deve ser verdadeiro ou falso.' using errcode = '22023'; end if;
    insert into public.rv_ajustes (chave, valor, atualizado_por)
    values ('ia_lote', public.rv_ia_lote_config() || jsonb_build_object('ativo', (p ->> 'lote_ativo')::boolean), v_email)
      on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  end if;
  return public.rv_ia_politica();
end $$;

-- rv_ia_custo_painel: igual + 'lote' {chamadas, brl, economia_brl, fila, enviado} e 'comparar_cache' {respostas, reaproveitadas}.
create or replace function public.rv_ia_custo_painel(p_dias integer default 30)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  pol jsonb;
  v_agora_br timestamp := now() at time zone 'America/Sao_Paulo';
  v_ini_mes timestamptz := date_trunc('month', v_agora_br) at time zone 'America/Sao_Paulo';
  v_dias integer := least(greatest(coalesce(p_dias, 30), 1), 366);
  v_desde timestamptz := (date_trunc('day', v_agora_br) - make_interval(days => v_dias - 1)) at time zone 'America/Sao_Paulo';
  v_desc numeric := coalesce(public.rv_num(public.rv_ajuste_json('ia_precos', '{}'::jsonb) ->> 'lote_desconto'), 0.5);
begin
  perform public.rv_exigir_gestor();
  pol := public.rv_ia_politica();
  return jsonb_build_object(
    'politica', pol,
    'modelos_config', public.rv_ajuste_json('ia_modelos', '{}'::jsonb),
    'precos', public.rv_ajuste_json('ia_precos', '{}'::jsonb),
    'dias', v_dias,
    'mes', (select jsonb_build_object('brl', coalesce(round(sum(c.custo_brl), 2), 0), 'usd', coalesce(round(sum(c.custo_usd), 4), 0),
                                      'chamadas', count(*))
              from public.rv_ia_custos c where c.em >= v_ini_mes),
    'por_origem', coalesce((select jsonb_agg(x order by x.brl desc) from (
        select c.origem, round(sum(c.custo_brl), 2) as brl, count(*) as chamadas
          from public.rv_ia_custos c where c.em >= v_ini_mes group by c.origem) x), '[]'::jsonb),
    'por_modelo', coalesce((select jsonb_agg(x order by x.brl desc) from (
        select c.modelo, round(sum(c.custo_brl), 2) as brl, count(*) as chamadas,
               sum(c.tokens_entrada + c.cache_leitura + c.cache_escrita) as tokens_entrada, sum(c.tokens_saida) as tokens_saida
          from public.rv_ia_custos c where c.em >= v_ini_mes group by c.modelo) x), '[]'::jsonb),
    'por_rota', coalesce((select jsonb_agg(x order by x.brl desc) from (
        select c.origem, c.rota, c.nivel, round(sum(c.custo_brl), 2) as brl, count(*) as chamadas,
               round(avg(c.custo_brl), 4) as brl_medio
          from public.rv_ia_custos c where c.em >= v_ini_mes group by c.origem, c.rota, c.nivel) x), '[]'::jsonb),
    'por_dia', coalesce((select jsonb_agg(x order by x.dia) from (
        select (c.em at time zone 'America/Sao_Paulo')::date as dia, round(sum(c.custo_brl), 2) as brl, count(*) as chamadas
          from public.rv_ia_custos c where c.em >= v_desde group by 1) x), '[]'::jsonb),
    'por_vistoria', (select jsonb_build_object('vistorias', count(*), 'brl_medio', coalesce(round(avg(t.brl), 2), 0))
                       from (select c.vistoria_id, sum(c.custo_brl) as brl from public.rv_ia_custos c
                              where c.em >= v_desde and c.vistoria_id is not null group by c.vistoria_id) t),
    'top_vistorias', coalesce((select jsonb_agg(x order by x.brl desc) from (
        select c.vistoria_id, round(sum(c.custo_brl), 2) as brl, count(*) as chamadas, max(c.em) as ultimo,
               max(v.tipo) as tipo, max(v.endereco) as endereco, max(r.codigo_rv) as codigo_rv
          from public.rv_ia_custos c
          left join public.app_vistorias v on v.id = c.vistoria_id
          left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
         where c.em >= v_desde and c.vistoria_id is not null
         group by c.vistoria_id order by sum(c.custo_brl) desc limit 10) x), '[]'::jsonb),
    'cache', (select jsonb_build_object(
                'leitura', coalesce(sum(c.cache_leitura), 0), 'escrita', coalesce(sum(c.cache_escrita), 0),
                'sem_cache', coalesce(sum(c.tokens_entrada), 0),
                'taxa_acerto', case when coalesce(sum(c.cache_leitura + c.cache_escrita), 0) = 0 then null
                                    else round(100.0 * sum(c.cache_leitura) / sum(c.cache_leitura + c.cache_escrita), 1) end)
                from public.rv_ia_custos c where c.em >= v_desde),
    'fotos_cache', (select jsonb_build_object('vereditos', count(*), 'reaproveitados', coalesce(sum(f.usos - 1), 0))
                      from public.rv_ia_foto_veredito f where f.em >= v_desde),
    'comparar_cache', (select jsonb_build_object('respostas', count(*), 'reaproveitadas', coalesce(sum(f.usos - 1), 0))
                         from public.rv_ia_comparar_cache f where f.em >= v_desde),
    'lote', (select jsonb_build_object(
               'chamadas', (select count(*) from public.rv_ia_custos c where c.em >= v_desde and c.lote),
               'brl', (select coalesce(round(sum(c.custo_brl), 2), 0) from public.rv_ia_custos c where c.em >= v_desde and c.lote),
               -- o que teria custado sem o lote menos o que custou
               'economia_brl', (select coalesce(round(sum(c.custo_brl) * (v_desc / nullif(1 - v_desc, 0)), 2), 0)
                                  from public.rv_ia_custos c where c.em >= v_desde and c.lote),
               'fila', (select count(*) from public.rv_ia_lote l where l.situacao = 'fila'),
               'enviado', (select count(*) from public.rv_ia_lote l where l.situacao = 'enviado'),
               'erros_6h', (select count(*) from public.rv_ia_lote l where l.situacao = 'erro' and coalesce(l.concluido_em, l.criado_em) > now() - interval '6 hours'))));
end $$;

-- ===========================================================================
-- 6. Permissões (APLICADAS à parte, depois do resto)
-- ===========================================================================
-- revoke all on public.rv_ia_lote, public.rv_ia_comparar_cache from anon;
-- revoke all on function public.rv_ia_comparar_cache_ler(text), public.rv_ia_comparar_cache_gravar(text, text, jsonb),
--   public.rv_ia_lote_config(), public.rv_ia_lote_candidatas(), public.rv_ia_lote_enfileirar(), public.rv_ia_lote_ha_trabalho(),
--   public.rv_ia_lote_disparar() from public, anon, authenticated;
-- grant execute on function public.rv_ia_comparar_cache_ler(text), public.rv_ia_comparar_cache_gravar(text, text, jsonb),
--   public.rv_ia_lote_config(), public.rv_ia_lote_candidatas(), public.rv_ia_lote_enfileirar(), public.rv_ia_lote_ha_trabalho()
--   to service_role;
-- revoke all on function public.rv_ia_situacao(uuid), public.rv_ia_politica() from public, anon;
-- grant execute on function public.rv_ia_politica(), public.rv_ia_custo_painel(integer), public.rv_ia_salvar_config(jsonb) to authenticated, service_role;

-- ===========================================================================
-- 7. Agendamento (APLICADO à parte): a cada 10 minutos
-- ===========================================================================
-- select cron.schedule('renova-ia-lote', '*/10 * * * *', $$select public.rv_ia_lote_disparar()$$);
