-- Fechamento: toda vistoria feita no sistema entra sozinha (24/12/2026). APLICADO em 24/12/2026, com o "sim" do Tiago. Cópia de antes: rv_backup.portal_vistorias_antes_20261224.
--
-- O QUE ACONTECIA
--  1) A vistoria finalizada no app só entrava no fechamento quando alguém clicava em "Puxar do sistema".
--  2) Agendamento com "Manhã"/"Tarde" no lugar da data não aparecia nesse botão, e quebrava a leitura do Drive.
--  3) O fechamento de janeiro de 2027 era gravado na aba JANEIRO da planilha de 2026. Na volta, o Drive lia essas linhas como
--     janeiro de 2026 e desligava as de janeiro de 2027.
--
-- Só aditivo: funções novas, duas funções com o corpo corrigido e um gatilho. Nenhuma linha é apagada.

-- Data da vistoria no fechamento: o início, quando é data de verdade; senão o dia do agendamento.
create or replace function public.portal_inicio_valido(p_inicio text, p_dia date)
returns text language sql immutable set search_path = '' as $$
  select case when p_inicio ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}' then left(p_inicio, 16)
              when p_inicio ~ '^\d{4}-\d{2}-\d{2}' then left(p_inicio, 10) || 'T09:00'
              when p_dia is not null then to_char(p_dia, 'YYYY-MM-DD') || case when p_inicio ~ '^\d{2}:\d{2}$' then 'T' || p_inicio
                                                                              when p_inicio ilike 'tarde%' then 'T14:00' else 'T09:00' end end
$$;

-- Vistoria datada 6 meses ou mais depois do mês do fechamento = aba do ano errado.
create or replace function public.portal_ano_errado(p_inicio text, p_mes text)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(p_inicio ~ '^\d{4}-\d{2}' and p_mes ~ '^\d{4}-\d{2}$'
    and (left(p_inicio, 4)::int * 12 + substr(p_inicio, 6, 2)::int) - (left(p_mes, 4)::int * 12 + substr(p_mes, 6, 2)::int) >= 6, false)
$$;

