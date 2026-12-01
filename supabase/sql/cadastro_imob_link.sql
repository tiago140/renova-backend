-- Link de cadastro dos usuários da imobiliária (Tiago, 30/11/2026). Pode rodar mais de uma vez.
-- Um link POR imobiliária (o link já carrega a empresa), válido por 7 dias e com limite de 10 cadastros. A pessoa cria o
-- próprio login e senha e entra como ADM SEM financeiro (o financeiro a Renova marca à mão). E-mail do domínio da
-- imobiliária entra na hora; e-mail de fora (Gmail etc.) fica aguardando a aprovação da Renova. E-mail que já existe na
-- base: "Cadastro já realizado". O token do link só existe no link: o banco guarda o SHA-256.
create table if not exists public.rv_convites_imob (
  id uuid primary key default gen_random_uuid(),
  imob_id text not null references public.portal_imobiliarias(id) on delete cascade,
  token_hash text not null unique,
  criado_em timestamptz not null default now(),
  criado_por text,
  expira_em timestamptz not null,
  limite integer not null default 10 check (limite between 1 and 50),
  cancelado_em timestamptz
);
create index if not exists rv_convites_imob_imob on public.rv_convites_imob (imob_id, criado_em desc);
create table if not exists public.rv_cadastros_link (
  id uuid primary key default gen_random_uuid(),
  convite_id uuid references public.rv_convites_imob(id) on delete set null,
  imob_id text not null,
  user_id uuid,
  email text not null,
  nome text not null default '',
  situacao text not null check (situacao in ('ativo', 'pendente', 'recusado')),
  criado_em timestamptz not null default now(),
  decidido_por text,
  decidido_em timestamptz
);
create index if not exists rv_cadastros_link_imob on public.rv_cadastros_link (imob_id, criado_em desc);
-- Registro de TUDO o que acontece no link (Tiago: "guarde log de tudo; qualquer vazamento aponte"): cada abertura, cada
-- tentativa e cada cadastro, com e-mail digitado, IP e navegador. Serve para medir vazamento do link. Fica 180 dias.
create table if not exists public.rv_convites_log (
  id bigint generated always as identity primary key,
  em timestamptz not null default now(),
  convite_id uuid,
  imob_id text,
  evento text not null,   -- abriu | token_invalido | expirado | cancelado | limite | ja_cadastrado | email_renova | invalido | criado | pendente | bloqueio_ip | erro
  email text,
  nome text,
  ip text,
  navegador text,
  detalhe text
);
create index if not exists rv_convites_log_convite on public.rv_convites_log (convite_id, em desc);
create index if not exists rv_convites_log_em on public.rv_convites_log (em desc);
alter table public.rv_convites_log enable row level security;
revoke all on public.rv_convites_log from anon, authenticated;

alter table public.rv_convites_imob enable row level security;
alter table public.rv_cadastros_link enable row level security;
revoke all on public.rv_convites_imob, public.rv_cadastros_link from anon, authenticated;

-- Domínios de e-mail que já são da imobiliária: usuários ativos + e-mails do cadastro, fora os provedores públicos.
create or replace function public.rv_dominios_da_imob(p_imob text)
returns text[] language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(distinct d), '{}') from (
    select lower(split_part(u.email, '@', 2)) as d
      from public.portal_imob_acessos a join auth.users u on u.id = a.user_id where a.imob_id = p_imob and u.email is not null
    union
    select lower(split_part(m[1], '@', 2))
      from public.portal_imobiliarias i,
           regexp_matches(coalesce(i.email_fin, '') || ' ' || coalesce(i.extra::text, ''), '([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})', 'g') m
     where i.id = p_imob
  ) x
  where d <> '' and d !~ '^(gmail|googlemail|hotmail|outlook|live|msn|yahoo|ymail|icloud|me|uol|bol|terra|ig|globo|globomail|r7|zipmail|protonmail|proton|aol)\.'
    and d not like '%renovavistoria.com.br'
$$;
revoke all on function public.rv_dominios_da_imob(text) from public, anon, authenticated;

-- Gera o link de UMA imobiliária (cancela o anterior ainda aberto). Devolve o token cru, que só aparece aqui.
create or replace function public.rv_convite_imob_gerar(p_imob text, p_dias integer default 7, p_limite integer default 10)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_token text := encode(extensions.gen_random_bytes(24), 'hex'); v_exp timestamptz;
begin
  perform public.rv_exigir_gestor();
  if not exists (select 1 from public.portal_imobiliarias i where i.id = p_imob) then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  v_exp := now() + make_interval(days => least(greatest(coalesce(p_dias, 7), 1), 30));
  update public.rv_convites_imob set cancelado_em = now() where imob_id = p_imob and cancelado_em is null and expira_em > now();
  insert into public.rv_convites_imob (imob_id, token_hash, criado_por, expira_em, limite)
  values (p_imob, encode(extensions.digest(v_token, 'sha256'), 'hex'), lower(coalesce(public.app_meu_email(), '')), v_exp,
          least(greatest(coalesce(p_limite, 10), 1), 50));
  return jsonb_build_object('imob_id', p_imob, 'token', v_token, 'expira_em', v_exp);
end $$;

