-- Juntar dois cadastros do mesmo vistoriador num único login (Tiago, 23/11/2026: "Junte tudo que tiver Carlos Miguel e
-- Miguel ... num único login"). O cadastro ANTIGO (das planilhas, e-mail @pendente.local) passa tudo para o NOVO (e-mail
-- real, do cadastro pelo link): repasses, fechamentos do mês, envios, sugestões da agenda, avisos, nomes das planilhas
-- (apelidos), regiões e extras. O cadastro antigo some da equipe e o login antigo fica bloqueado (não é apagado).
-- Cópia de tudo o que muda em rv_backup.membros_juntados.
create schema if not exists rv_backup;
create table if not exists rv_backup.membros_juntados (
  em timestamptz not null default now(), por text, velho text not null, novo text not null, membro_velho jsonb, membro_novo jsonb, contagens jsonb
);

create or replace function public.rv_juntar_vistoriador(p_velho text, p_novo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_velho text := lower(btrim(p_velho)); v_novo text := lower(btrim(p_novo));
  mv public.portal_membros; mn public.portal_membros;
  c jsonb := '{}'::jsonb; n int; uid_v uuid; uid_n uuid;
begin
  if coalesce(auth.role(), '') <> 'service_role' and not coalesce(public.rv_cad_eh_master(), false) then
    raise exception 'sem_permissao';
  end if;
  if v_velho = v_novo then raise exception 'São o mesmo cadastro.'; end if;
  select * into mv from public.portal_membros where lower(email) = v_velho for update;
  select * into mn from public.portal_membros where lower(email) = v_novo for update;
  if mv.email is null or mn.email is null then raise exception 'Cadastro não encontrado.'; end if;

  insert into rv_backup.membros_juntados (por, velho, novo, membro_velho, membro_novo)
  values (lower(coalesce(auth.jwt() ->> 'email', 'sistema')), v_velho, v_novo, to_jsonb(mv), to_jsonb(mn));

  update public.portal_membros set
    nome = coalesce(nullif(btrim(mv.nome), ''), mn.nome),
    apelidos = (select coalesce(array_agg(distinct a), '{}') from unnest(coalesce(mv.apelidos, '{}') || coalesce(mn.apelidos, '{}')
                 || array[upper(mn.nome), upper(mv.nome)]) a where coalesce(btrim(a), '') <> ''),
    regiao = coalesce(mn.regiao, mv.regiao),
    regioes_extra = (select coalesce(array_agg(distinct r), '{}') from unnest(coalesce(mv.regioes_extra, '{}') || coalesce(mn.regioes_extra, '{}')) r
                      where r is distinct from coalesce(mn.regiao, mv.regiao)),
    extras = coalesce(mv.extras, '{}') || coalesce(mn.extras, '{}'),
    criado_em = least(mv.criado_em, mn.criado_em), ativo = true
  where email = mn.email;

  update public.portal_repasse set membro_email = mn.email where lower(membro_email) = v_velho; get diagnostics n = row_count; c := c || jsonb_build_object('repasse', n);
  update public.portal_repasses_mes x set membro_email = mn.email where lower(x.membro_email) = v_velho
     and not exists (select 1 from public.portal_repasses_mes y where y.membro_email = mn.email and y.mes = x.mes);
  get diagnostics n = row_count; c := c || jsonb_build_object('repasses_mes', n);
  if exists (select 1 from public.portal_repasses_mes where lower(membro_email) = v_velho) then
    raise exception 'Os dois cadastros têm fechamento no mesmo mês. Junte esses meses à mão antes.';
  end if;
  update public.portal_envios set membro_email = mn.email, chave = replace(chave, ':' || v_velho || ':', ':' || mn.email || ':')
   where lower(membro_email) = v_velho; get diagnostics n = row_count; c := c || jsonb_build_object('envios', n);
  update public.rv_agenda_atribuicoes set sugerido_email = mn.email where lower(sugerido_email) = v_velho;
  get diagnostics n = row_count; c := c || jsonb_build_object('agenda_sugerido', n);
  update public.rv_agenda_atribuicoes set candidatos = replace(candidatos::text, '"' || v_velho || '"', '"' || mn.email || '"')::jsonb
   where candidatos::text like '%"' || v_velho || '"%'; get diagnostics n = row_count; c := c || jsonb_build_object('agenda_candidatos', n);
  update public.portal_notificacoes set para = 'vist:' || mn.email where para = 'vist:' || v_velho;
  get diagnostics n = row_count; c := c || jsonb_build_object('avisos', n);
  update public.rv_ia_uso_usuario x set email = mn.email where lower(x.email) = v_velho
     and not exists (select 1 from public.rv_ia_uso_usuario y where y.email = mn.email and y.dia = x.dia);
  update public.app_vistorias set vistoriador_email = mn.email where lower(vistoriador_email) = v_velho;
  get diagnostics n = row_count; c := c || jsonb_build_object('vistorias_app', n);

  select id into uid_v from auth.users where lower(email) = v_velho;
  select id into uid_n from auth.users where lower(email) = v_novo;
  if uid_v is not null and uid_n is not null then
    update public.uni_docs set owner = uid_n where owner = uid_v;
  end if;
  -- login antigo: bloqueado (não apagado), para ficar um único login
  if uid_v is not null then
    update auth.users set banned_until = '2999-12-31 00:00:00+00'::timestamptz where id = uid_v; -- data fixa: 'infinity' quebra a leitura dos logins (GoTrue)
    c := c || jsonb_build_object('login_antigo', 'bloqueado');
  end if;

  delete from public.portal_membros_dados where lower(email) = v_velho
     and exists (select 1 from public.portal_membros_dados d where lower(d.email) = v_novo);
  update public.portal_membros_dados set email = mn.email where lower(email) = v_velho;
  delete from public.portal_membros where email = mv.email;

  update rv_backup.membros_juntados set contagens = c where velho = v_velho and novo = v_novo and contagens is null;
  return jsonb_build_object('ok', true, 'nome', coalesce(nullif(btrim(mv.nome), ''), mn.nome), 'email', mn.email) || c;
end $$;
revoke all on function public.rv_juntar_vistoriador(text, text) from public, anon;
grant execute on function public.rv_juntar_vistoriador(text, text) to authenticated;

-- 24/11/2026: a junção também leva a agenda e as demais ligações pelo e-mail (aplicado como migration
-- juntar_vistoriador_agenda, que insere este bloco antes de "select id into uid_v ..."):
--   portal_agenda.vist_email, rv_agenda_atribuicoes.vist_email, rv_equipe_vistoria.lider_email, portal_checkins,
--   portal_garantias, portal_releitura, fin_nfs, app_fotos, rv_avaliacoes_vistoriador, app_vistorias_partes, portal_rescisoes.
