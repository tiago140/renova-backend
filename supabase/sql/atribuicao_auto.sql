-- Atribuição automática de vistoriador + avisos do agendamento (painel Renova).
--
-- Fluxo: a imobiliária (rv_imob_agendar), a rescisão (rv_agendar_da_rescisao), a API ou o
-- próprio painel (rv_salvar_agendamento) criam a linha em portal_agenda com origem_painel = 'rv'.
-- O gatilho AFTER INSERT rv_portal_agenda_atrib chama rv_atribuir_auto(id), que escolhe o
-- vistoriador (rv_sugerir_vistoriador) e grava em portal_agenda.vist_email/vist_nome — a partir daí
-- a vistoria já sai na Edge Function agenda-app (app do vistoriador). Linhas do painel antigo
-- (origem_painel null) só entram se rv_ajustes.atribuicao.aplicar_em_portal = true.
--
-- Ajuste (rv_ajustes, chave 'atribuicao'), padrões em rv_atribuicao_cfg():
--   ativa              true | false
--   modo               'automatica' (atribui) | 'sugerida' (só sugere; gestor aprova) | 'manual' (nada)
--   criterio           tokens separados por '+': regiao, carga, horario, historico, qualidade
--   aplicar_em_portal  false (linhas do painel antigo ficam de fora)
--   aceitar_sem_regiao false (vistoriador sem região cadastrada só como sugestão)
--   max_por_dia 6 · max_por_periodo 3 · duracao_min 90 · duracao_grande_min 150 (≥ 200 m² ou mobiliado)
--   notificar_equipe true · notificar_imob true
--
-- Aditivo: tabelas novas (rv_agenda_atribuicoes, rv_agenda_eventos), funções novas, 1 gatilho novo
-- em portal_agenda, 1 linha nova em rv_ajustes e rv_alertas_calc com 2 tipos de alerta a mais.
-- Migrações aplicadas: rv_atribuicao_auto, rv_atribuicao_auto_permissoes, rv_atribuir_auto_conflito,
-- rv_alertas_atribuicao, rv_atrib_troca_nome.

-- ---------------------------------------------------------------------------
-- Tabelas
create table if not exists public.rv_agenda_atribuicoes (
  agenda_id       text primary key,
  modo            text not null default 'manual',      -- automatica | sugerida | manual
  situacao        text not null default 'aguardando',  -- aguardando | sugerida | sem_candidato | atribuida | aprovada | trocada | sem_vistoriador
  vist_email      text,
  vist_nome       text,
  sugerido_email  text,
  sugerido_nome   text,
  motivo          text,
  candidatos      jsonb not null default '[]'::jsonb,
  criterio        text,
  atribuida_em    timestamptz,
  atribuida_por   text,                                -- 'auto' ou e-mail de quem escolheu
  app_visto_em    timestamptz,                         -- 1ª vez que o app do vistoriador baixou depois de atribuída
  app_visto_email text,
  criado_em       timestamptz not null default now(),
  atualizado_em   timestamptz not null default now()
);
create index if not exists rv_agenda_atribuicoes_vist on public.rv_agenda_atribuicoes (vist_email, atribuida_em);
alter table public.rv_agenda_atribuicoes enable row level security;

create table if not exists public.rv_agenda_eventos (
  id         bigserial primary key,
  agenda_id  text not null,
  tipo       text not null,  -- recebida | atribuida_auto | sugerida | sem_candidato | aguardando | atribuida | aprovada | trocada | removida | no_app
  texto      text,
  por        text,
  criado_em  timestamptz not null default now()
);
create index if not exists rv_agenda_eventos_agenda on public.rv_agenda_eventos (agenda_id, criado_em);
alter table public.rv_agenda_eventos enable row level security;

insert into public.rv_ajustes (chave, valor, atualizado_por)
values ('atribuicao', '{"ativa": true, "modo": "automatica", "criterio": "regiao+carga+horario", "aplicar_em_portal": false}'::jsonb, 'sistema')
on conflict (chave) do nothing;

