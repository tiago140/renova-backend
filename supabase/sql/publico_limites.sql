-- Página pública (painel-publico) — achados da auditoria:
--   * rv_publico_assinar: quando o link é de uma pessoa (rv_links.pessoa_id) com documento cadastrado em rv_pessoas,
--     o CPF/CNPJ informado tem de ser o dela (só dígitos); senão erro 22023 com mensagem clara.
--   * rv_publico_uploads: cada URL de upload de foto preparada para a contestação fica registrada (antes o teto de 400
--     contava só os arquivos que terminaram de subir). rv_publico_registrar_uploads(p_link_id, p_contestacao_id,
--     p_caminhos, p_max) grava e recusa (false) quando o link passaria do teto.
--   * rv_publico_limite + rv_publico_contar(p_chave, p_janela_s, p_max): contador simples por janela de tempo (por link e
--     por IP) para a Edge Function limitar abusos; true = pode seguir.
-- Tudo só pela chave de serviço. Aditivo: tabelas e funções novas; CREATE OR REPLACE de rv_publico_assinar (mesma
-- assinatura). Aplicado como migração "rv_publico_limites".

create table if not exists public.rv_publico_uploads (
  id             bigint generated always as identity primary key,
  link_id        uuid not null,
  contestacao_id uuid not null,
  caminho        text not null unique,
  criado_em      timestamptz not null default now()
);
create index if not exists rv_publico_uploads_link on public.rv_publico_uploads (link_id);
alter table public.rv_publico_uploads enable row level security;
revoke all on table public.rv_publico_uploads from anon, authenticated;

create table if not exists public.rv_publico_limite (
  chave  text not null,
  janela timestamptz not null,
  n      integer not null default 0,
  primary key (chave, janela)
);
alter table public.rv_publico_limite enable row level security;
revoke all on table public.rv_publico_limite from anon, authenticated;

create or replace function public.rv_publico_contar(p_chave text, p_janela_s integer, p_max integer)
 returns boolean
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_janela timestamptz;
  v_n integer;
begin
  perform public.rv_exigir_servico();
  if coalesce(p_chave, '') = '' or coalesce(p_janela_s, 0) <= 0 then return true; end if;
  v_janela := to_timestamp(floor(extract(epoch from now()) / p_janela_s) * p_janela_s);
  insert into public.rv_publico_limite as x (chave, janela, n) values (left(p_chave, 200), v_janela, 1)
  on conflict (chave, janela) do update set n = x.n + 1
  returning x.n into v_n;
  -- Limpeza leve das janelas antigas (1 em ~50 chamadas).
  if random() < 0.02 then
    delete from public.rv_publico_limite x where x.janela < now() - interval '1 day';
  end if;
  return v_n <= p_max;
end $function$;
revoke execute on function public.rv_publico_contar(text, integer, integer) from public, anon, authenticated;
grant execute on function public.rv_publico_contar(text, integer, integer) to service_role;

create or replace function public.rv_publico_registrar_uploads(p_link_id uuid, p_contestacao_id uuid, p_caminhos text[],
                                                               p_max integer)
 returns boolean
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_ja integer;
begin
  perform public.rv_exigir_servico();
  perform pg_advisory_xact_lock(hashtextextended('rv_publico_up|' || p_link_id, 0));
  select count(*) into v_ja from public.rv_publico_uploads u where u.link_id = p_link_id;
  if v_ja + coalesce(cardinality(p_caminhos), 0) > p_max then return false; end if;
  insert into public.rv_publico_uploads (link_id, contestacao_id, caminho)
  select p_link_id, p_contestacao_id, c from unnest(p_caminhos) c;
  return true;
end $function$;
revoke execute on function public.rv_publico_registrar_uploads(uuid, uuid, text[], integer) from public, anon, authenticated;
grant execute on function public.rv_publico_registrar_uploads(uuid, uuid, text[], integer) to service_role;

CREATE OR REPLACE FUNCTION public.rv_publico_assinar(p_link_id uuid, p_nome text, p_documento text, p_ip text, p_agente text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  l public.rv_links;
  a public.rv_assinaturas;
  v_doc_pessoa text;
begin
  perform public.rv_exigir_servico();
  select x.* into l from public.rv_links x where x.id = p_link_id;
  if not found or l.tipo <> 'assinatura' then
    raise exception 'Este link não é de assinatura.' using errcode = '22023';
  end if;
  select x.* into a from public.rv_assinaturas x where x.link_id = p_link_id;
  if found then
    return jsonb_build_object('ja_assinado', true, 'assinatura',
      jsonb_build_object('aceite_em', a.aceite_em, 'nome', a.nome, 'hash_snapshot', a.hash_snapshot));
  end if;
  -- O link é de uma pessoa com documento cadastrado: só ela assina (compara só os dígitos).
  if l.pessoa_id is not null then
    select nullif(regexp_replace(coalesce(p.documento, ''), '\D', '', 'g'), '') into v_doc_pessoa
      from public.rv_pessoas p where p.id = l.pessoa_id;
    if v_doc_pessoa is not null and v_doc_pessoa <> regexp_replace(coalesce(p_documento, ''), '\D', '', 'g') then
      raise exception 'O CPF/CNPJ informado não é o da pessoa para quem este link foi enviado. Confira os números ou peça um novo link à Renova.'
        using errcode = '22023';
    end if;
  end if;
  begin
    insert into public.rv_assinaturas (link_id, vistoria_id, pessoa_id, nome, documento, papel, ip, agente, hash_snapshot)
    values (l.id, l.vistoria_id, l.pessoa_id, left(btrim(p_nome), 120), regexp_replace(coalesce(p_documento, ''), '\D', '', 'g'),
            l.papel, left(p_ip, 100), left(p_agente, 500), public.rv_hash_laudo(l.vistoria_id))
    returning * into a;
  exception
    when unique_violation then
      select x.* into a from public.rv_assinaturas x where x.link_id = p_link_id;
      return jsonb_build_object('ja_assinado', true, 'assinatura',
        jsonb_build_object('aceite_em', a.aceite_em, 'nome', a.nome, 'hash_snapshot', a.hash_snapshot));
    when check_violation then
      raise exception 'CPF ou CNPJ inválido.' using errcode = '22023';
  end;
  return jsonb_build_object('ja_assinado', false, 'assinatura',
    jsonb_build_object('aceite_em', a.aceite_em, 'nome', a.nome, 'hash_snapshot', a.hash_snapshot));
end $function$;
