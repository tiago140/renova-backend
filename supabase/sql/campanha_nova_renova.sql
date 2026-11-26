-- Campanha "A nova Renova": 3 e-mails às 9h (Brasília) de 30/11, 01/12 e 02/12/2026, pela suporte@, para o grupo
-- "todos" de cada imobiliária. O cron só põe na fila (portal_emails, origem "campanha:<dia>:<imob>"); quem monta e
-- manda é a função email-envio (montarCampanha).
create table if not exists public.rv_campanhas (
  id bigint generated always as identity primary key,
  dia text not null,
  assunto text not null,
  quando timestamptz not null,
  enfileirada_em timestamptz,
  qtd integer
);
alter table public.rv_campanhas enable row level security;
revoke all on public.rv_campanhas from public, anon, authenticated;

insert into public.rv_campanhas (dia, assunto, quando)
select * from (values
  ('1', 'Algo novo está chegando…', timestamptz '2026-11-30 09:00 America/Sao_Paulo'),
  ('2', 'Falta pouco.',             timestamptz '2026-12-01 09:00 America/Sao_Paulo'),
  ('3', 'Chegou a nova Renova.',    timestamptz '2026-12-02 09:00 America/Sao_Paulo')) v(dia, assunto, quando)
where not exists (select 1 from public.rv_campanhas);

create or replace function public.rv_campanhas_disparar()
returns void language plpgsql security definer set search_path to '' as $$
declare c record; n integer;
begin
  for c in select * from public.rv_campanhas where enfileirada_em is null and quando <= now()
                                               and quando > now() - interval '6 hours' for update skip locked loop
    -- Um e-mail por endereço, mesmo que ele esteja em mais de uma imobiliária.
    insert into public.portal_emails (para, assunto, texto, tab, ref, origem, setor)
    select distinct on (lower(x.e)) x.e, c.assunto, c.assunto, null, null, 'campanha:' || c.dia || ':' || x.imob, 'suporte'
      from (select i.id imob, btrim(m) e from public.portal_imobiliarias i, public.rv_imob_emails(i.id, 'todos') m
             where nullif(btrim(m), '') is not null) x
     order by lower(x.e), x.imob;
    get diagnostics n = row_count;
    update public.rv_campanhas set enfileirada_em = now(), qtd = n where id = c.id;
  end loop;
end $$;
revoke all on function public.rv_campanhas_disparar() from public, anon, authenticated;

select cron.unschedule('renova-campanhas') where exists (select 1 from cron.job where jobname = 'renova-campanhas');
select cron.schedule('renova-campanhas', '* * * * *', 'select public.rv_campanhas_disparar()');

-- O nome da imobiliária também para os e-mails da campanha ("Olá, equipe da …").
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
                                                              where (up.origem like 'imob:%' and i.id = substr(up.origem, 6))
                                                                 or (up.origem like 'campanha:%' and i.id = split_part(up.origem, ':', 3))))
                            order by up.id), '[]'::jsonb) into v from up;
  return v;
end $$;
revoke all on function public.rv_portal_emails_pegar(integer) from public, anon, authenticated;
