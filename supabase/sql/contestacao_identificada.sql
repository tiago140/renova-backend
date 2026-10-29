-- Contestação identificada (29/10/2026). Quem contesta informa NOME, CPF e E-MAIL antes de começar; depois de enviada,
-- o mesmo link vira consulta (só leitura) liberada pelo CPF — inclusive depois do prazo — e a pessoa recebe por e-mail
-- o comprovante do que enviou e, depois, as respostas da Renova (fila rv_avisos_fila; sai quando o canal e-mail
-- for ligado em rv_avisos_config).
--
-- rv_contestacao_identidade: CPF e e-mail completos — só a equipe Renova lê (RLS gestor). Na contestação ficam o nome
--   e o CPF/e-mail mascarados (a imobiliária vê só isso).
-- Funções só para o servidor (painel-publico, service role): rv_publico_identificar, rv_publico_cpf_confere,
--   rv_publico_link_consulta. Avisos: rv_contestacao_avisar(contestação, 'contestacao_enviada'|'contestacao_respondida').

create table if not exists public.rv_contestacao_identidade (
  contestacao_id uuid primary key references public.rv_contestacoes(id) on delete cascade,
  nome text not null,
  cpf text not null check (cpf ~ '^\d{11}$'),
  email text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
alter table public.rv_contestacao_identidade enable row level security;
revoke all on public.rv_contestacao_identidade from anon, authenticated;
grant select on public.rv_contestacao_identidade to authenticated;
drop policy if exists rv_contestacao_identidade_gestor on public.rv_contestacao_identidade;
create policy rv_contestacao_identidade_gestor on public.rv_contestacao_identidade
  for select to authenticated using (public.app_eh_gestor());

alter table public.rv_contestacoes
  add column if not exists cpf_mascarado text,
  add column if not exists email_mascarado text;

alter table public.rv_avisos_fila drop constraint if exists rv_avisos_fila_evento_check;
alter table public.rv_avisos_fila add constraint rv_avisos_fila_evento_check
  check (evento in ('enviada', 'liberada', 'contestacao_enviada', 'contestacao_respondida'));

create or replace function public.rv_mascarar_cpf(p text)
returns text language sql immutable set search_path = '' as $$
  select case when length(d) = 11 then '***.' || substr(d, 4, 3) || '.' || substr(d, 7, 3) || '-**' else '***' end
    from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') d) x
$$;

create or replace function public.rv_mascarar_email(p text)
returns text language sql immutable set search_path = '' as $$
  select case when position('@' in coalesce(p, '')) > 1
              then left(p, 1) || '***' || substr(p, position('@' in p)) else '' end
$$;

create or replace function public.rv_publico_identificar(p_link_id uuid, p_nome text, p_cpf text, p_email text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  c record;
  v_cpf text := regexp_replace(coalesce(p_cpf, ''), '\D', '', 'g');
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_nome text := left(btrim(coalesce(p_nome, '')), 120);
begin
  perform public.rv_exigir_servico();
  perform public.rv_publico_contestacao(p_link_id);
  select x.* into c from public.rv_contestacoes x where x.link_id = p_link_id for update;
  if not found then raise exception 'Contestação não encontrada.' using errcode = '22023'; end if;
  if c.enviada_em is not null then
    raise exception 'Esta contestação já foi enviada. Consulte o andamento com o seu CPF.' using errcode = '22023';
  end if;
  insert into public.rv_contestacao_identidade (contestacao_id, nome, cpf, email)
  values (c.id, v_nome, v_cpf, v_email)
  on conflict (contestacao_id) do update set nome = excluded.nome, cpf = excluded.cpf, email = excluded.email,
                                             atualizado_em = now();
  update public.rv_contestacoes x set nome = v_nome, cpf_mascarado = public.rv_mascarar_cpf(v_cpf),
                                      email_mascarado = public.rv_mascarar_email(v_email)
   where x.id = c.id;
  return jsonb_build_object('id', c.id, 'cpf_mascarado', public.rv_mascarar_cpf(v_cpf),
                            'email_mascarado', public.rv_mascarar_email(v_email));
end $$;
revoke all on function public.rv_publico_identificar(uuid, text, text, text) from public, anon, authenticated;

create or replace function public.rv_publico_cpf_confere(p_link_id uuid, p_cpf text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_contestacoes c join public.rv_contestacao_identidade i on i.contestacao_id = c.id
                  where c.link_id = p_link_id
                    and i.cpf = regexp_replace(coalesce(p_cpf, ''), '\D', '', 'g'))
$$;
revoke all on function public.rv_publico_cpf_confere(uuid, text) from public, anon, authenticated;

-- link de contestação mesmo vencido (só para a consulta do que já foi enviado)
create or replace function public.rv_publico_link_consulta(p_token text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', l.id, 'tipo', l.tipo, 'papel', l.papel, 'vistoria_id', l.vistoria_id,
                            'pessoa_id', l.pessoa_id, 'expira_em', l.expira_em,
                            'situacao', r.situacao, 'codigo_rv', r.codigo_rv)
    from public.rv_links l
    join public.rv_contestacoes c on c.link_id = l.id and c.enviada_em is not null
    left join public.rv_revisoes r on r.vistoria_id = l.vistoria_id
   where l.token = p_token and l.tipo = 'contestacao' and l.cancelado_em is null
$$;
revoke all on function public.rv_publico_link_consulta(text) from public, anon, authenticated;

create or replace function public.rv_contestacao_avisar(p_contestacao uuid, p_evento text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  c record;
  i record;
  cod text;
  ender text;
  imob text;
  base text;
  tok text;
  linhas text;
  assunto text;
  corpo text;
begin
  select x.* into c from public.rv_contestacoes x where x.id = p_contestacao;
  select y.* into i from public.rv_contestacao_identidade y where y.contestacao_id = p_contestacao;
  if c.id is null or i.contestacao_id is null then return; end if;
  select coalesce(r.codigo_rv, ''), coalesce(v.endereco, ''), r.imob_id into cod, ender, imob
    from (select 1) s
    left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
    left join public.app_vistorias v on v.id = c.vistoria_id;
  select regexp_replace(a.valor #>> '{}', '/+$', '') into base from public.rv_ajustes a where a.chave = 'painel_url';
  select l.token into tok from public.rv_links l where l.id = c.link_id;
  select string_agg(format(E'%s. %s › %s\n   Você contestou: %s%s', n, coalesce(nullif(a.ambiente, ''), '-'),
                           coalesce(nullif(a.item, ''), '-'), a.texto,
                           case when a.resposta_situacao is null then E'\n   Resposta: aguardando a Renova'
                                else E'\n   Resposta: ' || initcap(a.resposta_situacao)
                                     || coalesce(' — ' || nullif(btrim(a.resposta), ''), '') end), E'\n\n' order by n)
    into linhas
    from (select a.*, row_number() over (order by a.criado_em) n from public.rv_apontamentos a
           where a.contestacao_id = c.id and a.substituido_em is null) a;
  if p_evento = 'contestacao_enviada' then
    assunto := 'Contestação recebida · ' || cod;
    corpo := format(E'Olá, %s.\n\nRecebemos a sua contestação da vistoria %s (%s) em %s.\n\n%s\n\n'
                    'Acompanhe o andamento pelo mesmo link, informando o seu CPF:\n%s\n\nRenova Vistorias',
                    i.nome, cod, ender, to_char(c.enviada_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'),
                    coalesce(linhas, ''), coalesce(base || '/l/' || tok, ''));
  else
    assunto := 'Contestação respondida · ' || cod;
    corpo := format(E'Olá, %s.\n\nA Renova respondeu a sua contestação da vistoria %s (%s).\n\n%s\n\n'
                    'Veja os detalhes pelo mesmo link, informando o seu CPF:\n%s\n\nRenova Vistorias',
                    i.nome, cod, ender, coalesce(linhas, ''), coalesce(base || '/l/' || tok, ''));
  end if;
  insert into public.rv_avisos_fila (evento, vistoria_id, canal, destino, imob_id, assunto, corpo)
  values (p_evento, c.vistoria_id, 'email', i.email, imob, assunto, corpo)
  on conflict (evento, vistoria_id, canal, destino) do update
    set assunto = excluded.assunto, corpo = excluded.corpo, status = 'aguardando_canal', tentativas = 0,
        erro = null, enviado_em = null, criado_em = now();
  -- sino do portal: equipe e imobiliária
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  select d, case when p_evento = 'contestacao_enviada' then 'Contestação recebida' else 'Contestação respondida' end,
         left(cod || ' · ' || ender || ' · ' || coalesce(nullif(c.nome, ''), 'contestante'), 300), 'vistorias', c.vistoria_id::text
    from unnest(array['equipe'] || case when imob is not null then array['imob:' || imob] else array[]::text[] end) d
   where p_evento = 'contestacao_enviada';
end $$;
revoke all on function public.rv_contestacao_avisar(uuid, text) from public, anon, authenticated;

create or replace function public.rv_contestacao_avisos_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  begin
    if new.enviada_em is not null and old.enviada_em is distinct from new.enviada_em then
      perform public.rv_contestacao_avisar(new.id, 'contestacao_enviada');
    elsif new.situacao = 'respondida' and old.situacao is distinct from 'respondida' then
      perform public.rv_contestacao_avisar(new.id, 'contestacao_respondida');
    end if;
  exception when others then
    raise warning 'rv_contestacao_avisos_tg: %', sqlerrm;
  end;
  return null;
end $$;
revoke all on function public.rv_contestacao_avisos_tg() from public, anon, authenticated;
drop trigger if exists rv_contestacao_avisos on public.rv_contestacoes;
create trigger rv_contestacao_avisos after update on public.rv_contestacoes
  for each row execute function public.rv_contestacao_avisos_tg();

-- reinício pelo master: a identidade também sai (cópia no histórico) e a pessoa se identifica de novo
drop trigger if exists rv_contestacao_limpar_identidade on public.rv_contestacoes;
drop function if exists public.rv_contestacao_limpar_identidade_tg();
do $$
declare d text := pg_get_functiondef('public.rv_reiniciar_contestacao(uuid,integer,text)'::regprocedure);
begin
  d := replace(d, $x$'fotos_preparadas', (select count(*) from public.rv_publico_uploads u where u.link_id = l.id));$x$,
               $x$'fotos_preparadas', (select count(*) from public.rv_publico_uploads u where u.link_id = l.id),
    'identidade', (select to_jsonb(i) - 'contestacao_id' from public.rv_contestacao_identidade i where i.contestacao_id = c.id));$x$);
  d := replace(d, $x$update public.rv_contestacoes x set situacao = 'aberta', nome = '', enviada_em = null where x.id = c.id;$x$,
               $x$update public.rv_contestacoes x set situacao = 'aberta', nome = '', enviada_em = null,
                                         cpf_mascarado = null, email_mascarado = null where x.id = c.id;
    delete from public.rv_contestacao_identidade i where i.contestacao_id = c.id;$x$);
  if d not like '%delete from public.rv_contestacao_identidade%' or d not like '%''identidade'', (select%' then
    raise exception 'rv_reiniciar_contestacao: trecho não encontrado';
  end if;
  execute d;
end $$;
