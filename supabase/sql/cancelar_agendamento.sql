-- Cancelar vistoria (Tiago, 26/11/2026). Enquanto está pendente (o vistoriador ainda não aceitou nem começou), a equipe
-- Renova e a própria imobiliária cancelam pelo painel. Depois que o vistoriador puxou, só ele cancela, pelo app.
-- A vistoria cancelada sai da agenda de verdade (libera o horário e some do app), mas fica guardada em
-- rv_agendas_canceladas e aparece no painel em laranja forte, com quem cancelou, quando e o motivo.

create table if not exists public.rv_agendas_canceladas (
  id text primary key,                -- o id que o agendamento tinha
  dia date,
  inicio text,
  tipo text,
  imovel text,
  bairro text,
  cidade text,
  imob_id text,
  empresa text,
  codigo_rv text,
  codigo_cliente text,
  vist_nome text,
  dados jsonb not null,               -- a linha inteira de portal_agenda (e as atribuições) como estavam
  motivo text,
  por text not null,
  por_tipo text not null,             -- renova | imobiliaria
  em timestamptz not null default now()
);
create index if not exists rv_agendas_canceladas_dia on public.rv_agendas_canceladas (dia);
alter table public.rv_agendas_canceladas enable row level security;
revoke all on public.rv_agendas_canceladas from anon, authenticated;

-- Por que não dá para cancelar pelo painel (null = pode).
create or replace function public.rv_cancelar_bloqueio(p_agenda text)
returns text language sql stable security definer set search_path = '' as $$
  select case
    when exists (select 1 from public.app_vistorias v where v.agenda_id::text = p_agenda)
      then 'O vistoriador já começou esta vistoria no app. Só ele pode cancelar, pelo app.'
    when exists (select 1 from public.rv_agenda_atribuicoes t where t.agenda_id::text = p_agenda and t.aceite = 'aceita')
      then 'O vistoriador já aceitou esta vistoria. Só ele pode cancelar, pelo app.'
    when exists (select 1 from public.rv_visitas_frustradas f where f.agenda_id::text = p_agenda)
      then 'Esta vistoria já foi registrada como frustrada.'
    else null end
$$;
revoke all on function public.rv_cancelar_bloqueio(text) from public, anon;
grant execute on function public.rv_cancelar_bloqueio(text) to authenticated;

-- p_imob_id: a imobiliária escolhida no painel (null para a equipe Renova)
create or replace function public.rv_cancelar_agendamento(p_agenda text, p_motivo text default null, p_imob_id text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  a public.portal_agenda;
  v_tipo text;
  v_bloq text;
  v_atr jsonb;
begin
  select x.* into a from public.portal_agenda x where x.id = p_agenda for update;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if coalesce(public.app_eh_gestor(), false) then
    v_tipo := 'renova';
  else
    perform public.rv_exigir_imob(p_imob_id);
    if not public.rv_agenda_da_imob(p_imob_id, a.imob_id, a.empresa) then
      raise exception 'Agendamento não encontrado.' using errcode = 'P0002';
    end if;
    v_tipo := 'imobiliaria';
  end if;
  v_bloq := public.rv_cancelar_bloqueio(a.id);
  if v_bloq is not null then raise exception '%', v_bloq using errcode = 'P0001'; end if;
  if v_tipo = 'imobiliaria' and nullif(btrim(coalesce(p_motivo, '')), '') is null then
    raise exception 'Conte o motivo do cancelamento.' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) into v_atr from public.rv_agenda_atribuicoes t where t.agenda_id::text = a.id;
  insert into public.rv_agendas_canceladas (id, dia, inicio, tipo, imovel, bairro, cidade, imob_id, empresa, codigo_rv, codigo_cliente,
                                            vist_nome, dados, motivo, por, por_tipo)
  values (a.id, a.dia::date, a.inicio, a.tipo, a.imovel, a.bairro, a.cidade, a.imob_id, a.empresa, a.codigo_rv, a.codigo_cliente,
          a.vist_nome, jsonb_build_object('agenda', to_jsonb(a), 'atribuicoes', v_atr),
          nullif(left(btrim(coalesce(p_motivo, '')), 500), ''), me, v_tipo)
  on conflict (id) do update set dados = excluded.dados, motivo = excluded.motivo, por = excluded.por, por_tipo = excluded.por_tipo, em = now();
  -- Pop-up na tela (Tiago, 26/11/2026): a equipe e todos os usuários da imobiliária veem na hora.
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  values ('equipe', 'Vistoria cancelada',
          coalesce(nullif(a.codigo_rv, ''), initcap(lower(coalesce(a.tipo, 'vistoria')))) || ' · ' || coalesce(a.imovel, '') || ' · ' || to_char(a.dia::date, 'DD/MM')
          || ' · cancelada ' || case when v_tipo = 'imobiliaria' then 'por ' || coalesce(nullif(a.empresa, ''), 'imobiliária') else 'pela Renova' end
          || coalesce('. Motivo: ' || nullif(btrim(coalesce(p_motivo, '')), ''), '') || '.', 'agenda', a.id);
  if coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)) is not null then
    insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
    values ('imobt:' || coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)), 'Vistoria cancelada',
            coalesce(nullif(a.codigo_rv, ''), initcap(lower(coalesce(a.tipo, 'vistoria')))) || ' · ' || coalesce(a.imovel, '') || ' · ' || to_char(a.dia::date, 'DD/MM')
            || ' · cancelada ' || case when v_tipo = 'imobiliaria' then 'pela imobiliária' else 'pela Renova' end
            || coalesce('. Motivo: ' || nullif(btrim(coalesce(p_motivo, '')), ''), '') || '.', 'agenda', a.id);
  end if;
  delete from public.rv_agenda_atribuicoes t where t.agenda_id::text = a.id;
  delete from public.portal_agenda x where x.id = a.id;
  return jsonb_build_object('ok', true, 'id', a.id);