-- ---------------------------------------------------------------------------
-- Auxiliares
create or replace function public.rv_atribuicao_cfg()
returns jsonb language sql stable security definer set search_path = '' as $$
  select '{"ativa": true, "modo": "automatica", "criterio": "regiao+carga+horario", "aplicar_em_portal": false,
           "aceitar_sem_regiao": false, "max_por_dia": 6, "max_por_periodo": 3, "duracao_min": 90,
           "duracao_grande_min": 150, "notificar_equipe": true, "notificar_imob": true}'::jsonb
         || coalesce((select a.valor from public.rv_ajustes a where a.chave = 'atribuicao' and jsonb_typeof(a.valor) = 'object'), '{}'::jsonb)
$$;

create or replace function public.rv_cfg_bool(p jsonb, p_chave text, p_padrao boolean)
returns boolean language sql immutable set search_path = '' as $$
  select case jsonb_typeof(p -> p_chave)
           when 'boolean' then (p ->> p_chave)::boolean
           when 'string' then lower(p ->> p_chave) in ('true', '1', 'sim')
           else p_padrao end
$$;

create or replace function public.rv_cfg_int(p jsonb, p_chave text, p_padrao integer)
returns integer language sql immutable set search_path = '' as $$
  select case when (p ->> p_chave) ~ '^\d{1,4}$' then (p ->> p_chave)::integer else p_padrao end
$$;

-- Região do vistoriador (portal_membros.regiao) ou da agenda (portal_agenda.grupo) → grupo da agenda.
create or replace function public.rv_grupo_de_regiao(p_regiao text)
returns text language sql immutable set search_path = '' as $$
  select case
           when x.r = '' then null
           when x.r like 'SOROCABA%' or x.r like '%CAPIVARI%' then 'SOROCABA'
           when x.r like 'LIMEIRA%' or x.r like 'PAULINIA%' or x.r like '%CAMPINAS%' then 'LIMEIRAPAULINIA'
           when x.r like 'CERQUILHO%' or x.r like 'TIETE%' then 'CERQUILHO E TIETÊ'
           when x.r like 'PIRACICABA%' then 'PIRACICABA'
           else x.r end
    from (select upper(btrim(public.app_sem_acento(coalesce(p_regiao, ''))))) as x(r)
$$;

-- "2026-10-28T10:30" → 630 (minutos do dia); período/texto → null.
create or replace function public.rv_atrib_minuto(p_inicio text)
returns integer language sql immutable set search_path = '' as $$
  select case when p_inicio ~ 'T\d{2}:\d{2}'
              then substring(p_inicio from 'T(\d{2}):')::integer * 60 + substring(p_inicio from 'T\d{2}:(\d{2})')::integer end
$$;

-- Manhã (até 12:29) / Tarde; "Manhã"/"Tarde" como vierem; null se não der para saber.
create or replace function public.rv_atrib_periodo(p_inicio text)
returns text language sql immutable set search_path = '' as $$
  select case when public.rv_atrib_minuto(p_inicio) is not null
              then case when public.rv_atrib_minuto(p_inicio) < 750 then 'Manhã' else 'Tarde' end
              else (select s from (select public.rv_slot_de(p_inicio) as s) z where z.s in ('Manhã', 'Tarde')) end
$$;

-- "10:30", "manhã", "tarde" ou "".
create or replace function public.rv_atrib_quando(p_inicio text)
returns text language sql immutable set search_path = '' as $$
  select case when public.rv_atrib_minuto(p_inicio) is not null then substring(p_inicio from 'T(\d{2}:\d{2})')
              else coalesce(lower(public.rv_atrib_periodo(p_inicio)), '') end
$$;

create or replace function public.rv_atrib_tipo(p_tipo text)
returns text language sql immutable set search_path = '' as $$
  select case upper(public.app_sem_acento(coalesce(p_tipo, '')))
           when 'ENTRADA' then 'Entrada' when 'SAIDA' then 'Saída' when 'REVISTORIA' then 'Revistoria'
           when 'CONSTATACAO' then 'Constatação' else coalesce(initcap(p_tipo), 'Vistoria') end
