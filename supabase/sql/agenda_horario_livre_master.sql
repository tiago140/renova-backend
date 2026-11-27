-- ADM master agenda em qualquer horário (ex.: 13:30, 14:00, 15:00), fora da grade fixa e sem o limite de lotação
-- (Tiago, 27/11/2026). Para todos os outros, nada muda: grade 09:00…16:00 e limite por horário/período.
create or replace function public.rv_inicio_agendamento(p_dia date, p_hora text, p_acompanhada boolean)
returns text language plpgsql stable set search_path = '' as $$
declare h text := btrim(coalesce(p_hora, ''));
begin
  if p_acompanhada then
    if h ~ '^\d:\d\d$' then h := '0' || h; end if;
    if h = any (public.rv_horarios()) then
      return to_char(p_dia, 'YYYY-MM-DD') || 'T' || h;
    end if;
    if public.rv_eh_master() and h ~ '^([01]\d|2[0-3]):[0-5]\d$' then
      return to_char(p_dia, 'YYYY-MM-DD') || 'T' || h;
    end if;
    raise exception 'Vistoria acompanhada: escolha um dos horários 09:00, 10:30, 12:00, 13:00, 14:30 ou 16:00.'
      using errcode = '22023';
  end if;
  case public.app_sem_acento(h)
    when 'manha' then return 'Manhã';
    when 'tarde' then return 'Tarde';
    else raise exception 'Vistoria não acompanhada: escolha o período Manhã (9:00–11:30) ou Tarde (13:00–16:00).'
           using errcode = '22023';
  end case;
end $$;

create or replace function public.rv_conferir_capacidade(p_dia date, p_grupo text, p_inicio text, p_ignorar_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_slot text := public.rv_slot_de(p_inicio);
  v_grupo text := public.rv_grupo_de_regiao(p_grupo);
  v_lim integer;
  v_n integer;
  v_vist integer;
begin
  if v_slot is null or p_dia is null then return; end if;
  -- ADM master pode encaixar acima do limite (horário fora da grade ou lotado).
  if public.rv_eh_master() then return; end if;
  v_lim := case when v_slot in ('Manhã', 'Tarde') then public.rv_ajuste_int('limite_por_periodo')
                else public.rv_limite_horario(p_grupo) end;
  if v_lim is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended('rv_agenda|' || p_dia || '|' || coalesce(v_grupo, '') || '|' || v_slot, 0));
  select count(*) into v_n from public.portal_agenda a
   where a.dia = p_dia and public.rv_grupo_de_regiao(a.grupo) is not distinct from v_grupo
     and public.rv_slot_de(a.inicio) = v_slot and a.id is distinct from p_ignorar_id;
  if v_n >= v_lim then
    if v_slot in ('Manhã', 'Tarde') then
      raise exception 'Período % de % já tem % vistorias na região %. Escolha outro período ou dia.',
        v_slot, to_char(p_dia, 'DD/MM'), v_n, public.rv_rotulo_grupo(v_grupo) using errcode = 'P0001';
    end if;
    if v_lim = 0 then
      raise exception 'Não há vistoriador cadastrado na região % para vistoria acompanhada. Fale com o administrador da Renova.',
        public.rv_rotulo_grupo(v_grupo) using errcode = 'P0001';
    end if;
    v_vist := public.rv_vistoriadores_no_grupo(v_grupo);
    raise exception 'Horário % de % lotado na região %: já tem % vistorias acompanhadas e a região tem % vistoriador(es) (limite de % por horário). Escolha outro horário ou fale com o administrador da Renova.',
      v_slot, to_char(p_dia, 'DD/MM'), public.rv_rotulo_grupo(v_grupo), v_n, v_vist, v_lim using errcode = 'P0001';
  end if;
end $$;
