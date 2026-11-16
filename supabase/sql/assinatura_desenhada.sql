-- Assinatura desenhada do vistoriador e da Renova (Tiago, 16/11/2026).
-- 1) Cada vistoriador cadastra a assinatura UMA vez (desenha no app, aceita o termo). Fica com histórico: refazer cria
--    uma versão nova; a antiga não é apagada (laudos já assinados continuam com a versão da época).
-- 2) Em cada vistoria ele ASSINA AO CONCLUIR ("Assinar e concluir", confirmando com a digital ou a senha do celular).
--    O registro guarda quem, quando, onde, em qual aparelho, por qual método e a versão da assinatura.
-- 3) A Renova tem a assinatura da empresa (cadastrada por um master); entra no laudo na liberação.
-- Ninguém assina por outro: rv_assinar_vistoria só grava para a conta de quem chamou, e só se a vistoria é dela
-- (vistoriador da vistoria ou membro da equipe). O desenho só sai dentro do laudo (as tabelas não têm política de
-- leitura: tudo passa pelas funções abaixo ou pela service role do gerador do laudo).
-- O desenho: tracos = [[[x,y],...],...] com x e y entre 0 e 1 (y para baixo), numa caixa de proporção 3:1.

-- (as tabelas chamam "rubricas" porque public.rv_assinaturas já existe: é a assinatura das partes pelo link)
create table if not exists public.rv_rubricas (
  id uuid primary key default gen_random_uuid(),
  dono text not null,                       -- e-mail do vistoriador (minúsculas) ou 'renova'
  versao int not null,
  tracos jsonb not null,
  termo_versao text not null,
  aparelho text,
  ativa boolean not null default true,
  criada_em timestamptz not null default now(),
  criada_por text,
  unique (dono, versao)
);
create unique index if not exists rv_rubricas_ativa on public.rv_rubricas (dono) where ativa;

create table if not exists public.rv_rubricas_laudo (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null,
  dono text not null,
  papel text not null check (papel in ('vistoriador', 'renova')),
  assinatura_id uuid not null references public.rv_rubricas (id),
  assinado_em timestamptz not null default now(),
  metodo text,                              -- bloqueio (digital/PIN do celular) | toque (celular sem bloqueio) | liberacao (Renova)
  lat double precision,
  lng double precision,
  aparelho text,
  conteudo_hash text,                       -- impressão do conteúdo da vistoria no momento da assinatura
  registrado_em timestamptz not null default now(),
  unique (vistoria_id, dono)
);
create index if not exists rv_rubricas_laudo_vistoria on public.rv_rubricas_laudo (vistoria_id);

alter table public.rv_rubricas enable row level security;
alter table public.rv_rubricas_laudo enable row level security;
revoke all on public.rv_rubricas, public.rv_rubricas_laudo from anon, authenticated;

-- Versão do termo em vigor (o app mostra o texto e manda de volta a versão aceita).
create or replace function public.rv_assinatura_termo_versao()
returns text language sql immutable set search_path = '' as $$ select '2026-11-16'::text $$;

