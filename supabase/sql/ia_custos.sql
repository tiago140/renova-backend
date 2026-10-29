-- Custo da IA: funil econômico, cache de veredito por foto, log de custo, orçamento e painel "Custo da IA".
-- ADITIVO: colunas novas (nulas) em app_fotos, 3 tabelas novas, linhas novas em rv_ajustes (on conflict do nothing),
-- funções novas rv_ia_*; rv_alertas_calc ganha o ramo 9 (orçamento da IA) — as 8 regras anteriores ficam iguais.
-- Nada de DROP/DELETE/TRUNCATE. Permissões (revoke/grant) no fim, aplicadas à parte. Documentação: painel/CUSTO_IA.md.
--
-- Preços (USD por milhão de tokens) da referência da API Claude (cache de 2026-10-06), para prompts até 100K tokens:
--   claude-haiku-5-5   entrada 0,10 · saída 0,50 · leitura de cache 0,01 · gravação de cache (5 min) 0,125
--   claude-sonnet-5-5  entrada 2,00 · saída 10,00 · leitura 0,20 · gravação 2,50
--   claude-opus-5-5    entrada 4,00 · saída 20,00 · leitura 0,20 · gravação 5,00
-- Message Batches: 50% de desconto em todos os tokens (inclusive cache). Câmbio USD→BRL configurável (usd_brl).

-- ===========================================================================
-- 1. Qualidade da foto medida no celular (níveis 0/1 do funil): nitidez (variância do laplaciano da miniatura)
--    e brilho médio (0–255). Nulas para fotos de apps antigos.
-- ===========================================================================
alter table public.app_fotos add column if not exists nitidez real;
alter table public.app_fotos add column if not exists brilho real;

-- ===========================================================================
-- 2. Tabelas
-- ===========================================================================
-- Uma linha por chamada paga à IA (só metadados: nunca o texto nem a foto).
create table if not exists public.rv_ia_custos (
  id bigint generated always as identity primary key,
  em timestamptz not null default now(),
  origem text not null check (origem in ('app', 'painel', 'api')),
  rota text not null,                 -- corrigir, descrever, comparar, ler_laudo, painel_texto, painel_foto, painel_critico, painel_geral
  modelo text not null,
  nivel smallint,                     -- funil do painel: 1 texto, 2 foto (Haiku), 3 crítico (Sonnet/Opus); null = app/api
  modo text,                          -- economico | completo | minimo (o efetivo na hora da chamada)
  tokens_entrada integer not null default 0,
  tokens_saida integer not null default 0,
  cache_leitura integer not null default 0,
  cache_escrita integer not null default 0,
  custo_usd numeric(14, 6) not null default 0,
  custo_brl numeric(14, 4) not null default 0,
  vistoria_id uuid,
  item_id text,
  ms integer,
  lote boolean not null default false -- Message Batches (50% de desconto)
);
create index if not exists rv_ia_custos_em on public.rv_ia_custos (em);
create index if not exists rv_ia_custos_vistoria on public.rv_ia_custos (vistoria_id) where vistoria_id is not null;
alter table public.rv_ia_custos enable row level security;
create policy rv_ia_custos_gestor_ler on public.rv_ia_custos for select to authenticated using ((select public.app_eh_gestor()));

-- Veredito por foto (cache: a mesma foto, com o mesmo contexto, nunca é paga duas vezes).
-- chave = SHA-256 de (sha256 da foto · nível · versão do prompt · item · contexto: leitura/quantidade/fotos da entrada).
create table if not exists public.rv_ia_foto_veredito (
  chave text primary key,
  sha256 text not null,
  nivel smallint not null,
  modelo text not null,
  status text not null check (status in ('ok', 'suspeito', 'ilegivel')),
  confianca numeric(4, 3) not null default 0,
  motivo text not null default '',
  mudanca text,                       -- nível 3 na saída: sim | nao | sem_entrada
  em timestamptz not null default now(),
  usos integer not null default 1
);
create index if not exists rv_ia_foto_veredito_sha on public.rv_ia_foto_veredito (sha256);
alter table public.rv_ia_foto_veredito enable row level security;
create policy rv_ia_foto_veredito_gestor_ler on public.rv_ia_foto_veredito for select to authenticated using ((select public.app_eh_gestor()));

