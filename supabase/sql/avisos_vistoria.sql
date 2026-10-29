-- Avisos da vistoria (28/10/2026). Aditivo: 2 tabelas, 1 coluna nova, 1 função de evento, 2 gatilhos.
--
-- Eventos:
--   "enviada"  -> a vistoria chegou ao servidor (primeira vez). Avisa só a equipe Renova.
--   "liberada" -> o laudo foi liberado (primeira vez). Avisa a imobiliária e a equipe Renova.
--
-- Canais:
--   portal   -> sino (portal_notificacoes). LIGADO.
--   email    -> fila em rv_avisos_fila. DESLIGADO em rv_avisos_config até conectar o provedor.
--   whatsapp -> fila em rv_avisos_fila. DESLIGADO em rv_avisos_config até conectar o provedor.
--
-- Nada disto pode travar o envio da vistoria nem a liberação: os gatilhos capturam erros e os
-- registram em rv_erro_registrar.
-- Não há envio real de e-mail/WhatsApp aqui: a fila fica com status 'aguardando_canal' até o
-- remetente ser ligado (função própria, quando as chaves forem conectadas).

alter table public.portal_imobiliarias add column if not exists whatsapp_avisos text;

create table if not exists public.rv_avisos_config (
  canal text primary key check (canal in ('email', 'whatsapp')),
  ligado boolean not null default false,
  atualizado_em timestamptz not null default now()
);
insert into public.rv_avisos_config (canal, ligado) values ('email', false), ('whatsapp', false)
  on conflict (canal) do nothing;

create table if not exists public.rv_avisos_fila (
  id bigint generated always as identity primary key,
  evento text not null check (evento in ('enviada', 'liberada')),
  vistoria_id uuid not null,
  canal text not null check (canal in ('portal', 'email', 'whatsapp')),
  destino text not null,
  imob_id text,
  assunto text not null default '',
  corpo text not null default '',
  status text not null default 'aguardando_canal' check (status in ('aguardando_canal', 'enviado', 'erro')),
  tentativas int not null default 0,
  erro text,
  criado_em timestamptz not null default now(),
  enviado_em timestamptz,
  unique (evento, vistoria_id, canal, destino)
);
create index if not exists rv_avisos_fila_status_idx on public.rv_avisos_fila (status, criado_em);

alter table public.rv_avisos_config enable row level security;
alter table public.rv_avisos_fila enable row level security;
revoke all on public.rv_avisos_config, public.rv_avisos_fila from anon, authenticated;

