-- 25/11/2026 (Tiago)
-- 1) Código do contrato: é o código que a IMOBILIÁRIA cadastra. No laudo ele vai no cartão ("Código do contrato"); o
--    código da Renova (REVIST) fica no título e no rodapé. A própria imobiliária agora cadastra e corrige o código nos
--    agendamentos dela (antes só a equipe Renova conseguia; no agendamento feito pela imobiliária o código dava erro).
-- 2) Contestação "gritando na tela" (sino + pop-up com som) para a equipe e para todos os usuários da imobiliária:
--    iniciada pelo locatário (identificou-se no link), concluída (enviada) e analisada pela Renova (tudo respondido).
-- 3) Correção: "Correção concluída · aguardando liberação" também vira pop-up para a equipe.

-- ---------------------------------------------------------------------------------------------------------------
-- 1) Código do contrato pela imobiliária
-- ---------------------------------------------------------------------------------------------------------------
create or replace function public.rv_definir_codigo_cliente(p_agenda text, p_codigo text)
 returns text
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_cod text := nullif(upper(btrim(coalesce(p_codigo, ''))), ''); v_imovel uuid; v record;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    -- imobiliária: só nos agendamentos dela
    if not exists (select 1 from public.portal_agenda a
                    where a.id = p_agenda
                      and exists (select 1 from public.rv_minhas_imobs() m(id) where public.rv_agenda_da_imob(m.id, a.imob_id, a.empresa))) then
      raise exception 'Sem permissão para mudar o código deste agendamento.' using errcode = '42501';
    end if;
  end if;
  if v_cod is not null and char_length(v_cod) > 30 then raise exception 'Código do contrato com no máximo 30 caracteres.' using errcode = '22023'; end if;
  update public.portal_agenda set codigo_cliente = v_cod, atualizado = now() where id = p_agenda returning imovel_id into v_imovel;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if v_cod is not null and v_imovel is not null then
    update public.rv_imoveis set codigo_imobiliaria = v_cod, atualizado_em = now()
     where id = v_imovel and nullif(btrim(codigo_imobiliaria), '') is null;
  end if;
  for v in select x.id from public.app_vistorias x where x.agenda_id = p_agenda loop
    perform public.rv_laudo_pedir(v.id);
  end loop;
  return public.rv_codigo_cliente_agenda(p_agenda);
end $function$;

-- ---------------------------------------------------------------------------------------------------------------
-- 2) Contestação: avisos na tela
-- ---------------------------------------------------------------------------------------------------------------
-- 2a) concluída (enviada) também para todos da imobiliária ("imobt:") e ANALISADA para a equipe e a imobiliária
do $$ declare d text; i int; j int; fim text := 'where p_evento = ''contestacao_enviada'';'; novo text; begin
  d := pg_get_functiondef('public.rv_contestacao_avisar(uuid,text)'::regprocedure);
  if position('imobt:' in d) > 0 then return; end if;
  i := position('insert into public.portal_notificacoes' in d);
  j := position(fim in d);
  if i = 0 or j < i then raise exception 'trecho de rv_contestacao_avisar não encontrado'; end if;
  novo := $n$insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  select x.d, x.t,
         left(cod || ' · ' || ender || ' · ' || (case c.papel when 'locador' then 'Proprietário' else 'Locatário' end) || ': '
              || coalesce(nullif(c.nome, ''), 'sem nome'), 300), 'vistorias', c.vistoria_id::text
    from (select unnest(array['equipe'] || case when imob is not null then array['imob:' || imob, 'imobt:' || imob] else array[]::text[] end) as d,
                 'Contestação recebida'::text as t
           where p_evento = 'contestacao_enviada'
          union all
          select unnest(array['equipe'] || case when imob is not null then array['imobt:' || imob] else array[]::text[] end),
                 'Contestação analisada'
           where p_evento <> 'contestacao_enviada') x;$n$;
  execute substr(d, 1, i - 1) || novo || substr(d, j + length(fim));
end $$;