-- Cache do nível de TEXTO do painel (revisar de novo o mesmo item, com o mesmo texto, não paga de novo).
-- Só o painel usa (dados da própria Renova, que já estão em app_vistorias/rv_correcoes); app e API não gravam conteúdo.
create table if not exists public.rv_ia_texto_cache (
  chave text primary key,
  modelo text not null,
  resposta jsonb not null,
  em timestamptz not null default now(),
  usos integer not null default 1
);
alter table public.rv_ia_texto_cache enable row level security;
create policy rv_ia_texto_cache_gestor_ler on public.rv_ia_texto_cache for select to authenticated using ((select public.app_eh_gestor()));

-- ===========================================================================
-- 3. Ajustes (padrões; o gestor muda em Ajustes → Custo da IA)
-- ===========================================================================
insert into public.rv_ajustes (chave, valor, atualizado_por) values
  ('ia_modo', '"economico"'::jsonb, 'sistema'),
  ('ia_modelos', '{
     "economico": {"corrigir": "claude-haiku-5-5", "descrever": "claude-sonnet-5-5", "comparar": "claude-sonnet-5-5",
                   "ler_laudo": "claude-sonnet-5-5", "painel_texto": "claude-haiku-5-5", "painel_foto": "claude-haiku-5-5",
                   "painel_critico": "claude-sonnet-5-5", "painel_geral": "claude-haiku-5-5"},
     "completo":  {"corrigir": "claude-sonnet-5-5", "descrever": "claude-opus-5-5", "comparar": "claude-opus-5-5",
                   "ler_laudo": "claude-opus-5-5", "painel_texto": "claude-sonnet-5-5", "painel_foto": "claude-haiku-5-5",
                   "painel_critico": "claude-opus-5-5", "painel_geral": "claude-sonnet-5-5"}
   }'::jsonb, 'sistema'),
  ('ia_orcamento', '{"mensal_brl": 200, "diario_brl": 20, "alerta_pct": 80, "forcar_ate": null, "forcado_por": null}'::jsonb, 'sistema'),
  ('ia_precos', '{
     "usd_brl": 5.60,
     "fonte": "Referência da API Claude (preços de 2026-10-06), prompts até 100K tokens",
     "lote_desconto": 0.5,
     "modelos": {
       "claude-haiku-5-5":  {"entrada": 0.10, "saida": 0.50,  "cache_leitura": 0.01, "cache_escrita": 0.125},
       "claude-sonnet-5-5": {"entrada": 2.00, "saida": 10.00, "cache_leitura": 0.20, "cache_escrita": 2.50},
       "claude-opus-5-5":   {"entrada": 4.00, "saida": 20.00, "cache_leitura": 0.20, "cache_escrita": 5.00}
     }
   }'::jsonb, 'sistema'),
  ('ia_foto_limiares', '{"nitidez_min": 12, "brilho_min": 35, "brilho_max": 240}'::jsonb, 'sistema')
on conflict (chave) do nothing;

-- ===========================================================================
-- 4. Funções
-- ===========================================================================
-- Custo em USD de uma chamada (preço do modelo; modelo desconhecido = o mais caro da tabela, por segurança).
create or replace function public.rv_ia_custo_usd(p_modelo text, p_entrada integer, p_saida integer,
                                                  p_cache_leitura integer, p_cache_escrita integer, p_lote boolean default false)
returns numeric language plpgsql stable security definer set search_path = '' as $$
declare
  pr jsonb := public.rv_ajuste_json('ia_precos', '{}'::jsonb);
  m jsonb;
  k text;
  v numeric;
begin
  for k in select jsonb_object_keys(coalesce(pr -> 'modelos', '{}'::jsonb)) loop
    if coalesce(p_modelo, '') like k || '%' then m := pr -> 'modelos' -> k; exit; end if;
  end loop;
  if m is null then
    select x.value into m from jsonb_each(coalesce(pr -> 'modelos', '{}'::jsonb)) x
     order by (x.value ->> 'saida')::numeric desc nulls last limit 1;
  end if;
  if m is null then m := '{"entrada": 4, "saida": 20, "cache_leitura": 0.2, "cache_escrita": 5}'::jsonb; end if;
  v := (coalesce(p_entrada, 0) * (m ->> 'entrada')::numeric
        + coalesce(p_saida, 0) * (m ->> 'saida')::numeric
        + coalesce(p_cache_leitura, 0) * (m ->> 'cache_leitura')::numeric
        + coalesce(p_cache_escrita, 0) * (m ->> 'cache_escrita')::numeric) / 1000000.0;
  if coalesce(p_lote, false) then v := v * (1 - coalesce((pr ->> 'lote_desconto')::numeric, 0.5)); end if;
  return round(v, 6);