-- Leitura do Drive: não desliga linha do portal por causa de aba do ano errado, e "Manhã" não quebra mais a leitura.
create or replace function public.portal_reconciliar(p_imob text, p_mes text, p_uids text[], p_sem boolean)
returns json language plpgsql security definer set search_path to 'public' as $function$
declare a int := 0; b int := 0; c int := 0; e int := 0; v_perde text[];
begin
  -- fechamento assumido pelo portal: o Drive não desativa nada
  if exists (select 1 from portal_lotes l where l.mes = p_mes and l.imob_id = p_imob and l.fonte_portal_em is not null) then
    return json_build_object('removidas', 0, 'substituidas', 0, 'portal', true);
  end if;
  update portal_vistorias set ativo = false, atualizado = now()
   where imob_id = p_imob and mes = p_mes and origem = 'planilha' and ativo and not (uid = any(p_uids));
  get diagnostics a = row_count;
  if coalesce(array_length(p_uids, 1), 0) > 0 then
    update portal_vistorias v set ativo = false, atualizado = now()
     where v.imob_id = p_imob and v.origem <> 'planilha' and v.ativo
       and not exists (select 1 from portal_lotes l where l.mes = v.mes and l.imob_id = v.imob_id and l.fonte_portal_em is not null)
       and exists (select 1 from portal_vistorias p
                    where p.imob_id = p_imob and p.mes = p_mes and p.origem = 'planilha' and p.uid = any(p_uids)
                      and not portal_ano_errado(p.inicio, p.mes)
                      and portal_chave_imovel(p.imovel) = portal_chave_imovel(v.imovel)
                      and (p.inicio is null or v.inicio is null or left(p.inicio, 10) = left(v.inicio, 10)));
    get diagnostics b = row_count;
  end if;
  -- mesma visita (imóvel + DIA + tipo) em duas abas do mesmo mês: fica só a linha mais completa
  -- (empate: a de menor uid). A aba de agenda traz o horário marcado e a aba real o horário em que ocorreu,
  -- por isso a comparação é pelo dia. A outra linha é desativada e não é reativada pelo Drive.
  select coalesce(array_agg(x.uid), '{}') into v_perde from (
    select uid, aba, left(inicio,10) dia, tipo, upper(regexp_replace(coalesce(imovel,''), '[^A-Za-z0-9]', '', 'g')) k,
           (vist is not null)::int + (valor_manual is not null)::int + (m2 is not null)::int + (moveis is not null)::int + (obs is not null)::int sc
      from portal_vistorias
     where imob_id = p_imob and mes = p_mes and origem = 'planilha' and cobrar and inicio is not null and tipo <> 'TELHADO'
  ) x
  where exists (select 1 from (
      select uid, aba, left(inicio,10) dia, tipo, upper(regexp_replace(coalesce(imovel,''), '[^A-Za-z0-9]', '', 'g')) k,
             (vist is not null)::int + (valor_manual is not null)::int + (m2 is not null)::int + (moveis is not null)::int + (obs is not null)::int sc
        from portal_vistorias
       where imob_id = p_imob and mes = p_mes and origem = 'planilha' and cobrar and inicio is not null and tipo <> 'TELHADO'
    ) y where y.k = x.k and y.dia = x.dia and y.tipo = x.tipo and y.aba is distinct from x.aba
          and (y.sc > x.sc or (y.sc = x.sc and y.uid < x.uid)));
  if coalesce(array_length(p_uids, 1), 0) > 0 then
    update portal_vistorias set ativo = true
     where imob_id = p_imob and mes = p_mes and origem = 'planilha' and uid = any(p_uids) and not ativo
       and not (uid = any(v_perde)) and not portal_ano_errado(inicio, mes);
  end if;
  update portal_vistorias set ativo = false, atualizado = now()
   where imob_id = p_imob and mes = p_mes and origem = 'planilha' and ativo and uid = any(v_perde);
  get diagnostics c = row_count;
  -- linha de dezembro de 2026 lida como "janeiro de 2026": fica desligada (não apagada)
  update portal_vistorias set ativo = false, atualizado = now()
   where imob_id = p_imob and mes = p_mes and origem = 'planilha' and ativo and portal_ano_errado(inicio, mes);
  get diagnostics e = row_count;
  return json_build_object('removidas', a, 'substituidas', b, 'repetidas', c, 'ano_errado', e);
end $function$;

-- Portal → Drive: não grava um ano na planilha de outro. Volta sozinho quando a imobiliária tiver a planilha do ano.
create or replace function public.portal_drive_fila_ano_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.mes >= '2027-01' and not exists (
       select 1 from public.portal_lotes l where l.imob_id = new.imob_id and left(l.mes, 4) = left(new.mes, 4) and l.arquivo_id is not null
          and not exists (select 1 from public.portal_lotes a where a.arquivo_id = l.arquivo_id and left(a.mes, 4) < left(new.mes, 4))) then
    new.status := 'erro'; new.feito_em := now();
    new.resultado := jsonb_build_object('motivo', 'Sem planilha de ' || left(new.mes, 4) || ' no Drive: o fechamento fica só no portal.');
  end if;
  return new;
end $$;
revoke all on function public.portal_drive_fila_ano_tg() from public, anon, authenticated;
create or replace trigger portal_drive_fila_ano before insert on public.portal_drive_fila
  for each row execute function public.portal_drive_fila_ano_tg();

-- Vistoria finalizada no app entra no fechamento do mês seguinte ao dela (ou no próximo ainda aberto).
-- Não entra: teste, frustrada (tem caminho próprio), a que já está lançada e a do mesmo imóvel e tipo em outro dia (volta em "conferir").
create or replace function public.portal_vistorias_do_app_lancar(p_desde date default null, p_simular boolean default true)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r record; v_d date; v_mes text; v_uid text; v_ini text; i int; k int;
  n_novas int := 0; n_religadas int := 0; n_ja int := 0; n_sem_m2 int := 0; v_conferir jsonb := '[]'; v_imobs jsonb := '{}';
