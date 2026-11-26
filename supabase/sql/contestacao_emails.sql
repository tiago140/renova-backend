-- E-mails da contestação, em HTML, pelo Titan (Tiago, 25/11/2026 — arte aprovada).
--
--   contestação ENVIADA  → locatário: "Recebemos sua contestação" + guia "Cuide como se fosse seu!"
--                          proprietário: versão VIP ("atendimento exclusivo", canal direto com a Renova)
--   contestação ANALISADA→ locatário: "Sua contestação foi avaliada" + avaliação 0 a 10 (NPS)
--                          proprietário: versão VIP de concluída
--                          imobiliária: cópia ("Contestação analisada pela Renova", botão para a análise)
--
-- O banco só põe na fila (rv_emails). A função email-envio (Edge, {acao:"fila"}) monta o HTML, manda pela caixa
-- suporte@ (SMTP do Titan) e marca enviado/erro. O pg_cron chama a cada minuto só quando há pendente.
-- A nota do NPS chega pela página pública /avaliar.html do portal (rv_nps_registrar, com o token do e-mail).

create table if not exists public.rv_emails (
  id bigint generated always as identity primary key,
  tipo text not null,                 -- contest_recebida_loc | contest_recebida_prop | contest_avaliada_loc | contest_avaliada_prop | contest_avaliada_imob
  contestacao_id uuid,
  para text not null,
  setor text not null default 'suporte' check (setor in ('suporte', 'financeiro', 'comercial')),
  status text not null default 'pendente' check (status in ('pendente', 'enviando', 'enviado', 'erro')),
  tentativas integer not null default 0,
  erro text,
  criado_em timestamptz not null default now(),
  enviado_em timestamptz,
  unique (tipo, contestacao_id, para)
);
create index if not exists rv_emails_pendentes_idx on public.rv_emails (id) where status in ('pendente', 'erro');
alter table public.rv_emails enable row level security;
revoke all on public.rv_emails from anon, authenticated;

create table if not exists public.rv_nps (
  id bigint generated always as identity primary key,
  token text not null unique default encode(extensions.gen_random_bytes(16), 'hex'),
  origem text not null default 'contestacao',
  contestacao_id uuid,
  vistoria_id uuid,
  imob_id text,
  papel text,
  nota integer check (nota between 0 and 10),
  comentario text check (comentario is null or char_length(comentario) <= 1000),
  criado_em timestamptz not null default now(),
  respondido_em timestamptz,
  unique (origem, contestacao_id)
);
alter table public.rv_nps enable row level security;
revoke all on public.rv_nps from anon, authenticated;

-- Põe os e-mails da contestação na fila. Chamada pelo gatilho que já avisa a equipe (rv_contestacao_avisar).
create or replace function public.rv_contestacao_emails_enfileirar(p_contestacao uuid, p_evento text)
returns void language plpgsql security definer set search_path to '' as $$
declare
  c public.rv_contestacoes;
  v_email text;
  v_imob text;
  v_prop boolean;
begin
  select x.* into c from public.rv_contestacoes x where x.id = p_contestacao;
  if c.id is null then return; end if;
  select nullif(lower(btrim(i.email)), '') into v_email from public.rv_contestacao_identidade i where i.contestacao_id = c.id;
  v_prop := c.papel = 'locador';
  select r.imob_id into v_imob from public.rv_revisoes r where r.vistoria_id = c.vistoria_id;
  if p_evento = 'contestacao_enviada' then
    if v_email is not null and v_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
      insert into public.rv_emails (tipo, contestacao_id, para)
      values (case when v_prop then 'contest_recebida_prop' else 'contest_recebida_loc' end, c.id, v_email)
      on conflict (tipo, contestacao_id, para) do nothing;
    end if;
  else
    if v_email is not null and v_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
      insert into public.rv_emails (tipo, contestacao_id, para)
      values (case when v_prop then 'contest_avaliada_prop' else 'contest_avaliada_loc' end, c.id, v_email)
      on conflict (tipo, contestacao_id, para) do nothing;
      if not v_prop then
        insert into public.rv_nps (origem, contestacao_id, vistoria_id, imob_id, papel)
        values ('contestacao', c.id, c.vistoria_id, v_imob, c.papel)
        on conflict (origem, contestacao_id) do nothing;
      end if;
    end if;
    -- Cópia para a imobiliária (os e-mails de aviso dela: ADM e financeiro, portal_emails_de).
    if v_imob is not null then
      insert into public.rv_emails (tipo, contestacao_id, para)
      select 'contest_avaliada_imob', c.id, lower(btrim(e))
        from public.portal_emails_de('imob:' || v_imob) e
       where btrim(coalesce(e, '')) ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
      on conflict (tipo, contestacao_id, para) do nothing;
    end if;
  end if;
end $$;

-- Gatilho que já existia: agora também enfileira os e-mails em HTML.
create or replace function public.rv_contestacao_avisos_tg()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
  begin
    if new.enviada_em is not null and old.enviada_em is distinct from new.enviada_em then
      perform public.rv_contestacao_avisar(new.id, 'contestacao_enviada');
      perform public.rv_contestacao_emails_enfileirar(new.id, 'contestacao_enviada');
    elsif new.situacao = 'respondida' and old.situacao is distinct from 'respondida' then
      perform public.rv_contestacao_avisar(new.id, 'contestacao_respondida');
      perform public.rv_contestacao_emails_enfileirar(new.id, 'contestacao_respondida');
    end if;
  exception when others then
    raise warning 'rv_contestacao_avisos_tg: %', sqlerrm;
  end;
  return null;