create or replace function public.rv_convite_imob_cancelar(p_imob text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  update public.rv_convites_imob set cancelado_em = now() where imob_id = p_imob and cancelado_em is null;
end $$;

-- Sinais de vazamento do link aberto de uma imobiliária, medidos no log. Cada sinal vem com o número que o disparou.
create or replace function public.rv_convite_sinais(p_imob text)
returns jsonb language sql stable security definer set search_path = '' as $$
  with c as (select x.id, x.limite, x.criado_em from public.rv_convites_imob x
              where x.imob_id = p_imob and x.cancelado_em is null and x.expira_em > now() order by x.criado_em desc limit 1),
  l as (select g.* from public.rv_convites_log g, c where g.convite_id = c.id),
  n as (select
      (select count(*) from l where evento = 'abriu') as aberturas,
      (select count(distinct ip) from l where ip is not null) as ips,
      (select count(*) from l where evento = 'pendente') as fora_do_dominio,
      (select count(*) from l where evento = 'limite') as depois_do_limite,
      (select count(*) from l where evento = 'ja_cadastrado') as ja_cadastrados,
      (select count(*) from l where evento = 'bloqueio_ip') as bloqueios,
      (select count(*) from l where evento in ('criado', 'pendente')) as cadastros,
      (select max(q) from (select count(*) q from l where evento in ('criado', 'pendente') group by ip) z) as max_por_ip,
      (select limite from c) as limite)
  select case when (select count(*) from c) = 0 then null else jsonb_build_object(
    'aberturas', n.aberturas, 'ips', n.ips, 'cadastros', n.cadastros, 'fora_do_dominio', n.fora_do_dominio,
    'depois_do_limite', n.depois_do_limite, 'ja_cadastrados', n.ja_cadastrados, 'bloqueios', n.bloqueios,
    'alertas', (select coalesce(jsonb_agg(a), '[]'::jsonb) from unnest(array[
        case when n.ips > greatest(n.limite * 3, 20) then format('aberto de %s aparelhos/redes diferentes (limite de %s cadastros)', n.ips, n.limite) end,
        case when n.fora_do_dominio >= 3 then format('%s cadastros com e-mail de fora da imobiliária', n.fora_do_dominio) end,
        case when n.depois_do_limite >= 1 then format('%s tentativas depois do limite de cadastros', n.depois_do_limite) end,
        case when coalesce(n.max_por_ip, 0) >= 4 then format('%s cadastros vindos do mesmo aparelho/rede', n.max_por_ip) end,
        case when n.bloqueios >= 1 then format('%s bloqueios por excesso de tentativas', n.bloqueios) end]) a where a is not null)) end
    from n
$$;
revoke all on function public.rv_convite_sinais(text) from public, anon, authenticated;

-- Log do link de uma imobiliária (ou de todas), para a equipe conferir.
create or replace function public.rv_convites_log_listar(p_imob text default null, p_limite integer default 200)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return coalesce((select jsonb_agg(x) from (
    select jsonb_build_object('em', g.em, 'imob', (select i.nome from public.portal_imobiliarias i where i.id = g.imob_id),
             'evento', g.evento, 'email', g.email, 'nome', g.nome, 'ip', g.ip, 'navegador', g.navegador, 'detalhe', g.detalhe) x
      from public.rv_convites_log g where (p_imob is null or g.imob_id = p_imob)
     order by g.em desc limit least(greatest(coalesce(p_limite, 200), 1), 1000)) q), '[]'::jsonb);
end $$;
revoke all on function public.rv_convites_log_listar(text, integer) from public, anon;
grant execute on function public.rv_convites_log_listar(text, integer) to authenticated;

-- Painel da equipe: por imobiliária, o link aberto (sem o token), quantos entraram e quem aguarda aprovação.
create or replace function public.rv_convites_imob_resumo()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object(
    'imobs', coalesce((select jsonb_agg(jsonb_build_object(
        'imob_id', i.id, 'nome', i.nome, 'regiao', i.regiao,
        'link', (select jsonb_build_object('expira_em', c.expira_em, 'limite', c.limite, 'criado_em', c.criado_em,
                        'usados', (select count(*) from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado'))
                   from public.rv_convites_imob c where c.imob_id = i.id and c.cancelado_em is null and c.expira_em > now()
                  order by c.criado_em desc limit 1),
        'sinais', public.rv_convite_sinais(i.id),
        'cadastros', (select count(*) from public.rv_cadastros_link k where k.imob_id = i.id and k.situacao = 'ativo'),
        'pendentes', (select count(*) from public.rv_cadastros_link k where k.imob_id = i.id and k.situacao = 'pendente'))
        order by i.nome) from public.portal_imobiliarias i), '[]'::jsonb),
    'pendentes', coalesce((select jsonb_agg(jsonb_build_object('id', k.id, 'imob_id', k.imob_id,
        'imob', (select i.nome from public.portal_imobiliarias i where i.id = k.imob_id), 'nome', k.nome, 'email', k.email,
        'criado_em', k.criado_em) order by k.criado_em) from public.rv_cadastros_link k where k.situacao = 'pendente'), '[]'::jsonb),
    'recentes', coalesce((select jsonb_agg(x) from (select jsonb_build_object('imob', (select i.nome from public.portal_imobiliarias i where i.id = k.imob_id),
        'nome', k.nome, 'email', k.email, 'situacao', k.situacao, 'criado_em', k.criado_em) x
        from public.rv_cadastros_link k order by k.criado_em desc limit 40) q), '[]'::jsonb));
end $$;

-- Aprova (vira ADM sem financeiro) ou recusa (apaga a conta criada pelo link) um cadastro que ficou aguardando.
create or replace function public.rv_cadastro_link_decidir(p_id uuid, p_aprovar boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare k public.rv_cadastros_link; v_eu text := lower(coalesce(public.app_meu_email(), ''));
begin
  perform public.rv_exigir_gestor();
  select * into k from public.rv_cadastros_link where id = p_id for update;
  if not found then raise exception 'Cadastro não encontrado.' using errcode = 'P0002'; end if;
  if k.situacao <> 'pendente' then raise exception 'Este cadastro já foi decidido.' using errcode = 'P0001'; end if;
  if coalesce(p_aprovar, false) then
    if exists (select 1 from public.portal_imob_acessos a where a.user_id = k.user_id) then
      raise exception 'Este usuário já tem acesso a uma imobiliária.' using errcode = 'P0001';
    end if;
    insert into public.portal_imob_acessos (user_id, imob_id, papel, financeiro, nome, criado_por)
    values (k.user_id, k.imob_id, 'admin', false, k.nome, 'link de cadastro · aprovado por ' || v_eu);
    update public.rv_cadastros_link set situacao = 'ativo', decidido_por = v_eu, decidido_em = now() where id = p_id;
  else
    if k.user_id is not null and not exists (select 1 from public.portal_imob_acessos a where a.user_id = k.user_id)
       and not exists (select 1 from public.gestores g join auth.users u on lower(u.email) = lower(g.email) where u.id = k.user_id) then
      delete from auth.users u where u.id = k.user_id and coalesce(u.raw_user_meta_data ->> 'origem', '') = 'link_cadastro_imob';
    end if;
    update public.rv_cadastros_link set situacao = 'recusado', decidido_por = v_eu, decidido_em = now() where id = p_id;
  end if;
  return jsonb_build_object('ok', true, 'situacao', case when coalesce(p_aprovar, false) then 'ativo' else 'recusado' end);
end $$;

revoke all on function public.rv_convite_imob_gerar(text, integer, integer), public.rv_convite_imob_cancelar(text),
  public.rv_convites_imob_resumo(), public.rv_cadastro_link_decidir(uuid, boolean) from public, anon;
grant execute on function public.rv_convite_imob_gerar(text, integer, integer), public.rv_convite_imob_cancelar(text),
  public.rv_convites_imob_resumo(), public.rv_cadastro_link_decidir(uuid, boolean) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------
-- Funções chamadas só pela função de borda cadastro-imob-link (service role). Nada aqui é liberado para anon/authenticated.
-- Tudo o que acontece vai para rv_convites_log: abertura, link inválido/vencido/cancelado, limite, e-mail repetido etc.
-- ---------------------------------------------------------------------------------------------------------------------
create or replace function public.rv_cadastro_link_abrir(p_token text, p_ip text, p_ua text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare c public.rv_convites_imob; v_usados int; v_nome text;
begin
  select * into c from public.rv_convites_imob x where x.token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
  if not found then
    insert into public.rv_convites_log (evento, ip, navegador, detalhe) values ('token_invalido', p_ip, left(p_ua, 300), left(coalesce(p_token, ''), 8) || '…');
    return jsonb_build_object('ok', false, 'codigo', 'invalido', 'message', 'Este link não é válido. Peça um novo link à Renova Vistorias.');
  end if;
  select i.nome into v_nome from public.portal_imobiliarias i where i.id = c.imob_id;
  if c.cancelado_em is not null then
    insert into public.rv_convites_log (convite_id, imob_id, evento, ip, navegador) values (c.id, c.imob_id, 'cancelado', p_ip, left(p_ua, 300));
    return jsonb_build_object('ok', false, 'codigo', 'cancelado', 'imob', v_nome, 'message', 'Este link foi substituído. Peça o link novo à Renova Vistorias.');
  end if;
  if c.expira_em <= now() then
    insert into public.rv_convites_log (convite_id, imob_id, evento, ip, navegador) values (c.id, c.imob_id, 'expirado', p_ip, left(p_ua, 300));
    return jsonb_build_object('ok', false, 'codigo', 'expirado', 'imob', v_nome, 'message', 'Este link venceu. Peça um novo link à Renova Vistorias.');
  end if;
  select count(*) into v_usados from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado';
  insert into public.rv_convites_log (convite_id, imob_id, evento, ip, navegador) values (c.id, c.imob_id, 'abriu', p_ip, left(p_ua, 300));
  return jsonb_build_object('ok', true, 'imob', v_nome, 'expira_em', c.expira_em, 'vagas', greatest(c.limite - v_usados, 0));
end $function$;

create or replace function public.rv_cadastro_link_log(p_evento text, p_ip text, p_ua text, p_detalhe text)
 returns void language sql security definer set search_path to '' as $function$
  insert into public.rv_convites_log (evento, ip, navegador, detalhe) values (left(p_evento, 40), p_ip, left(p_ua, 300), left(p_detalhe, 300))
$function$;

create or replace function public.rv_cadastro_link_registrar(p_token text, p_nome text, p_email text, p_senha text, p_ip text, p_ua text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare
  c public.rv_convites_imob; v_usados int; v_imob text;
  v_email text := lower(btrim(coalesce(p_email, ''))); v_nome text := left(btrim(regexp_replace(coalesce(p_nome, ''), '\s+', ' ', 'g')), 80);
  v_dom text; v_id uuid; v_ok boolean; v_ua text := left(coalesce(p_ua, ''), 300);
begin
  select * into c from public.rv_convites_imob x where x.token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex') for update;
  if not found then
    insert into public.rv_convites_log (evento, email, nome, ip, navegador, detalhe) values ('token_invalido', v_email, v_nome, p_ip, v_ua, 'tentativa de cadastro');
    return jsonb_build_object('ok', false, 'codigo', 'invalido', 'message', 'Este link não é válido. Peça um novo link à Renova Vistorias.');
  end if;
  select i.nome into v_imob from public.portal_imobiliarias i where i.id = c.imob_id;
  if c.cancelado_em is not null or c.expira_em <= now() then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
    values (c.id, c.imob_id, case when c.cancelado_em is not null then 'cancelado' else 'expirado' end, v_email, v_nome, p_ip, v_ua, 'tentativa de cadastro');
    return jsonb_build_object('ok', false, 'codigo', 'expirado', 'message', 'Este link não está mais valendo. Peça um novo link à Renova Vistorias.');
  end if;
  if char_length(v_nome) < 3 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]{2,}$' or char_length(v_email) > 160
     or char_length(coalesce(p_senha, '')) < 8 or char_length(p_senha) > 72 or p_senha !~ '[A-Za-z]' or p_senha !~ '[0-9]' then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
    values (c.id, c.imob_id, 'invalido', v_email, v_nome, p_ip, v_ua, 'nome, e-mail ou senha fora da regra');
    return jsonb_build_object('ok', false, 'codigo', 'invalido_dados', 'message', 'Confira os dados: nome completo, e-mail válido e senha com pelo menos 8 caracteres, com letras e números.');
  end if;
  if v_email like '%@renovavistoria.com.br' or exists (select 1 from public.gestores g where lower(g.email) = v_email)
     or exists (select 1 from public.portal_membros m where lower(m.email) = v_email) then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador) values (c.id, c.imob_id, 'email_renova', v_email, v_nome, p_ip, v_ua);
    return jsonb_build_object('ok', false, 'codigo', 'email_renova', 'message', 'Este e-mail é da equipe Renova. Use o e-mail da imobiliária.');
  end if;
  if exists (select 1 from auth.users u where lower(u.email) = v_email) then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador) values (c.id, c.imob_id, 'ja_cadastrado', v_email, v_nome, p_ip, v_ua);
    return jsonb_build_object('ok', true, 'codigo', 'ja_cadastrado', 'message', 'Cadastro já realizado. Entre no portal com o seu e-mail e a sua senha.');
  end if;
  select count(*) into v_usados from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado';
  if v_usados >= c.limite then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
    values (c.id, c.imob_id, 'limite', v_email, v_nome, p_ip, v_ua, v_usados || ' de ' || c.limite);
    return jsonb_build_object('ok', false, 'codigo', 'limite', 'message', 'Este link já atingiu o número de cadastros. Peça à Renova Vistorias para liberar mais.');
  end if;
  v_dom := split_part(v_email, '@', 2);
  v_ok := v_dom = any (public.rv_dominios_da_imob(c.imob_id));
  v_id := gen_random_uuid();
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data,
                          created_at, updated_at, confirmation_token, email_change, email_change_token_new, recovery_token)
  values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', v_email,
          extensions.crypt(p_senha, extensions.gen_salt('bf')), now(), '{"provider":"email","providers":["email"]}'::jsonb,
          jsonb_build_object('nome', v_nome, 'nome_pessoa', v_nome, 'tipo', 'imobiliaria', 'origem', 'link_cadastro_imob', 'imob_id', c.imob_id),
          now(), now(), '', '', '', '');
  insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), v_id, v_id::text, jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true), 'email', null, now(), now());
  if v_ok then
    insert into public.portal_imob_acessos (user_id, imob_id, papel, financeiro, nome, criado_por)
    values (v_id, c.imob_id, 'admin', false, v_nome, 'link de cadastro');
  end if;
  insert into public.rv_cadastros_link (convite_id, imob_id, user_id, email, nome, situacao)
  values (c.id, c.imob_id, v_id, v_email, v_nome, case when v_ok then 'ativo' else 'pendente' end);
  insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
  values (c.id, c.imob_id, case when v_ok then 'criado' else 'pendente' end, v_email, v_nome, p_ip, v_ua, 'domínio ' || v_dom);
  return jsonb_build_object('ok', true, 'codigo', case when v_ok then 'criado' else 'pendente' end, 'imob', v_imob,
    'message', case when v_ok then 'Acesso criado. Você já pode entrar no portal.'
                    else 'Cadastro recebido. Como o e-mail não é do domínio da imobiliária, a Renova confere e libera o seu acesso em seguida.' end);
