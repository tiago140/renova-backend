-- Aceite/recusa da vistoria pelo vistoriador (continuação de atribuicao_auto.sql).
--
-- Regra do dono: "mensagem de nova vistoria agendada, ele pode aceitar e negar; se aceitar ela vai
-- para a agenda; se negar volta pro painel com um aviso de recusada para adicionar outro vistoriador".
--
-- Fluxo: a atribuição (automática ou pela equipe) nasce com aceite = 'pendente' e um prazo
-- (rv_ajustes.atribuicao.prazo_aceite_min, padrão 120 min). O app mostra "Novas vistorias para
-- aceitar"; só vistoria aceita pode ser iniciada.
--   * rv_app_aceitar(agenda_id)           → aceite = 'aceita' (idempotente; só o vistoriador atribuído).
--   * rv_app_recusar(agenda_id, motivo)   → aceite = 'recusada', situação 'recusada', vistoriador sai
--     do agendamento (vaga liberada), a recusa entra em `recusas`, aviso para a equipe (sino + alerta
--     "Vistoria recusada por X — atribuir outro vistoriador") e, no modo 'automatica', o sistema já
--     oferece ao próximo candidato (quem recusou nunca volta a ser candidato desse agendamento).
--   * rv_aceite_vencidos() (pg_cron, a cada 10 min): prazo vencido → aviso para a equipe; no modo
--     'automatica' trata como recusa ("Sem resposta em N min") e reatribui.
--   * Gestor/master que atribui a si mesmo, e atribuições anteriores a esta função, contam como aceitas.
--   * Ajuste: exigir_aceite (padrão true) e prazo_aceite_min (padrão 120) em rv_ajustes 'atribuicao'.
--
-- Aditivo: colunas novas em rv_agenda_atribuicoes, funções novas, 1 job novo no pg_cron, 2 tipos de
-- alerta a mais em rv_alertas_calc. As funções de atribuicao_auto.sql reescritas aqui (mesma assinatura):
-- rv_atribuicao_cfg, rv_sugerir_vistoriador_interno, rv_atribuir_auto, rv_atrib_registrar_manual,
-- rv_app_marcar_recebidas, rv_agenda_atribuicao_info, rv_salvar_atribuicao.
-- Migrações aplicadas: rv_aceite_vistoria, rv_aceite_vistoria_grants, rv_aceite_vistoria_recusa_interna, rv_aceite_vistoria_aceitar_recusou.

-- ---------------------------------------------------------------------------
-- Colunas
alter table public.rv_agenda_atribuicoes
  add column if not exists aceite        text,          -- null (não exigido) | pendente | aceita | recusada | vencida
  add column if not exists aceite_prazo  timestamptz,
  add column if not exists aceite_em     timestamptz,
  add column if not exists aceite_por    text,
  add column if not exists aceite_motivo text,
  add column if not exists recusas       jsonb not null default '[]'::jsonb;  -- [{email, nome, motivo, em, por}]

-- O que já estava atribuído antes do aceite existir conta como aceito.
update public.rv_agenda_atribuicoes set aceite = 'aceita', aceite_em = coalesce(app_visto_em, atribuida_em, now()), aceite_por = 'legado'
 where aceite is null and vist_email is not null;

-- ---------------------------------------------------------------------------
-- Ajuste (dois padrões a mais)
create or replace function public.rv_atribuicao_cfg()
returns jsonb language sql stable security definer set search_path = '' as $$
  select '{"ativa": true, "modo": "automatica", "criterio": "regiao+carga+horario", "aplicar_em_portal": false,
           "aceitar_sem_regiao": false, "max_por_dia": 6, "max_por_periodo": 3, "duracao_min": 90,
           "duracao_grande_min": 150, "notificar_equipe": true, "notificar_imob": true,
           "exigir_aceite": true, "prazo_aceite_min": 120}'::jsonb
         || coalesce((select a.valor from public.rv_ajustes a where a.chave = 'atribuicao' and jsonb_typeof(a.valor) = 'object'), '{}'::jsonb)
$$;

-- Aceite inicial de uma atribuição: quem atribui a si mesmo (gestor/master) já aceitou; sem exigência, null.
create or replace function public.rv_aceite_inicial(p_vist_email text, p_por text)
returns text language sql stable security definer set search_path = '' as $$
  select case
           when not public.rv_cfg_bool(public.rv_atribuicao_cfg(), 'exigir_aceite', true) then null
           when lower(btrim(coalesce(p_por, ''))) = lower(btrim(coalesce(p_vist_email, ''))) then 'aceita'
           else 'pendente' end
$$;

create or replace function public.rv_aceite_prazo()
returns timestamptz language sql stable security definer set search_path = '' as $$
  select now() + make_interval(mins => public.rv_cfg_int(public.rv_atribuicao_cfg(), 'prazo_aceite_min', 120))
$$;

-- E-mails que já recusaram este agendamento (nunca mais são candidatos dele).
create or replace function public.rv_atrib_recusaram(p_agenda_id text)
returns setof text language sql stable security definer set search_path = '' as $$
  select lower(r ->> 'email') from public.rv_agenda_atribuicoes t, jsonb_array_elements(t.recusas) r
   where t.agenda_id = p_agenda_id and nullif(r ->> 'email', '') is not null
$$;