end $$;

-- Dados para montar cada e-mail (só a função email-envio, com a chave de serviço).
create or replace function public.rv_emails_pegar(p_limite integer default 20)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v jsonb;
begin
  with ps as (
    select e.id from public.rv_emails e
     where e.status = 'pendente' or (e.status = 'erro' and e.tentativas < 3 and e.criado_em > now() - interval '2 days')
        or (e.status = 'enviando' and e.criado_em < now() - interval '15 minutes' and e.tentativas < 3)
     order by e.id limit least(greatest(coalesce(p_limite, 20), 1), 50) for update skip locked),
  up as (update public.rv_emails e set status = 'enviando', tentativas = e.tentativas + 1 from ps where e.id = ps.id returning e.*)
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', up.id, 'tipo', up.tipo, 'para', up.para, 'setor', up.setor,
           'nome', coalesce(nullif(btrim(i.nome), ''), nullif(btrim(c.nome), '')),
           'papel', c.papel, 'enviada_em', c.enviada_em,
           'codigo', coalesce(r.codigo_rv, v.snapshot -> 'vistoria' ->> 'codigo_rv'),
           'tipo_vistoria', coalesce(v.tipo, ''), 'endereco', coalesce(v.endereco, ''),
           'imob_nome', im.nome, 'imob_whats', im.whatsapp_avisos, 'imob_email', im.email_fin,
           'itens', (select count(*) from public.rv_apontamentos a where a.contestacao_id = c.id and a.substituido_em is null),
           'mantidos', (select count(*) from public.rv_apontamentos a where a.contestacao_id = c.id and a.substituido_em is null and a.resposta_situacao in ('mantido', 'improcedente', 'negado')),
           'corrigidos', (select count(*) from public.rv_apontamentos a where a.contestacao_id = c.id and a.substituido_em is null and a.resposta_situacao in ('corrigido', 'procedente', 'aceito', 'alterado')),
           'nps_token', (select n.token from public.rv_nps n where n.origem = 'contestacao' and n.contestacao_id = c.id),
           'vistoria_id', c.vistoria_id) order by up.id), '[]'::jsonb)
    into v
    from up
    left join public.rv_contestacoes c on c.id = up.contestacao_id
    left join public.rv_contestacao_identidade i on i.contestacao_id = c.id
    left join public.app_vistorias v on v.id = c.vistoria_id
    left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
    left join public.portal_imobiliarias im on im.id = r.imob_id;
  return v;
end $$;

create or replace function public.rv_emails_feito(p_id bigint, p_ok boolean, p_erro text default null)
returns void language sql security definer set search_path to '' as $$
  update public.rv_emails set status = case when p_ok then 'enviado' else 'erro' end,
         enviado_em = case when p_ok then now() end, erro = case when p_ok then null else left(p_erro, 500) end
   where id = p_id
$$;

-- pg_cron (a cada minuto): chama a email-envio só quando há e-mail esperando.
create or replace function public.rv_emails_disparar()
returns void language plpgsql security definer set search_path to '' as $$
declare s text; a text;
begin
  if not exists (select 1 from public.rv_emails e
                  where e.status = 'pendente' or (e.status = 'erro' and e.tentativas < 3 and e.criado_em > now() - interval '2 days')) then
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

-- Página pública de avaliação (portal /avaliar.html): grava a nota (e o comentário, se vier) pelo token do e-mail.
create or replace function public.rv_nps_registrar(p_token text, p_nota integer, p_comentario text default null)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare n public.rv_nps;
begin
  if p_nota is null or p_nota < 0 or p_nota > 10 then raise exception 'Nota inválida.' using errcode = '22023'; end if;
  update public.rv_nps x set nota = p_nota,
         comentario = coalesce(nullif(left(btrim(coalesce(p_comentario, '')), 1000), ''), x.comentario),
         respondido_em = now()
   where x.token = p_token
  returning x.* into n;
  if n.id is null then raise exception 'Link de avaliação inválido.' using errcode = 'P0002'; end if;
  return jsonb_build_object('ok', true, 'nota', n.nota);
end $$;

-- Resumo para o portal (equipe): nota média e NPS das contestações.
create or replace function public.rv_nps_resumo(p_dias integer default 90)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
  perform public.rv_exigir_gestor();
  return (select jsonb_build_object(
            'enviados', count(*), 'respostas', count(nota),
            'media', round(avg(nota)::numeric, 1),
            'nps', case when count(nota) > 0 then round(100.0 * (count(*) filter (where nota >= 9) - count(*) filter (where nota <= 6)) / count(nota)) end)
            from public.rv_nps where criado_em > now() - make_interval(days => coalesce(p_dias, 90)));
end $$;

revoke all on function public.rv_contestacao_emails_enfileirar(uuid, text) from public, anon, authenticated;
revoke all on function public.rv_emails_pegar(integer) from public, anon, authenticated;
revoke all on function public.rv_emails_feito(bigint, boolean, text) from public, anon, authenticated;
revoke all on function public.rv_emails_disparar() from public, anon, authenticated;
revoke all on function public.rv_nps_registrar(text, integer, text) from public;
grant execute on function public.rv_nps_registrar(text, integer, text) to anon, authenticated;
revoke all on function public.rv_nps_resumo(integer) from public, anon;
grant execute on function public.rv_nps_resumo(integer) to authenticated;

select cron.schedule('renova-emails', '* * * * *', 'select public.rv_emails_disparar()')
 where not exists (select 1 from cron.job where jobname = 'renova-emails');
