-- Avisos de vistoria "gritando na tela de todos" (Tiago, 24/11/2026): Vistoria iniciada, Vistoria frustrada e
-- Vistoria liberada aparecem com pop-up e som para a equipe e para TODOS os usuários da imobiliária.
-- Destino novo "imobt:<imob>": avisos de vistoria para qualquer usuário da imobiliária (o "imob:" continua só para
-- administrador/financeiro, porque leva também cobrança e fechamento). "imobt:" nunca manda e-mail nem WhatsApp
-- (os gatilhos de e-mail/WhatsApp de portal_notificacoes só tratam "imob:" e "vist:").

create or replace function public.portal_meu_destino_ok(p text)
 returns boolean language sql stable security definer set search_path to 'public' as $function$
  select (p = 'equipe' and public.portal_gestor())
      or (p = 'crm' and public.portal_crm())
      or (p = 'g:' || public.portal_email() and public.portal_gestor())
      or (p = 'imob:' || coalesce(public.portal_minha_imob(), '-') and public.portal_imob_admin())
      or (p = 'imobt:' || coalesce(public.portal_minha_imob(), '-') and not public.portal_gestor())
      or (p = 'vist:' || public.portal_email())
$function$;

-- Vistoria iniciada: a primeira vez que a vistoria chega do app (o vistoriador começou no imóvel).
create or replace function public.rv_tg_vistoria_iniciada() returns trigger
language plpgsql security definer set search_path = '' as $$
declare a public.portal_agenda; v_imob text; v_quem text; v_txt text;
begin
  if new.agenda_id is null or new.agenda_id like 'treino-%' or coalesce(new.status, '') <> 'emAndamento' then return null; end if;
  select * into a from public.portal_agenda g where g.id = new.agenda_id;
  if a.id is null then return null; end if;
  v_imob := coalesce(nullif(a.imob_id, ''), public.rv_imob_por_nome(a.empresa));
  select coalesce(nullif(btrim(m.nome), ''), new.vistoriador_email) into v_quem from public.portal_membros m where lower(m.email) = lower(new.vistoriador_email);
  v_txt := concat_ws(' · ', nullif(a.codigo_rv, ''), initcap(lower(coalesce(a.tipo, ''))), coalesce(nullif(btrim(a.imovel), ''), new.endereco),
                     coalesce(v_quem, new.vistoriador_email), to_char(now() at time zone 'America/Sao_Paulo', 'HH24:MI'));
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref) values ('equipe', 'Vistoria iniciada', v_txt, 'vistorias', new.id::text);
  if v_imob is not null then
    insert into public.portal_notificacoes (para, titulo, texto, tab, ref) values ('imobt:' || v_imob, 'Vistoria iniciada', v_txt, 'vistorias', new.id::text);
  end if;
  return null;
exception when others then
  raise warning 'rv_tg_vistoria_iniciada: %', sqlerrm; return null; -- aviso nunca atrapalha o app
end $$;
drop trigger if exists rv_vistoria_iniciada on public.app_vistorias;
create trigger rv_vistoria_iniciada after insert on public.app_vistorias for each row execute function public.rv_tg_vistoria_iniciada();

-- Laudo liberado: também para todos os usuários da imobiliária (o portal junta com o "imob:" igual).
do $$ declare d text; antigo text := E'values (''imob:'' || p_imob, titulo, texto, ''vistorias'', p_vistoria::text);'; begin
  d := pg_get_functiondef('public.rv_avisar_evento(text,uuid,text)'::regprocedure);
  if position('imobt:' in d) > 0 then return; end if;
  if position(antigo in d) = 0 then raise exception 'trecho de rv_avisar_evento não encontrado'; end if;
  execute replace(d, antigo, antigo || E'\n    insert into public.portal_notificacoes (para, titulo, texto, tab, ref)\n    values (''imobt:'' || p_imob, titulo, texto, ''vistorias'', p_vistoria::text);');
end $$;

-- Vistoria frustrada: também para todos os usuários da imobiliária, na hora (o laudo de frustrada abre pelo agendamento).
do $$ declare d text; antigo text := E'          ''agenda'', v_id);\n  return jsonb_build_object(''ok'', true, ''id'', f.id'; begin
  d := pg_get_functiondef('public.rv_app_frustrada_registrar(text,text,text,timestamp with time zone,text,double precision,double precision)'::regprocedure);
  if position('imobt:' in d) > 0 then return; end if;
  if position(antigo in d) = 0 then raise exception 'trecho de rv_app_frustrada_registrar não encontrado'; end if;
  execute replace(d, antigo, E'          ''agenda'', v_id);\n'
    || E'  if v_imob is not null then\n'
    || E'    insert into public.portal_notificacoes (para, titulo, texto, tab, ref)\n'
    || E'    values (''imobt:'' || v_imob, ''Vistoria frustrada'', concat_ws('' · '', nullif(ag.codigo_rv, ''''), public.rv_frustrada_rotulo(f.motivo), ag.imovel,\n'
    || E'            to_char(coalesce(f.registrada_em, now()) at time zone ''America/Sao_Paulo'', ''DD/MM HH24:MI'')), ''frustrada'', v_id);\n'
    || E'  end if;\n'
    || E'  return jsonb_build_object(''ok'', true, ''id'', f.id');
end $$;
