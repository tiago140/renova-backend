-- Vistorias que não subiram: quatro motivos novos (Tiago, 21/12/2026, "faça todas as pendências ... quero mitigar
-- esses erros"). O app antigo segura a vistoria finalizada esperando a "Revisão padrão" da Nova; se o celular não
-- falar com o servidor na hora, ela nunca sobe e ninguém fica sabendo. Casos do dia: REVIST-2026-00518 e 00461
-- (Victor, fotos subiram e a vistoria não), 00478 (Victor, parada em emAndamento desde 18/12), 00488 (Reginaldo,
-- casca vazia desde 19/12).
--
-- Só aditivo: nada é apagado. A função public.rv_vistorias_nao_subiram() continua com os três motivos antigos
-- ('fotos sem vistoria', 'concluiu e não subiu', 'fotos faltando') e o MESMO formato de retorno, para o popup do
-- painel (gestao/js/nao-subiram.js e painel-src/src/dados/naoSubiram.ts) não quebrar. Entram quatro motivos:
--   'vistoria vazia'          (a) existe no servidor e está vazia (0 ambientes, 0 itens, 0 fotos) há mais de 6 h;
--   'parada no celular'       (b) 'emAndamento' COM conteúdo e sem atualização há mais de 12 h;
--   'check-in sem vistoria'   (c) o vistoriador fez check-in de chegada e nenhuma vistoria chegou;
--   'dia passou sem vistoria' (d) agenda de dia já passado, com vistoriador, sem vistoria e sem cancelamento.
--
-- Falso positivo (conferido no banco em 21/12/2026, não suposto):
--   * agenda CANCELADA sai de public.portal_agenda e vai para public.rv_agendas_canceladas (0 ids em comum hoje),
--     então quem olha só a portal_agenda já não vê cancelada;
--   * VISITA FRUSTRADA fica em public.rv_visitas_frustradas (agenda_id, motivo 'sem_acesso' etc.) e a agenda
--     CONTINUA na portal_agenda — por isso cada motivo novo precisa excluí-la na mão. É o caso de
--     REVIST-2026-00456 e 00505 (João Pedro): check-in feito, vistoria nenhuma e visita frustrada registrada;
--     não são pendência de envio e a função não acusa;
--   * check-in de teste: public.portal_checkins.teste;
--   * vistoria de TESTE/TREINO não tem marca própria em public.app_vistorias (não existe coluna nem status para
--     isso; o que existe é public.rv_apagar_vistoria_teste()). O que o banco mostra é o endereço escrito à mão
--     ('teste ignorar ALAMEDA ITAPORANGA, 555') e as contas internas @renovavistoria.com.br criando vistoria sem
--     agenda. Então: endereço com teste/treino/ignorar sai, e vistoria SEM agenda de conta interna sai. Conta
--     interna COM agenda fica (reginaldo@renovavistoria.com.br é vistoriador de verdade: é dele a 00488);
--   * horário normal de trabalho: linha do próprio dia só é acusada depois das 18:00 de Brasília (fim do
--     expediente, o mesmo horário da nova execução do alerta). Não há ajuste de jornada em rv_ajustes.
--
-- Janela de (d): 7 dias. Com 60 dias a lista trazia ~90 agendas antigas importadas da planilha (sem código RV,
-- de outubro) e o popup viraria um muro; o objetivo é "o que ficou do dia".

create or replace function public.rv_vistorias_nao_subiram()
returns table (
  motivo text, vistoria_id uuid, agenda_id text, codigo_rv text, imovel text, empresa text,
  vistoriador text, dia date, desde timestamptz, fotos integer, horas numeric
)
language sql
security definer
set search_path = ''
as $function$
  with base as (
    select (now() at time zone 'America/Sao_Paulo')::date as hoje_br,
           extract(hour from (now() at time zone 'America/Sao_Paulo'))::int as hora_br
  ), vist as (
    select v.*,
           coalesce(jsonb_array_length(case when jsonb_typeof(v.snapshot->'ambientes') = 'array'
                                            then v.snapshot->'ambientes' else '[]'::jsonb end), 0) as n_amb,
           coalesce(jsonb_array_length(case when jsonb_typeof(v.snapshot->'itens') = 'array'
                                            then v.snapshot->'itens' else '[]'::jsonb end), 0) as n_itens
      from public.app_vistorias v
  )
  select * from (
    /* ---- 1. fotos sem vistoria (como já era) ---- */
    select 'fotos sem vistoria'::text as motivo, f.vistoria_id, a.id as agenda_id, a.codigo_rv, a.imovel, a.empresa,
           coalesce(a.vist_nome, max(f.vistoriador_email)) as vistoriador, a.dia, min(f.criado_em) as desde,
           count(*)::int as fotos, round(extract(epoch from (now() - min(f.criado_em)))/3600, 1) as horas
      from public.app_fotos f
      left join lateral (
        select ag.* from public.portal_checkins c join public.portal_agenda ag on ag.id = c.agenda_id
         where c.membro_email = f.vistoriador_email
           and c.em between f.criado_em - interval '6 hours' and f.criado_em + interval '6 hours'
         order by abs(extract(epoch from (c.em - f.criado_em))) limit 1) a on true
     where not exists (select 1 from public.app_vistorias v where v.id = f.vistoria_id)
     group by f.vistoria_id, a.id, a.codigo_rv, a.imovel, a.empresa, a.vist_nome, a.dia
    having min(f.criado_em) < now() - interval '2 hours'
    union all
    /* ---- 2. concluiu e não subiu (como já era) ---- */
    select 'concluiu e não subiu', null::uuid, a.id, a.codigo_rv, a.imovel, a.empresa, a.vist_nome, a.dia,
           min(c.em), 0, round(extract(epoch from (now() - min(c.em)))/3600, 1)
      from public.portal_checkins c join public.portal_agenda a on a.id = c.agenda_id
     where c.tipo = 'saida' and c.em < now() - interval '2 hours' and c.em > now() - interval '60 days'
       and not exists (select 1 from public.app_vistorias v where v.agenda_id = a.id)
     group by a.id, a.codigo_rv, a.imovel, a.empresa, a.vist_nome, a.dia
    union all
    /* ---- 3. fotos faltando (como já era) ---- */
    select 'fotos faltando', v.id, v.agenda_id, a.codigo_rv, coalesce(a.imovel, v.endereco), a.empresa,
           coalesce(a.vist_nome, v.vistoriador_email), a.dia, v.atualizado_em,
           (v.total_fotos - v.fotos_confirmadas)::int,
           round(extract(epoch from (now() - v.atualizado_em))/3600, 1)
      from public.app_vistorias v left join public.portal_agenda a on a.id = v.agenda_id
     where v.status = 'finalizadaAguardandoEnvio' and v.fotos_confirmadas < v.total_fotos
       and v.atualizado_em < now() - interval '4 hours' and v.atualizado_em > now() - interval '60 days'
    union all
    /* ---- 4. NOVO (a): a vistoria existe no servidor e está vazia ----
       Casca vazia: nenhum ambiente, nenhum item e nenhuma foto, nem no snapshot nem em app_fotos. É a 00488.
       Uma linha por agenda (a mais antiga): a 00426 e a 00448 têm três cascas cada e o popup não precisa repetir. */
    (select distinct on (coalesce(v.agenda_id, v.id::text))
           'vistoria vazia', v.id, v.agenda_id, a.codigo_rv, coalesce(a.imovel, v.endereco), a.empresa,
           coalesce(a.vist_nome, v.vistoriador_email), a.dia, v.criado_em, 0,
           round(extract(epoch from (now() - v.criado_em))/3600, 1)
      from vist v
      left join public.portal_agenda a on a.id = v.agenda_id
      cross join base b
     where v.n_amb = 0 and v.n_itens = 0 and coalesce(v.total_fotos, 0) = 0
       and not exists (select 1 from public.app_fotos f where f.vistoria_id = v.id)
       and v.criado_em < now() - interval '6 hours' and v.criado_em > now() - interval '60 days'
       and ((v.criado_em at time zone 'America/Sao_Paulo')::date <> b.hoje_br or b.hora_br >= 18)
       and coalesce(a.imovel, v.endereco, '') !~* '(teste|treino|ignorar)'
       and not (v.agenda_id is null and coalesce(v.vistoriador_email, '') ilike '%@renovavistoria.com.br')
       and not exists (select 1 from public.rv_visitas_frustradas vf where vf.agenda_id = v.agenda_id)
     order by coalesce(v.agenda_id, v.id::text), v.criado_em)
    union all
    /* ---- 5. NOVO (b): começou, tem conteúdo e parou ----
       'emAndamento' com ambiente, item ou foto e sem nada novo há mais de 12 h. É a 00478 (13 ambientes,
       59 itens, 299 fotos, parada desde 18/12). 12 h já pula o expediente do dia. */
    select 'parada no celular', v.id, v.agenda_id, a.codigo_rv, coalesce(a.imovel, v.endereco), a.empresa,
           coalesce(a.vist_nome, v.vistoriador_email), a.dia, v.atualizado_em, coalesce(v.total_fotos, 0),
           round(extract(epoch from (now() - v.atualizado_em))/3600, 1)
      from vist v
      left join public.portal_agenda a on a.id = v.agenda_id
     where v.status = 'emAndamento'
       and (v.n_amb > 0 or v.n_itens > 0 or coalesce(v.total_fotos, 0) > 0)
       and v.atualizado_em < now() - interval '12 hours' and v.atualizado_em > now() - interval '60 days'
       and coalesce(a.imovel, v.endereco, '') !~* '(teste|treino|ignorar)'
       and not (v.agenda_id is null and coalesce(v.vistoriador_email, '') ilike '%@renovavistoria.com.br')
       and not exists (select 1 from public.rv_visitas_frustradas vf where vf.agenda_id = v.agenda_id)
    union all
    /* ---- 6. NOVO (c): fez check-in de chegada e nenhuma vistoria chegou ----
       Sem check-in de saída: com saída, quem acusa é o motivo 2, e o popup não mostra o mesmo imóvel duas vezes. */
    select 'check-in sem vistoria', null::uuid, a.id, a.codigo_rv, a.imovel, a.empresa,
           coalesce(a.vist_nome, min(c.membro_email)), a.dia, min(c.em), 0,
           round(extract(epoch from (now() - min(c.em)))/3600, 1)
      from public.portal_checkins c
      join public.portal_agenda a on a.id = c.agenda_id
      cross join base b
     where c.tipo = 'chegada' and coalesce(c.teste, false) = false
       and c.em < now() - interval '4 hours' and c.em > now() - interval '60 days'
       and not exists (select 1 from public.app_vistorias v where v.agenda_id = a.id)
       and not exists (select 1 from public.portal_checkins c2 where c2.agenda_id = a.id and c2.tipo = 'saida')
       and not exists (select 1 from public.portal_vistorias_elo e where e.agenda_id = a.id)
       and not exists (select 1 from public.rv_visitas_frustradas vf where vf.agenda_id = a.id)
       and (a.dia <> b.hoje_br or b.hora_br >= 18)
       and coalesce(a.imovel, '') !~* '(teste|treino|ignorar)'
     group by a.id, a.codigo_rv, a.imovel, a.empresa, a.vist_nome, a.dia
    union all
    /* ---- 7. NOVO (d): o dia da agenda passou e não veio vistoria nenhuma ----
       Agenda atribuída a vistoriador, dia anterior a hoje, sem vistoria no app, sem check-in (com check-in quem
       acusa são os motivos 2 e 6), sem vínculo em portal_vistorias_elo, sem visita frustrada e sem cancelamento
       (cancelada sai da portal_agenda). 'desde' = 18:00 do dia da agenda, o fim do expediente. */
    select 'dia passou sem vistoria', null::uuid, a.id, a.codigo_rv, a.imovel, a.empresa, a.vist_nome, a.dia,
           ((a.dia + time '18:00') at time zone 'America/Sao_Paulo'), 0,
           round(extract(epoch from (now() - ((a.dia + time '18:00') at time zone 'America/Sao_Paulo')))/3600, 1)
      from public.portal_agenda a cross join base b
     where a.dia < b.hoje_br and a.dia > b.hoje_br - 7
       and coalesce(a.vist_email, '') <> ''
       and not exists (select 1 from public.app_vistorias v where v.agenda_id = a.id)
       and not exists (select 1 from public.portal_checkins c
                        where c.agenda_id = a.id and c.tipo in ('chegada', 'saida') and coalesce(c.teste, false) = false)
       and not exists (select 1 from public.portal_vistorias_elo e where e.agenda_id = a.id)
       and not exists (select 1 from public.rv_visitas_frustradas vf where vf.agenda_id = a.id)
       and coalesce(a.imovel, '') !~* '(teste|treino|ignorar)'
  ) t
  where coalesce(public.app_eh_gestor(), false) or coalesce(public.rv_eh_servico(), false)
  order by t.horas desc
  limit 50;
$function$;

revoke all on function public.rv_vistorias_nao_subiram() from public, anon;
grant execute on function public.rv_vistorias_nao_subiram() to authenticated, service_role;

-- ---------------------------------------------------------------------------------------------------------------
-- Alerta da equipe: mesmo texto de antes, agora dizendo o endereço e o vistoriador linha a linha, porque com sete
-- motivos só o código RV não diz o que fazer. Duas execuções por dia (cron abaixo).
create or replace function public.rv_alerta_vistorias_nao_subiram()
returns integer
language plpgsql
security definer
set search_path = ''
as $function$
declare n integer; v_lista text;
begin
  select count(*),
         string_agg(coalesce(codigo_rv, '(sem código)')
                    || ' · ' || coalesce(nullif(left(imovel, 60), ''), 'endereço não identificado')
                    || ' · ' || coalesce(nullif(vistoriador, ''), 'vistoriador não identificado')
                    || ' · ' || motivo
                    || ' · parada há ' || case when horas < 48 then round(horas)::text || ' h'
                                               else round(horas/24)::text || ' dias' end,
                    chr(10) order by horas desc)
    into n, v_lista from public.rv_vistorias_nao_subiram();
  if coalesce(n, 0) = 0 then return 0; end if;
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', n || ' VISTORIA(S) NAO SUBIRAM',
          'Resolva hoje. Ligue para o vistoriador e peca para abrir a vistoria no app, com internet, e tocar em '
          || 'Sincronizar; ele nao pode desinstalar o app nem limpar os dados. Vistoria vazia ou parada no meio: '
          || 'peca para terminar e enviar. Check-in sem vistoria ou dia que passou sem vistoria: confirme com ele '
          || 'se a vistoria foi feita e se o imovel precisa voltar para a agenda.'
          || chr(10) || chr(10) || v_lista,
          'vistorias', 'nao-subiram-' || to_char(now() at time zone 'America/Sao_Paulo', 'YYYY-MM-DD-HH24'));
  return n;
end $function$;

revoke all on function public.rv_alerta_vistorias_nao_subiram() from public, anon, authenticated;

-- Cron: a execução da manhã continua (0 12 * * * = 9:00 de Brasília) e entra a do fim do dia
-- (0 21 * * * = 18:00 de Brasília), para pegar o que ficou do dia. Molde: renova-alerta-fotos-sem-vistoria.
select cron.schedule('renova-alerta-nao-subiram-fim-dia', '0 21 * * *',
                     $$select public.rv_alerta_vistorias_nao_subiram()$$)
 where not exists (select 1 from cron.job where jobname = 'renova-alerta-nao-subiram-fim-dia');
