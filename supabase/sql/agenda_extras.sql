-- Agendamento: serviços extras (vistoria de telhado, drone) e garantia obrigatória na entrada (Tiago, 25/11/2026).
--
-- 1) portal_agenda.extras: o que foi pedido além da vistoria ('telhado', 'drone'). Só SINALIZA no agendamento e na
--    agenda; a cobrança do telhado continua como está (entra quando a equipe inclui o ambiente "Vistoria de telhado"
--    na vistoria — telhado_cobranca.sql).
-- 2) Vistoria de ENTRADA não agenda sem a garantia locatícia ("Sem garantia" é uma escolha válida, mas tem que ser
--    feita). A regra fica em rv_validar_agendamento, usada só pelas três gravações do painel (rv_imob_agendar,
--    rv_salvar_agendamento e rv_imob_editar_agendamento); o portal antigo e as integrações não passam por ela.

alter table public.portal_agenda add column if not exists extras text[] not null default '{}';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'portal_agenda_extras_ok') then
    alter table public.portal_agenda add constraint portal_agenda_extras_ok check (extras <@ array['telhado', 'drone']::text[]);
  end if;
end $$;

-- JSON da tela → lista válida, sem repetição, na ordem fixa.
create or replace function public.rv_agenda_extras_validos(p jsonb)
returns text[] language sql immutable set search_path to '' as $$
  select coalesce(array_agg(x order by case x when 'telhado' then 1 else 2 end), '{}'::text[])
    from (select distinct lower(btrim(e)) as x
            from jsonb_array_elements_text(case when jsonb_typeof(p) = 'array' then p else '[]'::jsonb end) e) q
   where x in ('telhado', 'drone')
$$;

create or replace function public.rv_agenda_extras_texto(p text[])
returns text language sql immutable set search_path to '' as $$
  select coalesce(string_agg(case x when 'telhado' then 'Vistoria de telhado' when 'drone' then 'Drone' else x end, ' + '
                             order by case x when 'telhado' then 1 else 2 end), '')
    from unnest(coalesce(p, '{}'::text[])) x
$$;

-- Grava os extras de um agendamento. Equipe Renova: sempre. Imobiliária: no agendamento dela, enquanto ainda pode
-- editar (rv_imob_agenda_bloqueio — sem vistoriador, sem vistoria no app…).
create or replace function public.rv_agenda_extras_definir(p_agenda text, p_extras jsonb)
returns text[] language plpgsql security definer set search_path to '' as $$
declare
  a public.portal_agenda;
  v text[] := public.rv_agenda_extras_validos(p_extras);
  v_bloq text;
begin
  select x.* into a from public.portal_agenda x where x.id = p_agenda for update;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if not coalesce(public.app_eh_gestor(), false) then
    if not exists (select 1 from public.rv_minhas_imobs() m(id) where public.rv_agenda_da_imob(m.id, a.imob_id, a.empresa)) then
      raise exception 'Agendamento não encontrado.' using errcode = 'P0002';
    end if;
    v_bloq := public.rv_imob_agenda_bloqueio(a.id);
    if v_bloq is not null then raise exception '%', v_bloq using errcode = 'P0001'; end if;
  end if;
  if v is distinct from a.extras then
    update public.portal_agenda x set extras = v, atualizado = now() where x.id = a.id;
    perform public.rv_atrib_evento(a.id, 'extras', 'Extras do agendamento: ' || coalesce(nullif(public.rv_agenda_extras_texto(v), ''), 'nenhum'),
                                   nullif(public.app_meu_email(), ''));
  end if;
  return v;
end $$;

-- Validação comum das gravações do painel: + garantia obrigatória na ENTRADA.
create or replace function public.rv_validar_agendamento(p jsonb)
returns jsonb language plpgsql stable set search_path to '' as $$
declare
  v_tipo text := upper(public.app_sem_acento(btrim(coalesce(p ->> 'tipo', ''))));
  v_dia date;
  v_acomp boolean;
begin
  if v_tipo not in ('ENTRADA', 'SAIDA', 'REVISTORIA', 'CONSTATACAO') then
    raise exception 'Tipo inválido (ENTRADA, SAIDA, REVISTORIA ou CONSTATACAO).' using errcode = '22023';
  end if;
  begin
    v_dia := (p ->> 'dia')::date;
  exception when others then
    v_dia := null;
  end;
  if v_dia is null then raise exception 'Data inválida.' using errcode = '22023'; end if;
  v_acomp := v_tipo = 'SAIDA' or coalesce(nullif(p ->> 'acompanhada', '')::boolean, false);
  if nullif(p ->> 'mobilia', '') is not null and p ->> 'mobilia' not in ('sem', 'semi', 'mobiliado') then
    raise exception 'Mobília inválida (sem, semi ou mobiliado).' using errcode = '22023';
  end if;
  if nullif(p ->> 'chaves_local', '') is not null
     and p ->> 'chaves_local' not in ('imobiliaria', 'portaria', 'inquilino', 'cofre', 'outro') then
    raise exception 'Local das chaves inválido.' using errcode = '22023';
  end if;
  -- Entrada não agenda sem a garantia locatícia (Tiago, 25/11/2026).
  if v_tipo = 'ENTRADA' and public.rv_garantia_codigo(p ->> 'garantia') is null then
    raise exception 'Vistoria de entrada: informe a garantia locatícia (ou "Sem garantia").' using errcode = '22023';
  end if;
  return jsonb_build_object('tipo', v_tipo, 'dia', v_dia, 'acompanhada', v_acomp,
                            'inicio', public.rv_inicio_agendamento(v_dia, p ->> 'hora', v_acomp));
end $$;

revoke all on function public.rv_agenda_extras_validos(jsonb) from public, anon, authenticated;
revoke all on function public.rv_agenda_extras_texto(text[]) from public, anon, authenticated;
revoke all on function public.rv_agenda_extras_definir(text, jsonb) from public, anon;
grant execute on function public.rv_agenda_extras_definir(text, jsonb) to authenticated;