end $function$;

revoke all on function public.rv_cadastro_link_abrir(text, text, text) from public, anon, authenticated;
revoke all on function public.rv_cadastro_link_registrar(text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.rv_cadastro_link_log(text, text, text, text) from public, anon, authenticated;
grant execute on function public.rv_cadastro_link_abrir(text, text, text), public.rv_cadastro_link_registrar(text, text, text, text, text, text), public.rv_cadastro_link_log(text, text, text, text) to service_role;

-- ---------------------------------------------------------------------------------------------------------------------
-- LINK ÚNICO (Tiago, 30/11/2026): um só link para todos os grupos. A pessoa informa nome, imobiliária, e-mail e senha.
-- Quem decide é o DOMÍNIO do e-mail (crachá): bate com uma imobiliária e o nome digitado confere → entra na hora (ADM sem
-- financeiro); domínio conhecido mas nome de outra → espera aprovação com alerta; domínio desconhecido/gratuito → espera
-- aprovação e a Renova escolhe a imobiliária. Convite com imob_id nulo = link único. Limite = cadastros por imobiliária.
-- ---------------------------------------------------------------------------------------------------------------------
alter table public.rv_convites_imob alter column imob_id drop not null;
alter table public.rv_cadastros_link alter column imob_id drop not null;
alter table public.rv_cadastros_link add column if not exists imob_digitada text;
alter table public.rv_cadastros_link add column if not exists motivo text;

create or replace function public.rv_nome_limpo(p text) returns text language sql immutable set search_path to '' as $f$
  select btrim(regexp_replace(regexp_replace(translate(lower(coalesce(p, '')), 'áàâãäéèêëíìîïóòôõöúùûüçñ', 'aaaaaeeeeiiiiooooouuuucn'), '[^a-z0-9]+', ' ', 'g'),
    '\m(imobiliaria|imobiliarias|imobiliario|imobiliarios|imoveis|imovel|negocios|consultoria|gestao|assessoria|administracao|administradora|ltda|me|eireli|sa|e|de|da|do|a|o)\M', ' ', 'g'))
$f$;
create or replace function public.rv_nome_imob_bate(p_digitado text, p_nome text) returns boolean language sql immutable set search_path to '' as $f$
  with n as (select public.rv_nome_limpo(p_nome) nome, public.rv_nome_limpo(p_digitado) dig),
       m as (select (case when exists (select 1 from n, regexp_split_to_table(n.nome, '\s+') t where char_length(t) >= 2) then 2 else 1 end) minimo)
  select case when n.nome = '' then n.dig <> ''
    else exists (select 1 from regexp_split_to_table(n.nome, '\s+') t where char_length(t) >= m.minimo and (' ' || n.dig || ' ') like ('% ' || t || ' %'))
      or (char_length(replace(n.dig, ' ', '')) >= 4 and position(replace(n.dig, ' ', '') in replace(n.nome, ' ', '')) > 0) end
  from n, m
$f$;

create or replace function public.rv_convite_geral_gerar(p_dias integer default 7, p_limite integer default 10)
 returns jsonb language plpgsql security definer set search_path to '' as $f$
declare v_token text := encode(extensions.gen_random_bytes(24), 'hex'); v_exp timestamptz;
begin
  perform public.rv_exigir_gestor();
  v_exp := now() + make_interval(days => least(greatest(coalesce(p_dias, 7), 1), 30));
  update public.rv_convites_imob set cancelado_em = now() where imob_id is null and cancelado_em is null and expira_em > now();
  insert into public.rv_convites_imob (imob_id, token_hash, criado_por, expira_em, limite)
  values (null, encode(extensions.digest(v_token, 'sha256'), 'hex'), lower(coalesce(public.app_meu_email(), '')), v_exp, least(greatest(coalesce(p_limite, 10), 1), 50));
  return jsonb_build_object('token', v_token, 'expira_em', v_exp);
end $f$;
create or replace function public.rv_convite_geral_cancelar() returns void language plpgsql security definer set search_path to '' as $f$
begin
  perform public.rv_exigir_gestor();
  update public.rv_convites_imob set cancelado_em = now() where imob_id is null and cancelado_em is null;
end $f$;
revoke all on function public.rv_convite_geral_gerar(integer, integer), public.rv_convite_geral_cancelar() from public, anon;
grant execute on function public.rv_convite_geral_gerar(integer, integer), public.rv_convite_geral_cancelar() to authenticated;

create or replace function public.rv_convite_geral_sinais() returns jsonb language sql stable security definer set search_path to '' as $f$
  with c as (select x.id from public.rv_convites_imob x where x.imob_id is null and x.cancelado_em is null and x.expira_em > now() order by x.criado_em desc limit 1),
  l as (select g.* from public.rv_convites_log g, c where g.convite_id = c.id),
  k as (select q.* from public.rv_cadastros_link q, c where q.convite_id = c.id),
  n as (select (select count(*) from l where evento = 'abriu') aberturas, (select count(distinct ip) from l where ip is not null) ips,
               (select count(*) from k where situacao = 'ativo') ativos, (select count(*) from k where situacao = 'pendente') pendentes,
               (select count(*) from k where motivo = 'nome_nao_bate') nome_nao_bate, (select count(*) from k where motivo = 'dominio_desconhecido') desconhecidos,
               (select count(*) from l where evento = 'limite') depois_do_limite, (select count(*) from l where evento = 'ja_cadastrado') ja_cadastrados,
               (select count(*) from public.rv_convites_log g where g.evento = 'bloqueio_ip' and g.em > now() - interval '7 days') bloqueios,
               (select max(q) from (select count(*) q from l where evento in ('criado', 'pendente') group by ip) z) max_por_ip)
  select case when (select count(*) from c) = 0 then null else jsonb_build_object('aberturas', n.aberturas, 'ips', n.ips, 'ativos', n.ativos, 'pendentes', n.pendentes,
    'nome_nao_bate', n.nome_nao_bate, 'desconhecidos', n.desconhecidos, 'ja_cadastrados', n.ja_cadastrados, 'bloqueios', n.bloqueios,
    'alertas', (select coalesce(jsonb_agg(a), '[]'::jsonb) from unnest(array[
      case when n.nome_nao_bate >= 1 then format('%s cadastro(s) com nome de imobiliária que não bate com o e-mail', n.nome_nao_bate) end,
      case when n.desconhecidos >= 10 then format('%s cadastros com e-mail de domínio desconhecido', n.desconhecidos) end,
      case when coalesce(n.max_por_ip, 0) >= 6 then format('%s cadastros vindos do mesmo aparelho/rede', n.max_por_ip) end,
      case when n.depois_do_limite >= 1 then format('%s tentativa(s) depois do limite por imobiliária', n.depois_do_limite) end,
      case when n.bloqueios >= 1 then format('%s bloqueio(s) por excesso de tentativas', n.bloqueios) end]) a where a is not null)) end from n
$f$;
revoke all on function public.rv_convite_geral_sinais() from public, anon, authenticated;

create or replace function public.rv_cadastro_link_abrir(p_token text, p_ip text, p_ua text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare c public.rv_convites_imob; v_usados int; v_nome text;
begin
  select * into c from public.rv_convites_imob x where x.token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
  if not found then
    insert into public.rv_convites_log (evento, ip, navegador, detalhe) values ('token_invalido', p_ip, left(p_ua, 300), left(coalesce(p_token, ''), 8) || '…');
    return jsonb_build_object('ok', false, 'codigo', 'invalido', 'message', 'Este link não é válido. Peça um novo link à Renova Vistorias.');
  end if;
  select i.nome into v_nome from public.portal_imobiliarias i where i.id = c.imob_id;
  if c.cancelado_em is not null then
    insert into public.rv_convites_log (convite_id, imob_id, evento, ip, navegador) values (c.id, c.imob_id, 'cancelado', p_ip, left(p_ua, 300));
    return jsonb_build_object('ok', false, 'codigo', 'cancelado', 'imob', v_nome, 'message', 'Este link foi substituído. Peça o link novo à Renova Vistorias.');
  end if;
  if c.expira_em <= now() then
    insert into public.rv_convites_log (convite_id, imob_id, evento, ip, navegador) values (c.id, c.imob_id, 'expirado', p_ip, left(p_ua, 300));
    return jsonb_build_object('ok', false, 'codigo', 'expirado', 'imob', v_nome, 'message', 'Este link venceu. Peça um novo link à Renova Vistorias.');
  end if;
  insert into public.rv_convites_log (convite_id, imob_id, evento, ip, navegador) values (c.id, c.imob_id, 'abriu', p_ip, left(p_ua, 300));
  if c.imob_id is null then return jsonb_build_object('ok', true, 'geral', true, 'expira_em', c.expira_em); end if;
  select count(*) into v_usados from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado';
  return jsonb_build_object('ok', true, 'geral', false, 'imob', v_nome, 'expira_em', c.expira_em, 'vagas', greatest(c.limite - v_usados, 0));
end $function$;

drop function if exists public.rv_cadastro_link_registrar(text, text, text, text, text, text);
create or replace function public.rv_cadastro_link_registrar(p_token text, p_nome text, p_email text, p_senha text, p_ip text, p_ua text, p_imob_nome text default null)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare
  c public.rv_convites_imob; v_usados int; v_imob text; v_alvo text; v_motivo text; v_ids text[];
  v_email text := lower(btrim(coalesce(p_email, ''))); v_nome text := left(btrim(regexp_replace(coalesce(p_nome, ''), '\s+', ' ', 'g')), 80);
  v_dig text := left(btrim(regexp_replace(coalesce(p_imob_nome, ''), '\s+', ' ', 'g')), 80);
  v_dom text; v_id uuid; v_ok boolean; v_ua text := left(coalesce(p_ua, ''), 300); v_geral boolean;
begin
  select * into c from public.rv_convites_imob x where x.token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex') for update;
  if not found then
    insert into public.rv_convites_log (evento, email, nome, ip, navegador, detalhe) values ('token_invalido', v_email, v_nome, p_ip, v_ua, 'tentativa de cadastro');
    return jsonb_build_object('ok', false, 'codigo', 'invalido', 'message', 'Este link não é válido. Peça um novo link à Renova Vistorias.');
  end if;
  v_geral := c.imob_id is null;
  if c.cancelado_em is not null or c.expira_em <= now() then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
    values (c.id, c.imob_id, case when c.cancelado_em is not null then 'cancelado' else 'expirado' end, v_email, v_nome, p_ip, v_ua, 'tentativa de cadastro');
    return jsonb_build_object('ok', false, 'codigo', 'expirado', 'message', 'Este link não está mais valendo. Peça um novo link à Renova Vistorias.');
  end if;
  if char_length(v_nome) < 3 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]{2,}$' or char_length(v_email) > 160
     or char_length(coalesce(p_senha, '')) < 8 or char_length(p_senha) > 72 or p_senha !~ '[A-Za-z]' or p_senha !~ '[0-9]'
     or (v_geral and char_length(v_dig) < 2) then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
    values (c.id, c.imob_id, 'invalido', v_email, v_nome, p_ip, v_ua, 'nome, imobiliária, e-mail ou senha fora da regra');
    return jsonb_build_object('ok', false, 'codigo', 'invalido_dados', 'message', case when v_geral
      then 'Confira os dados: nome completo, nome da imobiliária, e-mail válido e senha com pelo menos 8 caracteres, com letras e números.'
      else 'Confira os dados: nome completo, e-mail válido e senha com pelo menos 8 caracteres, com letras e números.' end);
  end if;
  if v_email like '%@renovavistoria.com.br' or exists (select 1 from public.gestores g where lower(g.email) = v_email)
     or exists (select 1 from public.portal_membros m where lower(m.email) = v_email) then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador) values (c.id, c.imob_id, 'email_renova', v_email, v_nome, p_ip, v_ua);
    return jsonb_build_object('ok', false, 'codigo', 'email_renova', 'message', 'Este e-mail é da equipe Renova. Use o e-mail da imobiliária.');
  end if;
  if exists (select 1 from auth.users u where lower(u.email) = v_email) then
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe) values (c.id, c.imob_id, 'ja_cadastrado', v_email, v_nome, p_ip, v_ua, nullif(v_dig, ''));
    return jsonb_build_object('ok', true, 'codigo', 'ja_cadastrado', 'message', 'Cadastro já realizado. Entre no portal com o seu e-mail e a sua senha.');
  end if;
  v_dom := split_part(v_email, '@', 2);
  if v_geral then
    select array_agg(i.id) into v_ids from public.portal_imobiliarias i where v_dom = any (public.rv_dominios_da_imob(i.id));
    if coalesce(cardinality(v_ids), 0) = 1 then
      v_alvo := v_ids[1];
      select i.nome into v_imob from public.portal_imobiliarias i where i.id = v_alvo;
      v_ok := public.rv_nome_imob_bate(v_dig, v_imob);
      v_motivo := case when v_ok then 'dominio_ok' else 'nome_nao_bate' end;
    else
      v_alvo := null; v_ok := false; v_motivo := 'dominio_desconhecido';
    end if;
    select count(*) into v_usados from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado'
       and ((v_alvo is not null and k.imob_id = v_alvo) or (v_alvo is null and k.imob_id is null and k.situacao = 'pendente'));
    if v_usados >= (case when v_alvo is null then 200 else c.limite end) then
      insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
      values (c.id, v_alvo, 'limite', v_email, v_nome, p_ip, v_ua, v_usados || ' cadastros · digitou "' || v_dig || '"');
      return jsonb_build_object('ok', false, 'codigo', 'limite', 'message', 'A sua imobiliária já atingiu o número de cadastros deste link. Fale com a Renova Vistorias para liberar mais.');
    end if;
  else
    v_alvo := c.imob_id;
    select i.nome into v_imob from public.portal_imobiliarias i where i.id = v_alvo;
    select count(*) into v_usados from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado';
    if v_usados >= c.limite then
      insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
      values (c.id, c.imob_id, 'limite', v_email, v_nome, p_ip, v_ua, v_usados || ' de ' || c.limite);
      return jsonb_build_object('ok', false, 'codigo', 'limite', 'message', 'Este link já atingiu o número de cadastros. Peça à Renova Vistorias para liberar mais.');
    end if;
    v_ok := v_dom = any (public.rv_dominios_da_imob(c.imob_id));
    v_motivo := case when v_ok then 'dominio_ok' else 'fora_do_dominio' end;
  end if;
  v_id := gen_random_uuid();
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data,
                          created_at, updated_at, confirmation_token, email_change, email_change_token_new, recovery_token)
  values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', v_email,
          extensions.crypt(p_senha, extensions.gen_salt('bf')), now(), '{"provider":"email","providers":["email"]}'::jsonb,
          jsonb_build_object('nome', v_nome, 'nome_pessoa', v_nome, 'tipo', 'imobiliaria', 'origem', 'link_cadastro_imob', 'imob_id', v_alvo),
          now(), now(), '', '', '', '');
  insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), v_id, v_id::text, jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true), 'email', null, now(), now());
  if v_ok then
    insert into public.portal_imob_acessos (user_id, imob_id, papel, financeiro, nome, criado_por)
    values (v_id, v_alvo, 'admin', false, v_nome, case when v_geral then 'link único de cadastro' else 'link de cadastro' end);
  end if;
  insert into public.rv_cadastros_link (convite_id, imob_id, user_id, email, nome, situacao, imob_digitada, motivo)
  values (c.id, v_alvo, v_id, v_email, v_nome, case when v_ok then 'ativo' else 'pendente' end, nullif(v_dig, ''), v_motivo);
  insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, ip, navegador, detalhe)
  values (c.id, v_alvo, case when v_ok then 'criado' else 'pendente' end, v_email, v_nome, p_ip, v_ua,
          'domínio ' || v_dom || case when v_geral then ' · digitou "' || v_dig || '"' else '' end
          || case v_motivo when 'nome_nao_bate' then ' · NOME NÃO BATE com ' || coalesce(v_imob, '?') when 'dominio_desconhecido' then ' · domínio desconhecido' when 'fora_do_dominio' then ' · fora do domínio' else '' end);
  return jsonb_build_object('ok', true, 'codigo', case when v_ok then 'criado' else 'pendente' end, 'imob', case when v_ok then v_imob end,
    'message', case when v_ok then 'Acesso criado. Você já pode entrar no portal.'
                    else 'Cadastro recebido. A Renova confere o seu vínculo com a imobiliária e libera o acesso em seguida.' end);
