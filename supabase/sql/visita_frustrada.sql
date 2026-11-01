-- VISITA FRUSTRADA (pedido do Tiago, 01/11/2026): o vistoriador foi e a vistoria não aconteceu (inquilino não apareceu
-- ou atrasou, chave não abre / sem acesso, imóvel impedido, cancelada na hora). Registrada no app com motivo, foto,
-- local e horário; entra sozinha no fechamento (portal_vistorias, frustrada = true) pelo valor da tabela de preços
-- (FRUSTRADA); o gestor corrige ou isenta, com motivo, e tudo fica no registro de alterações.
-- Aditivo: tabela nova, funções novas, políticas novas de Storage só para a pasta frustradas/. Nada existente muda.

create table if not exists public.rv_visitas_frustradas (
  id uuid primary key default gen_random_uuid(),
  agenda_id text not null references public.portal_agenda (id) on delete cascade,
  motivo text not null check (motivo in ('morador_ausente', 'sem_acesso', 'imovel_impedido', 'cancelada_na_hora')),
  obs text,
  foto_path text not null,
  lat double precision,
  lng double precision,
  dist_m integer,                              -- distância até o endereço do agendamento (quando há coordenadas)
  registrada_em timestamptz not null,          -- horário em que o vistoriador registrou (relógio do aparelho)
  criada_em timestamptz not null default now(),
  registrada_por text not null,
  situacao text not null default 'registrada' check (situacao in ('registrada', 'anulada')),
  cobrar boolean not null default true,        -- cobra a visita da imobiliária (padrão: sim, pelo motivo)
  cobranca_motivo text,                        -- por que o gestor mudou (isentou / voltou a cobrar / anulou)
  cobranca_por text,
  cobranca_em timestamptz,
  imob_id text,                                -- imobiliária cobrada (null = o gestor precisa escolher)
  fechamento_mes text,                         -- mês da linha em portal_vistorias (quando já lançada)
  unique (agenda_id)
);
create index if not exists rv_visitas_frustradas_em on public.rv_visitas_frustradas (criada_em desc);
create index if not exists rv_visitas_frustradas_imob on public.rv_visitas_frustradas (imob_id);

alter table public.rv_visitas_frustradas enable row level security;
revoke all on public.rv_visitas_frustradas from anon;
revoke insert, update, delete on public.rv_visitas_frustradas from authenticated;
grant select on public.rv_visitas_frustradas to authenticated;
drop policy if exists rv_frustradas_ler on public.rv_visitas_frustradas;
create policy rv_frustradas_ler on public.rv_visitas_frustradas for select to authenticated
  using ((select public.app_eh_gestor())
         or registrada_por = (select public.app_meu_email())
         or (imob_id is not null and imob_id in (select public.rv_minhas_imobs())));

-- Quem registra grava a foto em vistorias/frustradas/<agenda_id>/<arquivo>; só o vistoriador do agendamento (ou gestor).
create or replace function public.rv_pode_gravar_frustrada(p_agenda text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.portal_agenda a
                  where a.id = p_agenda
                    and (lower(btrim(coalesce(a.vist_email, ''))) = (select public.app_meu_email()) or public.app_eh_gestor()))
$$;
revoke all on function public.rv_pode_gravar_frustrada(text) from public, anon;
grant execute on function public.rv_pode_gravar_frustrada(text) to authenticated;

drop policy if exists rv_frustrada_storage_inserir on storage.objects;
create policy rv_frustrada_storage_inserir on storage.objects for insert to authenticated
  with check (bucket_id = 'vistorias' and (storage.foldername(name))[1] = 'frustradas'
              and public.rv_pode_gravar_frustrada((storage.foldername(name))[2]));
drop policy if exists rv_frustrada_storage_ler on storage.objects;
create policy rv_frustrada_storage_ler on storage.objects for select to authenticated
  using (bucket_id = 'vistorias' and (storage.foldername(name))[1] = 'frustradas'
         and (public.rv_pode_gravar_frustrada((storage.foldername(name))[2])
              or exists (select 1 from public.rv_visitas_frustradas f
                          where f.agenda_id = (storage.foldername(name))[2]
                            and f.imob_id is not null and f.imob_id in (select public.rv_minhas_imobs()))));

-- Texto sem acento/pontuação para casar o nome da imobiliária do agendamento (a agenda quase nunca traz imob_id).
create or replace function public.rv_chave_texto(t text)
returns text language sql immutable set search_path = '' as $$
  select regexp_replace(lower(translate(coalesce(t, ''), 'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇç',
                                                         'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCc')), '[^a-z0-9]', '', 'g')
$$;