-- Confere o desenho: 1 a 60 traços, 12 a 6000 pontos, coordenadas entre 0 e 1.
create or replace function public.rv_assinatura_tracos_ok(p jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare t jsonb; pt jsonb; n int := 0;
begin
  if p is null or jsonb_typeof(p) <> 'array' or jsonb_array_length(p) not between 1 and 60 then return false; end if;
  for t in select * from jsonb_array_elements(p) loop
    if jsonb_typeof(t) <> 'array' then return false; end if;
    for pt in select * from jsonb_array_elements(t) loop
      if jsonb_typeof(pt) <> 'array' or jsonb_array_length(pt) <> 2 then return false; end if;
      if (pt ->> 0)::numeric not between 0 and 1 or (pt ->> 1)::numeric not between 0 and 1 then return false; end if;
      n := n + 1;
    end loop;
  end loop;
  return n between 12 and 6000;
exception when others then return false;
end $$;

create or replace function public.rv_assinatura_gravar(p_dono text, p_tracos jsonb, p_termo text, p_aparelho text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_versao int; v_id uuid;
begin
  if not public.rv_assinatura_tracos_ok(p_tracos) then
    raise exception 'Assinatura inválida: desenhe de novo, ocupando bem o espaço.' using errcode = '22023';
  end if;
  if coalesce(p_termo, '') <> public.rv_assinatura_termo_versao() then
    raise exception 'O termo de uso da assinatura mudou. Atualize o aplicativo e aceite o termo de novo.' using errcode = '22023';
  end if;
  update public.rv_rubricas set ativa = false where dono = p_dono and ativa;
  select coalesce(max(versao), 0) + 1 into v_versao from public.rv_rubricas where dono = p_dono;
  insert into public.rv_rubricas (dono, versao, tracos, termo_versao, aparelho, criada_por)
  values (p_dono, v_versao, p_tracos, p_termo, left(coalesce(p_aparelho, ''), 120), public.app_meu_email())
  returning id into v_id;
  return jsonb_build_object('tem', true, 'versao', v_versao, 'criada_em', now(), 'tracos', p_tracos,
                            'termo_versao', public.rv_assinatura_termo_versao());
end $$;
revoke all on function public.rv_assinatura_gravar(text, jsonb, text, text) from public, anon, authenticated;

-- App: a minha assinatura em vigor (ou tem=false).
create or replace function public.rv_assinatura_minha()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select jsonb_build_object('tem', true, 'versao', a.versao, 'criada_em', a.criada_em, 'tracos', a.tracos,
                               'termo_versao', public.rv_assinatura_termo_versao())
       from public.rv_rubricas a where a.dono = public.app_meu_email() and a.ativa and public.app_meu_email() <> ''),
    jsonb_build_object('tem', false, 'termo_versao', public.rv_assinatura_termo_versao()))
$$;

-- App: cadastrar (ou refazer) a minha assinatura.
create or replace function public.rv_assinatura_cadastrar(p_tracos jsonb, p_termo text, p_aparelho text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(public.app_meu_email(), '') = '' then
    raise exception 'Entre no aplicativo para cadastrar a assinatura.' using errcode = '42501';
  end if;
  return public.rv_assinatura_gravar(public.app_meu_email(), p_tracos, p_termo, p_aparelho);
end $$;

-- Painel: assinatura da empresa (só master).
create or replace function public.rv_assinatura_renova_cadastrar(p_tracos jsonb, p_termo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not coalesce(public.rv_eh_master(), false) then
    raise exception 'Só o administrador master cadastra a assinatura da Renova.' using errcode = '42501';
  end if;
  return public.rv_assinatura_gravar('renova', p_tracos, p_termo, 'painel');
end $$;

create or replace function public.rv_assinatura_renova()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select jsonb_build_object('tem', true, 'versao', a.versao, 'criada_em', a.criada_em, 'tracos', a.tracos,
                               'por', a.criada_por, 'termo_versao', public.rv_assinatura_termo_versao())
       from public.rv_rubricas a where a.dono = 'renova' and a.ativa and public.app_eh_gestor()),
    jsonb_build_object('tem', false, 'termo_versao', public.rv_assinatura_termo_versao()))
$$;