$$;

-- "Entrada · 28/10 10:30 · Rua X, 10 (RV-2026-00012)"
create or replace function public.rv_atrib_resumo(a public.portal_agenda)
returns text language sql stable set search_path = '' as $$
  select concat_ws(' · ', public.rv_atrib_tipo(a.tipo),
                   nullif(btrim(to_char(a.dia, 'DD/MM') || ' ' || public.rv_atrib_quando(a.inicio)), ''),
                   nullif(btrim(coalesce(a.imovel, '')), ''))
         || coalesce(' (' || a.codigo_rv || ')', '')
$$;

-- A fila de e-mails do portal (portal_emails) está entregando? Com tudo dando erro, os avisos que
-- gerariam e-mail (imob:/vist:) não são criados — o painel mostra a confirmação na própria agenda.
create or replace function public.rv_fila_email_ok()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((select bool_or(e.status not in ('erro', 'pendente'))
                     from (select x.status from public.portal_emails x
                            where x.criado_em < now() - interval '10 minutes'
                            order by x.id desc limit 20) e), true)
$$;

create or replace function public.rv_atrib_evento(p_agenda_id text, p_tipo text, p_texto text, p_por text)
returns void language sql security definer set search_path = '' as $$
  insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por) values (p_agenda_id, p_tipo, p_texto, p_por)
$$;

