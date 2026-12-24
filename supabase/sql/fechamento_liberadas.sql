-- Fechamento: a vistoria já liberada ao cliente também entra, mesmo que o app ainda a marque como "em andamento" (24/12/2026).
-- NÃO APLICADO: só com o "pode aplicar" do Tiago. Só muda a condição da busca; o resto da função é igual ao que está no ar.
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
     where (v.status like 'finalizada%' or exists (select 1 from public.rv_revisoes rv
                                                    where rv.vistoria_id = v.id and rv.situacao in ('liberada', 'em_contestacao', 'encerrada')))
       and coalesce(a.imovel, '') <> '' and a.imovel !~* '^\s*teste'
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

select public.portal_vistorias_do_app_lancar(null, false);