end $$;

-- Gasto (R$) desde um instante.
create or replace function public.rv_ia_gasto_brl(p_desde timestamptz)
returns numeric language sql stable security definer set search_path = '' as $$
  select coalesce(sum(c.custo_brl), 0) from public.rv_ia_custos c where c.em >= p_desde
$$;

-- Política vigente (servidor e gestor): modo configurado, modo EFETIVO (mínimo ao estourar o orçamento, salvo se um
-- gestor forçou), modelos do modo, limiares das fotos e o estado do orçamento. Períodos no fuso de Brasília.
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
    'orcamento', jsonb_build_object(
      'mensal_brl', v_lim_mes, 'diario_brl', v_lim_dia, 'alerta_pct', v_alerta,
      'mes_brl', round(v_mes, 2), 'dia_brl', round(v_dia, 2),
      'pct_mes', case when v_lim_mes is null then null else round(100 * v_mes / v_lim_mes, 1) end,
      'pct_dia', case when v_lim_dia is null then null else round(100 * v_dia / v_lim_dia, 1) end,
      'inicio_mes', v_ini_mes, 'inicio_dia', v_ini_dia,
      'estourou', v_estourou, 'forcado', v_forcado, 'forcar_ate', v_forcar_ate, 'forcado_por', o ->> 'forcado_por'));
end $$;

-- Registra uma chamada paga (só o servidor). Calcula o custo pelo preço em rv_ajustes.ia_precos.
create or replace function public.rv_ia_registrar_custo(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_usd numeric;
  v_cambio numeric := coalesce(public.rv_num(public.rv_ajuste_json('ia_precos', '{}'::jsonb) ->> 'usd_brl'), 5.6);
  v_origem text := coalesce(nullif(p ->> 'origem', ''), 'app');
  v_vist uuid;
begin
  perform public.rv_exigir_servico();
  if v_origem not in ('app', 'painel', 'api') then v_origem := 'app'; end if;
  begin
    v_vist := nullif(p ->> 'vistoria_id', '')::uuid;
  exception when others then v_vist := null;
  end;
  v_usd := public.rv_ia_custo_usd(p ->> 'modelo', coalesce((p ->> 'entrada')::integer, 0), coalesce((p ->> 'saida')::integer, 0),
                                  coalesce((p ->> 'cache_leitura')::integer, 0), coalesce((p ->> 'cache_escrita')::integer, 0),
                                  coalesce((p ->> 'lote')::boolean, false));
  insert into public.rv_ia_custos (origem, rota, modelo, nivel, modo, tokens_entrada, tokens_saida, cache_leitura, cache_escrita,
                                   custo_usd, custo_brl, vistoria_id, item_id, ms, lote)
  values (v_origem, left(coalesce(nullif(p ->> 'rota', ''), '?'), 40), left(coalesce(nullif(p ->> 'modelo', ''), '?'), 80),
          (p ->> 'nivel')::smallint, left(p ->> 'modo', 20),
          coalesce((p ->> 'entrada')::integer, 0), coalesce((p ->> 'saida')::integer, 0),
          coalesce((p ->> 'cache_leitura')::integer, 0), coalesce((p ->> 'cache_escrita')::integer, 0),
          v_usd, round(v_usd * v_cambio, 4), v_vist, left(p ->> 'item_id', 200), (p ->> 'ms')::integer,
          coalesce((p ->> 'lote')::boolean, false));
  return jsonb_build_object('custo_usd', v_usd, 'custo_brl', round(v_usd * v_cambio, 4));
end $$;

-- Alertas do orçamento (usada por rv_alertas_calc): uma linha por período que passou do alerta_pct.
create or replace function public.rv_ia_orcamento_alertas()
returns table(chave text, gravidade text, titulo text, texto text)
language plpgsql stable security definer set search_path = '' as $$
declare
  o jsonb := public.rv_ajuste_json('ia_orcamento', '{}'::jsonb);
  v_agora_br timestamp := now() at time zone 'America/Sao_Paulo';
  v_alerta numeric := coalesce(public.rv_num(o ->> 'alerta_pct'), 80);
  r record;
  v_forcado boolean;
begin
  begin
    v_forcado := nullif(o ->> 'forcar_ate', '')::timestamptz > now();
  exception when others then v_forcado := false;
  end;
  for r in
    select 'mes'::text as per, 'do mês'::text as nome, to_char(v_agora_br, 'YYYY-MM') as rot,
           public.rv_ia_gasto_brl(date_trunc('month', v_agora_br) at time zone 'America/Sao_Paulo') as gasto,
           nullif(public.rv_num(o ->> 'mensal_brl'), 0) as lim
    union all
    select 'dia', 'do dia', to_char(v_agora_br, 'YYYY-MM-DD'),
           public.rv_ia_gasto_brl(date_trunc('day', v_agora_br) at time zone 'America/Sao_Paulo'),
           nullif(public.rv_num(o ->> 'diario_brl'), 0)
  loop
    continue when r.lim is null or r.gasto < r.lim * v_alerta / 100;
    chave := 'ia_orcamento:' || r.rot || ':' || case when r.gasto >= r.lim then '100' else v_alerta::text end;
    gravidade := case when r.gasto >= r.lim then 'alta' else 'media' end;
    titulo := 'Orçamento da IA ' || r.nome || ': ' || round(100 * r.gasto / r.lim) || '%';
    texto := 'R$ ' || to_char(r.gasto, 'FM999G990D00') || ' de R$ ' || to_char(r.lim, 'FM999G990D00') ||
             case when r.gasto >= r.lim and coalesce(v_forcado, false) then ' · liberado por um gestor (modo normal)'
                  when r.gasto >= r.lim then ' · modo mínimo ligado (sem IA nas fotos) até o próximo período'
                  else ' · ao chegar a 100% a IA passa ao modo mínimo' end;
    return next;
  end loop;
end $$;

-- Painel "Custo da IA" (gestor): mês e hoje × orçamento, por origem/modelo/rota, média por vistoria, top 10,
-- taxa de acerto do cache, série diária, cache de fotos e a configuração atual.
create or replace function public.rv_ia_custo_painel(p_dias integer default 30)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  pol jsonb;
  v_agora_br timestamp := now() at time zone 'America/Sao_Paulo';
  v_ini_mes timestamptz := date_trunc('month', v_agora_br) at time zone 'America/Sao_Paulo';
  v_dias integer := least(greatest(coalesce(p_dias, 30), 1), 366);
  v_desde timestamptz := (date_trunc('day', v_agora_br) - make_interval(days => v_dias - 1)) at time zone 'America/Sao_Paulo';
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
                      from public.rv_ia_foto_veredito f where f.em >= v_desde));
