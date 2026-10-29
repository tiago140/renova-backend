-- "Remover acesso" da imobiliária (o painel já chama rv_remover_acesso_imob(p_user_id, p_imob_id); antes não existia
-- e o painel avisava que o acesso continuava ativo).
-- Sem DELETE (regra do banco compartilhado): a remoção fica registrada em public.rv_imob_acessos_removidos e vale em
-- tudo que é do painel Renova:
--   * rv_minhas_imobs / rv_minhas_imobs_admin deixam de devolver essa imobiliária para esse usuário (corta na hora as
--     telas e RPCs da imobiliária: rv_exigir_imob, agenda, vistorias, laudos);
--   * rv_listar_acessos_imob não lista mais o acesso removido;
--   * as sessões do usuário deixam de renovar (auth.refresh_tokens revogados);
--   * se a conta é só da imobiliária (não é da equipe, master nem vistoriador), auth.users.banned_until vai para daqui
--     a 100 anos: não entra mais em nada (inclusive nas telas do portal, que leem portal_imob_acessos direto).
--     Conta que também é da equipe/vistoriador não é bloqueada (só perde o acesso à imobiliária).
-- rv_criar_acesso_imob:
--   * troca de senha encerra as sessões abertas com a senha antiga;
--   * dar de novo o acesso (mesma imobiliária) reativa e desbloqueia o que esta remoção bloqueou;
--   * e-mail ligado a OUTRA imobiliária: se aquele acesso foi removido, o vínculo passa para esta; se não, a mensagem
--     explica onde remover antes.
-- A linha em portal_imob_acessos continua lá (quem apaga é o portal, se quiser).
-- Aditivo: tabela e funções novas, CREATE OR REPLACE. Aplicado como migração "rv_remover_acesso_imob".

create table if not exists public.rv_imob_acessos_removidos (
  user_id uuid not null,
  imob_id text not null,
  removido_em timestamptz not null default now(),
  removido_por text,
  reativado_em timestamptz,
  bloqueou_conta boolean not null default false,
  primary key (user_id, imob_id)
);
alter table public.rv_imob_acessos_removidos enable row level security;
revoke all on table public.rv_imob_acessos_removidos from anon, authenticated;
grant select on table public.rv_imob_acessos_removidos to authenticated;
do $$ begin
  if not exists (select 1 from pg_policy where polname = 'rv_imob_acessos_removidos_gestor_ler'
                  and polrelid = 'public.rv_imob_acessos_removidos'::regclass) then
    create policy rv_imob_acessos_removidos_gestor_ler on public.rv_imob_acessos_removidos for select to authenticated
      using (public.app_eh_gestor());
  end if;
end $$;

create or replace function public.rv_acesso_imob_removido(p_user_id uuid, p_imob_id text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_imob_acessos_removidos r
                  where r.user_id = p_user_id and r.imob_id = p_imob_id and r.reativado_em is null)
$$;
revoke execute on function public.rv_acesso_imob_removido(uuid, text) from public, anon;
grant execute on function public.rv_acesso_imob_removido(uuid, text) to authenticated, service_role;

create or replace function public.rv_minhas_imobs()
 returns setof text
 language sql
 stable security definer
 set search_path to ''
as $function$
  select x.m from (
    select a.imob_id as m from public.portal_imob_acessos a where a.user_id = (select auth.uid())
    union
    select m.m from (select public.portal_minha_imob() as m) m
     where m.m is not null and (select auth.uid()) is not null
  ) x
  where not public.rv_acesso_imob_removido((select auth.uid()), x.m)
$function$;

create or replace function public.rv_minhas_imobs_admin()
 returns setof text
 language sql
 stable security definer
 set search_path to ''
as $function$
  select a.imob_id from public.portal_imob_acessos a
   where a.user_id = (select auth.uid()) and a.papel = 'admin'
     and not public.rv_acesso_imob_removido(a.user_id, a.imob_id)
$function$;

create or replace function public.rv_listar_acessos_imob(p_imob_id text)
 returns table(user_id uuid, email text, nome text, papel text, criado_em timestamp with time zone, ultimo_login timestamp with time zone)
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
begin
  perform public.rv_exigir_gestor();
  return query select a.user_id, u.email::text, coalesce(u.raw_user_meta_data ->> 'nome', '')::text, a.papel,
                      a.criado_em, u.last_sign_in_at
                 from public.portal_imob_acessos a join auth.users u on u.id = a.user_id
                where a.imob_id = p_imob_id and not public.rv_acesso_imob_removido(a.user_id, a.imob_id)
                order by u.email;
end $function$;