end $function$;
revoke all on function public.rv_cadastro_link_registrar(text, text, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.rv_cadastro_link_registrar(text, text, text, text, text, text, text) to service_role;

drop function if exists public.rv_cadastro_link_decidir(uuid, boolean);
create or replace function public.rv_cadastro_link_decidir(p_id uuid, p_aprovar boolean, p_imob text default null)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare k public.rv_cadastros_link; v_eu text := lower(coalesce(public.app_meu_email(), '')); v_imob text;
begin
  perform public.rv_exigir_gestor();
  select * into k from public.rv_cadastros_link where id = p_id for update;
  if not found then raise exception 'Cadastro não encontrado.' using errcode = 'P0002'; end if;
  if k.situacao <> 'pendente' then raise exception 'Este cadastro já foi decidido.' using errcode = 'P0001'; end if;
  if coalesce(p_aprovar, false) then
    v_imob := coalesce(nullif(p_imob, ''), k.imob_id);
    if v_imob is null or not exists (select 1 from public.portal_imobiliarias i where i.id = v_imob) then
      raise exception 'Escolha a imobiliária desta pessoa antes de aprovar.' using errcode = 'P0001';
    end if;
    if exists (select 1 from public.portal_imob_acessos a where a.user_id = k.user_id) then
      raise exception 'Este usuário já tem acesso a uma imobiliária.' using errcode = 'P0001';
    end if;
    insert into public.portal_imob_acessos (user_id, imob_id, papel, financeiro, nome, criado_por)
    values (k.user_id, v_imob, 'admin', false, k.nome, 'link de cadastro · aprovado por ' || v_eu);
    update public.rv_cadastros_link set situacao = 'ativo', imob_id = v_imob, decidido_por = v_eu, decidido_em = now() where id = p_id;
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, detalhe) values (k.convite_id, v_imob, 'aprovado', k.email, k.nome, 'por ' || v_eu);
  else
    if k.user_id is not null and not exists (select 1 from public.portal_imob_acessos a where a.user_id = k.user_id)
       and not exists (select 1 from public.gestores g join auth.users u on lower(u.email) = lower(g.email) where u.id = k.user_id) then
      delete from auth.users u where u.id = k.user_id and coalesce(u.raw_user_meta_data ->> 'origem', '') = 'link_cadastro_imob';
    end if;
    update public.rv_cadastros_link set situacao = 'recusado', decidido_por = v_eu, decidido_em = now() where id = p_id;
    insert into public.rv_convites_log (convite_id, imob_id, evento, email, nome, detalhe) values (k.convite_id, k.imob_id, 'recusado', k.email, k.nome, 'por ' || v_eu);
  end if;
  return jsonb_build_object('ok', true, 'situacao', case when coalesce(p_aprovar, false) then 'ativo' else 'recusado' end);