begin
  for r in
    select distinct on (v.agenda_id) v.id vid, v.agenda_id, v.vistoriador_email, a.dia, a.inicio, a.imovel, a.m2, a.vist_nome,
           coalesce(a.mobiliado, false) mobiliado, coalesce(a.planejados, false) planejados, im.id imob_id, im.nome,
           case when t.t like 'SAI%' then 'SAIDA' when t.t like 'CONST%' then 'CONSTATACAO' when t.t like 'REV%' then 'REVISTORIA' else 'ENTRADA' end tipo,
           public.portal_chave_imovel(a.imovel) chave
      from public.app_vistorias v
      join public.portal_agenda a on a.id = v.agenda_id
      cross join lateral (select upper(translate(coalesce(a.tipo, v.tipo::text, ''), 'íãÍÃ', 'iaIA')) t) t
      join lateral (select i.id, i.nome from public.portal_imobiliarias i
                     where i.id = a.imob_id or (a.imob_id is null and upper(i.nome) = upper(a.empresa)) limit 1) im on true
     where v.status like 'finalizada%' and coalesce(a.imovel, '') <> '' and a.imovel !~* '^\s*teste'
       and a.dia >= coalesce(p_desde, greatest(date '2026-12-01', (now() at time zone 'America/Sao_Paulo')::date - 45))
       and not exists (select 1 from public.rv_visitas_frustradas f where f.agenda_id = a.id)
     order by v.agenda_id, v.atualizado_em desc, v.criado_em desc
  loop
    v_ini := public.portal_inicio_valido(r.inicio, r.dia); v_uid := 'sis-' || r.vid;
    if exists (select 1 from public.portal_vistorias_elo e join public.portal_vistorias p on p.uid = e.uid
                where (e.vistoria_id = r.vid or e.agenda_id = r.agenda_id) and p.ativo is not false and not public.portal_ano_errado(p.inicio, p.mes))
       or exists (select 1 from public.portal_vistorias p where p.imob_id = r.imob_id and p.ativo is not false and p.tipo <> 'TELHADO' and not coalesce(p.frustrada, false)
                   and not public.portal_ano_errado(p.inicio, p.mes) and left(p.inicio, 10) in (to_char(r.dia, 'YYYY-MM-DD'), left(v_ini, 10))
                   and public.portal_chave_imovel(p.imovel) = r.chave) then
      n_ja := n_ja + 1; continue;
    end if;

    v_d := (greatest(date_trunc('month', r.dia::timestamp), date_trunc('month', now() at time zone 'America/Sao_Paulo') - interval '1 month') + interval '1 month')::date;
    v_mes := to_char(v_d, 'YYYY-MM'); i := 0;
    while i < 24 and exists (select 1 from public.portal_lotes l where l.mes = v_mes and l.imob_id = r.imob_id and (l.liberado or l.recebido or l.aprovado)) loop
      v_d := (v_d + interval '1 month')::date; v_mes := to_char(v_d, 'YYYY-MM'); i := i + 1;
    end loop;

    if exists (select 1 from public.portal_vistorias p where p.imob_id = r.imob_id and p.mes = v_mes and p.ativo is not false and p.tipo = r.tipo
                and not coalesce(p.frustrada, false) and public.portal_chave_imovel(p.imovel) = r.chave) then
      v_conferir := v_conferir || jsonb_build_object('imobiliaria', r.nome, 'imovel', r.imovel, 'tipo', r.tipo, 'dia', r.dia); continue;
    end if;
    if coalesce(r.m2, 0) <= 0 then n_sem_m2 := n_sem_m2 + 1; end if;
    v_imobs := jsonb_set(v_imobs, array[r.nome], to_jsonb(coalesce((v_imobs ->> r.nome)::int, 0) + 1));
    if p_simular then n_novas := n_novas + 1; continue; end if;

    insert into public.portal_lotes (mes, imob_id, origem) values (v_mes, r.imob_id, 'portal') on conflict (mes, imob_id) do nothing;
    update public.portal_lotes set conferido = false, atualizado = now()
     where mes = v_mes and imob_id = r.imob_id and conferido and not (coalesce(liberado, false) or coalesce(recebido, false) or coalesce(aprovado, false));
    -- já tinha sido lançada e o Drive desligou: volta como estava, com os valores digitados
    update public.portal_vistorias set ativo = true, atualizado = now() where mes = v_mes and imob_id = r.imob_id and uid = v_uid and ativo is false;
    get diagnostics k = row_count;
    if k > 0 then n_religadas := n_religadas + 1;
    else
      insert into public.portal_vistorias (uid, mes, imob_id, empresa, imovel, inicio, tipo, frustrada, cobrar, m2, mobiliado, moveis_tipo, vist, origem, atualizado, ativo)
      values (v_uid, v_mes, r.imob_id, r.nome, r.imovel, v_ini, r.tipo, false, true, case when r.m2 > 0 then r.m2 end, r.mobiliado,
              case when r.mobiliado then 'moveis' when r.planejados then 'planejado' end,
              coalesce((select m.nome from public.portal_membros m where lower(m.email) = lower(r.vistoriador_email) limit 1), nullif(r.vist_nome, '')), 'portal', now(), true)
      on conflict (mes, imob_id, uid) do nothing;
      n_novas := n_novas + 1;
    end if;
    insert into public.portal_vistorias_elo (uid, vistoria_id, agenda_id, metodo) values (v_uid, r.vid, r.agenda_id, 'app_direto') on conflict (uid) do nothing;
  end loop;
  return jsonb_build_object('simulado', p_simular, 'novas', n_novas, 'religadas', n_religadas, 'ja_lancadas', n_ja, 'sem_metragem', n_sem_m2, 'por_imobiliaria', v_imobs, 'conferir', v_conferir);