-- Imobiliária cobrada: a do agendamento; senão a da revisão da vistoria; senão pelo nome (nome ou apelidos).
create or replace function public.rv_frustrada_imob(p_agenda text)
returns text language plpgsql stable security definer set search_path = '' as $$
declare
  ag public.portal_agenda;
  r text;
  n integer;
begin
  select a.* into ag from public.portal_agenda a where a.id = p_agenda;
  if not found then return null; end if;
  if nullif(ag.imob_id, '') is not null then return ag.imob_id; end if;
  select rv.imob_id into r from public.app_vistorias v join public.rv_revisoes rv on rv.vistoria_id = v.id
   where v.agenda_id = p_agenda and rv.imob_id is not null limit 1;
  if r is not null then return r; end if;
  if public.rv_chave_texto(ag.empresa) = '' then return null; end if;
  select count(*), min(i.id) into n, r from public.portal_imobiliarias i
   where public.rv_chave_texto(i.nome) = public.rv_chave_texto(ag.empresa)
      or exists (select 1 from unnest(coalesce(i.aliases, '{}'::text[])) al where public.rv_chave_texto(al) = public.rv_chave_texto(ag.empresa));
  return case when n = 1 then r else null end;
end $$;
revoke all on function public.rv_frustrada_imob(text) from public, anon, authenticated;

