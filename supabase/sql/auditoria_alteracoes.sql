-- Registro de alterações estruturais da operação de vistorias (pedido do Tiago, 01/11/2026).
-- Quem, quando, o que mudou (campos, antes e depois). Não se edita nem se apaga; só o ADM master lê.
-- Espelha o que o Portal já faz em portal_auditoria, sem mexer nele nem na RPC do Portal.
-- Não registra o que é só ruído (data de atualização, último acesso, IA rodando) nem segredos (hash de chave).

create table if not exists public.rv_auditoria (
  id bigint generated always as identity primary key,
  em timestamptz not null default now(),
  quem text not null,
  tabela text not null,
  chave text,
  op text not null check (op in ('insert', 'update', 'delete')),
  campos text[],
  antes jsonb,
  depois jsonb
);
create index if not exists rv_auditoria_em on public.rv_auditoria (em desc);
create index if not exists rv_auditoria_tabela on public.rv_auditoria (tabela, em desc);

create or replace function public.rv_auditoria_imutavel()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'O registro de alterações não pode ser alterado nem apagado.' using errcode = 'P0001';
end $$;
drop trigger if exists rv_auditoria_imutavel on public.rv_auditoria;
create trigger rv_auditoria_imutavel before update or delete on public.rv_auditoria
  for each row execute function public.rv_auditoria_imutavel();

alter table public.rv_auditoria enable row level security;
drop policy if exists rv_auditoria_master on public.rv_auditoria;
create policy rv_auditoria_master on public.rv_auditoria for select to authenticated
  using ((select public.rv_eh_master()));
revoke all on public.rv_auditoria from anon;
revoke insert, update, delete on public.rv_auditoria from authenticated;
grant select on public.rv_auditoria to authenticated;

-- Gatilho genérico. Argumentos: [0] colunas que formam a chave (ex.: 'vistoria_id'),
-- [1] colunas de ruído que não contam como mudança, [2] colunas secretas que nunca são gravadas.
create or replace function public.rv_tg_auditar()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  papel text := coalesce(current_setting('request.jwt.claims', true)::jsonb ->> 'role', '');
  a jsonb; d jsonb; cs text[]; k text;
  ruido text[] := string_to_array(coalesce(tg_argv[1], ''), ',');
  segredo text[] := string_to_array(coalesce(tg_argv[2], ''), ',');
  s text;
begin
  a := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  d := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  foreach s in array segredo loop
    if s <> '' then a := a - s; d := d - s; end if;
  end loop;
  if tg_op = 'UPDATE' then
    select array_agg(x.key order by x.key) into cs
      from jsonb_each(d) x
     where (a -> x.key) is distinct from x.value and not (x.key = any (ruido));
    if cs is null then return null; end if;
  end if;
  select string_agg(coalesce(coalesce(d, a) ->> btrim(c), ''), '|') into k
    from unnest(string_to_array(coalesce(tg_argv[0], ''), ',')) c;
  insert into public.rv_auditoria (quem, tabela, chave, op, campos, antes, depois)
  values (coalesce(nullif(public.app_meu_email(), ''), case when papel = 'service_role' then 'sistema' else nullif(papel, '') end, 'sistema'),
          tg_table_name, k, lower(tg_op), cs, a, d);
  return null;
end $$;
revoke all on function public.rv_tg_auditar() from public, anon, authenticated;

-- Onde liga (mudanças de estrutura, acesso, configuração e situação do laudo)
drop trigger if exists aud_rv_revisoes on public.rv_revisoes;
create trigger aud_rv_revisoes after insert or update or delete on public.rv_revisoes
  for each row execute function public.rv_tg_auditar('vistoria_id', 'atualizado_em,ia_em', '');
drop trigger if exists aud_rv_personalizacao on public.rv_personalizacao;
create trigger aud_rv_personalizacao after insert or update or delete on public.rv_personalizacao
  for each row execute function public.rv_tg_auditar('imob_id', 'atualizado_em,versao', '');
drop trigger if exists aud_rv_membros on public.rv_membros;
create trigger aud_rv_membros after insert or update or delete on public.rv_membros
  for each row execute function public.rv_tg_auditar('email', '', '');
drop trigger if exists aud_rv_masters on public.rv_masters;
create trigger aud_rv_masters after insert or update or delete on public.rv_masters
  for each row execute function public.rv_tg_auditar('email', '', '');
drop trigger if exists aud_rv_convites on public.rv_convites;
create trigger aud_rv_convites after insert or update or delete on public.rv_convites
  for each row execute function public.rv_tg_auditar('email', '', '');
drop trigger if exists aud_rv_api_chaves on public.rv_api_chaves;
create trigger aud_rv_api_chaves after insert or update or delete on public.rv_api_chaves
  for each row execute function public.rv_tg_auditar('id', 'ultimo_uso', 'hash');
drop trigger if exists aud_rv_links on public.rv_links;
create trigger aud_rv_links after insert or update or delete on public.rv_links
  for each row execute function public.rv_tg_auditar('id', 'acessos,ultimo_acesso', 'token');
drop trigger if exists aud_rv_ajustes on public.rv_ajustes;
create trigger aud_rv_ajustes after insert or update or delete on public.rv_ajustes
  for each row execute function public.rv_tg_auditar('chave', 'atualizado_em', '');
drop trigger if exists aud_rv_avisos_config on public.rv_avisos_config;
create trigger aud_rv_avisos_config after insert or update or delete on public.rv_avisos_config
  for each row execute function public.rv_tg_auditar('canal', 'atualizado_em', '');

-- Relatório do ADM master, com filtro por tabela e busca por chave/pessoa.
create or replace function public.rv_log_alteracoes(p_limite integer default 300, p_tabela text default null, p_busca text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not coalesce(public.rv_eh_master(), false) then
    raise exception 'Só o ADM master vê o registro de alterações.' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(x order by x.em desc) from (
      select a.id, a.em, a.quem, a.tabela,
             case a.tabela
               when 'rv_revisoes' then coalesce((select r.codigo_rv from public.rv_revisoes r where r.vistoria_id::text = a.chave), a.chave)
               when 'rv_personalizacao' then coalesce((select i.nome from public.portal_imobiliarias i where i.id::text = a.chave), a.chave)
               else a.chave end as chave,
             a.op, a.campos, a.antes, a.depois,
             (select m.nome from public.rv_membros m where lower(m.email) = lower(a.quem) limit 1) as quem_nome
        from public.rv_auditoria a
       where (nullif(p_tabela, '') is null or a.tabela = p_tabela)
         and (nullif(btrim(p_busca), '') is null
              or a.quem ilike '%' || btrim(p_busca) || '%' or a.chave ilike '%' || btrim(p_busca) || '%')
       order by a.em desc
       limit greatest(1, least(coalesce(p_limite, 300), 2000))) x), '[]'::jsonb);
end $$;
revoke all on function public.rv_log_alteracoes(integer, text, text) from public, anon;
grant execute on function public.rv_log_alteracoes(integer, text, text) to authenticated;
