-- E-mails do portal pelo Titan, separados por setor e por responsável (Tiago, 25/11/2026).
--
-- Quem recebe (cadastro da imobiliária, portal_imobiliarias.extra):
--   avisos_fin  → "Responsável financeiro": só financeiro (fechamento, aprovação, boleto/Pix, vencimento, pagamento).
--                 Vazio: o e-mail do financeiro do cadastro (email_fin). Mais os usuários do portal com papel financeiro.
--   avisos_op   → "Responsável operacional": laudo liberado, contestação, rescisão, feedback, orientações.
--                 Vazio: o contato operacional do cadastro de cliente. Mais os usuários com papel operacional.
--                 Sem ninguém: os ADMs do portal (nenhum aviso fica sem destino).
--   todos       → avisos gerais que a Renova disparar: financeiro + operacional + todos os usuários do portal.
-- Cada campo aceita vários e-mails, separados por vírgula, ponto e vírgula ou espaço.
--
-- Quem envia: financeiro@ para o que é de dinheiro (setor 'financeiro'), suporte@ para o resto. O robô antigo
-- (portal_emails_pegar, Gmail) nunca entregou nada e sai de cena: a função email-envio manda pelo Titan.
-- Os e-mails antigos que falharam NÃO são reenviados (só saem os criados daqui em diante).

alter table public.portal_emails add column if not exists setor text not null default 'suporte';

-- Lista de e-mails escrita no cadastro → e-mails válidos, minúsculos, sem repetição.
create or replace function public.rv_lista_emails(p text)
returns setof text language sql immutable set search_path to '' as $$
  select distinct lower(btrim(x)) from regexp_split_to_table(coalesce(p, ''), '[,;\s]+') x
   where btrim(x) ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
     and lower(btrim(x)) !~ '\.local$' and lower(btrim(x)) !~ '@(pendente|exemplo|example)\.'
$$;

-- Destinatários de uma imobiliária por grupo: 'financeiro' | 'operacional' | 'todos'.
create or replace function public.rv_imob_emails(p_imob text, p_grupo text)
returns setof text language plpgsql stable security definer set search_path to '' as $$
declare
  im public.portal_imobiliarias;
  v_fin text[];
  v_op text[];
  v_usuarios text[];
