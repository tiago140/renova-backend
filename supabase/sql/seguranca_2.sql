-- Blindagem 2 (Tiago, 27/11/2026: "faça toda a proteção se fosse um hacker").
-- 1) Código no celular (MFA/TOTP) de verdade: quem marcar "exigir o código" (rv_mfa_obrigatorio) só tem poderes de
--    equipe/master com a sessão confirmada pelo código (aal2). Senha vazada sozinha não abre mais nada da equipe.
--    Tabela vazia = nada muda para ninguém; cada um liga para si no painel depois de cadastrar o código.
-- 2) Alerta de login de gestor/master vindo de um endereço de rede novo (a cada 10 min).
-- 3) Alerta de volume: alguém puxando laudos em massa (função chamada pelos servidores).

-- 1 ------------------------------------------------------------------------------------------------------------
create table if not exists public.rv_mfa_obrigatorio (
  email text primary key,
  desde timestamptz not null default now()
);
alter table public.rv_mfa_obrigatorio enable row level security;
revoke all on public.rv_mfa_obrigatorio from anon, authenticated;

-- true = esta sessão pode usar os poderes da conta (não exige o código, ou já confirmou o código nesta sessão)
create or replace function public.rv_mfa_ok()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(auth.jwt() ->> 'aal', 'aal1') = 'aal2'
      or not exists (select 1 from public.rv_mfa_obrigatorio o where o.email = lower(coalesce(auth.jwt() ->> 'email', '')))
$$;
grant execute on function public.rv_mfa_ok() to anon, authenticated;

-- portas de entrada dos poderes da equipe: agora também pedem rv_mfa_ok()
create or replace function public.is_gestor()
returns boolean language sql stable security definer set search_path to 'public' as $$
  select exists (
    select 1 from public.gestores g
     where g.email = lower(coalesce(auth.jwt() ->> 'email', ''))
       and coalesce((auth.jwt() -> 'user_metadata' ->> 'email_verified')::boolean, true)
  ) and public.rv_mfa_ok();
$$;

create or replace function public.portal_nivel_em(p text[])
returns boolean language sql stable security definer set search_path to 'public' as $$
  select coalesce((select g.papel = any(p) or g.papeis && p from gestores g where g.email = lower(coalesce(auth.jwt()->>'email',''))), false)
     and public.rv_mfa_ok()
$$;

create or replace function public.rv_eh_master()
returns boolean language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.rv_masters m where m.ativo and m.email = lower(btrim(coalesce(public.app_meu_email(), ''))))
     and public.rv_mfa_ok()
$$;

create or replace function public.app_eh_gestor()
returns boolean language sql stable security definer set search_path to '' as $$
  select coalesce(public.app_meu_email(), '') <> ''
     and (exists (select 1 from public.gestores g where lower(btrim(g.email)) = public.app_meu_email()) or public.rv_eh_master())
     and public.rv_mfa_ok()
$$;

create or replace function public.rv_gestor()
returns boolean language sql stable security definer set search_path to 'public' as $$
  select (exists(select 1 from rv_membros where user_id = auth.uid() and ativo and papel = 'gestor') or coalesce(public.portal_gestor(), false))
     and public.rv_mfa_ok()
$$;