-- Aviso para a equipe (sino do portal: para = 'equipe', aba Agenda) e, se a fila de e-mail funciona,
-- confirmação para a imobiliária (para = 'imob:<id>').
create or replace function public.rv_atrib_avisar(a public.portal_agenda, p_situacao text, p_vist_nome text, p_motivo text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  cfg jsonb := public.rv_atribuicao_cfg();
  r text := public.rv_atrib_resumo(a);
  cod text := coalesce(' · ' || a.codigo_rv, '');
  t text; x text;
begin
  if public.rv_cfg_bool(cfg, 'notificar_equipe', true) then
    case p_situacao
      when 'atribuida' then t := 'Atribuída automaticamente a ' || coalesce(p_vist_nome, '?') || cod;
                            x := r || coalesce(' · ' || nullif(a.empresa, ''), '') || '. Motivo: ' || coalesce(p_motivo, '—') || '. Para trocar, abra a Agenda do painel.';
      when 'sugerida' then t := 'Aprovar vistoriador sugerido' || cod;
                           x := r || coalesce(' · ' || nullif(a.empresa, ''), '') || '. Sugerido: ' || coalesce(p_vist_nome, '?') || ' (' || coalesce(p_motivo, '') || '). Aprove com um toque na Agenda do painel.';
      when 'sem_candidato' then t := 'Nova vistoria sem vistoriador disponível' || cod;
                                x := r || coalesce(' · ' || nullif(a.empresa, ''), '') || '. ' || coalesce(p_motivo, '') || ' Atribua na Agenda do painel.';
      when 'aguardando' then t := 'Nova vistoria para atribuir' || cod;
                             x := r || coalesce(' · ' || nullif(a.empresa, ''), '') || '. Atribuição automática desligada: escolha o vistoriador na Agenda do painel.';
      else t := null;
    end case;
    if t is not null then
      insert into public.portal_notificacoes (para, titulo, texto, tab, ref) values ('equipe', t, x, 'agenda', a.id);
    end if;
  end if;
  if p_situacao in ('atribuida', 'manual') and a.imob_id is not null
     and public.rv_cfg_bool(cfg, 'notificar_imob', true) and public.rv_fila_email_ok() then
    insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
    values ('imob:' || a.imob_id, 'Vistoria confirmada' || cod,
            r || '. Vistoriador: ' || coalesce(p_vist_nome, 'a definir') || '.', null, a.id);
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Candidatos, do melhor para o pior, com o motivo. Interna (sem checagem de acesso).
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

-- Para o painel (só gestor).
create or replace function public.rv_sugerir_vistoriador(agenda_id text)
returns table (posicao integer, email text, nome text, pontos integer, disponivel boolean, motivo text, detalhes jsonb)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return query select * from public.rv_sugerir_vistoriador_interno(rv_sugerir_vistoriador.agenda_id);
end $$;

-- ---------------------------------------------------------------------------
-- Atribui (ou só sugere) o melhor candidato. Chamada pelo gatilho; o gestor também pode chamar
-- (botão "Atribuir automaticamente"), com p_modo para forçar 'automatica' ou 'sugerida'.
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
begin
  -- Fora do gatilho: só a equipe (o service_role e o SQL direto passam).
  if pg_trigger_depth() = 0 and coalesce(auth.role(), '') not in ('', 'service_role') then
    perform public.rv_exigir_gestor();
  end if;
  if v_modo not in ('automatica', 'sugerida') then v_modo := 'automatica'; end if;
  select a.* into ag from public.portal_agenda a where a.id = v_id for update;
  if not found then return jsonb_build_object('ok', false, 'motivo', 'Agendamento não encontrado.'); end if;
  if ag.vist_email is not null then return jsonb_build_object('ok', false, 'motivo', 'Já tem vistoriador.'); end if;
  if ag.origem_painel is distinct from 'rv' and not public.rv_cfg_bool(cfg, 'aplicar_em_portal', false) then
    return jsonb_build_object('ok', false, 'motivo', 'Agendamento do painel antigo (aplicar_em_portal desligado).');
  end if;
  -- Dois pedidos ao mesmo tempo no mesmo dia não pegam o mesmo horário do mesmo vistoriador.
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
    perform set_config('rv.atrib_auto', '1', true);
    update public.portal_agenda a set vist_email = v_top ->> 'email', vist_nome = v_top ->> 'nome', atualizado = now() where a.id = v_id;
    perform set_config('rv.atrib_auto', '', true);
  end if;

  insert into public.rv_agenda_atribuicoes as t (agenda_id, modo, situacao, vist_email, vist_nome, sugerido_email, sugerido_nome,
                                                 motivo, candidatos, criterio, atribuida_em, atribuida_por, app_visto_em, app_visto_email)
  values (v_id, case when v_sit = 'atribuida' then 'automatica' else 'sugerida' end, v_sit,
          case when v_sit = 'atribuida' then v_top ->> 'email' end, case when v_sit = 'atribuida' then v_top ->> 'nome' end,
          v_top ->> 'email', v_top ->> 'nome', v_motivo, v_cands, cfg ->> 'criterio',
          case when v_sit = 'atribuida' then now() end, case when v_sit = 'atribuida' then 'auto' end, null, null)
  on conflict on constraint rv_agenda_atribuicoes_pkey do update set
    modo = excluded.modo, situacao = excluded.situacao, vist_email = excluded.vist_email, vist_nome = excluded.vist_nome,
    sugerido_email = excluded.sugerido_email, sugerido_nome = excluded.sugerido_nome, motivo = excluded.motivo,
    candidatos = excluded.candidatos, criterio = excluded.criterio, atribuida_em = excluded.atribuida_em,
    atribuida_por = excluded.atribuida_por, app_visto_em = null, app_visto_email = null, atualizado_em = now();

  perform public.rv_atrib_evento(v_id, case v_sit when 'atribuida' then 'atribuida_auto' else v_sit end,
            case v_sit when 'atribuida' then 'Atribuída automaticamente a ' || (v_top ->> 'nome') || ' (' || v_motivo || ')'
                       when 'sugerida' then 'Sugerido: ' || (v_top ->> 'nome') || ' (' || v_motivo || ')'
                       else v_motivo end, 'auto');
  ag.vist_email := case when v_sit = 'atribuida' then v_top ->> 'email' end;
  perform public.rv_atrib_avisar(ag, v_sit, v_top ->> 'nome', v_motivo);

  return jsonb_build_object('ok', v_sit = 'atribuida', 'situacao', v_sit, 'vist_email', v_top ->> 'email', 'vist_nome', v_top ->> 'nome',
                            'motivo', v_motivo, 'candidatos', v_cands);
end $$;

-- Escolha manual (painel, portal antigo, rescisão com vistoriador, rv_atribuir_vistoriador…).
create or replace function public.rv_atrib_registrar_manual(a public.portal_agenda, p_antes text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  t public.rv_agenda_atribuicoes;
  v_por text := nullif(public.app_meu_email(), '');
  v_email text := nullif(lower(btrim(coalesce(a.vist_email, ''))), '');
  v_nome text;
  v_aprov boolean;
  v_sit text;
begin
  select x.* into t from public.rv_agenda_atribuicoes x where x.agenda_id = a.id;
  if v_email is null then
    insert into public.rv_agenda_atribuicoes as r (agenda_id, modo, situacao) values (a.id, 'manual', 'sem_vistoriador')
    on conflict (agenda_id) do update set situacao = 'sem_vistoriador', vist_email = null, vist_nome = null,
      atribuida_em = null, atribuida_por = null, app_visto_em = null, app_visto_email = null, atualizado_em = now();
    perform public.rv_atrib_evento(a.id, 'removida', 'Vistoriador retirado (' || coalesce(p_antes, '?') || ')', v_por);
    return;
  end if;
  v_nome := coalesce(nullif(btrim(a.vist_nome), ''), (select m.nome from public.portal_membros m where lower(m.email) = v_email limit 1), v_email);
  v_aprov := t.situacao = 'sugerida' and lower(t.sugerido_email) = v_email;
  v_sit := case when v_aprov then 'aprovada' when nullif(btrim(coalesce(p_antes, '')), '') is null then 'atribuida' else 'trocada' end;
  insert into public.rv_agenda_atribuicoes as r (agenda_id, modo, situacao, vist_email, vist_nome, motivo, atribuida_em, atribuida_por)
  values (a.id, case when v_aprov then 'sugerida' else 'manual' end, v_sit, v_email, v_nome,
          case when v_aprov then t.motivo else 'Escolhido por ' || coalesce(v_por, 'equipe') end, now(), coalesce(v_por, 'equipe'))
  on conflict (agenda_id) do update set modo = excluded.modo, situacao = excluded.situacao, vist_email = excluded.vist_email,
    vist_nome = excluded.vist_nome, motivo = excluded.motivo, atribuida_em = now(), atribuida_por = excluded.atribuida_por,
    app_visto_em = null, app_visto_email = null, atualizado_em = now();
  perform public.rv_atrib_evento(a.id, v_sit,
            case v_sit when 'aprovada' then 'Sugestão aprovada: ' || v_nome
                       when 'trocada' then 'Vistoriador trocado: '
                                           || coalesce((select m.nome from public.portal_membros m where lower(m.email) = lower(btrim(p_antes)) limit 1), p_antes, '?')
                                           || ' → ' || v_nome
                       else 'Vistoriador definido: ' || v_nome end, v_por);
  perform public.rv_atrib_avisar(a, 'manual', v_nome, null);
end $$;

-- ---------------------------------------------------------------------------
-- Gatilho (AFTER): nunca derruba o INSERT/UPDATE (erros viram WARNING).
create or replace function public.rv_portal_agenda_atrib_depois()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  cfg jsonb;
  v_por text := nullif(public.app_meu_email(), '');
begin
  if coalesce(current_setting('rv.atrib_auto', true), '') = '1' then return null; end if;
  cfg := public.rv_atribuicao_cfg();
  if new.origem_painel is distinct from 'rv' and not public.rv_cfg_bool(cfg, 'aplicar_em_portal', false) then return null; end if;
  begin
    if tg_op = 'INSERT' then
      perform public.rv_atrib_evento(new.id, 'recebida',
                'Pedido recebido' || coalesce(' de ' || nullif(new.empresa, ''), '') || ': ' || public.rv_atrib_resumo(new), v_por);
      if new.vist_email is not null then
        perform public.rv_atrib_registrar_manual(new, null);
      elsif public.rv_cfg_bool(cfg, 'ativa', true) and coalesce(cfg ->> 'modo', 'automatica') in ('automatica', 'sugerida') then
        perform public.rv_atribuir_auto(new.id);
      else
        insert into public.rv_agenda_atribuicoes (agenda_id, modo, situacao) values (new.id, 'manual', 'aguardando')
        on conflict (agenda_id) do nothing;
        perform public.rv_atrib_evento(new.id, 'aguardando', 'Atribuição automática desligada: aguardando a equipe.', 'auto');
        perform public.rv_atrib_avisar(new, 'aguardando', null, null);
      end if;
    elsif lower(coalesce(new.vist_email, '')) is distinct from lower(coalesce(old.vist_email, '')) then
      perform public.rv_atrib_registrar_manual(new, old.vist_email);
    end if;
  exception when others then
    raise warning 'rv_portal_agenda_atrib (%): %', new.id, sqlerrm;
  end;
  return null;
end $$;

create or replace trigger rv_portal_agenda_atrib after insert or update of vist_email on public.portal_agenda
  for each row execute function public.rv_portal_agenda_atrib_depois();

-- ---------------------------------------------------------------------------
-- App: a Edge Function agenda-app marca "já está no app" (service_role).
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
    insert into public.rv_agenda_atribuicoes as t (agenda_id, modo, situacao, vist_email, vist_nome, app_visto_em, app_visto_email)
    select a.id, 'manual', 'atribuida', v_email, a.vist_nome, now(), v_email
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

-- Painel: situação da atribuição de cada agendamento. Gestor recebe tudo (motivo, candidatos);
-- imobiliária só as dela e só o andamento (recebida → vistoriador definido → no app).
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
                              'automatica', t.atribuida_por = 'auto', 'app_visto_em', t.app_visto_em)
           || case when v_gestor then jsonb_build_object('motivo', t.motivo, 'candidatos', coalesce(t.candidatos, '[]'::jsonb),
                                                        'sugerido_email', t.sugerido_email, 'sugerido_nome', t.sugerido_nome,
                                                        'atribuida_por', t.atribuida_por)
                   else '{}'::jsonb end), '[]'::jsonb)
    into r
    from public.portal_agenda a
    left join public.rv_agenda_atribuicoes t on t.agenda_id = a.id
   where a.id = any (p_ids[1:1000])
     and (v_gestor or a.imob_id in (select public.rv_minhas_imobs())
          or (a.imob_id is null and a.empresa in (select public.rv_nomes_minhas_imobs())));
  return r;