-- 2b) iniciada: a pessoa se identificou no link de contestação (nome, CPF e e-mail) e começou a apontar
create or replace function public.rv_tg_contestacao_iniciada() returns trigger
language plpgsql security definer set search_path = '' as $$
declare c record; cod text; ender text; imob text; txt text;
begin
  select x.* into c from public.rv_contestacoes x where x.id = new.contestacao_id;
  if c.id is null or c.enviada_em is not null then return null; end if;
  select coalesce(r.codigo_rv, ''), coalesce(v.endereco, ''), r.imob_id into cod, ender, imob
    from (select 1) s
    left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
    left join public.app_vistorias v on v.id = c.vistoria_id;
  txt := left(concat_ws(' · ', nullif(cod, ''), nullif(ender, ''),
              (case c.papel when 'locador' then 'Proprietário' else 'Locatário' end) || ': ' || coalesce(nullif(btrim(new.nome), ''), 'sem nome')), 300);
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  select d, 'Contestação iniciada', txt, 'vistorias', c.vistoria_id::text
    from unnest(array['equipe'] || case when imob is not null then array['imobt:' || imob] else array[]::text[] end) d;
  return null;
exception when others then
  raise warning 'rv_tg_contestacao_iniciada: %', sqlerrm; return null; -- aviso nunca atrapalha a contestação
end $$;
drop trigger if exists rv_contestacao_iniciada on public.rv_contestacao_identidade;
create trigger rv_contestacao_iniciada after insert on public.rv_contestacao_identidade
  for each row execute function public.rv_tg_contestacao_iniciada();

-- ---------------------------------------------------------------------------------------------------------------
-- 3) Correção concluída: avisa a equipe que a vistoria está aguardando liberação
-- ---------------------------------------------------------------------------------------------------------------
create or replace function public.rv_tg_correcao_concluida() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v record; quem text;
begin
  if new.correcao_ok_em is null or old.correcao_ok_em is not null
     or new.situacao in ('liberada', 'encerrada', 'em_contestacao') then return null; end if;
  select x.endereco, x.agenda_id into v from public.app_vistorias x where x.id = new.vistoria_id;
  if coalesce(v.agenda_id, '') like 'treino-%' then return null; end if;
  select coalesce(nullif(btrim(g.nome), ''), new.correcao_ok_por) into quem from public.gestores g where lower(g.email) = lower(new.correcao_ok_por);
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', 'Correção concluída',
          left(concat_ws(' · ', nullif(new.codigo_rv, ''), nullif(v.endereco, ''), 'corrigida por ' || coalesce(quem, new.correcao_ok_por, 'equipe')), 300),
          'vistorias', new.vistoria_id::text);
  return null;
exception when others then
  raise warning 'rv_tg_correcao_concluida: %', sqlerrm; return null;
end $$;
drop trigger if exists rv_correcao_concluida_aviso on public.rv_revisoes;
create trigger rv_correcao_concluida_aviso after update of correcao_ok_em on public.rv_revisoes
  for each row execute function public.rv_tg_correcao_concluida();

-- 01/12/2026 (Tiago): a SUGESTÃO DE REPAROS voltou ao automático (estava fora desde 30/11). No banco:
-- rv_personalizacao_padrao() -> 'mostrar_sugestao_reparos' true; rv_personalizacao() -> coalesce(..., true);
-- coluna rv_personalizacao.mostrar_sugestao_reparos com default true; a única linha existente passou a true.
-- A imobiliária continua podendo tirar a seção na Personalização do laudo, e a equipe em Opções na hora de imprimir.

-- 01/12/2026, mais tarde (Tiago): a SUGESTÃO DE REPAROS é OPCIONAL. O padrão voltou a false no banco (função padrão,
-- coalesce de rv_personalizacao, default da coluna e a linha existente). Quem está logado marca "Sugestão de reparos"
-- em Opções na hora de imprimir, ou a imobiliária deixa ligada na Personalização. A avaliação do vistoriador pela
-- equipe, na liberação, também virou opcional (só grava se a pessoa marcar).