end $$;

-- Salva a configuração (gestor): modo, modelos por modo, orçamento, câmbio e "forçar" (libera o modo normal por N horas
-- mesmo com o orçamento estourado; 0 = tira a liberação).
create or replace function public.rv_ia_salvar_config(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_email text := public.app_meu_email();
  v_permitidos text[] := array['claude-haiku-5-5', 'claude-sonnet-5-5', 'claude-opus-5-5'];
  v_rotas text[] := array['corrigir', 'descrever', 'comparar', 'ler_laudo', 'painel_texto', 'painel_foto', 'painel_critico', 'painel_geral'];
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
  return public.rv_ia_politica();
end $$;

-- ===========================================================================
-- 5. Alertas da Operação: rv_alertas_calc ganha o ramo 9 (orçamento da IA). As regras 1–8 são as de operacao_2.sql,
--    sem mudança; a chave do alerta muda ao passar de 80% para 100% (o "visto" de 80% não esconde o de 100%).
-- ===========================================================================
create or replace function public.rv_alertas_calc()
returns table(chave text, tipo text, gravidade text, titulo text, texto text, link text, em timestamptz)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  lim jsonb := public.rv_ajuste_json('alertas_limites', '{}'::jsonb);
  v_atraso numeric := coalesce(public.rv_num(lim ->> 'atraso_min'), 30);
  v_gps numeric := coalesce(public.rv_num(lim ->> 'sem_gps_min'), 30);
  v_fora numeric := coalesce(public.rv_num(lim ->> 'fora_m'), 300);
  v_fotos numeric := coalesce(public.rv_num(lim ->> 'fotos_h'), 2);
  v_rev numeric := coalesce(public.rv_num(lim ->> 'revisao_h'), 24);
  v_cont numeric := coalesce(public.rv_num(lim ->> 'contestacao_dias'), 3);
  v_limite integer := coalesce(public.rv_ajuste_int('limite_por_horario'), 5);
begin
  return query
  with hoje as (select * from public.rv_operacao_base(v_hoje - 1, v_hoje, null))
  -- 1. atrasada: passou do horário (+ tolerância) sem início
  select 'atrasada:' || h.agenda_id, 'atrasada'::text, 'alta'::text,
         'Vistoria atrasada · ' || coalesce(h.vist_nome, 'sem vistoriador'),
         to_char(h.previsto at time zone 'America/Sao_Paulo', 'HH24:MI') || ' · ' || coalesce(h.empresa, '') || ' · ' || coalesce(h.endereco, ''),
         '/agenda/' || h.agenda_id, h.previsto
    from hoje h
   where h.dia = v_hoje and h.agenda_id is not null and not h.concluida and not h.em_andamento
     and h.previsto + make_interval(mins => v_atraso::integer) < now()
     and (h.slot is null or h.slot not in ('Manhã', 'Tarde') or h.atrasada)
  union all
  -- 2. sem GPS: em expediente (vistoria em andamento, ou entre a 1ª chegada e a última saída) e sem posição há muito tempo
  select 'sem_gps:' || j.email || ':' || v_hoje, 'sem_gps', 'media',
         'Sem GPS há ' || coalesce(floor(extract(epoch from (now() - j.ult)) / 60)::text || ' min', 'o dia todo') || ' · ' || coalesce(j.nome, j.email),
         'Em expediente (vistoria em andamento ou entre vistorias) e sem posição recente.',
         '/operacao', coalesce(j.ult, now())
    from (
      select h.vist_email as email, min(h.vist_nome) as nome,
             (select max(g.em) from public.rv_pontos_gps(now() - interval '12 hours', now() + interval '5 minutes', h.vist_email) g) as ult
        from hoje h
       where h.dia = v_hoje and h.vist_email is not null
       group by h.vist_email
      having bool_or(h.em_andamento) or (bool_or(h.inicio_real is not null) and bool_or(not h.concluida and not h.em_andamento and h.previsto < now() + interval '2 hours'))
    ) j
   where j.ult is null or j.ult < now() - make_interval(mins => v_gps::integer)
  union all
  -- 3. concluída fora do endereço
  select 'fora:' || coalesce(h.vistoria_id::text, h.agenda_id), 'fora', 'media',
         'Concluída fora do endereço · ' || coalesce(h.vist_nome, ''),
         coalesce(h.codigo_rv || ' · ', '') || coalesce(h.endereco, '') || coalesce(' · ' || h.dist_m || ' m do imóvel', ''),
         case when h.vistoria_id is not null then '/vistorias/' || h.vistoria_id else '/operacao' end, coalesce(h.fim_real, h.previsto)
    from hoje h where h.concluida and h.fora and coalesce(h.dist_m, v_fora + 1) > v_fora
  union all
  -- 4. fotos não enviadas
  select 'fotos:' || v.id, 'fotos', 'alta',
         'Fotos não enviadas · ' || coalesce(pm.nome, v.vistoriador_email),
         (v.total_fotos - v.fotos_confirmadas) || ' de ' || v.total_fotos || ' fotos faltando, ' ||
           floor(extract(epoch from (now() - public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim'))) / 3600) || ' h depois de concluir · ' || coalesce(v.endereco, ''),
         '/vistorias/' || v.id, public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim')
    from public.app_vistorias v
    left join lateral (select p.nome from public.portal_membros p where lower(p.email) = lower(v.vistoriador_email) limit 1) pm on true
   where v.status in ('finalizadaAguardandoEnvio', 'enviada') and coalesce(v.fotos_confirmadas, 0) < coalesce(v.total_fotos, 0)
     and public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim') < now() - make_interval(secs => (v_fotos * 3600)::double precision)
     and public.rv_ts(v.snapshot -> 'vistoria' ->> 'fim') > now() - interval '14 days'
  union all
  -- 5. revisão parada
  select 'revisao:' || r.vistoria_id, 'revisao', 'media',
         'Revisão parada há ' || floor(extract(epoch from (now() - r.atualizado_em)) / 3600) || ' h',
         coalesce(r.codigo_rv || ' · ', '') || coalesce(v.endereco, ''), '/vistorias/' || r.vistoria_id, r.atualizado_em
    from public.rv_revisoes r join public.app_vistorias v on v.id = r.vistoria_id
   where r.situacao = 'em_revisao' and r.atualizado_em < now() - make_interval(secs => (v_rev * 3600)::double precision)
  union all
  -- 6. contestação aberta há muitos dias
  select 'contestacao:' || c.id, 'contestacao', 'alta',
         'Contestação aberta há ' || floor(extract(epoch from (now() - c.enviada_em)) / 86400) || ' dias',
         coalesce(c.nome, '') || ' · ' || coalesce(r.codigo_rv, ''), '/contestacoes/' || c.id, c.enviada_em
    from public.rv_contestacoes c left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
   where c.situacao = 'aberta' and c.enviada_em is not null and c.enviada_em < now() - make_interval(days => v_cont::integer)
  union all
  -- 7. horário lotado (hoje e próximos 2 dias)
  select 'lotado:' || a.dia || ':' || coalesce(a.grupo, '') || ':' || public.rv_slot_de(a.inicio), 'lotado', 'baixa',
         'Horário lotado · ' || to_char(a.dia, 'DD/MM') || ' ' || public.rv_slot_de(a.inicio),
         count(*) || ' vistorias na região ' || coalesce(a.grupo, '—') || ' (limite ' || v_limite || ')',
         '/agenda?d=' || a.dia || '&v=dia', min(public.rv_inicio_ts(a.dia, a.inicio))
    from public.portal_agenda a
   where a.dia between v_hoje and v_hoje + 2 and public.rv_slot_de(a.inicio) ~ '^\d{2}:\d{2}$'
   group by a.dia, a.grupo, public.rv_slot_de(a.inicio)
  having count(*) >= v_limite
  union all
  -- 8. frustrada (últimos 2 dias)
  select 'frustrada:' || pv.uid, 'frustrada', 'baixa', 'Vistoria frustrada · ' || coalesce(pv.vist, ''),
         coalesce(pv.empresa, '') || ' · ' || coalesce(pv.imovel, ''), '/operacao', public.rv_ts(pv.inicio)
    from public.portal_vistorias pv
   where pv.frustrada and coalesce(pv.ativo, true) and pv.inicio ~ '^\d{4}-\d{2}-\d{2}' and left(pv.inicio, 10)::date >= v_hoje - 1
  union all
  -- 9. orçamento da IA (ia_custos.sql): passou do alerta_pct (padrão 80%) do mês ou do dia; 100% = modo mínimo
  select o.chave, 'ia_orcamento'::text, o.gravidade, o.titulo, o.texto, '/ajustes', now()
    from public.rv_ia_orcamento_alertas() o;
end $$;

-- ===========================================================================
-- 6. Permissões (aplicadas À PARTE, depois do resto). Funções internas só para o servidor; as do painel exigem gestor
--    por dentro (rv_exigir_gestor) e ficam liberadas para authenticated.
-- ===========================================================================
revoke all on function public.rv_ia_custo_usd(text, integer, integer, integer, integer, boolean) from public, anon, authenticated;
revoke all on function public.rv_ia_gasto_brl(timestamptz) from public, anon, authenticated;
revoke all on function public.rv_ia_registrar_custo(jsonb) from public, anon, authenticated;
revoke all on function public.rv_ia_orcamento_alertas() from public, anon, authenticated;
revoke all on function public.rv_ia_politica() from public, anon;
revoke all on function public.rv_ia_custo_painel(integer) from public, anon;
revoke all on function public.rv_ia_salvar_config(jsonb) from public, anon;
grant execute on function public.rv_ia_politica(), public.rv_ia_custo_painel(integer), public.rv_ia_salvar_config(jsonb) to authenticated;
grant execute on function public.rv_ia_custo_usd(text, integer, integer, integer, integer, boolean), public.rv_ia_gasto_brl(timestamptz),
  public.rv_ia_registrar_custo(jsonb), public.rv_ia_orcamento_alertas(), public.rv_ia_politica(), public.rv_ia_custo_painel(integer),
  public.rv_ia_salvar_config(jsonb) to service_role;

-- ===========================================================================
-- 7. Segredo servidor → painel-ia (APLICADO à parte; o valor nunca aparece em arquivo nem em log). Usado pelo header
--    x-ia-segredo (pg_net/pg_cron e testes), conferido pelo SHA-256 em privado.rv_segredos_servico (nome 'ia').
-- ===========================================================================
-- do $$ declare s text := encode(extensions.gen_random_bytes(32), 'hex'); begin
--   if exists (select 1 from vault.secrets where name = 'rv_ia_segredo') then return; end if;
--   perform vault.create_secret(s, 'rv_ia_segredo', 'pg_net/pg_cron -> Edge Function painel-ia (header x-ia-segredo)');
--   insert into privado.rv_segredos_servico (nome, hash_sha256) values ('ia', encode(extensions.digest(s, 'sha256'), 'hex'))
--     on conflict (nome) do update set hash_sha256 = excluded.hash_sha256, atualizado_em = now();
-- end $$;