-- ---------------------------------------------------------------------------
-- Candidatos (igual a atribuicao_auto.sql, menos quem já recusou).
create or replace function public.rv_sugerir_vistoriador_interno(p_agenda_id text)
returns table (posicao integer, email text, nome text, pontos integer, disponivel boolean, motivo text, detalhes jsonb)
language plpgsql stable security definer set search_path = '' as $$
#variable_conflict use_column
declare
  ag public.portal_agenda;
  cfg jsonb := public.rv_atribuicao_cfg();
  crit text := lower(coalesce(cfg ->> 'criterio', 'regiao+carga+horario'));
  c_reg boolean := crit like '%regiao%';
  c_carga boolean := crit like '%carga%';
  c_hora boolean := crit like '%horario%';
  c_hist boolean := crit like '%historico%';
  c_qual boolean := crit like '%qualidade%';
  v_max_dia integer := public.rv_cfg_int(cfg, 'max_por_dia', 6);
  v_max_per integer := public.rv_cfg_int(cfg, 'max_por_periodo', 3);
  v_dn integer := public.rv_cfg_int(cfg, 'duracao_min', 90);
  v_dg integer := public.rv_cfg_int(cfg, 'duracao_grande_min', 150);
  v_grupo text; v_min integer; v_per text; v_dur integer; v_seg date; v_hora text;
  v_rank jsonb := '[]'::jsonb;
begin
  select a.* into ag from public.portal_agenda a where a.id = p_agenda_id;
  if not found then return; end if;
  v_grupo := public.rv_grupo_de_regiao(coalesce(nullif(ag.grupo, ''), case when ag.imob_id is not null then public.rv_grupo_da_imob(ag.imob_id) end));
  v_min := public.rv_atrib_minuto(ag.inicio);
  v_per := public.rv_atrib_periodo(ag.inicio);
  v_hora := public.rv_atrib_quando(ag.inicio);
  v_dur := case when coalesce(ag.m2, 0) >= 200 or coalesce(ag.mobiliado, false) then v_dg else v_dn end;
  v_seg := ag.dia - (extract(isodow from ag.dia)::integer - 1);
  if c_qual then
    begin
      v_rank := coalesce(public.rv_ranking_calc(ag.dia - 90, ag.dia, null, null, null, 3), '[]'::jsonb);
    exception when others then v_rank := '[]'::jsonb;
    end;
  end if;

  return query
  with mem as (
    select distinct on (lower(btrim(pm.email)))
           lower(btrim(pm.email)) as em, coalesce(nullif(btrim(pm.nome), ''), pm.email) as nm,
           public.rv_grupo_de_regiao(pm.regiao) as gr
      from public.portal_membros pm
     where pm.ativo and coalesce(pm.papel, 'vistoriador') = 'vistoriador'
       and nullif(btrim(pm.email), '') is not null
       and coalesce(pm.extras ->> 'atribuicao_auto', 'true') <> 'false'
       and lower(btrim(pm.email)) not in (select public.rv_atrib_recusaram(ag.id))
  ), cand as (
    select m.*, case when v_grupo is null or m.gr = v_grupo then 'mesma' when m.gr is null then 'sem' else 'outra' end as reg
      from mem m
     where not c_reg or v_grupo is null or m.gr is null or m.gr = v_grupo
  ), sem as (
    select lower(btrim(x.vist_email)) as em, x.id, x.dia, x.inicio,
           case when coalesce(x.m2, 0) >= 200 or coalesce(x.mobiliado, false) then v_dg else v_dn end as dur
      from public.portal_agenda x
     where x.vist_email is not null and x.id <> ag.id and x.dia between v_seg and v_seg + 6
  ), carga as (
    select c.em,
           count(s.id) filter (where s.dia = ag.dia) as n_dia,
           count(s.id) as n_semana,
           count(s.id) filter (where s.dia = ag.dia and v_per is not null and public.rv_atrib_periodo(s.inicio) = v_per) as n_per,
           min(public.rv_atrib_quando(s.inicio)) filter (
             where s.dia = ag.dia and v_min is not null and public.rv_atrib_minuto(s.inicio) is not null
               and v_min < public.rv_atrib_minuto(s.inicio) + s.dur and public.rv_atrib_minuto(s.inicio) < v_min + v_dur) as choque
      from cand c left join sem s on s.em = c.em
     group by c.em
  ), hist as (
    select lower(btrim(h.vist_email)) as em, count(*) as n
      from public.portal_agenda h
     where h.vist_email is not null and h.id <> ag.id and h.dia between ag.dia - 180 and ag.dia
       and ((ag.imob_id is not null and h.imob_id = ag.imob_id) or (nullif(ag.empresa, '') is not null and h.empresa = ag.empresa))
     group by 1
  ), rr as (
    select t.vist_email as em, max(t.atribuida_em) as ult
      from public.rv_agenda_atribuicoes t where t.atribuida_por = 'auto' group by 1
  ), nota as (
    select lower(r ->> 'email') as em, (r ->> 'score')::numeric as score
      from jsonb_array_elements(case when jsonb_typeof(v_rank) = 'array' then v_rank else '[]'::jsonb end) r
     where (r ->> 'score') ~ '^-?\d+(\.\d+)?$'
  ), calc as (
    select c.em, c.nm, c.gr, c.reg, k.n_dia, k.n_semana, k.n_per, k.choque, coalesce(h.n, 0) as n_hist, nt.score, rr.ult,
           exists (select 1 from auth.users u where lower(u.email) = c.em) as tem_login,
           (100
            + case when not c_reg then 0 when c.reg = 'mesma' then 50 when c.reg = 'sem' then 0 else -50 end
            - case when c_carga then 12 * k.n_dia + 2 * k.n_semana else 0 end
            + case when c_hist then 3 * least(coalesce(h.n, 0), 5) else 0 end
            + case when c_qual and nt.score is not null then round((nt.score - 50) / 5) else 0 end)::integer as pts
      from cand c
      join carga k on k.em = c.em
      left join hist h on h.em = c.em
      left join nota nt on nt.em = c.em
      left join rr on rr.em = c.em
  ), final as (
    select f.*,
           (f.tem_login and not (c_hora and f.choque is not null) and f.n_dia < v_max_dia
             and (v_per is null or f.n_per < v_max_per)) as livre
      from calc f
  )
  select (row_number() over (order by f.livre desc, f.pts desc, f.ult asc nulls first, f.em))::integer,
         f.em, f.nm, f.pts, f.livre,
         concat_ws(' · ',
           case when not f.tem_login then 'sem acesso ao app' end,
           case when c_hora and f.choque is not null then 'ocupado às ' || v_hora || ' (já tem ' || f.choque || ')' end,
           case when f.n_dia >= v_max_dia then 'dia cheio (' || f.n_dia || ' de ' || v_max_dia || ')' end,
           case when v_per is not null and f.n_per >= v_max_per then 'período cheio (' || f.n_per || ' de ' || v_max_per || ')' end,
           case when not c_reg or v_grupo is null then null when f.reg = 'mesma' then 'mesma região' || coalesce(' (' || v_grupo || ')', '')
                when f.reg = 'sem' then 'sem região cadastrada' else 'outra região' end,
           case when f.livre and v_min is not null then 'livre às ' || v_hora
                when f.livre and v_per is not null then 'livre na ' || lower(v_per) || ' (' || f.n_per || ' de ' || v_max_per || ')' end,
           case when c_carga then f.n_dia || case when f.n_dia = 1 then ' vistoria' else ' vistorias' end || ' no dia, ' || f.n_semana || ' na semana' end,
           case when c_hist and f.n_hist > 0 then 'já atendeu esta imobiliária ' || f.n_hist || '×' end,
           case when c_qual and f.score is not null then 'nota ' || round(f.score) end),
         jsonb_build_object('regiao', f.gr, 'regiao_ok', f.reg, 'no_dia', f.n_dia, 'na_semana', f.n_semana, 'no_periodo', f.n_per,
                            'choque', f.choque, 'historico', f.n_hist, 'nota', f.score, 'ultima_auto', f.ult, 'tem_login', f.tem_login)
    from final f
   order by 1;
