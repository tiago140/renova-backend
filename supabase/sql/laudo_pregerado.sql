-- Laudo pronto antes do clique (29/10/2026). O PDF é montado no servidor assim que a vistoria é liberada e de novo
-- quando o conteúdo muda (correção, foto incluída/tirada, assinatura, link novo). No clique, a função só devolve o
-- arquivo pronto (mesmo hash = reaproveitado).
--
-- rv_laudo_fila: uma linha por vistoria com pedido pendente (pedido_em). Vários pedidos seguidos viram um só.
-- rv_laudo_pedir(v): marca o pedido (só vistoria liberada / em contestação / encerrada).
-- rv_laudo_processar(): a cada 20 s (pg_cron), para os pedidos com mais de 10 s sem mudança, chama
--   POST {portal}/api/laudo_pdf {token do link de fotos do laudo, acao: pdf} pelo pg_net (sem esperar a resposta).
--   O gerador confere o hash: se nada mudou, não gera de novo.
-- Na liberação a chamada sai na hora (sem esperar o ciclo).

create table if not exists public.rv_laudo_fila (
  vistoria_id uuid primary key,
  pedido_em timestamptz not null default now(),
  enviado_em timestamptz,
  envios integer not null default 0,
  ultimo_pedido_http bigint
);
alter table public.rv_laudo_fila enable row level security;
revoke all on public.rv_laudo_fila from anon, authenticated;

create or replace function public.rv_laudo_pedir(p_vistoria uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if p_vistoria is null or not exists (select 1 from public.rv_revisoes r where r.vistoria_id = p_vistoria
                                         and r.situacao in ('liberada', 'em_contestacao', 'encerrada')) then
    return;
  end if;
  insert into public.rv_laudo_fila (vistoria_id, pedido_em) values (p_vistoria, now())
  on conflict (vistoria_id) do update set pedido_em = now();
end $$;
revoke all on function public.rv_laudo_pedir(uuid) from public, anon, authenticated;

create or replace function public.rv_laudo_enviar(p_vistoria uuid)
returns bigint language plpgsql security definer set search_path = '' as $$
declare
  tok text;
  base text;
  id bigint;
begin
  select l.token into tok from public.rv_links l
   where l.vistoria_id = p_vistoria and l.tipo = 'fotos' and l.cancelado_em is null and l.expira_em > now()
   order by l.do_laudo desc, l.criado_em desc limit 1;
  select regexp_replace(a.valor #>> '{}', '/painel/?$', '') into base from public.rv_ajustes a where a.chave = 'painel_url';
  if tok is null or base is null or base !~ '^https://' then return null; end if;
  select net.http_post(url := base || '/api/laudo_pdf',
                       body := jsonb_build_object('token', tok, 'acao', 'pdf'),
                       headers := '{"Content-Type": "application/json"}'::jsonb,
                       timeout_milliseconds := 120000) into id;
  update public.rv_laudo_fila f set enviado_em = now(), envios = f.envios + 1, ultimo_pedido_http = id
   where f.vistoria_id = p_vistoria;
  return id;
end $$;
revoke all on function public.rv_laudo_enviar(uuid) from public, anon, authenticated;

create or replace function public.rv_laudo_processar()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  f record;
  n integer := 0;
begin
  for f in select q.vistoria_id from public.rv_laudo_fila q
            where q.pedido_em < now() - interval '10 seconds'
              and (q.enviado_em is null or q.enviado_em < q.pedido_em)
            order by q.pedido_em limit 20 loop
    perform public.rv_laudo_enviar(f.vistoria_id);
    n := n + 1;
  end loop;
  delete from public.rv_laudo_fila q where q.enviado_em is not null and q.enviado_em >= q.pedido_em
     and q.enviado_em < now() - interval '1 day';
  return n;
end $$;
revoke all on function public.rv_laudo_processar() from public, anon, authenticated;

-- liberação: links do laudo + PDF na hora
create or replace function public.rv_links_laudo_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao in ('liberada', 'em_contestacao', 'encerrada')
     and (tg_op = 'INSERT' or old.situacao is distinct from new.situacao) then
    begin
      perform public.rv_garantir_links_laudo(new.vistoria_id);
      if tg_op = 'INSERT' or old.situacao not in ('liberada', 'em_contestacao', 'encerrada') then
        perform public.rv_laudo_pedir(new.vistoria_id);
        perform public.rv_laudo_enviar(new.vistoria_id);
      end if;
    exception when others then
      raise warning 'rv_links_laudo_tg: %', sqlerrm;
    end;
  end if;
  return null;
end $$;

-- mudanças de conteúdo depois de liberada
create or replace function public.rv_laudo_mudou_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  begin
    perform public.rv_laudo_pedir(case tg_table_name when 'app_vistorias' then new.id else new.vistoria_id end);
  exception when others then
    raise warning 'rv_laudo_mudou_tg: %', sqlerrm;
  end;
  return null;
end $$;
revoke all on function public.rv_laudo_mudou_tg() from public, anon, authenticated;

drop trigger if exists rv_laudo_mudou on public.rv_correcoes;
create trigger rv_laudo_mudou after insert or update on public.rv_correcoes
  for each row execute function public.rv_laudo_mudou_tg();
drop trigger if exists rv_laudo_mudou on public.app_vistorias;
create trigger rv_laudo_mudou after update of snapshot on public.app_vistorias
  for each row when (new.snapshot is distinct from old.snapshot) execute function public.rv_laudo_mudou_tg();
drop trigger if exists rv_laudo_mudou on public.rv_assinaturas;
create trigger rv_laudo_mudou after insert on public.rv_assinaturas
  for each row execute function public.rv_laudo_mudou_tg();
drop trigger if exists rv_laudo_mudou on public.rv_links;
create trigger rv_laudo_mudou after insert or update of cancelado_em on public.rv_links
  for each row execute function public.rv_laudo_mudou_tg();

select cron.unschedule(jobid) from cron.job where jobname = 'renova-laudo-pregerar';
select cron.schedule('renova-laudo-pregerar', '20 seconds', 'select public.rv_laudo_processar()');
