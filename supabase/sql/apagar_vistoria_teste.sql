-- Apagar vistoria de teste (Tiago, 26/11/2026). Só tiago@renovavistoria.com.br, mesmo havendo outros masters.
-- Uma vistoria por vez, confirmando com o código. Antes de apagar, cada registro vai para rv_backup.vistorias_apagadas
-- (dá para restaurar). Evidência não se apaga: PDF do laudo, assinaturas, acessos ao link, datas do laudo e o registro
-- da garantia ficam guardados; os links
-- da vistoria são só cancelados. A rescisão ligada à agenda perde só o vínculo.

create schema if not exists rv_backup;
create table if not exists rv_backup.vistorias_apagadas (
  id bigint generated always as identity primary key,
  lote uuid not null,
  vistoria_id text not null,
  codigo text,
  tabela text not null,
  dados jsonb not null,
  apagado_em timestamptz not null default now(),
  por text
);
create index if not exists vistorias_apagadas_lote on rv_backup.vistorias_apagadas (lote);
revoke all on rv_backup.vistorias_apagadas from public, anon, authenticated;

create table if not exists public.rv_vistorias_apagadas_log (
  id bigint generated always as identity primary key,
  lote uuid not null,
  vistoria_id text not null,
  codigo text,
  endereco text,
  imob_id text,
  contagens jsonb not null,
  por text not null,
  apagado_em timestamptz not null default now()
);
alter table public.rv_vistorias_apagadas_log enable row level security;
revoke all on public.rv_vistorias_apagadas_log from anon, authenticated;

create or replace function public.rv_eh_dono_tiago()
returns boolean language sql stable security definer set search_path = '' as $$
  select lower(coalesce(auth.jwt() ->> 'email', '')) = 'tiago@renovavistoria.com.br'
$$;
revoke all on function public.rv_eh_dono_tiago() from public, anon;
grant execute on function public.rv_eh_dono_tiago() to authenticated;

create or replace function public.rv_apagar_vistoria_teste(p_vistoria uuid, p_confirmar text default null, p_simular boolean default true)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v public.app_vistorias;
  v_codigo text;
  v_situacao text;
  v_imob text;
  v_agenda text;
  v_apaga_agenda boolean;
  alvo record;
  n bigint;
  cont jsonb := '{}'::jsonb;
  total bigint := 0;
  alertas text[] := '{}';
  lote uuid := gen_random_uuid();
  v_mantidos jsonb;