end $$;

-- Ajustes (só gestor).
create or replace function public.rv_atribuicao_config()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return public.rv_atribuicao_cfg() || jsonb_build_object('fila_email_ok', public.rv_fila_email_ok());
end $$;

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
     or public.rv_cfg_int(novo, 'duracao_grande_min', -1) not between 15 and 600 then
    raise exception 'Limites inválidos.' using errcode = '22023';
  end if;
  novo := jsonb_build_object(
    'ativa', public.rv_cfg_bool(novo, 'ativa', true), 'modo', novo ->> 'modo', 'criterio', lower(novo ->> 'criterio'),
    'aplicar_em_portal', public.rv_cfg_bool(novo, 'aplicar_em_portal', false),
    'aceitar_sem_regiao', public.rv_cfg_bool(novo, 'aceitar_sem_regiao', false),
    'max_por_dia', public.rv_cfg_int(novo, 'max_por_dia', 6), 'max_por_periodo', public.rv_cfg_int(novo, 'max_por_periodo', 3),
    'duracao_min', public.rv_cfg_int(novo, 'duracao_min', 90), 'duracao_grande_min', public.rv_cfg_int(novo, 'duracao_grande_min', 150),
    'notificar_equipe', public.rv_cfg_bool(novo, 'notificar_equipe', true), 'notificar_imob', public.rv_cfg_bool(novo, 'notificar_imob', true));
  insert into public.rv_ajustes (chave, valor, atualizado_em, atualizado_por) values ('atribuicao', novo, now(), public.app_meu_email())
  on conflict (chave) do update set valor = excluded.valor, atualizado_em = now(), atualizado_por = excluded.atualizado_por;
  return novo;