end $$;
revoke all on function public.rv_cancelar_agendamento(text, text, text) from public, anon;
grant execute on function public.rv_cancelar_agendamento(text, text, text) to authenticated;

-- Canceladas do período, para a agenda e a lista de vistorias (laranja). Equipe: todas; imobiliária: só as dela.
create or replace function public.rv_canceladas_periodo(p_de date, p_ate date, p_imob_id text default null)
returns setof jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not coalesce(public.app_eh_gestor(), false) then
    perform public.rv_exigir_imob(p_imob_id);
  end if;
  return query
    select jsonb_build_object('id', c.id, 'dia', c.dia, 'inicio', c.inicio, 'tipo', c.tipo, 'imovel', c.imovel, 'bairro', c.bairro,
                              'cidade', c.cidade, 'imob_id', c.imob_id, 'empresa', c.empresa, 'codigo_rv', c.codigo_rv,
                              'codigo_cliente', c.codigo_cliente, 'vist_nome', c.vist_nome, 'motivo', c.motivo,
                              'por', case when coalesce(public.app_eh_gestor(), false) then c.por else null end,
                              'por_tipo', c.por_tipo, 'em', c.em)
      from public.rv_agendas_canceladas c
     where c.dia between p_de and p_ate
       and (coalesce(public.app_eh_gestor(), false) or public.rv_agenda_da_imob(p_imob_id, c.imob_id, c.empresa))
     order by c.dia, c.inicio;
end $$;
revoke all on function public.rv_canceladas_periodo(date, date, text) from public, anon;
grant execute on function public.rv_canceladas_periodo(date, date, text) to authenticated;

-- 01/12/2026 (Tiago): todos (qualquer usuário da imobiliária e a Renova) cancelam enquanto a vistoria não está no app;
-- o aceite do vistoriador não trava mais. Com a vistoria no app, só o vistoriador (pelo app) ou a equipe Renova.
create or replace function public.rv_cancelar_bloqueio(p_agenda text) returns text language sql stable security definer set search_path to '' as $function$
  select case
    when exists (select 1 from public.rv_visitas_frustradas f where f.agenda_id::text = p_agenda)
      then 'Esta vistoria já foi registrada como frustrada.'
    when coalesce(public.app_eh_gestor(), false) then null
    when exists (select 1 from public.app_vistorias v where v.agenda_id::text = p_agenda)
      then 'O vistoriador já começou esta vistoria no app. Agora só ele ou a equipe Renova podem cancelar: fale com a Renova.'
    else null end
$function$;

-- 01/12/2026 (Tiago): nomes de locador e locatário na lista de vistorias e no Excel.
-- public.rv_partes_nomes(partes jsonb, papel text): no máximo 2 nomes; com empresa (tipo pj), a empresa e 1 nome.
-- public.rv_agendas_partes_resumo(p_agendas text[]): {agenda_id: {locador: [], locatario: []}}; equipe vê todos,
-- imobiliária só os agendamentos dela. Só nomes, sem CPF nem contato.
