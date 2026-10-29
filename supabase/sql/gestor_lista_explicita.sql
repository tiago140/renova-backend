-- Gestor deixa de ser "qualquer e-mail @renovavistoria.com.br". Agora é gestor quem está na lista
-- explícita da equipe interna (public.gestores) ou é master ativo (public.rv_masters).
-- Antes de trocar foi conferido: todas as contas que já agiam como gestor estão na lista
-- (5 e-mails da Renova + 2 da Guess em public.gestores; 4 masters em rv_masters), então ninguém
-- da equipe perde acesso; um vistoriador ou conta nova com e-mail da Renova só vira gestor se for
-- cadastrado em public.gestores.
-- app_definir_acesso (troca senha em auth.users, usado na tela "Equipe" do app): só master.
-- Aditivo: só CREATE OR REPLACE e REVOKE/GRANT. Aplicado como migração "rv_gestor_lista_explicita".

create or replace function public.app_eh_gestor()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(public.app_meu_email(), '') <> ''
     and (exists (select 1 from public.gestores g where lower(btrim(g.email)) = public.app_meu_email())
          or public.rv_eh_master())
$$;

create or replace function public.app_definir_acesso(p_email text, p_senha text, p_nome text default ''::text)
 returns text
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_id uuid;
begin
  -- Antes: "current_user not in (postgres)" — dentro de SECURITY DEFINER current_user é sempre o dono,
  -- então a conferência nunca barrava ninguém. Agora: master logado, chave de serviço ou o próprio banco.
  if not (coalesce(public.rv_eh_master(), false)
          or coalesce(auth.jwt() ->> 'role', '') = 'service_role'
          or (nullif(current_setting('request.jwt.claims', true), '') is null and session_user <> 'authenticator')) then
    raise exception 'Somente o adm master pode criar ou trocar acessos.' using errcode = '42501';
  end if;
  if v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'E-mail inválido.' using errcode = '22023';
  end if;
  if char_length(coalesce(p_senha, '')) < 6 then
    raise exception 'A senha precisa ter pelo menos 6 caracteres.';
  end if;
  select u.id into v_id from auth.users u where lower(u.email) = v_email;
  if v_id is null then
    v_id := gen_random_uuid();
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                            raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                            confirmation_token, email_change, email_change_token_new, recovery_token)
    values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', v_email,
            extensions.crypt(p_senha, extensions.gen_salt('bf')), now(),
            '{"provider":"email","providers":["email"]}'::jsonb,
            jsonb_build_object('nome', p_nome, 'origem', 'app_vistoria'), now(), now(), '', '', '', '');
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), v_id, v_id::text,
            jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true),
            'email', null, now(), now());
    return 'criado';
  end if;
  update auth.users u set encrypted_password = extensions.crypt(p_senha, extensions.gen_salt('bf')), updated_at = now()
   where u.id = v_id;
  -- Senha nova: as sessões abertas com a senha antiga deixam de renovar.
  update auth.refresh_tokens t set revoked = true, updated_at = now()
   where t.user_id = v_id::text and not coalesce(t.revoked, false);
  return 'senha trocada';
end;
$function$;

revoke execute on function public.app_definir_acesso(text, text, text) from public, anon;
grant execute on function public.app_definir_acesso(text, text, text) to authenticated;