-- App: assinar a vistoria ao concluir. Só a própria conta, só vistoria dela, só com assinatura cadastrada.
-- Assinar de novo (vistoria reaberta e concluída outra vez) atualiza o registro.
create or replace function public.rv_assinar_vistoria(
  p_vistoria uuid, p_metodo text, p_assinado_em timestamptz default null, p_lat double precision default null,
  p_lng double precision default null, p_aparelho text default null, p_hash text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := public.app_meu_email();
  v_ass uuid;
  v_quando timestamptz := least(coalesce(p_assinado_em, now()), now());
begin
  if coalesce(me, '') = '' then raise exception 'Entre no aplicativo para assinar.' using errcode = '42501'; end if;
  if not (exists (select 1 from public.app_vistorias v where v.id = p_vistoria and lower(v.vistoriador_email) = me)
          or exists (select 1 from public.rv_equipe_vistoria e where e.vistoria_id = p_vistoria and e.situacao = 'ativa' and me = any (e.membros))) then
    raise exception 'Esta vistoria não é sua.' using errcode = '42501';
  end if;
  select a.id into v_ass from public.rv_rubricas a where a.dono = me and a.ativa;
  if v_ass is null then
    raise exception 'Cadastre a sua assinatura no aplicativo antes de assinar a vistoria.' using errcode = 'P0001';
  end if;
  insert into public.rv_rubricas_laudo as x (vistoria_id, dono, papel, assinatura_id, assinado_em, metodo, lat, lng, aparelho, conteudo_hash)
  values (p_vistoria, me, 'vistoriador', v_ass, v_quando,
          case when p_metodo in ('bloqueio', 'biometria', 'senha', 'toque') then p_metodo else 'toque' end,
          p_lat, p_lng, left(coalesce(p_aparelho, ''), 120), left(coalesce(p_hash, ''), 200))
  on conflict (vistoria_id, dono) do update
     set assinatura_id = excluded.assinatura_id, assinado_em = excluded.assinado_em, metodo = excluded.metodo,
         lat = excluded.lat, lng = excluded.lng, aparelho = excluded.aparelho, conteudo_hash = excluded.conteudo_hash,
         registrado_em = now();
  return jsonb_build_object('ok', true, 'assinado_em', v_quando);
end $$;

-- Painel (equipe Renova): quem já cadastrou a assinatura. Sem o desenho.
create or replace function public.rv_assinaturas_painel()
returns table (email text, nome text, tem boolean, versao int, criada_em timestamptz, laudos_assinados bigint)
language sql stable security definer set search_path = '' as $$
  select lower(m.email), m.nome, a.id is not null, a.versao, a.criada_em,
         (select count(*) from public.rv_rubricas_laudo l where l.dono = lower(m.email))
    from public.portal_membros m
    left join public.rv_rubricas a on a.dono = lower(m.email) and a.ativa
   where public.app_eh_gestor() and m.ativo and m.papel = 'vistoriador'
   order by m.nome
$$;

-- Gerador do laudo (service role): as assinaturas da vistoria, com o desenho. A da Renova é registrada na primeira
-- vez que o laudo liberado é gerado (fica presa à versão da assinatura daquele momento).
create or replace function public.rv_assinaturas_da_vistoria(p_vistoria uuid, p_liberada_em timestamptz default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_ass uuid;
begin
  if p_liberada_em is not null
     and not exists (select 1 from public.rv_rubricas_laudo l where l.vistoria_id = p_vistoria and l.dono = 'renova') then
    select a.id into v_ass from public.rv_rubricas a where a.dono = 'renova' and a.ativa;
    if v_ass is not null then
      insert into public.rv_rubricas_laudo (vistoria_id, dono, papel, assinatura_id, assinado_em, metodo)
      values (p_vistoria, 'renova', 'renova', v_ass, p_liberada_em, 'liberacao')
      on conflict (vistoria_id, dono) do nothing;
    end if;
  end if;
  return coalesce((select jsonb_object_agg(l.dono, jsonb_build_object('assinado_em', l.assinado_em, 'metodo', l.metodo,
                                                                    'tracos', a.tracos, 'versao', a.versao))
                     from public.rv_rubricas_laudo l join public.rv_rubricas a on a.id = l.assinatura_id
                    where l.vistoria_id = p_vistoria), '{}'::jsonb);
end $$;

revoke all on function public.rv_assinatura_minha() from public, anon;
revoke all on function public.rv_assinatura_cadastrar(jsonb, text, text) from public, anon;
revoke all on function public.rv_assinatura_renova_cadastrar(jsonb, text) from public, anon;
revoke all on function public.rv_assinatura_renova() from public, anon;
revoke all on function public.rv_assinar_vistoria(uuid, text, timestamptz, double precision, double precision, text, text) from public, anon;
revoke all on function public.rv_assinaturas_painel() from public, anon;
revoke all on function public.rv_assinaturas_da_vistoria(uuid, timestamptz) from public, anon, authenticated;
grant execute on function public.rv_assinatura_minha() to authenticated;
grant execute on function public.rv_assinatura_cadastrar(jsonb, text, text) to authenticated;
grant execute on function public.rv_assinatura_renova_cadastrar(jsonb, text) to authenticated;
grant execute on function public.rv_assinatura_renova() to authenticated;
grant execute on function public.rv_assinar_vistoria(uuid, text, timestamptz, double precision, double precision, text, text) to authenticated;
grant execute on function public.rv_assinaturas_painel() to authenticated;
grant execute on function public.rv_assinaturas_da_vistoria(uuid, timestamptz) to service_role;
grant execute on function public.rv_assinatura_termo_versao() to authenticated, service_role;
