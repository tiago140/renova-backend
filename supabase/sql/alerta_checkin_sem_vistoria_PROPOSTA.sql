-- PROPOSTA (21/12/2026) — NÃO APLICADO. Esperando o "pode aplicar" do Tiago.
--
-- Caso: REVIST-2026-00461 (agendamento rv-17f1678d474dde706fc00869, 17/12). As 83 fotos subiram e ficaram em
-- app_fotos, mas a linha da vistoria NUNCA foi criada em app_vistorias. Sem chave estrangeira em app_fotos, as
-- fotos existiram sem a vistoria e o serviço sumiu da operação. Tiago: "Isso não pode acontecer."
--
-- O QUE JÁ EXISTE E JÁ FUNCIONOU (não é refeito aqui):
--   rv_alerta_fotos_sem_vistoria() + cron renova-alerta-fotos-sem-vistoria (*/30), de alerta_fotos_sem_vistoria.sql,
--   avisou a equipe por portal_notificacoes nesta mesma falha em 17, 18, 19 e 20/12 ("FOTOS SEM VISTORIA").
--   O buraco que sobra é o caso SEM NENHUMA FOTO no servidor: aí não há de onde o alerta partir.
--
-- O QUE ESTE SCRIPT ACRESCENTA (tudo aditivo: 2 funções novas e 1 cron; nenhum DROP, DELETE ou TRUNCATE):
--   1) rv_alerta_checkin_sem_vistoria(): check-in de CONCLUSÃO ('saida') há mais de 2 h e nenhuma vistoria
--      daquele agendamento no servidor -> avisa a equipe (portal_notificacoes, o mesmo caminho dos outros avisos).
--   2) rv_vistorias_sem_registro(): relatório para o painel, "vistorias com fotos no servidor e sem registro"
--      somado aos agendamentos com check-in de conclusão e sem vistoria. Só leitura, só para a equipe Renova.
--
-- Conferido no banco antes de propor: portal_checkins.tipo usa 'chegada', 'saida' e 'posicao' ('saida' = conclusão)
-- e portal_notificacoes tem (para, titulo, texto, tab, ref, lida_em, criado_em).
--
-- Dois casos reais serviram de teste para não dar alarme falso nem deixar passar:
--   * rv-17f1678d474dde706fc00869 (REVIST-2026-00461): a vistoria não chegou -> TEM de alertar.
--   * rv-f1b357cc3978b5c4ea6caf67: o agendamento foi refeito com outro id e sumiu de portal_agenda, mas a
--     vistoria (253916f6…, 75 fotos) está no servidor -> NÃO pode alertar. Por isso o join com portal_agenda é
--     LEFT (agendamento apagado não esconde a perda) e há a guarda pelo rastreio (rv_posicoes).
-- Rodado contra produção em 21/12/2026, janela de 60 dias: nenhum alarme falso.

-- 1) Alerta: concluiu no celular e a vistoria não chegou (nem foto, nem dados).
create or replace function public.rv_alerta_checkin_sem_vistoria()
returns integer language plpgsql security definer set search_path = '' as $f$
declare x record; n integer := 0;
begin
  for x in
    select c.agenda_id,
           min(c.em) as concluiu_em,
           max(c.membro_email) as email,
           max(a.codigo_rv) as codigo_rv,
           (select count(*) from public.app_fotos f
             where f.vistoria_id in (select x.vistoria_id from public.rv_posicoes x where x.agenda_id = c.agenda_id)) as fotos
      from public.portal_checkins c
      -- LEFT: agendamento apagado/refeito não pode esconder a vistoria que não chegou.
      left join public.portal_agenda a on a.id = c.agenda_id
     where c.tipo = 'saida'
       and coalesce(c.teste, false) = false
       and c.em < now() - interval '2 hours'
       and c.em > now() - interval '30 days'
       and not exists (select 1 from public.app_vistorias v where v.agenda_id = c.agenda_id)
       -- O id do agendamento muda quando ele é refeito: se a vistoria vista no rastreio daquele
       -- agendamento chegou ao servidor, não há nada perdido (conferido em 21/12/2026).
       and not exists (select 1 from public.rv_posicoes x join public.app_vistorias v on v.id = x.vistoria_id
                        where x.agenda_id = c.agenda_id)
     group by c.agenda_id
  loop
    -- Um aviso por agendamento a cada 24 h (igual ao alerta das fotos sem vistoria).
    if not exists (select 1 from public.portal_notificacoes p
                    where p.para = 'equipe' and p.ref = x.agenda_id
                      and p.titulo like 'VISTORIA NAO CHEGOU%' and p.criado_em > now() - interval '24 hours') then
      insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
      values ('equipe', 'VISTORIA NAO CHEGOU',
              coalesce(x.codigo_rv || ': ', '') || 'o celular de ' || coalesce(x.email, 'vistoriador desconhecido') ||
              ' marcou a conclusão há mais de 2 h e a vistoria não está no servidor' ||
              case when x.fotos > 0 then ' (nem os dados, apesar de ' || x.fotos || ' foto(s) terem chegado)' else ' (nenhuma foto também)' end ||
              '. Peça ao vistoriador para abrir o app e tocar em Sincronizar, ou use o reenvio forçado ' ||
              '(rv_painel_reenvio_pedir_nao_chegou). Não deixe o aparelho ser formatado nem o app desinstalado.',
              'agenda', x.agenda_id);
      n := n + 1;
    end if;
  end loop;
  return n;
