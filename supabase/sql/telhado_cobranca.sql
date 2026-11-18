-- Cobrança da Vistoria de telhado (Tiago, 18/11/2026): serviço extra de preço fixo, um por região.
-- Quando a equipe inclui o ambiente "Vistoria de telhado" numa vistoria (ambientes_painel.sql), entra sozinha uma
-- linha no fechamento da imobiliária (portal_vistorias, tipo TELHADO) com o valor da região dela. A regra do mês é
-- a mesma da visita frustrada: fechamento do mês seguinte ao da vistoria; se já foi enviado, o próximo aberto.
-- Tirar o ambiente tira a linha, desde que o fechamento ainda não tenha sido enviado à imobiliária.
create table if not exists public.portal_telhado_precos (
  regiao text primary key,
  valor numeric not null check (valor >= 0),
  atualizado timestamptz not null default now(),
  por text
);
alter table public.portal_telhado_precos enable row level security;
revoke all on public.portal_telhado_precos from anon;
grant select, insert, update, delete on public.portal_telhado_precos to authenticated;
drop policy if exists ptp_ler on public.portal_telhado_precos;
create policy ptp_ler on public.portal_telhado_precos for select to authenticated using ((select public.portal_fech()));
drop policy if exists ptp_adm on public.portal_telhado_precos;
create policy ptp_adm on public.portal_telhado_precos for all to authenticated
  using ((select public.portal_adm())) with check ((select public.portal_adm()));

create or replace function public.rv_telhado_lancar(p_vistoria uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  r public.rv_revisoes;
  v public.app_vistorias;
  ag public.portal_agenda;
  ex public.portal_vistorias;
  v_uid text := 'telhado-' || p_vistoria::text;
  v_tem boolean;
  v_mes text; v_d date; v_dia date; i int := 0; v_val numeric; v_nome text;
begin
  select x.* into r from public.rv_revisoes x where x.vistoria_id = p_vistoria;
  if not found then return; end if;
  v_tem := exists (select 1 from jsonb_array_elements(case when jsonb_typeof(r.ambientes_painel) = 'array' then r.ambientes_painel else '[]'::jsonb end) a
                    where a ->> 'tipo' = 'telhado');
  select x.* into ex from public.portal_vistorias x where x.uid = v_uid order by x.mes desc limit 1;
  if not v_tem then
    -- ambiente removido: a linha sai, se o fechamento ainda não foi para a imobiliária
    if ex.uid is not null and not exists (select 1 from public.portal_lotes l where l.mes = ex.mes and l.imob_id = ex.imob_id
                                           and (l.liberado or l.recebido or l.aprovado)) then
      delete from public.portal_vistorias x where x.mes = ex.mes and x.imob_id = ex.imob_id and x.uid = v_uid;
      update public.portal_lotes set conferido = false, atualizado = now()
       where mes = ex.mes and imob_id = ex.imob_id and conferido;
    end if;
    return;
  end if;
  if ex.uid is not null then return; end if; -- já lançada
  if r.imob_id is null or r.imob_id = 'renova-vistorias' then return; end if; -- avulsa: a cobrança é feita à parte
  select x.* into v from public.app_vistorias x where x.id = p_vistoria;
  if not found then return; end if;
  select a.* into ag from public.portal_agenda a where a.id = v.agenda_id;
  v_dia := coalesce(ag.dia, (v.criado_em at time zone 'America/Sao_Paulo')::date);
  v_d := (greatest(date_trunc('month', v_dia::timestamp)::date, date_trunc('month', (now() at time zone 'America/Sao_Paulo'))::date) + interval '1 month')::date;
  v_mes := to_char(v_d, 'YYYY-MM');
  while i < 24 and exists (select 1 from public.portal_lotes l where l.mes = v_mes and l.imob_id = r.imob_id
                            and (l.liberado or l.recebido or l.aprovado)) loop
    v_d := (v_d + interval '1 month')::date; v_mes := to_char(v_d, 'YYYY-MM'); i := i + 1;
  end loop;
  select im.nome, (select p.valor from public.portal_telhado_precos p where upper(btrim(p.regiao)) = upper(btrim(coalesce(im.regiao, ''))) limit 1)
    into v_nome, v_val from public.portal_imobiliarias im where im.id = r.imob_id;
  insert into public.portal_lotes (mes, imob_id, origem) values (v_mes, r.imob_id, 'portal') on conflict (mes, imob_id) do nothing;
  update public.portal_lotes set conferido = false, atualizado = now()
   where mes = v_mes and imob_id = r.imob_id and conferido and not (liberado or recebido or aprovado);
  insert into public.portal_vistorias (uid, mes, imob_id, empresa, imovel, inicio, tipo, frustrada, cobrar, vist, origem,
                                       atualizado, ativo, valor_manual, obs)
  values (v_uid, v_mes, r.imob_id, coalesce(nullif(ag.empresa, ''), v_nome), coalesce(nullif(ag.imovel, ''), v.endereco),
          coalesce(nullif(ag.inicio, ''), to_char(v_dia, 'YYYY-MM-DD') || 'T09:00'), 'TELHADO', false, true,
          'Renova Vistorias', 'portal', now(), true, v_val,
          'Vistoria de telhado (drone)' || coalesce(' · laudo ' || nullif(r.codigo_rv, ''), ''))
  on conflict (mes, imob_id, uid) do nothing;
end $$;
revoke all on function public.rv_telhado_lancar(uuid) from public, anon, authenticated;

create or replace function public.rv_telhado_lancar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.rv_telhado_lancar(new.vistoria_id);
  return null;
end $$;
revoke all on function public.rv_telhado_lancar_tg() from public, anon, authenticated;

drop trigger if exists rv_telhado_lancar on public.rv_revisoes;
create trigger rv_telhado_lancar
  after update of ambientes_painel on public.rv_revisoes
  for each row when (old.ambientes_painel is distinct from new.ambientes_painel)
  execute function public.rv_telhado_lancar_tg();
