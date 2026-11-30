-- Pré-orçamento da saída ligado ao parecer comparativo (Tiago, 30/11/2026). Pode rodar mais de uma vez.
-- Cada linha leva o item (item_id), a classificação que vale (a conferida pelo revisor em rv_classificacoes, senão a do
-- app) e o responsável. Só o que é do locatário entra como cobrável; estrutura, desgaste, "já constava" e alteração
-- vêm marcados para ficar de fora. A faxina por ambiente passa a entrar (serviço "Fazer faxina").
create or replace function public.rv_pre_orcamento_da_saida(p_vistoria uuid)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare v record;
begin
  perform public.rv_exigir_gestor();
  select x.snapshot into v from public.app_vistorias x where x.id = p_vistoria;
  if v.snapshot is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  return coalesce((
    with linhas as (
      select (amb.a ->> 'ordem')::int as oa, (i ->> 'ordem')::int as oi, coalesce(amb.a ->> 'nome', '') as ambiente,
             i ->> 'id' as item_id, i ->> 'nome' as item, i ->> 'descricao' as descricao, i ->> 'entrada_texto' as entrada,
             btrim(i ->> 'reparo') as servico,
             coalesce((select c.classificacao from public.rv_classificacoes c
                        where c.vistoria_id = p_vistoria and c.item_id::text = i ->> 'id' limit 1),
                      nullif(translate(lower(btrim(coalesce(i ->> 'classificacao', ''))), 'çãáéíóú', 'caaeiou'), '')) as cls
        from jsonb_array_elements(v.snapshot -> 'itens') i
        left join lateral (select a from jsonb_array_elements(v.snapshot -> 'ambientes') a
                            where a ->> 'id' = i ->> 'ambiente_id' limit 1) amb on true
       where nullif(btrim(coalesce(i ->> 'reparo', '')), '') is not null
      union all
      select (a ->> 'ordem')::int, 100000, coalesce(a ->> 'nome', ''), null, 'Faxina',
             coalesce(nullif(btrim(a ->> 'faxina_texto'), ''), 'Realizar faxina completa no ambiente'), null,
             'Fazer faxina', 'faxina'
        from jsonb_array_elements(v.snapshot -> 'ambientes') a
       where lower(coalesce(a ->> 'faxina', '')) in ('true', '1', 'sim')
    ), r as (
      select l.*, case when l.cls = 'manutencao' then 'locador' when l.cls in ('desgaste', 'ja_constava') then 'nao_cobravel'
                       when l.cls = 'alteracao' then 'verificar' else 'locatario' end as responsavel
        from linhas l
    )
    select jsonb_agg(jsonb_build_object(
             'ambiente', r.ambiente, 'item', r.item, 'item_id', r.item_id, 'descricao', r.descricao, 'entrada', r.entrada,
             'servico', r.servico, 'classificacao', r.cls, 'responsavel', r.responsavel,
             'cobravel', r.responsavel = 'locatario', 'unidade', coalesce(p.unidade, 'un'),
             'qtd', 1, 'valor_unit', p.valor, 'total', p.valor) order by r.oa, r.oi)
      from r left join public.rv_fixin_precos p on p.ativo and lower(p.servico) = lower(r.servico)), '[]'::jsonb);
end $function$;
revoke execute on function public.rv_pre_orcamento_da_saida(uuid) from public, anon;
grant execute on function public.rv_pre_orcamento_da_saida(uuid) to authenticated;
