-- Avisos da Renova para os vistoriadores, com pop-up no app (Tiago, 25/11/2026).
--
-- A equipe escreve o aviso no painel (Operação › "Enviar aviso aos vistoriadores"): para todos ou para alguns.
-- O app pergunta por avisos (rv_app_avisos) ao abrir, ao voltar para a tela, a cada minuto enquanto está aberto e
-- na tarefa de segundo plano (~15 min com o app fechado): cada aviso novo vira notificação do celular e um pop-up
-- no app com o botão "Entendi" (rv_app_aviso_visto). O painel mostra quem recebeu e quem viu.
-- Sem Firebase: com o app fechado o aviso chega na próxima conferência de segundo plano, não na hora.

create table if not exists public.rv_avisos_app (
  id uuid primary key default gen_random_uuid(),
  titulo text not null check (char_length(btrim(titulo)) between 1 and 80),
  texto text not null check (char_length(btrim(texto)) between 1 and 600),
  para text[] not null default '{}', -- vazio = todos os vistoriadores; senão, os e-mails (minúsculos)
  criado_por text not null,
  criado_em timestamptz not null default now(),
  expira_em timestamptz not null,
  cancelado_em timestamptz
);
create table if not exists public.rv_avisos_app_vistos (
  aviso_id uuid not null references public.rv_avisos_app (id) on delete cascade,
  email text not null,
  recebido_em timestamptz not null default now(), -- o app buscou (a notificação apareceu)
  visto_em timestamptz,                           -- tocou em "Entendi"
  primary key (aviso_id, email)
);
create index if not exists rv_avisos_app_validos_idx on public.rv_avisos_app (expira_em) where cancelado_em is null;
alter table public.rv_avisos_app enable row level security;
alter table public.rv_avisos_app_vistos enable row level security;
revoke all on public.rv_avisos_app from anon, authenticated;
revoke all on public.rv_avisos_app_vistos from anon, authenticated;

-- ---------- Painel (equipe Renova) ----------
create or replace function public.rv_aviso_app_enviar(p_titulo text, p_texto text, p_para text[] default '{}', p_horas integer default 24)
returns uuid language plpgsql security definer set search_path to '' as $$
declare
  v_id uuid;
  v_para text[];
  v_titulo text := nullif(btrim(coalesce(p_titulo, '')), '');
  v_texto text := nullif(btrim(coalesce(p_texto, '')), '');
begin
  perform public.rv_exigir_gestor();
  if v_texto is null then raise exception 'Escreva a mensagem do aviso.' using errcode = '22023'; end if;
  if char_length(v_texto) > 600 then raise exception 'Mensagem com no máximo 600 caracteres.' using errcode = '22023'; end if;
  v_titulo := left(coalesce(v_titulo, 'Aviso da Renova'), 80);
  select coalesce(array_agg(distinct lower(btrim(e))), '{}'::text[]) into v_para
    from unnest(coalesce(p_para, '{}'::text[])) e where btrim(coalesce(e, '')) <> '';
  insert into public.rv_avisos_app (titulo, texto, para, criado_por, expira_em)
  values (v_titulo, v_texto, v_para, coalesce(nullif(public.app_meu_email(), ''), 'equipe'),
          now() + make_interval(hours => least(greatest(coalesce(p_horas, 24), 1), 168)))
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.rv_aviso_app_cancelar(p_id uuid)
returns void language plpgsql security definer set search_path to '' as $$
begin
  perform public.rv_exigir_gestor();
  update public.rv_avisos_app set cancelado_em = now() where id = p_id and cancelado_em is null;
end $$;

-- Últimos avisos, com quem recebeu e quem viu.
create or replace function public.rv_avisos_app_lista(p_limite integer default 30)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
  perform public.rv_exigir_gestor();
  return coalesce((
    select jsonb_agg(to_jsonb(q) order by q.criado_em desc)
      from (select a.id, a.titulo, a.texto, a.para, a.criado_por, a.criado_em, a.expira_em, a.cancelado_em,
                   (a.cancelado_em is null and a.expira_em > now()) as ativo,
                   (select count(*) from public.rv_avisos_app_vistos v where v.aviso_id = a.id) as recebidos,
                   (select count(*) from public.rv_avisos_app_vistos v where v.aviso_id = a.id and v.visto_em is not null) as vistos,
                   coalesce((select jsonb_agg(jsonb_build_object(
                                      'email', v.email,
                                      'nome', (select m.nome from public.portal_membros m where lower(m.email) = v.email limit 1),
                                      'recebido_em', v.recebido_em, 'visto_em', v.visto_em) order by v.recebido_em)
                               from public.rv_avisos_app_vistos v where v.aviso_id = a.id), '[]'::jsonb) as quem
              from public.rv_avisos_app a
             order by a.criado_em desc
             limit least(greatest(coalesce(p_limite, 30), 1), 100)) q), '[]'::jsonb);
end $$;

-- ---------- App (vistoriador logado) ----------
-- Avisos que ainda valem para mim e que eu ainda não marquei como visto. Buscar já registra o "recebido".
create or replace function public.rv_app_avisos()
returns jsonb language plpgsql security definer set search_path to '' as $$
declare
  v_eu text := lower(btrim(coalesce(public.app_meu_email(), '')));
  v_res jsonb;
begin
  if v_eu = '' or not exists (select 1 from public.portal_membros m where lower(m.email) = v_eu) then return '[]'::jsonb; end if;
  insert into public.rv_avisos_app_vistos (aviso_id, email)
  select a.id, v_eu from public.rv_avisos_app a
   where a.cancelado_em is null and a.expira_em > now() and (a.para = '{}' or v_eu = any (a.para))
  on conflict (aviso_id, email) do nothing;
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'titulo', a.titulo, 'texto', a.texto, 'em', a.criado_em) order by a.criado_em), '[]'::jsonb)
    into v_res
    from public.rv_avisos_app a
    join public.rv_avisos_app_vistos v on v.aviso_id = a.id and v.email = v_eu
   where a.cancelado_em is null and a.expira_em > now() and v.visto_em is null;
  return v_res;
end $$;

create or replace function public.rv_app_aviso_visto(p_id uuid)
returns void language plpgsql security definer set search_path to '' as $$
declare v_eu text := lower(btrim(coalesce(public.app_meu_email(), '')));
begin
  if v_eu = '' then return; end if;
  update public.rv_avisos_app_vistos set visto_em = now() where aviso_id = p_id and email = v_eu and visto_em is null;
end $$;

revoke all on function public.rv_aviso_app_enviar(text, text, text[], integer) from public, anon;
revoke all on function public.rv_aviso_app_cancelar(uuid) from public, anon;
revoke all on function public.rv_avisos_app_lista(integer) from public, anon;
revoke all on function public.rv_app_avisos() from public, anon;
revoke all on function public.rv_app_aviso_visto(uuid) from public, anon;
grant execute on function public.rv_aviso_app_enviar(text, text, text[], integer) to authenticated;
grant execute on function public.rv_aviso_app_cancelar(uuid) to authenticated;
grant execute on function public.rv_avisos_app_lista(integer) to authenticated;
grant execute on function public.rv_app_avisos() to authenticated;
grant execute on function public.rv_app_aviso_visto(uuid) to authenticated;