end $$;

-- ---------------------------------------------------------------------------
-- Operação › Alertas: dois tipos a mais em rv_alertas_calc ("sem_vistoriador" e "atribuicao").
-- Aplicado acrescentando os dois blocos ao fim da função que estiver no banco (sem reescrever o resto,
-- que outras frentes também editam). Idempotente.
do $do$
declare
  d text := pg_get_functiondef('public.rv_alertas_calc'::regproc);
  extra text := $x$
  union all
  select 'sem_vist:' || a.id, 'sem_vistoriador', case when a.dia <= v_hoje + 1 then 'alta' else 'media' end,
         case when t.situacao = 'sugerida' then 'Aprovar vistoriador sugerido · ' || coalesce(t.sugerido_nome, '?')
              else 'Vistoria sem vistoriador' end || coalesce(' · ' || a.codigo_rv, ''),
         concat_ws(' · ', public.rv_atrib_tipo(a.tipo), to_char(a.dia, 'DD/MM') || ' ' || public.rv_atrib_quando(a.inicio),
                   nullif(a.imovel, ''), nullif(a.empresa, ''), t.motivo),
         '/agenda/' || a.id, a.criado_em
    from public.portal_agenda a left join public.rv_agenda_atribuicoes t on t.agenda_id = a.id
   where a.vist_email is null and a.dia between v_hoje and v_hoje + 7 and a.origem_painel = 'rv'
  union all
  select 'auto:' || t.agenda_id, 'atribuicao', 'baixa',
         'Atribuída automaticamente a ' || coalesce(t.vist_nome, '?') || coalesce(' · ' || a.codigo_rv, ''),
         concat_ws(' · ', public.rv_atrib_tipo(a.tipo), to_char(a.dia, 'DD/MM') || ' ' || public.rv_atrib_quando(a.inicio),
                   nullif(a.imovel, ''), t.motivo),
         '/agenda/' || a.id, t.atribuida_em
    from public.rv_agenda_atribuicoes t join public.portal_agenda a on a.id = t.agenda_id
   where t.atribuida_por = 'auto' and t.situacao = 'atribuida' and t.atribuida_em > now() - interval '24 hours'
     and lower(a.vist_email) = t.vist_email;
