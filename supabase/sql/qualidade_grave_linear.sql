-- rv_qualidade_grave em uma passada só (20/12/2026). Aplicado em 20/12/2026 (migração qualidade_grave_linear), com o "pode aplicar" do Tiago.
--
-- Por quê: a versão no ar relê a lista de fotos do laudo DUAS vezes para CADA item (itens x fotos x 2). Num laudo
-- grande (171 itens, 1.521 fotos, snapshot de ~960 KB) isso custa 0,4 a 0,7 s de processador por chamada, e a função
-- é chamada:
--   * a cada item gravado pela IA  (rv_ia_gravar -> rv_ia_tentar_liberar -> rv_ia_sombra_registrar ->
--     rv_ia_avaliar_liberacao -> rv_bloqueios_interno -> rv_qualidade_grave);
--   * a cada consulta de bloqueios do painel (rv_bloqueios_interno);
--   * pelo vigia, de 30 em 30 min, para TODAS as vistorias concluídas (rv_qualidade_vigiar: 14 a 24 s por rodada,
--     pico de 85 s em 10/12);
--   * ao pedir/enviar o laudo (rv_laudo_pedir, rv_laudo_enviar).
-- Em 10/12/2026 (15:20 a 18:50 UTC) o banco ficou saturado e as gravações da IA de dois laudos grandes estouraram o
-- limite de 8 s do servidor (45 "statement timeout" e 26 "Não foi possível gravar").
--
-- O que muda: só a forma de calcular. Lê os itens uma vez, agrupa as fotos por item uma vez e cruza os dois.
-- O resultado é o mesmo, na mesma ordem (primeiro os itens sem foto visível, depois os de texto de preenchimento,
-- cada grupo na ordem do laudo). Conferido em produção, só com leitura, em 20/12/2026: 382 vistorias, 0 diferenças;
-- 1,1 s no total contra 13,5 s (nos 5 maiores laudos: 10 a 16 ms contra 340 a 460 ms).
--
-- Só aditivo: create or replace com a mesma assinatura. Dono, permissões e quem chama continuam iguais.
-- Para voltar atrás: reaplicar a definição anterior, guardada no fim deste arquivo.

create or replace function public.rv_qualidade_grave(p_vistoria uuid)
 returns jsonb
 language sql
 stable security definer
 set search_path to ''
as $function$
  with sn as materialized (select v.snapshot s from public.app_vistorias v where v.id = p_vistoria),
  it as (
    select e.ord, e.i->>'id' as id, e.i->>'nome' as nome, coalesce(e.i->>'descricao','') as descricao
      from sn, jsonb_array_elements(coalesce(s->'itens','[]'::jsonb)) with ordinality e(i, ord)
  ), fo as (
    select f->>'item_id' as item_id,
           bool_or(coalesce((f->>'oculta')::int,0)=1) as tem_oculta,
           bool_or(coalesce((f->>'oculta')::int,0)=0) as tem_visivel
      from sn, jsonb_array_elements(coalesce(s->'fotos','[]'::jsonb)) f
     where f->>'item_id' is not null
     group by 1
  ), u as (
    select 1 as grupo, it.ord, it.nome, 'sem_foto_visivel'::text as motivo
      from it join fo on fo.item_id = it.id
     where fo.tem_oculta and not fo.tem_visivel
    union all
    select 2, it.ord, it.nome, 'texto_de_preenchimento'::text
      from it
     where regexp_replace(lower(it.descricao),'[^a-zà-ú0-9]','','g') in ('sistema','teste','xxxx','nada','ok','bomestado')
        or length(trim(it.descricao)) between 1 and 5
  )
  select coalesce(jsonb_agg(jsonb_build_object('item', nome, 'motivo', motivo) order by grupo, ord), '[]'::jsonb)
    from u
$function$;

-- Conferência depois de aplicar (só leitura): os laudos com defeito grave têm de ser os mesmos de antes.
--   select count(*) filter (where jsonb_array_length(public.rv_qualidade_grave(v.id)) > 0) as com_defeito, count(*) as total
--     from public.app_vistorias v where jsonb_typeof(v.snapshot->'itens') = 'array';
--   -- em 20/12/2026: com_defeito = 3, total = 382
--   select jobname, max(end_time - start_time) from cron.job_run_details d join cron.job j using (jobid)
--    where jobname = 'renova-qualidade-vigia' and start_time > now() - interval '2 hours' group by 1;
--   -- esperado: cair de ~20 s para poucos segundos

-- Definição anterior (para voltar atrás, se preciso):
--   create or replace function public.rv_qualidade_grave(p_vistoria uuid) returns jsonb
--    language sql stable security definer set search_path to '' as $anterior$
--     with sn as (select v.snapshot s from public.app_vistorias v where v.id = p_vistoria),
--     semfoto as (
--       select i->>'nome' as nome, 'sem_foto_visivel'::text as motivo
--         from sn, jsonb_array_elements(coalesce(s->'itens','[]'::jsonb)) i
--        where exists (select 1 from jsonb_array_elements(coalesce(s->'fotos','[]'::jsonb)) f
--                       where f->>'item_id'=i->>'id' and coalesce((f->>'oculta')::int,0)=1)
--          and not exists (select 1 from jsonb_array_elements(coalesce(s->'fotos','[]'::jsonb)) f
--                       where f->>'item_id'=i->>'id' and coalesce((f->>'oculta')::int,0)=0)
--     ), ph as (
--       select i->>'nome' as nome, 'texto_de_preenchimento'::text as motivo
--         from sn, jsonb_array_elements(coalesce(s->'itens','[]'::jsonb)) i
--        where regexp_replace(lower(coalesce(i->>'descricao','')),'[^a-zà-ú0-9]','','g') in ('sistema','teste','xxxx','nada','ok','bomestado')
--           or length(trim(coalesce(i->>'descricao',''))) between 1 and 5
--     )
--     select coalesce(jsonb_agg(jsonb_build_object('item', nome, 'motivo', motivo)), '[]'::jsonb)
--       from (select * from semfoto union all select * from ph) u
--   $anterior$;