create or replace function public.rv_remover_acesso_imob(p_user_id uuid, p_imob_id text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_email text;
  v_so_imob boolean;
  v_sessoes integer;
begin
  perform public.rv_exigir_gestor();
  if not exists (select 1 from public.portal_imob_acessos a where a.user_id = p_user_id and a.imob_id = p_imob_id) then
    raise exception 'Acesso não encontrado nesta imobiliária.' using errcode = 'P0002';
  end if;
  select lower(u.email) into v_email from auth.users u where u.id = p_user_id;
  v_so_imob := v_email is not null
    and not exists (select 1 from public.gestores g where lower(btrim(g.email)) = v_email)
    and not exists (select 1 from public.rv_masters m where lower(btrim(m.email)) = v_email)
    and not exists (select 1 from public.portal_membros pm where lower(btrim(pm.email)) = v_email)
    and v_email not like '%@renovavistoria.com.br';
  insert into public.rv_imob_acessos_removidos as r (user_id, imob_id, removido_em, removido_por, reativado_em, bloqueou_conta)
  values (p_user_id, p_imob_id, now(), public.app_meu_email(), null, v_so_imob)
  on conflict (user_id, imob_id) do update
     set removido_em = now(), removido_por = excluded.removido_por, reativado_em = null,
         bloqueou_conta = excluded.bloqueou_conta;
  update auth.refresh_tokens t set revoked = true, updated_at = now()
   where t.user_id = p_user_id::text and not coalesce(t.revoked, false);
  get diagnostics v_sessoes = row_count;
  if v_so_imob then
    update auth.users u set banned_until = now() + interval '100 years', updated_at = now() where u.id = p_user_id;
  end if;
  return jsonb_build_object('ok', true, 'removido', true, 'sessoes_encerradas', v_sessoes, 'conta_bloqueada', v_so_imob);
end $function$;
revoke execute on function public.rv_remover_acesso_imob(uuid, text) from public, anon;
grant execute on function public.rv_remover_acesso_imob(uuid, text) to authenticated, service_role;

create or replace function public.rv_criar_acesso_imob(p_imob_id text, p_email text, p_nome text, p_senha text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_id uuid;
  v_meta jsonb;
  v_atual text;
  v_res text;
begin
  perform public.rv_exigir_gestor();
  if not exists (select 1 from public.portal_imobiliarias i where i.id = p_imob_id) then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  if v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'E-mail inválido.' using errcode = '22023';
  end if;
  if char_length(coalesce(p_senha, '')) < 8 then
    raise exception 'A senha precisa ter pelo menos 8 caracteres.' using errcode = '22023';
  end if;
  if v_email like '%@renovavistoria.com.br' or exists (select 1 from public.gestores g where lower(g.email) = v_email) then
    raise exception 'Este e-mail é da equipe Renova; use outro e-mail para a imobiliária.' using errcode = 'P0001';
  end if;
  select u.id, u.raw_user_meta_data into v_id, v_meta from auth.users u where lower(u.email) = v_email limit 1;
  if v_id is not null then
    select a.imob_id into v_atual from public.portal_imob_acessos a where a.user_id = v_id;
    if v_atual is not null and v_atual <> p_imob_id then
      if public.rv_acesso_imob_removido(v_id, v_atual) then
        -- O acesso àquela imobiliária já foi removido: o vínculo (um por usuário) passa para esta.
        update public.portal_imob_acessos a set imob_id = p_imob_id, papel = 'admin' where a.user_id = v_id;
        v_atual := p_imob_id;
      else
        raise exception 'Este e-mail já está ligado a outra imobiliária (%). Para usá-lo aqui, remova antes o acesso dele lá (Acessos da imobiliária → Remover) e tente de novo.',
          coalesce((select i.nome from public.portal_imobiliarias i where i.id = v_atual), v_atual) using errcode = 'P0001';
      end if;
    end if;
    if v_atual = p_imob_id or coalesce(v_meta ->> 'origem', '') = 'painel_rv_imob' then
      update auth.users u set encrypted_password = extensions.crypt(p_senha, extensions.gen_salt('bf')), updated_at = now()
       where u.id = v_id;
      -- Senha nova: as sessões abertas com a senha antiga deixam de renovar.
      update auth.refresh_tokens t set revoked = true, updated_at = now()
       where t.user_id = v_id::text and not coalesce(t.revoked, false);
      v_res := 'senha trocada';
    else
      v_res := 'vinculado';
    end if;
    -- Dar o acesso de novo reativa o que rv_remover_acesso_imob tinha removido NESTA imobiliária e desbloqueia a
    -- conta, se a remoção a tinha bloqueado (a remoção de outra imobiliária continua valendo).
    if exists (select 1 from public.rv_imob_acessos_removidos r
                where r.user_id = v_id and r.reativado_em is null and r.bloqueou_conta) then
      update auth.users u set banned_until = null, updated_at = now() where u.id = v_id;
      update public.rv_imob_acessos_removidos r set bloqueou_conta = false
       where r.user_id = v_id and r.reativado_em is null;
    end if;
    update public.rv_imob_acessos_removidos r set reativado_em = now()
     where r.user_id = v_id and r.imob_id = p_imob_id and r.reativado_em is null;
  else
    v_id := gen_random_uuid();
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                            raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                            confirmation_token, email_change, email_change_token_new, recovery_token)
    values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', v_email,
            extensions.crypt(p_senha, extensions.gen_salt('bf')), now(),
            '{"provider":"email","providers":["email"]}'::jsonb,
            jsonb_build_object('nome', coalesce(p_nome, ''), 'origem', 'painel_rv_imob', 'imob_id', p_imob_id),
            now(), now(), '', '', '', '');
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), v_id, v_id::text,
            jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true),
            'email', null, now(), now());
    v_res := 'criado';
  end if;
  insert into public.portal_imob_acessos (user_id, imob_id, papel) values (v_id, p_imob_id, 'admin')
  on conflict (user_id) do nothing;
  return jsonb_build_object('user_id', v_id, 'email', v_email, 'resultado', v_res);
end $function$;
