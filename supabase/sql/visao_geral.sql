-- Operação › Visão geral (painel Renova): vistorias do período com a etapa de cada uma, frustradas da planilha e
-- capacidade (vagas) por dia e região. Só leitura, só gestor. Aditivo: só cria uma função (sem tabela nova).
-- Aplicado em 26/10/2026 (migrações rv_visao_geral + rv_visao_geral_grants). Contrato: painel/BACKEND.md › Operação.
-- As contas por imobiliária / dia / vistoriador são feitas no painel (painel/src/dados/visao.ts).

create or replace function public.rv_visao_geral(p_de date, p_ate date, p_regiao text default null, p_tipo text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_lh integer := coalesce(public.rv_ajuste_int('limite_por_horario'), 5);
  v_nh integer := coalesce(array_length(public.rv_horarios(), 1), 6);
  v_tipo text := nullif(upper(public.app_sem_acento(coalesce(p_tipo, ''))), '');
  r jsonb;
begin
  perform public.rv_exigir_gestor();
  if p_de is null or p_ate is null or p_ate < p_de or p_ate - p_de > 92 then
    raise exception 'Período inválido (até 92 dias).' using errcode = '22023';
  end if;

  with b as (
    select b.*, coalesce(a.imob_id, rv.imob_id) as imob_id,
           exists (select 1 from public.rv_contestacoes c where c.vistoria_id = b.vistoria_id and c.enviada_em is not null) as contestada
      from public.rv_operacao_base(p_de, p_ate, p_regiao) b
      left join public.portal_agenda a on a.id = b.agenda_id
      left join public.rv_revisoes rv on rv.vistoria_id = b.vistoria_id
     where v_tipo is null or b.tipo = v_tipo
  ), fr as (
    select left(pv.inicio, 10)::date as dia, pv.imob_id, coalesce(i.nome, pv.empresa) as empresa, pv.vist,
           upper(public.app_sem_acento(coalesce(pv.tipo, ''))) as tipo, i.regiao
      from public.portal_vistorias pv
      left join public.portal_imobiliarias i on i.id = pv.imob_id
     where coalesce(pv.ativo, true) and pv.frustrada and pv.inicio ~ '^\d{4}-\d{2}-\d{2}'
       and left(pv.inicio, 10)::date between p_de and p_ate
       and (nullif(p_regiao, '') is null or i.regiao = p_regiao)
       and (v_tipo is null or upper(public.app_sem_acento(coalesce(pv.tipo, ''))) = v_tipo)
  ), reg as (
    select distinct a.grupo as regiao from public.portal_agenda a
     where a.grupo is not null and a.dia > v_hoje - 180 and (nullif(p_regiao, '') is null or a.grupo = p_regiao)
  ), cap as (
    select d::date as dia, reg.regiao,
           (select count(*) from public.portal_agenda a where a.dia = d::date and a.grupo = reg.regiao) as ocupadas,
           case when extract(isodow from d) = 7 then 0 else v_lh * v_nh end as vagas
      from generate_series(p_de, p_ate, interval '1 day') d cross join reg
  )
  select jsonb_build_object(
    'de', p_de, 'ate', p_ate, 'regiao', nullif(p_regiao, ''), 'tipo', v_tipo, 'gerado_em', now(),
    'horarios', to_jsonb(public.rv_horarios()), 'limite_por_horario', v_lh,
    'linhas', coalesce((select jsonb_agg(jsonb_build_object(
        'agenda_id', b.agenda_id, 'vistoria_id', b.vistoria_id, 'codigo_rv', b.codigo_rv, 'tipo', b.tipo, 'dia', b.dia,
        'slot', b.slot, 'previsto', b.previsto, 'regiao', b.regiao, 'imob_id', b.imob_id, 'empresa', b.empresa,
        'endereco', b.endereco, 'bairro', b.bairro, 'vist_email', b.vist_email, 'vist_nome', b.vist_nome,
        'inicio', b.inicio_real, 'fim', b.fim_real, 'duracao_min', b.duracao_min,
        'atraso_min', case when b.agenda_id is not null and b.inicio_real is not null and b.previsto is not null
                           then round(extract(epoch from (b.inicio_real - b.previsto)) / 60)::integer end,
        'situacao', b.situacao, 'liberada_em', b.liberada_em, 'contestada', b.contestada,
        'atrasada', b.atrasada or (b.agenda_id is not null and b.inicio_real is not null and b.previsto is not null
                                   and b.inicio_real - b.previsto > interval '15 minutes'),
        'sem_registro', b.atrasada and b.dia < v_hoje,
        'etapa', case when b.situacao in ('liberada', 'em_contestacao', 'encerrada') then 'liberada'
                      when b.situacao = 'em_revisao' then 'em_revisao'
                      when b.concluida then 'concluida'
                      when b.em_andamento then 'em_andamento'
                      else 'agendada' end
      ) order by b.dia, b.previsto nulls last) from b), '[]'::jsonb),
    'frustradas', coalesce((select jsonb_agg(jsonb_build_object('dia', fr.dia, 'imob_id', fr.imob_id, 'empresa', fr.empresa,
        'vistoriador', fr.vist, 'tipo', fr.tipo, 'regiao', fr.regiao) order by fr.dia) from fr), '[]'::jsonb),
    'capacidade', coalesce((select jsonb_agg(jsonb_build_object('dia', cap.dia, 'regiao', cap.regiao, 'ocupadas', cap.ocupadas, 'vagas', cap.vagas)
        order by cap.dia, cap.regiao) from cap), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- Permissões (aplicadas à parte; conferido em 26/10/2026: anon sem execute)
-- revoke all on function public.rv_visao_geral(date, date, text, text) from public, anon;
-- grant execute on function public.rv_visao_geral(date, date, text, text) to authenticated, service_role;
