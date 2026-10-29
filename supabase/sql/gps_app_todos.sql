-- GPS no painel (Grupo 4.1): o app só tinha a posição aceita de quem está em portal_membros ou na agenda do
-- portal. Quem entra no app com acesso próprio (sem cadastro no portal) e abre vistoria sem agendamento tinha
-- todas as posições recusadas ("Só vistoriadores enviam posição") e o mapa do painel ficava vazio.
-- Agora também vale quem tem vistoria no app atualizada nos últimos 2 dias. Aditivo (mesma função, regra a mais).
create or replace function public.rv_app_posicoes(p_pontos jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_email text := public.app_meu_email();
  p jsonb; v_lat double precision; v_lng double precision; v_em timestamptz; n_ok integer := 0; n_ign integer := 0;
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
    if v_lat is null or v_lng is null or abs(v_lat) > 90 or abs(v_lng) > 180 or (v_lat = 0 and v_lng = 0)
       or v_em > now() + interval '5 minutes' or v_em < now() - interval '48 hours' then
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
