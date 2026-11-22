-- Teto por vistoria e menos apontamentos (Tiago, 21/11/2026).
-- 1) O teto de IA por vistoria passava (R$ 3,18 e R$ 1,65 com teto de R$ 1,50): o gasto do lote só aparece quando a
--    resposta volta. rv_ia_teto_vistoria passa a devolver também 'em_voo' (pedidos já enviados ao lote × custo médio
--    de um pedido do lote). A painel-ia soma isso, consulta a cada 5 s (era 30 s) e, a partir de 60% do teto, tira o
--    modelo maior dos itens críticos.
-- 2) Apontamentos: ~5.400 em 30 dias, 200+ por vistoria. Na painel-ia: "fotos em X" vira um só por vistoria; foto de
--    item não crítico com confiança < 70% ou em tom de dúvida vira aviso; apontamento de gravidade baixa vindo do texto
--    vira aviso. Aqui: a Correção conta só os de gravidade alta e média, e as vistorias ainda em revisão já ficam
--    limpas desses (marcados como substituídos, continuam no histórico).

create or replace function public.rv_ia_teto_vistoria(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'teto', nullif(public.rv_ajuste_json('ia_orcamento', '{}'::jsonb) ->> 'por_vistoria_brl', '')::numeric,
    'gasto', coalesce((select sum(c.custo_brl) from public.rv_ia_custos c where c.vistoria_id = p_vistoria), 0),
    'em_voo', round(coalesce((select count(*) from public.rv_ia_lote l where l.vistoria_id = p_vistoria and l.situacao = 'enviado'), 0)
                    * coalesce((select avg(c.custo_brl) * 2 from public.rv_ia_custos c where c.lote and c.em > now() - interval '30 days'), 0.02), 4))
$$;
revoke all on function public.rv_ia_teto_vistoria(uuid) from public, anon, authenticated;
grant execute on function public.rv_ia_teto_vistoria(uuid) to service_role;

-- Correção: "apontamentos" = gravidade alta e média (os leves não seguram a vistoria em "Em correção")
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_correcao_painel';
  if position('a.situacao = ''aberto'' and a.gravidade <> ''baixa''' in d) = 0 then
    if position('where a.vistoria_id = x.id and a.substituido_em is null and a.situacao = ''aberto'') ac on true' in d) = 0 then
      raise exception 'rv_correcao_painel: âncora não encontrada';
    end if;
    execute replace(d, 'where a.vistoria_id = x.id and a.substituido_em is null and a.situacao = ''aberto'') ac on true',
      'where a.vistoria_id = x.id and a.substituido_em is null and a.situacao = ''aberto'' and a.gravidade <> ''baixa'') ac on true');
  end if;
end $$;

-- Limpeza das vistorias ainda em revisão (as liberadas não mudam)
update public.rv_ia_achados x set substituido_em = now()
  from public.rv_revisoes r
 where r.vistoria_id = x.vistoria_id and r.situacao = 'em_revisao'
   and x.substituido_em is null and x.situacao = 'aberto'
   and (
     (x.origem = 'ia' and x.gravidade = 'baixa' and x.tipo in ('padrao', 'faltou_descrever', 'divergencia', 'estado', 'contradicao', 'quantidade'))
     or (x.tipo = 'foto_sem_texto' and x.gravidade = 'media'
         and (coalesce((x.evidencia ->> 'confianca')::numeric, 0) < 0.7
              or coalesce(x.evidencia ->> 'texto', '') ~* '\m(poss[ií]vel|possivelmente|parece|aparenta|verificar|confirmar|pode ser|talvez)\M'))
   );

-- 3) "Revisão humana: item crítico e a IA está sem orçamento…" saía um por item (25 numa vistoria só). Agora fica um
--    por vistoria, com a lista dos itens. Roda depois de cada gravação da NOVA e já junta os que estão abertos.
create or replace function public.rv_nova_juntar_sem_orcamento(p_vistoria uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  ids uuid[];
  rotulos text[];
  v_primeiro uuid;
begin
  select array_agg(a.id order by a.em), array_agg(substring(a.descricao from '^Revisão humana: (.*?): item crítico') order by a.em)
    into ids, rotulos
    from public.rv_ia_achados a
   where a.vistoria_id = p_vistoria and a.substituido_em is null and a.situacao = 'aberto'
     and a.descricao like 'Revisão humana:%sem orçamento para olhar as fotos%';
  if coalesce(array_length(ids, 1), 0) < 2 then return; end if;
  v_primeiro := ids[1];
  update public.rv_ia_achados set
    item_id = null, escopo = 'geral',
    descricao = 'Revisão humana: ' || array_length(ids, 1) || ' itens críticos ficaram sem a NOVA olhar as fotos (orçamento): '
                || array_to_string(rotulos[1:15], '; ') || case when array_length(ids, 1) > 15 then '; e mais ' || (array_length(ids, 1) - 15) else '' end
                || '. Confira as fotos desses itens.'
   where id = v_primeiro;
  update public.rv_ia_achados set substituido_em = now() where id = any (ids[2:]);
end $$;
revoke all on function public.rv_nova_juntar_sem_orcamento(uuid) from public, anon, authenticated;

do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_ia_gravar';
  if position('rv_nova_juntar_sem_orcamento' in d) = 0 then
    if position('  perform public.rv_nova_autonomia_aplicar(v_corr); -- nova_autonomia.sql' in d) = 0 then
      raise exception 'rv_ia_gravar: âncora não encontrada';
    end if;
    execute replace(d, '  perform public.rv_nova_autonomia_aplicar(v_corr); -- nova_autonomia.sql',
      '  perform public.rv_nova_autonomia_aplicar(v_corr); -- nova_autonomia.sql' || chr(10) ||
      '  perform public.rv_nova_juntar_sem_orcamento(e.vistoria_id); -- nova_menos_apontamentos.sql');
  end if;
end $$;

select public.rv_nova_juntar_sem_orcamento(r.vistoria_id) from public.rv_revisoes r where r.situacao = 'em_revisao';

-- 4) A Correção mostra quantos ITENS têm apontamento (o número de apontamentos assusta e não diz o trabalho).
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_correcao_painel';
  if position('itens_apontados' in d) = 0 then
    if position('left join lateral (select count(*)::int as n from public.rv_ia_achados a' in d) = 0 then
      raise exception 'rv_correcao_painel: âncora (achados) não encontrada';
    end if;
    execute replace(replace(replace(d,
      'coalesce(ac.n, 0) as achados_abertos,',
      'coalesce(ac.n, 0) as achados_abertos, coalesce(ac.itens, 0) as itens_apontados,'),
      'left join lateral (select count(*)::int as n from public.rv_ia_achados a',
      'left join lateral (select count(*)::int as n, count(distinct coalesce(a.item_id, ''*''))::int as itens from public.rv_ia_achados a'),
      '''achados_abertos'', e.achados_abertos,',
      '''achados_abertos'', e.achados_abertos, ''itens_apontados'', e.itens_apontados,');
  end if;
end $$;