-- Lança (ou atualiza) a linha da visita frustrada no fechamento. Uma linha por agendamento: uid 'fr-<agenda>'.
create or replace function public.rv_frustrada_lancar(p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  f public.rv_visitas_frustradas;
  ag public.portal_agenda;
  v_mes text;
  v_nome text;
  v_d date;
  i int := 0;
begin
  select x.* into f from public.rv_visitas_frustradas x where x.id = p_id;
  if not found then return; end if;
  select a.* into ag from public.portal_agenda a where a.id = f.agenda_id;
  if not found or f.imob_id is null then return; end if;     -- sem imobiliária: o gestor escolhe e lança depois
  -- Regra do portal (mesDestino): a visita entra no fechamento do MÊS SEGUINTE ao dela (nunca antes do próximo mês de hoje);
  -- se o fechamento daquele mês já foi liberado/recebido/aprovado, vai para o próximo aberto. Já lançada: não muda de mês.
  if f.fechamento_mes is not null then
    v_mes := f.fechamento_mes;
  else
    v_d := (greatest(date_trunc('month', ag.dia::timestamp)::date, date_trunc('month', (now() at time zone 'America/Sao_Paulo'))::date) + interval '1 month')::date;
    v_mes := to_char(v_d, 'YYYY-MM');
    while i < 24 and exists (select 1 from public.portal_lotes l where l.mes = v_mes and l.imob_id = f.imob_id
                              and (l.liberado or l.recebido or l.aprovado)) loop
      v_d := (v_d + interval '1 month')::date; v_mes := to_char(v_d, 'YYYY-MM'); i := i + 1;
    end loop;
  end if;
  -- o fechamento do mês precisa existir (o portal só mostra linhas de um lote); linha nova reabre a conferência
  insert into public.portal_lotes (mes, imob_id, origem) values (v_mes, f.imob_id, 'portal') on conflict (mes, imob_id) do nothing;
  update public.portal_lotes set conferido = false, atualizado = now()
   where mes = v_mes and imob_id = f.imob_id and conferido and not (liberado or recebido or aprovado);
  select m.nome into v_nome from public.portal_membros m where lower(m.email) = lower(f.registrada_por) limit 1;
  insert into public.portal_vistorias (uid, mes, imob_id, empresa, imovel, inicio, tipo, frustrada, cobrar, vist, origem,
                                       atualizado, ativo, obs)
  values ('fr-' || f.agenda_id, v_mes, f.imob_id, ag.empresa, ag.imovel,
          coalesce(nullif(ag.inicio, ''), to_char(ag.dia, 'YYYY-MM-DD') || 'T09:00'), upper(coalesce(ag.tipo, 'ENTRADA')),
          true, (f.cobrar and f.situacao = 'registrada'), coalesce(v_nome, ag.vist_nome, f.registrada_por), 'app', now(),
          f.situacao = 'registrada', 'Visita frustrada (app): ' || f.motivo || coalesce(' · ' || nullif(f.obs, ''), ''))
  on conflict (mes, imob_id, uid) do update
     set frustrada = true, cobrar = excluded.cobrar, ativo = excluded.ativo, obs = excluded.obs, atualizado = now();
  update public.rv_visitas_frustradas set fechamento_mes = v_mes where id = f.id;
end $$;
revoke all on function public.rv_frustrada_lancar(uuid) from public, anon, authenticated;

create or replace function public.rv_frustrada_rotulo(p_motivo text)
returns text language sql immutable set search_path = '' as $$
  select case p_motivo
    when 'morador_ausente' then 'Inquilino/morador não apareceu ou atrasou'
    when 'sem_acesso' then 'Chave não abre / sem acesso ao imóvel'
    when 'imovel_impedido' then 'Imóvel não está pronto ou tem outro impedimento'
    when 'cancelada_na_hora' then 'Cancelada na hora pela imobiliária'
    else p_motivo end
$$;

-- Chamada do app (vistoriador do agendamento). Idempotente: registrar de novo devolve o que já existe.
create or replace function public.rv_app_frustrada_registrar(
  agenda_id text, motivo text, foto_path text, registrada_em timestamptz,
  obs text default null, lat double precision default null, lng double precision default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id text := rv_app_frustrada_registrar.agenda_id;
  eu text := nullif(public.app_meu_email(), '');
  ag public.portal_agenda;
  f public.rv_visitas_frustradas;
  v_dist integer;
  v_imob text;
  v_foto text := btrim(coalesce(rv_app_frustrada_registrar.foto_path, ''));
  v_existe boolean;
begin
  if eu is null then raise exception 'Sem login.' using errcode = '42501'; end if;
  select a.* into ag from public.portal_agenda a where a.id = v_id for update;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if lower(btrim(coalesce(ag.vist_email, ''))) <> eu and not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Esta vistoria não está atribuída a você.' using errcode = '42501';
  end if;
  if rv_app_frustrada_registrar.motivo not in ('morador_ausente', 'sem_acesso', 'imovel_impedido', 'cancelada_na_hora') then
    raise exception 'Escolha o motivo da visita frustrada.' using errcode = 'P0001';
  end if;
  if v_foto = '' or v_foto not like 'frustradas/' || v_id || '/%' then
    raise exception 'A foto da visita frustrada é obrigatória.' using errcode = 'P0001';
  end if;
  select x.* into f from public.rv_visitas_frustradas x where x.agenda_id = v_id;
  v_existe := found;
  if v_existe and f.situacao = 'registrada' then
    return jsonb_build_object('ok', true, 'id', f.id, 'repetido', true, 'cobrar', f.cobrar);
  end if;
  if exists (select 1 from public.app_vistorias v where v.agenda_id = v_id and v.status in ('finalizadaAguardandoEnvio', 'enviada')) then
    raise exception 'Esta vistoria já foi feita: não dá para marcar como frustrada.' using errcode = 'P0001';
  end if;
  if lat is not null and lng is not null and ag.geo_lat is not null and ag.geo_lng is not null then
    v_dist := round(6371000 * 2 * asin(least(1, sqrt(
        power(sin(radians(ag.geo_lat - lat) / 2), 2)
        + cos(radians(lat)) * cos(radians(ag.geo_lat)) * power(sin(radians(ag.geo_lng - lng) / 2), 2)))))::integer;
  end if;
  v_imob := public.rv_frustrada_imob(v_id);
  if v_existe then   -- reabre uma anulada
    update public.rv_visitas_frustradas
       set motivo = rv_app_frustrada_registrar.motivo, obs = nullif(btrim(coalesce(rv_app_frustrada_registrar.obs, '')), ''),
           foto_path = v_foto, lat = rv_app_frustrada_registrar.lat, lng = rv_app_frustrada_registrar.lng, dist_m = v_dist,
           registrada_em = coalesce(rv_app_frustrada_registrar.registrada_em, now()), registrada_por = eu,
           situacao = 'registrada', cobrar = true, imob_id = v_imob
     where id = f.id returning * into f;
  else
    insert into public.rv_visitas_frustradas (agenda_id, motivo, obs, foto_path, lat, lng, dist_m, registrada_em, registrada_por, imob_id)
    values (v_id, rv_app_frustrada_registrar.motivo, nullif(btrim(coalesce(rv_app_frustrada_registrar.obs, '')), ''), v_foto,
            rv_app_frustrada_registrar.lat, rv_app_frustrada_registrar.lng, v_dist,
            coalesce(rv_app_frustrada_registrar.registrada_em, now()), eu, v_imob)
    returning * into f;
  end if;
  perform public.rv_frustrada_lancar(f.id);
  perform public.rv_atrib_evento(v_id, 'frustrada', 'Visita frustrada: ' || public.rv_frustrada_rotulo(f.motivo), eu);
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', 'Visita frustrada' || coalesce(' · ' || ag.codigo_rv, ''),
          public.rv_frustrada_rotulo(f.motivo) || ' · ' || coalesce(ag.empresa, '') || ' · ' || coalesce(ag.imovel, '')
            || case when v_imob is null then ' · escolha a imobiliária para cobrar' else '' end,
          'agenda', v_id);
  return jsonb_build_object('ok', true, 'id', f.id, 'cobrar', f.cobrar, 'sem_imobiliaria', v_imob is null);
end $$;
revoke all on function public.rv_app_frustrada_registrar(text, text, text, timestamptz, text, double precision, double precision) from public, anon;
grant execute on function public.rv_app_frustrada_registrar(text, text, text, timestamptz, text, double precision, double precision) to authenticated;

-- Gestor: isentar, voltar a cobrar, anular o registro ou escolher a imobiliária. Sempre com motivo.
create or replace function public.rv_frustrada_corrigir(p_id uuid, p_cobrar boolean, p_motivo text,
                                                        p_anular boolean default false, p_imob text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  eu text := nullif(public.app_meu_email(), '');
  f public.rv_visitas_frustradas;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova corrige a cobrança da visita frustrada.' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_motivo, ''))) < 5 then
    raise exception 'Escreva o motivo da alteração.' using errcode = 'P0001';
  end if;
  select x.* into f from public.rv_visitas_frustradas x where x.id = p_id for update;
  if not found then raise exception 'Visita frustrada não encontrada.' using errcode = 'P0002'; end if;
  if nullif(btrim(coalesce(p_imob, '')), '') is not null then
    if not exists (select 1 from public.portal_imobiliarias i where i.id = btrim(p_imob)) then
      raise exception 'Imobiliária não encontrada.' using errcode = 'P0001';
    end if;
    f.imob_id := btrim(p_imob);
  end if;
  update public.rv_visitas_frustradas
     set cobrar = coalesce(p_cobrar, cobrar), situacao = case when p_anular then 'anulada' else 'registrada' end,
         imob_id = f.imob_id, cobranca_motivo = btrim(p_motivo), cobranca_por = eu, cobranca_em = now()
   where id = p_id returning * into f;
  perform public.rv_frustrada_lancar(f.id);
  select x.* into f from public.rv_visitas_frustradas x where x.id = p_id;   -- relê: o lançamento grava o mês do fechamento
  perform public.rv_atrib_evento(f.agenda_id, 'frustrada_corrigida',
    case when p_anular then 'Visita frustrada anulada: ' when f.cobrar then 'Visita frustrada cobrada: ' else 'Visita frustrada isenta: ' end
      || btrim(p_motivo), eu);
  return jsonb_build_object('ok', true, 'cobrar', f.cobrar, 'situacao', f.situacao, 'lancada', f.fechamento_mes is not null);
end $$;
revoke all on function public.rv_frustrada_corrigir(uuid, boolean, text, boolean, text) from public, anon;
grant execute on function public.rv_frustrada_corrigir(uuid, boolean, text, boolean, text) to authenticated;

-- Lista para o painel (gestor vê tudo; imobiliária só as dela; vistoriador as que registrou), com os dados da agenda.
create or replace function public.rv_frustradas_lista(p_de date default null, p_ate date default null)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.registrada_em desc), '[]'::jsonb) from (
    select f.id, f.agenda_id, f.motivo, public.rv_frustrada_rotulo(f.motivo) as motivo_rotulo, f.obs, f.foto_path, f.lat, f.lng,
           f.dist_m, f.registrada_em, f.registrada_por, f.situacao, f.cobrar, f.cobranca_motivo, f.cobranca_por, f.cobranca_em,
           f.imob_id, f.fechamento_mes, a.dia, a.tipo, a.imovel, a.empresa, a.codigo_rv,
           coalesce(a.vist_nome, f.registrada_por) as vistoriador,
           (select m.nome from public.portal_membros m where lower(m.email) = lower(f.registrada_por) limit 1) as vistoriador_nome
      from public.rv_visitas_frustradas f join public.portal_agenda a on a.id = f.agenda_id
     where (p_de is null or a.dia >= p_de) and (p_ate is null or a.dia <= p_ate)
       and (public.app_eh_gestor() or f.registrada_por = public.app_meu_email()
            or (f.imob_id is not null and f.imob_id in (select public.rv_minhas_imobs())))
  ) x
$$;
revoke all on function public.rv_frustradas_lista(date, date) from public, anon;
grant execute on function public.rv_frustradas_lista(date, date) to authenticated;

-- Registro de alterações (auditoria_alteracoes.sql): quem corrigiu a cobrança e quando.
drop trigger if exists aud_rv_visitas_frustradas on public.rv_visitas_frustradas;
create trigger aud_rv_visitas_frustradas after insert or update or delete on public.rv_visitas_frustradas
  for each row execute function public.rv_tg_auditar('agenda_id', '', '');