end $function$$x$;
  p integer;
begin
  if position('sem_vistoriador' in d) > 0 then return; end if;
  p := length(d) - position(reverse(E';\nend $function$') in reverse(d)) - length(E';\nend $function$') + 2;
  if p < 1 or substr(d, p, length(E';\nend $function$')) <> E';\nend $function$' then
    raise exception 'rv_alertas_calc: fim da função não encontrado';
  end if;
  execute substr(d, 1, p - 1) || extra;
end $do$;

-- ---------------------------------------------------------------------------
-- Permissões (aplicadas em migração separada):
-- revoke all on table public.rv_agenda_atribuicoes, public.rv_agenda_eventos from anon, authenticated;
-- revoke execute on function public.rv_atribuicao_cfg(), rv_cfg_bool, rv_cfg_int, rv_atrib_evento, rv_atrib_avisar,
--   rv_sugerir_vistoriador_interno, rv_atrib_registrar_manual, rv_portal_agenda_atrib_depois, rv_app_marcar_recebidas,
--   rv_fila_email_ok from public, anon, authenticated;
-- revoke execute on function rv_atribuir_auto, rv_sugerir_vistoriador, rv_agenda_atribuicao_info, rv_atribuicao_config,
--   rv_salvar_atribuicao from public, anon;   (authenticated mantém; cada uma confere gestor/imobiliária)
-- grant execute on function public.rv_app_marcar_recebidas(text, text[]) to service_role;