-- situação do código para quem está logado (painel)
create or replace function public.rv_mfa_situacao()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'exigido', exists (select 1 from public.rv_mfa_obrigatorio o where o.email = lower(coalesce(auth.jwt() ->> 'email', ''))),
    'aal', coalesce(auth.jwt() ->> 'aal', 'aal1'),
    'fatores', (select count(*) from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified'))
$$;
revoke all on function public.rv_mfa_situacao() from public, anon;
grant execute on function public.rv_mfa_situacao() to authenticated;

-- ligar/desligar "exigir o código" para a PRÓPRIA conta. Ligar e desligar só com a sessão já confirmada pelo código
-- (aal2) e com um código cadastrado: ninguém se tranca para fora, e senha roubada não desliga a proteção.
create or replace function public.rv_mfa_exigir(p_ligar boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if v_email = '' then raise exception 'Entre de novo.' using errcode = '42501'; end if;
  if coalesce(auth.jwt() ->> 'aal', 'aal1') <> 'aal2' then
    raise exception 'Confirme o código do celular primeiro.' using errcode = '42501';
  end if;
  if not exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified') then
    raise exception 'Cadastre o código no celular primeiro.' using errcode = '42501';
  end if;
  if p_ligar then
    insert into public.rv_mfa_obrigatorio (email) values (v_email) on conflict do nothing;
  else
    delete from public.rv_mfa_obrigatorio where email = v_email;
  end if;
  perform public.rv_seguranca_registrar(case when p_ligar then 'mfa_exigido' else 'mfa_desligado' end,
                                        jsonb_build_object('email', v_email), not p_ligar);
  return public.rv_mfa_situacao();
end $$;
revoke all on function public.rv_mfa_exigir(boolean) from public, anon;
grant execute on function public.rv_mfa_exigir(boolean) to authenticated;

-- 2 ------------------------------------------------------------------------------------------------------------
create table if not exists public.rv_seguranca_ips (
  email text not null,
  ip text not null,
  primeiro timestamptz not null default now(),
  ultimo timestamptz not null default now(),
  primary key (email, ip)
);
alter table public.rv_seguranca_ips enable row level security;
revoke all on public.rv_seguranca_ips from anon, authenticated;

-- sessões novas de gestores e masters nos últimos 15 min: endereço nunca visto → alerta (o 1º de cada pessoa só
-- registra, sem alerta, para não disparar na estreia)
create or replace function public.rv_seguranca_sessoes()
returns integer language plpgsql security definer set search_path = '' as $$
declare s record; v_n int := 0; v_tem boolean;
begin
  for s in
    select distinct on (lower(u.email), host(x.ip)) lower(u.email) email, host(x.ip) ip, x.user_agent, x.created_at
      from auth.sessions x join auth.users u on u.id = x.user_id
     where x.created_at > now() - interval '15 minutes' and x.ip is not null
       and (exists (select 1 from public.gestores g where lower(g.email) = lower(u.email))
            or exists (select 1 from public.rv_masters m where m.ativo and lower(m.email) = lower(u.email)))
  loop
    select exists (select 1 from public.rv_seguranca_ips i where i.email = s.email) into v_tem;
    if exists (select 1 from public.rv_seguranca_ips i where i.email = s.email and i.ip = s.ip) then
      update public.rv_seguranca_ips set ultimo = now() where email = s.email and ip = s.ip;
    else
      insert into public.rv_seguranca_ips (email, ip) values (s.email, s.ip);
      insert into public.rv_seguranca_eventos (tipo, ip, quem, detalhe)
      values ('login_ip_novo', s.ip, s.email, jsonb_build_object('navegador', left(coalesce(s.user_agent, ''), 160), 'quando', s.created_at));
      if v_tem then
        perform public.rv_seguranca_registrar('login de ' || s.email || ' de um endereço novo',
          jsonb_build_object('ip', s.ip, 'navegador', left(coalesce(s.user_agent, ''), 160)), true);
      end if;
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;
revoke all on function public.rv_seguranca_sessoes() from public, anon, authenticated;

-- histórico dos últimos 90 dias como "já visto" (sem alerta)
insert into public.rv_seguranca_ips (email, ip, primeiro, ultimo)
select lower(u.email), host(x.ip), min(x.created_at), max(x.created_at)
  from auth.sessions x join auth.users u on u.id = x.user_id
 where x.ip is not null and x.created_at > now() - interval '90 days'
   and (exists (select 1 from public.gestores g where lower(g.email) = lower(u.email))
        or exists (select 1 from public.rv_masters m where m.ativo and lower(m.email) = lower(u.email)))
 group by 1, 2
on conflict do nothing;

select cron.unschedule('rv-seguranca-sessoes') where exists (select 1 from cron.job where jobname = 'rv-seguranca-sessoes');
select cron.schedule('rv-seguranca-sessoes', '*/10 * * * *', $$select public.rv_seguranca_sessoes()$$);

-- 3 ------------------------------------------------------------------------------------------------------------
-- conta quantas vezes p_email usou p_tipo nesta hora; passou de p_limite → registra e alerta (uma vez por hora).
-- Não bloqueia (para não travar trabalho legítimo); serve para descobrir cópia em massa.
create or replace function public.rv_seguranca_volume(p_email text, p_tipo text, p_limite int)
returns void language plpgsql security definer set search_path = '' as $$
declare v_n int;
begin
  insert into public.rv_publico_limite as l (chave, janela, n)
  values ('vol:' || p_tipo || ':' || lower(coalesce(p_email, '?')), date_trunc('hour', now()), 1)
  on conflict (chave, janela) do update set n = l.n + 1 returning l.n into v_n;
  if v_n = p_limite + 1 then
    perform public.rv_seguranca_registrar('volume alto de ' || p_tipo,
      jsonb_build_object('email', p_email, 'na_hora', v_n, 'limite', p_limite), true);
  end if;
end $$;
revoke all on function public.rv_seguranca_volume(text, text, int) from public, anon, authenticated;
grant execute on function public.rv_seguranca_volume(text, text, int) to service_role;