begin
  if me <> 'tiago@renovavistoria.com.br' then
    raise exception 'Só o Tiago pode apagar vistorias.' using errcode = '42501';
  end if;
  select x.* into v from public.app_vistorias x where x.id = p_vistoria;
  if v.id is null then raise exception 'Vistoria não encontrada.'; end if;
  select r.codigo_rv, r.situacao, r.imob_id into v_codigo, v_situacao, v_imob from public.rv_revisoes r where r.vistoria_id = v.id;
  v_codigo := coalesce(v_codigo, v.snapshot -> 'vistoria' ->> 'codigo_rv', v.id::text);
  v_agenda := v.agenda_id::text;
  v_apaga_agenda := v_agenda is not null
    and not exists (select 1 from public.app_vistorias o where o.agenda_id::text = v_agenda and o.id <> v.id);

  if v_situacao in ('liberada', 'em_contestacao', 'encerrada') then
    alertas := array_append(alertas, 'O laudo já foi liberado para a imobiliária.');
  end if;
  if exists (select 1 from public.rv_contestacoes c where c.vistoria_id = v.id) then
    alertas := array_append(alertas, 'Há contestação registrada nesta vistoria.');
  end if;
  if v_agenda is not null and exists (select 1 from public.portal_rescisoes r where r.agenda_id::text = v_agenda) then
    alertas := array_append(alertas, 'Há uma rescisão ligada a este agendamento (ela continua, só perde o vínculo).');
  end if;
  v_mantidos := jsonb_build_object(
    'laudos_pdf', (select count(*) from public.rv_laudos_pdf p where p.vistoria_id = v.id),
    'assinaturas', (select count(*) from public.rv_assinaturas a where a.vistoria_id = v.id),
    'links', (select count(*) from public.rv_links l where l.vistoria_id = v.id and l.cancelado_em is null));

  if not p_simular then
    if upper(btrim(coalesce(p_confirmar, ''))) <> upper(v_codigo) then
      raise exception 'Digite o código % para confirmar.', v_codigo;
    end if;
  end if;

  -- ordem: filhos antes dos pais. chave v = id da vistoria; a = id do agendamento.
  for alvo in
    select * from (values
      (1, 'rv_apontamentos', 'contestacao_id', 'c'),
      (2, 'rv_contestacao_identidade', 'contestacao_id', 'c'),
      (3, 'rv_contestacoes', 'vistoria_id', 'v'),
      (4, 'rv_nps', 'vistoria_id', 'v'),
      (5, 'rv_equipe_divisao', 'vistoria_id', 'v'),
      (6, 'rv_equipe_juntadas', 'vistoria_id', 'v'),
      (7, 'rv_equipe_vistoria', 'vistoria_id', 'v'),
      (8, 'rv_ia_achados', 'vistoria_id', 'v'),
      (9, 'rv_ia_execucoes', 'vistoria_id', 'v'),
      (10, 'rv_ia_lote', 'vistoria_id', 'v'),
      (11, 'rv_ia_urgentes', 'vistoria_id', 'v'),
      (12, 'rv_correcoes', 'vistoria_id', 'v'),
      (13, 'rv_correcao_presenca', 'vistoria_id', 'v'),
      (14, 'rv_correcao_sinal', 'vistoria_id', 'v'),
      (15, 'rv_refazer', 'vistoria_id', 'v'),
      (16, 'rv_reenvio_pedidos', 'vistoria_id', 'v'),
      (17, 'rv_pre_orcamentos', 'vistoria_id', 'v'),
      (18, 'rv_itens_novos', 'vistoria_id', 'v'),
      (19, 'rv_midias_ajustes', 'vistoria_id', 'v'),
      (20, 'rv_rubricas_laudo', 'vistoria_id', 'v'),
      (22, 'rv_laudo_fila', 'vistoria_id', 'v'),
      (23, 'rv_laudos_pdf_reservas', 'vistoria_id', 'v'),
      (24, 'rv_avisos_fila', 'vistoria_id', 'v'),
      (25, 'rv_erros_internos', 'vistoria_id', 'v'),
      (26, 'rv_ext_vistorias', 'vistoria_id', 'v'),
      (27, 'rv_contestacao_reinicios', 'vistoria_id', 'v'),
      (28, 'rv_vistoria_agenda_ajuste', 'vistoria_id', 'v'),
      (29, 'rv_eventos_saida', 'vistoria_id', 'v'),
      (31, 'rv_posicoes', 'vistoria_id', 'v'),
      (32, 'app_fotos', 'vistoria_id', 'v'),
      (33, 'app_vistorias_partes', 'vistoria_id', 'v'),
      (34, 'rv_revisoes', 'vistoria_id', 'v'),
      (34, 'rv_contestacao_laudos', 'vistoria_id', 'v'),
      (34, 'rv_avaliacoes_vistoriador', 'vistoria_id', 'v'),
      (35, 'app_vistorias', 'id', 'v'),
      (40, 'portal_checkins', 'agenda_id', 'a'),
      (41, 'rv_agenda_atribuicoes', 'agenda_id', 'a'),
      (42, 'rv_agenda_eventos', 'agenda_id', 'a'),
      (43, 'rv_posicoes', 'agenda_id', 'a'),
      (44, 'rv_equipe_vistoria', 'agenda_id', 'a'),
      (45, 'rv_eventos_saida', 'agenda_id', 'a'),
      (47, 'rv_vistoria_agenda_ajuste', 'agenda_id', 'a'),
      (48, 'rv_visitas_frustradas', 'agenda_id', 'a'),
      (49, 'portal_agenda', 'id', 'a')
    ) as t(ordem, tabela, coluna, chave) order by ordem
  loop
    if alvo.chave = 'a' and not v_apaga_agenda then continue; end if;
    if to_regclass('public.' || alvo.tabela) is null then continue; end if;
    if not exists (select 1 from information_schema.columns c where c.table_schema = 'public'
                    and c.table_name = alvo.tabela and c.column_name = alvo.coluna) then continue; end if;
    if alvo.chave = 'c' then
      execute format('select count(*) from public.%I x where x.%I in (select c.id from public.rv_contestacoes c where c.vistoria_id = $1)',
                     alvo.tabela, alvo.coluna) into n using v.id;
    else
      execute format('select count(*) from public.%I x where x.%I::text = $1', alvo.tabela, alvo.coluna)
        into n using case when alvo.chave = 'v' then v.id::text else v_agenda end;
    end if;
    if n = 0 then continue; end if;
    cont := cont || jsonb_build_object(alvo.tabela, coalesce((cont ->> alvo.tabela)::bigint, 0) + n);
    total := total + n;
    if not p_simular then
      if alvo.chave = 'c' then
        execute format('insert into rv_backup.vistorias_apagadas (lote, vistoria_id, codigo, tabela, dados, por)
                        select $2, $3, $4, %L, to_jsonb(x), $5 from public.%I x
                         where x.%I in (select c.id from public.rv_contestacoes c where c.vistoria_id = $1)',
                       alvo.tabela, alvo.tabela, alvo.coluna) using v.id, lote, v.id::text, v_codigo, me;
        execute format('delete from public.%I x where x.%I in (select c.id from public.rv_contestacoes c where c.vistoria_id = $1)',
                       alvo.tabela, alvo.coluna) using v.id;
      else
        execute format('insert into rv_backup.vistorias_apagadas (lote, vistoria_id, codigo, tabela, dados, por)
                        select $2, $3, $4, %L, to_jsonb(x), $5 from public.%I x where x.%I::text = $1',
                       alvo.tabela, alvo.tabela, alvo.coluna)
          using case when alvo.chave = 'v' then v.id::text else v_agenda end, lote, v.id::text, v_codigo, me;
        execute format('delete from public.%I x where x.%I::text = $1', alvo.tabela, alvo.coluna)
          using case when alvo.chave = 'v' then v.id::text else v_agenda end;
      end if;
    end if;
  end loop;

  if not p_simular then
    update public.rv_links set cancelado_em = now() where vistoria_id = v.id and cancelado_em is null;
    if v_apaga_agenda then
      update public.portal_rescisoes set agenda_id = null where agenda_id::text = v_agenda;
    end if;
    insert into public.rv_vistorias_apagadas_log (lote, vistoria_id, codigo, endereco, imob_id, contagens, por)
    values (lote, v.id::text, v_codigo, v.endereco, v_imob, cont, me);
  end if;

  return jsonb_build_object('simulado', p_simular, 'codigo', v_codigo, 'endereco', v.endereco, 'tipo', v.tipo,
    'situacao', v_situacao, 'total', total, 'contagens', cont, 'alertas', to_jsonb(alertas), 'mantidos', v_mantidos,
    'agenda', v_apaga_agenda, 'lote', case when p_simular then null else lote end);
end $$;
revoke all on function public.rv_apagar_vistoria_teste(uuid, text, boolean) from public, anon;
grant execute on function public.rv_apagar_vistoria_teste(uuid, text, boolean) to authenticated;