end $$;
revoke all on function public.portal_vistorias_do_app_lancar(date, boolean) from public, anon, authenticated;
grant execute on function public.portal_vistorias_do_app_lancar(date, boolean) to service_role;

-- Frustrada: "Manhã" vira a data do agendamento, nas novas e nas que já estão no fechamento.
create or replace function public.portal_vist_inicio_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.origem = 'app' and new.uid like 'fr-%' and coalesce(new.inicio, '') !~ '^\d{4}-\d{2}-\d{2}' then
    new.inicio := coalesce((select public.portal_inicio_valido(new.inicio, a.dia) from public.portal_agenda a where a.id = substr(new.uid, 4)), new.inicio);
  end if;
  return new;
end $$;
revoke all on function public.portal_vist_inicio_tg() from public, anon, authenticated;
create or replace trigger portal_vist_inicio before insert or update of inicio, ativo on public.portal_vistorias
  for each row execute function public.portal_vist_inicio_tg();
update public.portal_vistorias v set inicio = public.portal_inicio_valido(v.inicio, a.dia), atualizado = now()
  from public.portal_agenda a where v.origem = 'app' and v.uid = 'fr-' || a.id and v.inicio !~ '^\d{4}-\d{2}-\d{2}';

-- As linhas de dezembro de 2026 que estão em "janeiro de 2026": desligadas, não apagadas.
update public.portal_vistorias set ativo = false, atualizado = now() where origem = 'planilha' and ativo and public.portal_ano_errado(inicio, mes);

-- Lança o que falta agora e, daqui em diante, de hora em hora.
select public.portal_vistorias_do_app_lancar(null, false);
select cron.schedule('renova-vistorias-no-fechamento', '25 * * * *', $c$select public.portal_vistorias_do_app_lancar(null, false)$c$);