begin
  select x.* into im from public.portal_imobiliarias x where x.id = p_imob;
  if im.id is null then return; end if;
  select coalesce(array_agg(distinct lower(u.email)), '{}') into v_usuarios
    from public.portal_imob_acessos a join auth.users u on u.id = a.user_id
   where a.imob_id = p_imob and u.email is not null and lower(u.email) !~ '\.local$' and lower(u.email) !~ '@(pendente|exemplo|example)\.';
  select coalesce(array_agg(e), '{}') into v_fin from (
    select e from public.rv_lista_emails(coalesce(nullif(btrim(im.extra ->> 'avisos_fin'), ''), im.email_fin)) e
    union
    select lower(u.email) from public.portal_imob_acessos a join auth.users u on u.id = a.user_id
     where a.imob_id = p_imob and a.papel = 'financeiro' and u.email is not null) q;
  select coalesce(array_agg(e), '{}') into v_op from (
    select e from public.rv_lista_emails(coalesce(nullif(btrim(im.extra ->> 'avisos_op'), ''),
                                                 im.extra #>> '{cadastro_link,operacional,email}')) e
    union
    select lower(u.email) from public.portal_imob_acessos a join auth.users u on u.id = a.user_id
     where a.imob_id = p_imob and a.papel = 'operacional' and u.email is not null) q;
  -- sem ninguém no grupo: os ADMs do portal (e, no financeiro, o que houver)
  if coalesce(array_length(v_fin, 1), 0) = 0 then
    select coalesce(array_agg(distinct lower(u.email)), '{}') into v_fin
      from public.portal_imob_acessos a join auth.users u on u.id = a.user_id
     where a.imob_id = p_imob and coalesce(a.papel, 'admin') = 'admin' and u.email is not null;
  end if;
  if coalesce(array_length(v_op, 1), 0) = 0 then
    select coalesce(array_agg(distinct lower(u.email)), '{}') into v_op
      from public.portal_imob_acessos a join auth.users u on u.id = a.user_id
     where a.imob_id = p_imob and coalesce(a.papel, 'admin') = 'admin' and u.email is not null;
  end if;
  return query
    select distinct e from unnest(case p_grupo
                                    when 'financeiro' then v_fin
                                    when 'operacional' then v_op
                                    else v_fin || v_op || v_usuarios end) e
     where e ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' and e !~ '\.local$' and e !~ '@(pendente|exemplo|example)\.';
end $$;

-- Aviso é de dinheiro? (vai para o responsável financeiro e sai por financeiro@)
create or replace function public.rv_aviso_financeiro(p_tab text, p_titulo text)
returns boolean language sql immutable set search_path to '' as $$
  select coalesce(p_tab, '') in ('financeiro', 'cobrancas', 'fechamentos', 'vfin')
      or coalesce(p_titulo, '') ~* '(fechamento|cobran|boleto|pagamento|repasse|demonstrativo|nota fiscal)'
$$;

-- Aviso do portal (portal_notificacoes) → e-mail: agora por grupo e com o setor de quem envia.
create or replace function public.portal_tg_notif_email()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare c portal_avisos_cfg; e text; v_fin boolean;
begin
  select * into c from portal_avisos_cfg where id = 1;
  if c is null or not c.ativo then return new; end if;
  if new.para like 'imob:%' and not c.emails_imob then return new; end if;
  if new.para like 'vist:%' and not c.emails_vist then return new; end if;
  if new.para not like 'imob:%' and new.para not like 'vist:%' then return new; end if;
  v_fin := public.rv_aviso_financeiro(new.tab, new.titulo);
  if new.para like 'imob:%' then
    for e in select * from public.rv_imob_emails(substr(new.para, 6), case when v_fin then 'financeiro' else 'operacional' end) loop
      insert into portal_emails (para, assunto, texto, tab, ref, origem, setor)
      values (e, new.titulo, new.texto, new.tab, new.ref, new.para, case when v_fin then 'financeiro' else 'suporte' end);
    end loop;
  else
    for e in select * from portal_emails_de(new.para) loop
      insert into portal_emails (para, assunto, texto, tab, ref, origem, setor)
      values (e, new.titulo, new.texto, new.tab, new.ref, new.para, case when v_fin then 'financeiro' else 'suporte' end);
    end loop;
  end if;
  return new;
end $$;

-- Robô antigo (Gmail, nunca entregou): não pega mais nada. Os lembretes passam para rv_emails_disparar.
create or replace function public.portal_emails_pegar(p_token text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
begin
  if p_token is null or not exists (select 1 from portal_integracao where token = p_token) then raise exception 'token inválido'; end if;
  return jsonb_build_object('cfg', '{}'::jsonb, 'emails', '[]'::jsonb);
end $$;

-- Fila do portal → função email-envio (só os criados a partir de agora).
create or replace function public.rv_portal_emails_pegar(p_limite integer default 30)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v jsonb; v_desde timestamptz;
begin
  select (a.valor #>> '{}')::timestamptz into v_desde from public.rv_ajustes a where a.chave = 'emails_titan_desde';
  if v_desde is null then return '[]'::jsonb; end if;
  with ps as (
    select e.id from public.portal_emails e
     where e.criado_em >= v_desde
       and (e.status = 'pendente' or (e.status = 'erro' and e.tentativas < 3 and e.criado_em > now() - interval '2 days')
            or (e.status = 'enviando' and e.criado_em < now() - interval '15 minutes' and e.tentativas < 3))
     order by e.id limit least(greatest(coalesce(p_limite, 30), 1), 60) for update skip locked),
  up as (update public.portal_emails e set status = 'enviando', tentativas = e.tentativas + 1 from ps where e.id = ps.id returning e.*)
  select coalesce(jsonb_agg(jsonb_build_object('id', up.id, 'para', up.para, 'assunto', up.assunto, 'texto', up.texto,
                                               'tab', up.tab, 'ref', up.ref, 'origem', up.origem, 'setor', up.setor,
                                               'imob_nome', (select i.nome from public.portal_imobiliarias i
                                                              where up.origem like 'imob:%' and i.id = substr(up.origem, 6)))
                            order by up.id), '[]'::jsonb) into v from up;
  return v;
end $$;

create or replace function public.rv_portal_emails_feito(p_id bigint, p_ok boolean, p_erro text default null)
returns void language sql security definer set search_path to '' as $$
  update public.portal_emails set status = case when p_ok then 'ok' else 'erro' end,
         enviado_em = case when p_ok then now() end, erro = case when p_ok then null else left(p_erro, 500) end
   where id = p_id
$$;

-- Aviso geral da Renova para as imobiliárias (grupo "todos"), pela caixa suporte@. Só a equipe Renova.
create or replace function public.rv_aviso_imobs_enviar(p_assunto text, p_texto text, p_imobs text[] default null)
returns integer language plpgsql security definer set search_path to '' as $$
declare n integer := 0; im record; e text;
begin
  perform public.rv_exigir_gestor();
  if nullif(btrim(coalesce(p_assunto, '')), '') is null or nullif(btrim(coalesce(p_texto, '')), '') is null then
    raise exception 'Escreva o assunto e a mensagem.' using errcode = '22023';
  end if;
  for im in select i.id from public.portal_imobiliarias i where p_imobs is null or i.id = any (p_imobs) loop
    for e in select * from public.rv_imob_emails(im.id, 'todos') loop
      insert into public.portal_emails (para, assunto, texto, tab, ref, origem, setor)
      values (e, left(btrim(p_assunto), 150), left(btrim(p_texto), 4000), null, null, 'aviso:' || im.id, 'suporte');
      n := n + 1;
    end loop;
  end loop;
  return n;
end $$;

-- pg_cron a cada minuto: lembretes do dia (antes eram puxados pelo robô antigo) e envio quando há fila.
create or replace function public.rv_emails_disparar()
returns void language plpgsql security definer set search_path to '' as $$
declare s text; a text; v_desde timestamptz;
begin
  begin
    perform public.portal_lembretes();
  exception when others then
    raise warning 'rv_emails_disparar (lembretes): %', sqlerrm;
  end;
  select (x.valor #>> '{}')::timestamptz into v_desde from public.rv_ajustes x where x.chave = 'emails_titan_desde';
  if not exists (select 1 from public.rv_emails e
                  where e.status = 'pendente' or (e.status = 'erro' and e.tentativas < 3 and e.criado_em > now() - interval '2 days'))
     and not (v_desde is not null and exists (select 1 from public.portal_emails e
                  where e.criado_em >= v_desde and (e.status = 'pendente'
                        or (e.status = 'erro' and e.tentativas < 3 and e.criado_em > now() - interval '2 days')))) then
    return;
  end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_ia_segredo';
  if s is null then return; end if;
  select decrypted_secret into a from vault.decrypted_secrets where name = 'rv_anon_jwt';
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/email-envio',
    body := jsonb_build_object('acao', 'fila'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-ia-segredo', s)
               || case when nullif(btrim(a), '') is not null
                       then jsonb_build_object('Authorization', 'Bearer ' || btrim(a), 'apikey', btrim(a)) else '{}'::jsonb end,
    timeout_milliseconds := 120000);
end $$;

revoke all on function public.rv_lista_emails(text) from public, anon, authenticated;
revoke all on function public.rv_imob_emails(text, text) from public, anon, authenticated;
revoke all on function public.rv_aviso_financeiro(text, text) from public, anon, authenticated;
revoke all on function public.rv_portal_emails_pegar(integer) from public, anon, authenticated;
revoke all on function public.rv_portal_emails_feito(bigint, boolean, text) from public, anon, authenticated;
revoke all on function public.rv_aviso_imobs_enviar(text, text, text[]) from public, anon;
grant execute on function public.rv_aviso_imobs_enviar(text, text, text[]) to authenticated;

-- Começa a valer agora: o que já estava na fila (os 583 que falharam) não é reenviado.
insert into public.rv_ajustes (chave, valor, atualizado_por) values ('emails_titan_desde', to_jsonb(now()::text), 'sistema')
on conflict (chave) do nothing;