end $f$;
revoke all on function public.rv_alerta_checkin_sem_vistoria() from public, anon, authenticated;

comment on function public.rv_alerta_checkin_sem_vistoria() is
  'Avisa a equipe quando houve check-in de conclusão há mais de 2 h e o agendamento não tem vistoria no servidor (21/12/2026, REVIST-2026-00461).';

-- 2) Relatório para o painel: tudo o que indica vistoria feita e não registrada.
--    origem = 'fotos_sem_vistoria' (fotos no servidor, nenhuma linha em app_vistorias)
--           | 'checkin_sem_vistoria' (conclusão marcada, nenhuma vistoria do agendamento)
create or replace function public.rv_vistorias_sem_registro(p_dias integer default 30)
returns table (
  origem text,
  vistoria_id uuid,
  agenda_id text,
  codigo_rv text,
  vistoriador_email text,
  imovel text,
  fotos bigint,
  desde timestamptz,
  horas_parada numeric
) language sql stable security definer set search_path = '' as $f$
  with dias as (select greatest(1, least(coalesce(p_dias, 30), 365)) as d)
  select 'fotos_sem_vistoria'::text as origem,
         f.vistoria_id,
         (select x.agenda_id from public.rv_posicoes x
           where x.vistoria_id = f.vistoria_id and x.agenda_id is not null order by x.em desc limit 1) as agenda_id,
         null::text as codigo_rv,
         max(f.vistoriador_email) as vistoriador_email,
         null::text as imovel,
         count(*) as fotos,
         min(f.criado_em) as desde,
         round(extract(epoch from (now() - min(f.criado_em))) / 3600.0, 1) as horas_parada
    from public.app_fotos f, dias
   where not exists (select 1 from public.app_vistorias v where v.id = f.vistoria_id)
     and f.criado_em > now() - (dias.d || ' days')::interval
   group by f.vistoria_id
  union all
  select 'checkin_sem_vistoria'::text as origem,
         null::uuid as vistoria_id,
         c.agenda_id,
         max(a.codigo_rv) as codigo_rv,
         max(c.membro_email) as vistoriador_email,
         max(a.imovel) as imovel,
         0::bigint as fotos,
         min(c.em) as desde,
         round(extract(epoch from (now() - min(c.em))) / 3600.0, 1) as horas_parada
    from public.portal_checkins c
    left join public.portal_agenda a on a.id = c.agenda_id, dias
   where c.tipo = 'saida'
     and coalesce(c.teste, false) = false
     and c.em > now() - (dias.d || ' days')::interval
     and c.em < now() - interval '2 hours'
     and not exists (select 1 from public.app_vistorias v where v.agenda_id = c.agenda_id)
     and not exists (select 1 from public.rv_posicoes x join public.app_vistorias v on v.id = x.vistoria_id
                      where x.agenda_id = c.agenda_id)
   group by c.agenda_id
   order by desde
$f$;
revoke all on function public.rv_vistorias_sem_registro(integer) from public, anon;
grant execute on function public.rv_vistorias_sem_registro(integer) to authenticated;

comment on function public.rv_vistorias_sem_registro(integer) is
  'Painel: vistorias com fotos no servidor e sem registro, e agendamentos concluídos sem vistoria (21/12/2026).';

-- Só a equipe Renova lê o relatório (a função é security definer: sem esta trava, qualquer login veria tudo).
create or replace function public.rv_vistorias_sem_registro_painel(p_dias integer default 30)
returns jsonb language plpgsql stable security definer set search_path = '' as $f$
begin
  perform public.rv_exigir_gestor();
  return coalesce((select jsonb_agg(to_jsonb(r) order by r.desde) from public.rv_vistorias_sem_registro(p_dias) r), '[]'::jsonb);
end $f$;
revoke all on function public.rv_vistorias_sem_registro_painel(integer) from public, anon;
grant execute on function public.rv_vistorias_sem_registro_painel(integer) to authenticated;

-- 3) Agenda do alerta: de 30 em 30 minutos, como o das fotos sem vistoria. Não recria se já existir.
select cron.schedule('renova-alerta-checkin-sem-vistoria', '*/30 * * * *',
                     $$select public.rv_alerta_checkin_sem_vistoria()$$)
 where not exists (select 1 from cron.job where jobname = 'renova-alerta-checkin-sem-vistoria');

-- Conferência depois de aplicar (não muda nada):
--   select * from public.rv_vistorias_sem_registro(30);
--   select public.rv_alerta_checkin_sem_vistoria();   -- devolve quantos avisos novos criou
--   select jobname, schedule, active from cron.job where jobname like 'renova-alerta-%';