end $$;

-- ---------------------------------------------------------------------------
-- Atribuição automática (igual a atribuicao_auto.sql + aceite pendente com prazo).
create or replace function public.rv_atribuir_auto(agenda_id text, p_modo text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id text := rv_atribuir_auto.agenda_id;
  ag public.portal_agenda;
  cfg jsonb := public.rv_atribuicao_cfg();
  v_modo text := lower(coalesce(nullif(btrim(p_modo), ''), cfg ->> 'modo', 'automatica'));
  v_cands jsonb;
  v_top jsonb;
  v_sit text;
  v_motivo text;
  v_grupo text;
  v_aceite text;
begin
  -- Fora do gatilho e fora da recusa (rv.atrib_interno): só a equipe (service_role e SQL direto passam).
  if pg_trigger_depth() = 0 and coalesce(current_setting('rv.atrib_interno', true), '') <> '1'
     and coalesce(auth.role(), '') not in ('', 'service_role') then
    perform public.rv_exigir_gestor();
  end if;
  if v_modo not in ('automatica', 'sugerida') then v_modo := 'automatica'; end if;
  select a.* into ag from public.portal_agenda a where a.id = v_id for update;
  if not found then return jsonb_build_object('ok', false, 'motivo', 'Agendamento não encontrado.'); end if;
  if ag.vist_email is not null then return jsonb_build_object('ok', false, 'motivo', 'Já tem vistoriador.'); end if;
  if ag.origem_painel is distinct from 'rv' and not public.rv_cfg_bool(cfg, 'aplicar_em_portal', false) then
    return jsonb_build_object('ok', false, 'motivo', 'Agendamento do painel antigo (aplicar_em_portal desligado).');
  end if;
  perform pg_advisory_xact_lock(hashtextextended('rv_atrib|' || ag.dia, 0));

  select coalesce(jsonb_agg(to_jsonb(s) order by s.posicao), '[]'::jsonb) into v_cands
    from (select * from public.rv_sugerir_vistoriador_interno(v_id) limit 8) s;
  select e into v_top from jsonb_array_elements(v_cands) e where (e ->> 'disponivel')::boolean order by (e ->> 'posicao')::integer limit 1;
  v_grupo := public.rv_grupo_de_regiao(ag.grupo);

  if v_top is null then
    v_sit := 'sem_candidato';
    v_motivo := 'Nenhum vistoriador livre' || coalesce(' na região ' || v_grupo, '') || ' em ' || to_char(ag.dia, 'DD/MM')
                || coalesce(' ' || nullif(public.rv_atrib_quando(ag.inicio), ''), '') || '.';
  else
    v_motivo := v_top ->> 'motivo';
    if v_modo = 'sugerida' or (v_top -> 'detalhes' ->> 'regiao_ok' = 'sem' and not public.rv_cfg_bool(cfg, 'aceitar_sem_regiao', false)) then
      v_sit := 'sugerida';
    else
      v_sit := 'atribuida';
    end if;
  end if;

  if v_sit = 'atribuida' then
    v_aceite := public.rv_aceite_inicial(v_top ->> 'email', 'auto');
    perform set_config('rv.atrib_auto', '1', true);
    update public.portal_agenda a set vist_email = v_top ->> 'email', vist_nome = v_top ->> 'nome', atualizado = now() where a.id = v_id;
    perform set_config('rv.atrib_auto', '', true);
  end if;

  insert into public.rv_agenda_atribuicoes as t (agenda_id, modo, situacao, vist_email, vist_nome, sugerido_email, sugerido_nome,
                                                 motivo, candidatos, criterio, atribuida_em, atribuida_por, app_visto_em, app_visto_email,
                                                 aceite, aceite_prazo, aceite_em, aceite_por, aceite_motivo)
  values (v_id, case when v_sit = 'atribuida' then 'automatica' else 'sugerida' end, v_sit,
          case when v_sit = 'atribuida' then v_top ->> 'email' end, case when v_sit = 'atribuida' then v_top ->> 'nome' end,
          v_top ->> 'email', v_top ->> 'nome', v_motivo, v_cands, cfg ->> 'criterio',
          case when v_sit = 'atribuida' then now() end, case when v_sit = 'atribuida' then 'auto' end, null, null,
          v_aceite, case when v_aceite = 'pendente' then public.rv_aceite_prazo() end, null, null, null)
  on conflict on constraint rv_agenda_atribuicoes_pkey do update set
    modo = excluded.modo, situacao = excluded.situacao, vist_email = excluded.vist_email, vist_nome = excluded.vist_nome,
    sugerido_email = excluded.sugerido_email, sugerido_nome = excluded.sugerido_nome, motivo = excluded.motivo,
    candidatos = excluded.candidatos, criterio = excluded.criterio, atribuida_em = excluded.atribuida_em,
    atribuida_por = excluded.atribuida_por, app_visto_em = null, app_visto_email = null, atualizado_em = now(),
    aceite = excluded.aceite, aceite_prazo = excluded.aceite_prazo, aceite_em = null, aceite_por = null, aceite_motivo = null;

  perform public.rv_atrib_evento(v_id, case v_sit when 'atribuida' then 'atribuida_auto' else v_sit end,
            case v_sit when 'atribuida' then 'Atribuída automaticamente a ' || (v_top ->> 'nome') || ' (' || v_motivo || ')'
                                             || case when v_aceite = 'pendente' then ' · aguardando aceite' else '' end
                       when 'sugerida' then 'Sugerido: ' || (v_top ->> 'nome') || ' (' || v_motivo || ')'
                       else v_motivo end, 'auto');
  ag.vist_email := case when v_sit = 'atribuida' then v_top ->> 'email' end;
  perform public.rv_atrib_avisar(ag, v_sit, v_top ->> 'nome', v_motivo);

  return jsonb_build_object('ok', v_sit = 'atribuida', 'situacao', v_sit, 'vist_email', v_top ->> 'email', 'vist_nome', v_top ->> 'nome',
                            'motivo', v_motivo, 'candidatos', v_cands, 'aceite', v_aceite);
end $$;

-- Escolha manual (igual a atribuicao_auto.sql + aceite; quem atribui a si mesmo já aceitou).
create or replace function public.rv_atrib_registrar_manual(a public.portal_agenda, p_antes text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  t public.rv_agenda_atribuicoes;
  v_por text := nullif(public.app_meu_email(), '');
  v_email text := nullif(lower(btrim(coalesce(a.vist_email, ''))), '');
  v_nome text;
  v_aprov boolean;
  v_sit text;
  v_aceite text;
begin
  select x.* into t from public.rv_agenda_atribuicoes x where x.agenda_id = a.id;
  if v_email is null then
    insert into public.rv_agenda_atribuicoes as r (agenda_id, modo, situacao) values (a.id, 'manual', 'sem_vistoriador')
    on conflict (agenda_id) do update set situacao = 'sem_vistoriador', vist_email = null, vist_nome = null,
      atribuida_em = null, atribuida_por = null, app_visto_em = null, app_visto_email = null, atualizado_em = now(),
      aceite = null, aceite_prazo = null, aceite_em = null, aceite_por = null, aceite_motivo = null;
    perform public.rv_atrib_evento(a.id, 'removida', 'Vistoriador retirado (' || coalesce(p_antes, '?') || ')', v_por);
    return;
  end if;
  v_nome := coalesce(nullif(btrim(a.vist_nome), ''), (select m.nome from public.portal_membros m where lower(m.email) = v_email limit 1), v_email);
  v_aprov := t.situacao = 'sugerida' and lower(t.sugerido_email) = v_email;
  v_sit := case when v_aprov then 'aprovada' when nullif(btrim(coalesce(p_antes, '')), '') is null then 'atribuida' else 'trocada' end;
  v_aceite := public.rv_aceite_inicial(v_email, coalesce(v_por, 'equipe'));
  insert into public.rv_agenda_atribuicoes as r (agenda_id, modo, situacao, vist_email, vist_nome, motivo, atribuida_em, atribuida_por,
                                                 aceite, aceite_prazo, aceite_em, aceite_por)
  values (a.id, case when v_aprov then 'sugerida' else 'manual' end, v_sit, v_email, v_nome,
          case when v_aprov then t.motivo else 'Escolhido por ' || coalesce(v_por, 'equipe') end, now(), coalesce(v_por, 'equipe'),
          v_aceite, case when v_aceite = 'pendente' then public.rv_aceite_prazo() end,
          case when v_aceite = 'aceita' then now() end, case when v_aceite = 'aceita' then v_email end)
  on conflict (agenda_id) do update set modo = excluded.modo, situacao = excluded.situacao, vist_email = excluded.vist_email,
    vist_nome = excluded.vist_nome, motivo = excluded.motivo, atribuida_em = now(), atribuida_por = excluded.atribuida_por,
    app_visto_em = null, app_visto_email = null, atualizado_em = now(),
    aceite = excluded.aceite, aceite_prazo = excluded.aceite_prazo, aceite_em = excluded.aceite_em, aceite_por = excluded.aceite_por, aceite_motivo = null;
  perform public.rv_atrib_evento(a.id, v_sit,
            case v_sit when 'aprovada' then 'Sugestão aprovada: ' || v_nome
                       when 'trocada' then 'Vistoriador trocado: '
                                           || coalesce((select m.nome from public.portal_membros m where lower(m.email) = lower(btrim(p_antes)) limit 1), p_antes, '?')
                                           || ' → ' || v_nome
                       else 'Vistoriador definido: ' || v_nome end
            || case when v_aceite = 'pendente' then ' · aguardando aceite' when v_aceite = 'aceita' then ' · aceita' else '' end, v_por);
  perform public.rv_atrib_avisar(a, 'manual', v_nome, null);
end $$;

-- App baixou (igual a atribuicao_auto.sql; linha nova = atribuição anterior ao aceite → aceita).
create or replace function public.rv_app_marcar_recebidas(p_email text, p_ids text[])
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  n integer := 0;
  r record;
  aplicar boolean := public.rv_cfg_bool(public.rv_atribuicao_cfg(), 'aplicar_em_portal', false);
begin
  if v_email = '' or p_ids is null or cardinality(p_ids) = 0 then return 0; end if;
  for r in
    insert into public.rv_agenda_atribuicoes as t (agenda_id, modo, situacao, vist_email, vist_nome, app_visto_em, app_visto_email, aceite, aceite_em, aceite_por)
    select a.id, 'manual', 'atribuida', v_email, a.vist_nome, now(), v_email, 'aceita', now(), 'legado'
      from public.portal_agenda a
     where a.id = any (p_ids[1:500]) and lower(btrim(a.vist_email)) = v_email and (a.origem_painel = 'rv' or aplicar)
    on conflict (agenda_id) do update set app_visto_em = now(), app_visto_email = excluded.app_visto_email,
      vist_email = excluded.vist_email, vist_nome = coalesce(excluded.vist_nome, t.vist_nome), atualizado_em = now()
      where t.app_visto_em is null or t.app_visto_email is distinct from excluded.app_visto_email
    returning t.agenda_id
  loop
    perform public.rv_atrib_evento(r.agenda_id, 'no_app', 'Baixada no app do vistoriador', v_email);
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- Recusa (interna): tira o vistoriador, registra, avisa a equipe e, no modo automático, reatribui.
create or replace function public.rv_atrib_recusar_interno(p_agenda_id text, p_email text, p_motivo text, p_por text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  ag public.portal_agenda;
  cfg jsonb := public.rv_atribuicao_cfg();
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_nome text;
  v_motivo text := nullif(left(btrim(coalesce(p_motivo, '')), 300), '');
  v_cod text;
  v_re jsonb := null;
  v_titulo text;
  v_texto text;
begin
  select a.* into ag from public.portal_agenda a where a.id = p_agenda_id for update;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  v_nome := coalesce((select m.nome from public.portal_membros m where lower(m.email) = v_email limit 1), nullif(ag.vist_nome, ''), v_email);
  v_cod := coalesce(' · ' || ag.codigo_rv, '');

  -- Agendamento sem o vistoriador (gatilho suspenso: a história fica aqui).
  perform set_config('rv.atrib_auto', '1', true);
  update public.portal_agenda a set vist_email = null, vist_nome = null, atualizado = now() where a.id = p_agenda_id;
  perform set_config('rv.atrib_auto', '', true);

  insert into public.rv_agenda_atribuicoes as t (agenda_id, modo, situacao, recusas)
  values (p_agenda_id, 'manual', 'recusada', '[]'::jsonb)
  on conflict (agenda_id) do update set
    situacao = 'recusada', vist_email = null, vist_nome = null, atribuida_em = null, atribuida_por = null,
    app_visto_em = null, app_visto_email = null, atualizado_em = now(),
    aceite = 'recusada', aceite_em = now(), aceite_por = p_por, aceite_motivo = v_motivo,
    recusas = t.recusas || jsonb_build_object('email', v_email, 'nome', v_nome, 'motivo', v_motivo, 'em', now(), 'por', p_por);
  perform public.rv_atrib_evento(p_agenda_id, 'recusada',
            'Recusada por ' || v_nome || coalesce(' (' || v_motivo || ')', '') || case when p_por = 'auto' then ' · prazo vencido' else '' end, p_por);

  -- Modo automático: já oferece ao próximo (quem recusou fica de fora).
  if public.rv_cfg_bool(cfg, 'ativa', true) and lower(coalesce(cfg ->> 'modo', 'automatica')) = 'automatica' then
    perform set_config('rv.atrib_interno', '1', true);  -- a chamada vem do vistoriador, não de um gestor
    v_re := public.rv_atribuir_auto(p_agenda_id);
    perform set_config('rv.atrib_interno', '', true);
  end if;

  -- Sempre avisa a equipe (sino do portal; o alerta de Operação sai de rv_alertas_calc).
  v_titulo := 'Vistoria recusada por ' || v_nome || ' — atribuir outro vistoriador' || v_cod;
  v_texto := public.rv_atrib_resumo(ag) || coalesce(' · ' || nullif(ag.empresa, ''), '') || coalesce('. Motivo: ' || v_motivo, '')
             || case when (v_re ->> 'ok')::boolean then '. Oferecida automaticamente a ' || (v_re ->> 'vist_nome') || ' (aguardando aceite).'
                     when v_re is not null and v_re ->> 'situacao' = 'sugerida' then '. Sugerido: ' || (v_re ->> 'vist_nome') || ' — aprove na Agenda.'
                     else '. Escolha outro vistoriador na Agenda do painel.' end;
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref) values ('equipe', v_titulo, v_texto, 'agenda', ag.id);

  return jsonb_build_object('ok', true, 'situacao', 'recusada', 'reatribuida', coalesce((v_re ->> 'ok')::boolean, false),
                            'novo_vistoriador', v_re ->> 'vist_nome');
end $$;

-- ---------------------------------------------------------------------------
-- App (só o vistoriador atribuído; idempotentes).
create or replace function public.rv_app_aceitar(agenda_id text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id text := rv_app_aceitar.agenda_id;
  eu text := nullif(public.app_meu_email(), '');
  ag public.portal_agenda;
  t public.rv_agenda_atribuicoes;
begin
  if eu is null then raise exception 'Sem login.' using errcode = '42501'; end if;
  select a.* into ag from public.portal_agenda a where a.id = v_id for update;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  select x.* into t from public.rv_agenda_atribuicoes x where x.agenda_id = v_id;
  if lower(btrim(coalesce(ag.vist_email, ''))) <> eu then
    -- Já não é dele (recusou antes, ou a equipe trocou): nada a aceitar.
    if exists (select 1 from public.rv_atrib_recusaram(v_id) r where r = eu) then
      return jsonb_build_object('ok', false, 'aceite', 'recusada', 'motivo', 'Você já recusou esta vistoria.');
    end if;
    raise exception 'Esta vistoria não está atribuída a você.' using errcode = '42501';
  end if;
  if t.aceite = 'aceita' then return jsonb_build_object('ok', true, 'aceite', 'aceita', 'repetido', true); end if;
  insert into public.rv_agenda_atribuicoes as r (agenda_id, modo, situacao, vist_email, vist_nome, aceite, aceite_em, aceite_por)
  values (v_id, 'manual', 'atribuida', eu, ag.vist_nome, 'aceita', now(), eu)
  on conflict on constraint rv_agenda_atribuicoes_pkey do update set aceite = 'aceita', aceite_em = now(), aceite_por = eu, aceite_motivo = null, atualizado_em = now();
  perform public.rv_atrib_evento(v_id, 'aceita', 'Aceita pelo vistoriador', eu);
  return jsonb_build_object('ok', true, 'aceite', 'aceita');
end $$;

create or replace function public.rv_app_recusar(agenda_id text, motivo text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id text := rv_app_recusar.agenda_id;
  eu text := nullif(public.app_meu_email(), '');
  ag public.portal_agenda;
  t public.rv_agenda_atribuicoes;
begin
  if eu is null then raise exception 'Sem login.' using errcode = '42501'; end if;
  select a.* into ag from public.portal_agenda a where a.id = v_id for update;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  select x.* into t from public.rv_agenda_atribuicoes x where x.agenda_id = v_id;
  if lower(btrim(coalesce(ag.vist_email, ''))) <> eu then
    if exists (select 1 from public.rv_atrib_recusaram(v_id) r where r = eu) then
      return jsonb_build_object('ok', true, 'situacao', 'recusada', 'repetido', true);
    end if;
    raise exception 'Esta vistoria não está atribuída a você.' using errcode = '42501';
  end if;
  if t.aceite = 'aceita' and t.aceite_por <> 'legado' then
    raise exception 'Vistoria já aceita. Para devolver, fale com o escritório.' using errcode = 'P0001';
  end if;
  return public.rv_atrib_recusar_interno(v_id, eu, motivo, eu);
end $$;

-- ---------------------------------------------------------------------------
-- Prazo vencido (pg_cron, a cada 10 min). Modo automático: vira recusa e reatribui; senão só avisa.
create or replace function public.rv_aceite_vencidos()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  cfg jsonb := public.rv_atribuicao_cfg();
  auto boolean := public.rv_cfg_bool(cfg, 'ativa', true) and lower(coalesce(cfg ->> 'modo', 'automatica')) = 'automatica';
  prazo integer := public.rv_cfg_int(cfg, 'prazo_aceite_min', 120);
  r record;
  n integer := 0;
begin
  for r in
    select t.agenda_id, t.vist_email, coalesce(t.vist_nome, t.vist_email) as nome, a.codigo_rv, a.dia
      from public.rv_agenda_atribuicoes t join public.portal_agenda a on a.id = t.agenda_id
     where t.aceite = 'pendente' and t.aceite_prazo < now() and lower(a.vist_email) = t.vist_email and a.dia >= current_date
     order by a.dia, t.aceite_prazo
     limit 50
  loop
    begin
      if auto then
        perform public.rv_atrib_recusar_interno(r.agenda_id, r.vist_email, 'Sem resposta em ' || prazo || ' min', 'auto');
      else
        update public.rv_agenda_atribuicoes set aceite = 'vencida', atualizado_em = now() where agenda_id = r.agenda_id;
        perform public.rv_atrib_evento(r.agenda_id, 'aceite_vencido', r.nome || ' não respondeu em ' || prazo || ' min', 'auto');
        insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
        values ('equipe', r.nome || ' ainda não aceitou a vistoria' || coalesce(' · ' || r.codigo_rv, ''),
                'Sem resposta em ' || prazo || ' min (' || to_char(r.dia, 'DD/MM') || '). Confirme com o vistoriador ou troque na Agenda do painel.',
                'agenda', r.agenda_id);
      end if;
      n := n + 1;
    exception when others then
      raise warning 'rv_aceite_vencidos (%): %', r.agenda_id, sqlerrm;
    end;
  end loop;
  return n;
end $$;

do $do$
begin
  if not exists (select 1 from cron.job where jobname = 'renova-aceite-vencidos') then
    perform cron.schedule('renova-aceite-vencidos', '*/10 * * * *', $$select public.rv_aceite_vencidos()$$);
  end if;
end $do$;

-- ---------------------------------------------------------------------------
-- Painel: situação (igual a atribuicao_auto.sql + aceite e recusas).
create or replace function public.rv_agenda_atribuicao_info(p_ids text[])
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_gestor boolean := coalesce(public.app_eh_gestor(), false);
  r jsonb;
begin
  if not v_gestor and not public.rv_eh_imob() then
    raise exception 'Sem acesso ao painel Renova.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(
           jsonb_build_object('agenda_id', a.id, 'recebida_em', a.criado_em, 'situacao', t.situacao, 'modo', t.modo,
                              'vist_nome', coalesce(a.vist_nome, t.vist_nome), 'atribuida_em', t.atribuida_em,
                              'automatica', t.atribuida_por = 'auto', 'app_visto_em', t.app_visto_em,
                              'aceite', t.aceite, 'aceite_em', t.aceite_em)
           || case when v_gestor then jsonb_build_object('motivo', t.motivo, 'candidatos', coalesce(t.candidatos, '[]'::jsonb),
                                                        'sugerido_email', t.sugerido_email, 'sugerido_nome', t.sugerido_nome,
                                                        'atribuida_por', t.atribuida_por, 'aceite_prazo', t.aceite_prazo,
                                                        'aceite_motivo', t.aceite_motivo, 'recusas', coalesce(t.recusas, '[]'::jsonb))
                   else '{}'::jsonb end), '[]'::jsonb)
    into r
    from public.portal_agenda a
    left join public.rv_agenda_atribuicoes t on t.agenda_id = a.id
   where a.id = any (p_ids[1:1000])
     and (v_gestor or a.imob_id in (select public.rv_minhas_imobs())
          or (a.imob_id is null and a.empresa in (select public.rv_nomes_minhas_imobs())));
  return r;
end $$;

-- Ajustes (igual a atribuicao_auto.sql + exigir_aceite e prazo_aceite_min).
create or replace function public.rv_salvar_atribuicao(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  atual jsonb := public.rv_atribuicao_cfg();
  novo jsonb;
  tok text;
begin
  perform public.rv_exigir_gestor();
  if jsonb_typeof(p) is distinct from 'object' then raise exception 'Ajuste inválido.' using errcode = '22023'; end if;
  novo := atual || (p - 'fila_email_ok');
  if coalesce(novo ->> 'modo', '') not in ('automatica', 'sugerida', 'manual') then
    raise exception 'Modo inválido (automatica, sugerida ou manual).' using errcode = '22023';
  end if;
  foreach tok in array string_to_array(lower(coalesce(novo ->> 'criterio', '')), '+') loop
    if btrim(tok) not in ('regiao', 'carga', 'horario', 'historico', 'qualidade') then
      raise exception 'Critério inválido: %', tok using errcode = '22023';
    end if;
  end loop;
  if public.rv_cfg_int(novo, 'max_por_dia', -1) not between 1 and 30
     or public.rv_cfg_int(novo, 'max_por_periodo', -1) not between 1 and 15
     or public.rv_cfg_int(novo, 'duracao_min', -1) not between 15 and 600
     or public.rv_cfg_int(novo, 'duracao_grande_min', -1) not between 15 and 600
     or public.rv_cfg_int(novo, 'prazo_aceite_min', -1) not between 10 and 2880 then
    raise exception 'Limites inválidos.' using errcode = '22023';
  end if;
  novo := jsonb_build_object(
    'ativa', public.rv_cfg_bool(novo, 'ativa', true), 'modo', novo ->> 'modo', 'criterio', lower(novo ->> 'criterio'),
    'aplicar_em_portal', public.rv_cfg_bool(novo, 'aplicar_em_portal', false),
    'aceitar_sem_regiao', public.rv_cfg_bool(novo, 'aceitar_sem_regiao', false),
    'max_por_dia', public.rv_cfg_int(novo, 'max_por_dia', 6), 'max_por_periodo', public.rv_cfg_int(novo, 'max_por_periodo', 3),
    'duracao_min', public.rv_cfg_int(novo, 'duracao_min', 90), 'duracao_grande_min', public.rv_cfg_int(novo, 'duracao_grande_min', 150),
    'notificar_equipe', public.rv_cfg_bool(novo, 'notificar_equipe', true), 'notificar_imob', public.rv_cfg_bool(novo, 'notificar_imob', true),
    'exigir_aceite', public.rv_cfg_bool(novo, 'exigir_aceite', true), 'prazo_aceite_min', public.rv_cfg_int(novo, 'prazo_aceite_min', 120));
  insert into public.rv_ajustes (chave, valor, atualizado_em, atualizado_por) values ('atribuicao', novo, now(), public.app_meu_email())
  on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  return novo;
end $$;

-- ---------------------------------------------------------------------------
-- Operação › Alertas: "recusada" (alta) e "aceite_vencido" (média); a recusada sai do "sem_vistoriador"
-- para não duplicar. Mesmo método de atribuicao_auto.sql (acrescenta ao fim da função que estiver no banco).
do $do$
declare
  d text := pg_get_functiondef('public.rv_alertas_calc'::regproc);
  marca text := $m$where a.vist_email is null and a.dia between v_hoje and v_hoje + 7 and a.origem_painel = 'rv'$m$;
  extra text := $x$
  union all
  select 'recusa:' || t.agenda_id, 'recusada', 'alta',
         'Vistoria recusada por ' || coalesce(t.recusas -> -1 ->> 'nome', '?') || ' — atribuir outro vistoriador' || coalesce(' · ' || a.codigo_rv, ''),
         concat_ws(' · ', public.rv_atrib_tipo(a.tipo), to_char(a.dia, 'DD/MM') || ' ' || public.rv_atrib_quando(a.inicio),
                   nullif(a.imovel, ''), nullif(a.empresa, ''), 'Motivo: ' || coalesce(t.recusas -> -1 ->> 'motivo', 'não informado')),
         '/agenda/' || a.id, t.aceite_em
    from public.rv_agenda_atribuicoes t join public.portal_agenda a on a.id = t.agenda_id
   where t.situacao = 'recusada' and a.vist_email is null and a.dia >= v_hoje
  union all
  select 'aceite:' || t.agenda_id, 'aceite_vencido', 'media',
         coalesce(t.vist_nome, '?') || ' ainda não aceitou a vistoria' || coalesce(' · ' || a.codigo_rv, ''),
         concat_ws(' · ', public.rv_atrib_tipo(a.tipo), to_char(a.dia, 'DD/MM') || ' ' || public.rv_atrib_quando(a.inicio),
                   nullif(a.imovel, ''), 'prazo venceu ' || to_char(t.aceite_prazo at time zone 'America/Sao_Paulo', 'DD/MM HH24:MI')),
         '/agenda/' || a.id, t.aceite_prazo
    from public.rv_agenda_atribuicoes t join public.portal_agenda a on a.id = t.agenda_id
   where t.aceite in ('vencida', 'pendente') and t.aceite_prazo < now() and lower(a.vist_email) = t.vist_email and a.dia >= v_hoje;
end $function$$x$;
  p integer;
begin
  if position('aceite_vencido' in d) > 0 then return; end if;
  if position(marca in d) = 0 then raise exception 'rv_alertas_calc: bloco sem_vistoriador não encontrado'; end if;
  d := replace(d, marca, marca || $m$ and coalesce(t.situacao, '') <> 'recusada'$m$);
  p := length(d) - position(reverse(E';\nend $function$') in reverse(d)) - length(E';\nend $function$') + 2;
  if p < 1 or substr(d, p, length(E';\nend $function$')) <> E';\nend $function$' then
    raise exception 'rv_alertas_calc: fim da função não encontrado';
  end if;
  execute substr(d, 1, p - 1) || extra;
end $do$;

-- ---------------------------------------------------------------------------
-- Permissões (migração separada rv_aceite_vistoria_grants):
-- revoke execute on function public.rv_aceite_inicial(text, text), public.rv_aceite_prazo(), public.rv_atrib_recusaram(text),
--   public.rv_atrib_recusar_interno(text, text, text, text), public.rv_aceite_vencidos() from public, anon, authenticated;
-- revoke execute on function public.rv_app_aceitar(text), public.rv_app_recusar(text, text) from public, anon;
-- grant execute on function public.rv_app_aceitar(text), public.rv_app_recusar(text, text) to authenticated;