create or replace function public.rv_avisar_evento(p_evento text, p_vistoria uuid, p_imob text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  marcado bigint;
  codigo text;
  endereco text;
  quem text;
  nome_imob text;
  titulo text;
  texto text;
  r record;
begin
  select coalesce(rv.codigo_rv, 'Vistoria'), coalesce(v.endereco, ''), coalesce(v.vistoriador_email, '')
    into codigo, endereco, quem
    from (select 1) s
    left join public.app_vistorias v on v.id = p_vistoria
    left join public.rv_revisoes rv on rv.vistoria_id = p_vistoria;
  if p_evento = 'enviada' then
    titulo := 'Vistoria enviada';
    texto := codigo || ' · ' || endereco || ' · enviada por ' || quem;
  else
    select nome into nome_imob from public.portal_imobiliarias where id = p_imob;
    titulo := 'Laudo liberado';
    texto := codigo || ' · ' || endereco || coalesce(' · ' || nome_imob, '');
  end if;

  -- Trava: o evento vale uma vez por vistoria. A linha-marcador ('*') só entra na primeira vez.
  insert into public.rv_avisos_fila (evento, vistoria_id, canal, destino, imob_id, assunto, corpo, status, enviado_em)
  values (p_evento, p_vistoria, 'portal', '*', p_imob, titulo, texto, 'enviado', now())
  on conflict (evento, vistoria_id, canal, destino) do nothing
  returning id into marcado;
  if marcado is null then return; end if;

  -- Sino da equipe Renova (sempre).
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', titulo, texto, 'vistorias', p_vistoria::text);
  insert into public.rv_avisos_fila (evento, vistoria_id, canal, destino, imob_id, assunto, corpo, status, enviado_em)
  values (p_evento, p_vistoria, 'portal', 'equipe', p_imob, titulo, texto, 'enviado', now())
  on conflict (evento, vistoria_id, canal, destino) do nothing;

  -- E-mail da equipe Renova (masters ativos): fila, aguardando canal.
  insert into public.rv_avisos_fila (evento, vistoria_id, canal, destino, imob_id, assunto, corpo)
  select p_evento, p_vistoria, 'email', lower(m.email), p_imob, titulo, texto
    from public.rv_masters m where m.ativo
  on conflict (evento, vistoria_id, canal, destino) do nothing;

  if p_evento = 'liberada' and p_imob is not null then
    -- Sino da imobiliária.
    insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
    values ('imob:' || p_imob, titulo, texto, 'vistorias', p_vistoria::text);
    insert into public.rv_avisos_fila (evento, vistoria_id, canal, destino, imob_id, assunto, corpo, status, enviado_em)
    values (p_evento, p_vistoria, 'portal', 'imob:' || p_imob, p_imob, titulo, texto, 'enviado', now())
    on conflict (evento, vistoria_id, canal, destino) do nothing;

    -- E-mail: financeiro da imobiliária e usuários que acessam a imobiliária.
    insert into public.rv_avisos_fila (evento, vistoria_id, canal, destino, imob_id, assunto, corpo)
    select p_evento, p_vistoria, 'email', x.email, p_imob, titulo, texto
      from (
        select lower(i.email_fin) as email from public.portal_imobiliarias i
         where i.id = p_imob and i.email_fin is not null and i.email_fin <> ''
        union
        select lower(u.email::text) from public.portal_imob_acessos a
          join auth.users u on u.id = a.user_id
         where a.imob_id = p_imob and u.email is not null
      ) x
    on conflict (evento, vistoria_id, canal, destino) do nothing;

    -- WhatsApp: número de avisos da imobiliária (quando cadastrado).
    insert into public.rv_avisos_fila (evento, vistoria_id, canal, destino, imob_id, assunto, corpo)
    select p_evento, p_vistoria, 'whatsapp', i.whatsapp_avisos, p_imob, titulo, texto
      from public.portal_imobiliarias i
     where i.id = p_imob and i.whatsapp_avisos is not null and i.whatsapp_avisos <> ''
    on conflict (evento, vistoria_id, canal, destino) do nothing;
  end if;
exception when others then
  raise warning 'rv_avisar_evento: %', sqlerrm;
  perform public.rv_erro_registrar('rv_avisos_' || p_evento, p_vistoria, sqlstate || ': ' || sqlerrm);
end $$;

create or replace function public.rv_avisos_tg_vistoria()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.status not in ('finalizadaAguardandoEnvio', 'enviada') then return null; end if;
  if tg_op = 'UPDATE' and old.status = new.status then return null; end if;
  perform public.rv_avisar_evento('enviada', new.id, null);
  return null;
end $$;

create or replace function public.rv_avisos_tg_revisao()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao <> 'liberada' or old.situacao = 'liberada' then return null; end if;
  perform public.rv_avisar_evento('liberada', new.vistoria_id, new.imob_id);
  return null;
end $$;

drop trigger if exists rv_avisos_vistoria on public.app_vistorias;
create trigger rv_avisos_vistoria after insert or update of status on public.app_vistorias
  for each row execute function public.rv_avisos_tg_vistoria();

drop trigger if exists rv_avisos_revisao on public.rv_revisoes;
create trigger rv_avisos_revisao after update of situacao on public.rv_revisoes
  for each row execute function public.rv_avisos_tg_revisao();

revoke execute on function public.rv_avisar_evento(text, uuid, text), public.rv_avisos_tg_vistoria(),
  public.rv_avisos_tg_revisao() from public, anon, authenticated;
