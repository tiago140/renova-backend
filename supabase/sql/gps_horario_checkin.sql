-- GPS e check-in (LGPD e hora certa). Aditivo.
-- 1) rv_app_posicoes: o servidor também confere o horário do expediente
--    (6h–22h, horário de Brasília). Ponto fora disso é ignorado, mesmo que um
--    app antigo ou com vistoria esquecida aberta mande.
-- 2) rv_app_checkin_v2: igual ao rv_app_checkin, mas recebe a hora real do
--    check-in (p_em). Check-in feito sem internet e enviado depois fica com a
--    hora em que aconteceu, não com a hora do envio. Aceita até 48 h para trás.

create or replace function public.rv_app_posicoes(p_pontos jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_email text := public.app_meu_email();
  p jsonb; v_lat double precision; v_lng double precision; v_em timestamptz; n_ok integer := 0; n_ign integer := 0;
  v_hora integer;
begin
  if v_email = '' then raise exception 'Entre de novo no app.' using errcode = '42501'; end if;
  if not exists (select 1 from public.portal_membros m where lower(m.email) = v_email and coalesce(m.ativo, true))
     and not exists (select 1 from public.portal_agenda a where lower(a.vist_email) = v_email and a.dia >= current_date - 1)
     and not exists (select 1 from public.app_vistorias v where lower(v.vistoriador_email) = v_email
                       and v.atualizado_em > now() - interval '2 days') then
    raise exception 'Só vistoriadores enviam posição.' using errcode = '42501';
  end if;
  if p_pontos is null or jsonb_typeof(p_pontos) <> 'array' or jsonb_array_length(p_pontos) > 500 then
    raise exception 'Lote inválido (até 500 posições).' using errcode = '22023';
  end if;
  for p in select x from jsonb_array_elements(p_pontos) x order by x ->> 'em' loop
    v_lat := public.rv_num(p ->> 'lat'); v_lng := public.rv_num(p ->> 'lng');
    v_em := coalesce(public.rv_ts(p ->> 'em'), now());
    v_hora := extract(hour from v_em at time zone 'America/Sao_Paulo')::integer;
    if v_lat is null or v_lng is null or abs(v_lat) > 90 or abs(v_lng) > 180 or (v_lat = 0 and v_lng = 0)
       or v_em > now() + interval '5 minutes' or v_em < now() - interval '48 hours'
       or v_hora < 6 or v_hora >= 22 then
      n_ign := n_ign + 1; continue;
    end if;
    if exists (select 1 from public.rv_posicoes r where r.email = v_email and r.em between v_em - interval '50 seconds' and v_em + interval '50 seconds') then
      n_ign := n_ign + 1; continue;
    end if;
    insert into public.rv_posicoes (email, lat, lng, acc, bateria, velocidade, em, agenda_id, vistoria_id)
    values (v_email, v_lat, v_lng, public.rv_num(p ->> 'acc'),
            case when public.rv_num(p ->> 'bateria') between 0 and 100 then public.rv_num(p ->> 'bateria')::integer end,
            public.rv_num(p ->> 'velocidade'), v_em, nullif(p ->> 'agenda_id', ''),
            case when (p ->> 'vistoria_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (p ->> 'vistoria_id')::uuid end);
    n_ok := n_ok + 1;
  end loop;
  return jsonb_build_object('ok', true, 'gravadas', n_ok, 'ignoradas', n_ign);
end $function$;

create or replace function public.rv_app_checkin_v2(
  p_agenda_id text, p_tipo text, p_lat double precision, p_lng double precision,
  p_acc double precision default null, p_bateria integer default null, p_em timestamptz default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  r jsonb;
begin
  r := public.rv_app_checkin(p_agenda_id, p_tipo, p_lat, p_lng, p_acc, p_bateria);
  if p_em is not null and not coalesce((r ->> 'duplicado')::boolean, false)
     and p_em <= now() + interval '5 minutes' and p_em >= now() - interval '48 hours'
     and p_em < (r ->> 'em')::timestamptz - interval '1 minute' then
    update public.portal_checkins
       set em = p_em,
           obs = coalesce(obs, '') || ' · enviado depois (sem internet na hora)'
     where id = (r ->> 'id')::bigint;
    r := r || jsonb_build_object('em', p_em);
  end if;
  return r;
end $function$;

revoke execute on function public.rv_app_checkin_v2(text, text, double precision, double precision, double precision, integer, timestamptz) from public, anon;
grant execute on function public.rv_app_checkin_v2(text, text, double precision, double precision, double precision, integer, timestamptz) to authenticated;