end $function$;
revoke all on function public.rv_cadastro_link_decidir(uuid, boolean, text) from public, anon;
grant execute on function public.rv_cadastro_link_decidir(uuid, boolean, text) to authenticated;

create or replace function public.rv_convites_imob_resumo() returns jsonb language plpgsql security definer set search_path to '' as $function$
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object(
    'geral', jsonb_build_object(
      'link', (select jsonb_build_object('expira_em', c.expira_em, 'limite', c.limite, 'criado_em', c.criado_em,
                 'usados', (select count(*) from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado'))
                 from public.rv_convites_imob c where c.imob_id is null and c.cancelado_em is null and c.expira_em > now() order by c.criado_em desc limit 1),
      'sinais', public.rv_convite_geral_sinais()),
    'imobs', coalesce((select jsonb_agg(jsonb_build_object('imob_id', i.id, 'nome', i.nome, 'regiao', i.regiao,
        'link', (select jsonb_build_object('expira_em', c.expira_em, 'limite', c.limite, 'criado_em', c.criado_em,
                   'usados', (select count(*) from public.rv_cadastros_link k where k.convite_id = c.id and k.situacao <> 'recusado'))
                   from public.rv_convites_imob c where c.imob_id = i.id and c.cancelado_em is null and c.expira_em > now() order by c.criado_em desc limit 1),
        'sinais', public.rv_convite_sinais(i.id),
        'logins', (select count(*) from public.portal_imob_acessos a where a.imob_id = i.id),
        'dominios', to_jsonb(public.rv_dominios_da_imob(i.id)),
        'cadastros', (select count(*) from public.rv_cadastros_link k where k.imob_id = i.id and k.situacao = 'ativo'),
        'pendentes', (select count(*) from public.rv_cadastros_link k where k.imob_id = i.id and k.situacao = 'pendente')) order by i.nome)
      from public.portal_imobiliarias i), '[]'::jsonb),
    'pendentes', coalesce((select jsonb_agg(jsonb_build_object('id', k.id, 'imob_id', k.imob_id,
        'imob', (select i.nome from public.portal_imobiliarias i where i.id = k.imob_id), 'imob_digitada', k.imob_digitada, 'motivo', k.motivo,
        'sugestao', case when k.imob_id is null then (select case when count(*) = 1 then min(i.id) end from public.portal_imobiliarias i
                                                        where public.rv_nome_limpo(k.imob_digitada) <> '' and public.rv_nome_imob_bate(k.imob_digitada, i.nome)) end,
        'nome', k.nome, 'email', k.email, 'criado_em', k.criado_em) order by k.criado_em)
      from public.rv_cadastros_link k where k.situacao = 'pendente'), '[]'::jsonb),
    'recentes', coalesce((select jsonb_agg(x) from (select jsonb_build_object('imob', (select i.nome from public.portal_imobiliarias i where i.id = k.imob_id),
        'nome', k.nome, 'email', k.email, 'situacao', k.situacao, 'criado_em', k.criado_em) x from public.rv_cadastros_link k order by k.criado_em desc limit 40) q), '[]'::jsonb));
end $function$;

-- ---------------------------------------------------------------------------------------------------------------------
-- 30/11/2026 (Tiago): (1) domínio de rede/franquia nunca serve de crachá (ex.: remax.com.br): tabela
-- rv_dominios_compartilhados, consultada por rv_dominios_da_imob. (2) Imobiliária nova com nome parecido com uma que já
-- existe só entra com CNPJ diferente: rv_imob_conferir_nova(p_nome, p_cnpj), chamada pela função de borda "cadastro".
-- (As definições estão aplicadas no banco; rv_dominios_da_imob também lê portal_imobiliarias.dominios.)
-- ---------------------------------------------------------------------------------------------------------------------
alter table public.portal_imobiliarias add column if not exists dominios text[] not null default '{}';
create table if not exists public.rv_dominios_compartilhados (dominio text primary key, motivo text, criado_em timestamptz not null default now());
alter table public.rv_dominios_compartilhados enable row level security;
revoke all on public.rv_dominios_compartilhados from anon, authenticated;
insert into public.rv_dominios_compartilhados (dominio, motivo) values ('remax.com.br', 'rede RE/MAX: o mesmo domínio serve a todas as franquias') on conflict do nothing;

-- ---------------------------------------------------------------------------------------------------------------------
-- 30/11/2026 (Tiago): avisos no sino para toda a equipe Renova (portal_notificacoes, para = 'equipe', tab 'cadastros'):
--   rv_cadastros_link (insert)   → "Novo usuário pelo link de cadastro" ou "Cadastro aguardando aprovação"
--   portal_imob_acessos (insert) → "Novo usuário de imobiliária" (cadastro manual) ou "Cadastro pelo link aprovado"
--   portal_imobiliarias (insert) → "Nova imobiliária cadastrada"
-- Funções rv_tg_aviso_cadastro_link, rv_tg_aviso_imob_acesso e rv_tg_aviso_imob_nova: aplicadas no banco. Nenhuma trava
-- o cadastro (erro vira warning). Só o sino: e-mail e WhatsApp continuam desligados.
-- ---------------------------------------------------------------------------------------------------------------------

-- 01/12/2026 (Tiago): aprovação por toda a equipe Renova, com imobiliária nova e liberação automática do domínio.
-- Função nova public.rv_cadastro_link_aprovar(p_id uuid, p_aprovar boolean, p_imob text, p_nova_imob text):
--   exige só rv_exigir_gestor (qualquer nível da equipe); p_nova_imob cria a imobiliária na hora (barra nome parecido
--   via rv_imob_conferir_nova); depois de aprovar, os pendentes do mesmo domínio (não gratuito, de uma só imobiliária)
--   entram junto, e os próximos entram sozinhos porque rv_dominios_da_imob lê os acessos. Recusa delega a
--   rv_cadastro_link_decidir, que fica só para isso. O portal (gestao/app.js, ligarLinksPend) chama a função nova.
