-- Correção › "Corrigir com a NOVA" em várias vistorias de uma vez (Tiago, 21/11/2026).
--   rv_correcao_nova(ids, 'previa') → o que vai acontecer em cada uma (itens a corrigir, ou por que fica de fora) e o
--                                      custo estimado nos dois modos; não muda nada.
--   rv_correcao_nova(ids, 'lote')   → põe os itens que faltam na fila do lote (metade do preço, até ~1 h).
--   rv_correcao_nova(ids, 'agora')  → marca como urgentes (rv_ia_urgentes): a rotina de 1 em 1 minuto (renova-ia-agora)
--                                      corrige na hora, mesmo com a revisão imediata desligada para o resto.
-- Respeita o de sempre: orçamento do mês e do dia, teto por vistoria e o modo mínimo (a política da NOVA no servidor).

create table if not exists public.rv_ia_urgentes (
  vistoria_id uuid primary key,
  pedido_em timestamptz not null default now(),
  por text
);
alter table public.rv_ia_urgentes enable row level security;
revoke all on public.rv_ia_urgentes from anon, authenticated;

create or replace function public.rv_correcao_nova(p_vistorias uuid[], p_modo text default 'previa')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v uuid;
  s jsonb;
  it text;
  alvos text[];
  rodando text[];
  vs record;
  n_itens int;
  tot_itens int := 0;
  tot_vist int := 0;
  res jsonb := '[]'::jsonb;
  motivo text;
  v_custo numeric;
  n_fila int;
  v_teto jsonb;
  v_livre numeric;
  est_agora numeric;
  est_lote numeric;
  tot_agora numeric := 0;
  tot_lote numeric := 0;
  v_quem text := public.app_meu_email();
  v_urg boolean;
begin
  perform public.rv_exigir_gestor();
  if p_modo not in ('previa', 'lote', 'agora') then raise exception 'Modo inválido.' using errcode = '22023'; end if;
  if coalesce(array_length(p_vistorias, 1), 0) > 50 then raise exception 'No máximo 50 vistorias por vez.' using errcode = '22023'; end if;
  -- custo médio por item corrigido (últimos 30 dias, preço cheio); o lote cobra a metade
  select coalesce(sum(c.custo_brl) / nullif(count(distinct (c.vistoria_id, coalesce(c.item_id, ''))), 0), 0.04)
    into v_custo
    from public.rv_ia_custos c
   where c.em > now() - interval '30 days' and c.vistoria_id is not null and not coalesce(c.lote, false)
     and c.rota like 'painel%';

  foreach v in array coalesce(p_vistorias, '{}'::uuid[]) loop
    motivo := null; n_itens := 0; n_fila := 0; est_agora := 0; est_lote := 0;
    select a.status, a.total_fotos, a.fotos_confirmadas, r.situacao,
           exists (select 1 from public.rv_ia_urgentes u where u.vistoria_id = a.id) as urgente
      into vs
      from public.app_vistorias a left join public.rv_revisoes r on r.vistoria_id = a.id where a.id = v;
    if not found then motivo := 'Vistoria não encontrada.'; v_urg := false;
    else v_urg := vs.urgente; end if;
    if motivo is not null then null;
    elsif vs.situacao in ('liberada', 'encerrada', 'em_contestacao') then motivo := 'Já liberada.';
    elsif vs.status not in ('finalizadaAguardandoEnvio', 'enviada') then motivo := 'Ainda em campo (o vistoriador não finalizou).';
    elsif coalesce(vs.fotos_confirmadas, 0) < coalesce(vs.total_fotos, 0) then motivo := 'Fotos ainda chegando do app.';
    end if;
    if motivo is null then
      s := public.rv_ia_situacao(v);
      rodando := array(select jsonb_array_elements_text(coalesce(s -> 'rodando', '[]'::jsonb)));
      alvos := array(select x from jsonb_array_elements_text(coalesce(s -> 'itens_pendentes', '[]'::jsonb)) x where x <> all (rodando));
      if not coalesce((s ->> 'geral_concluida')::boolean, false) and not ('' = any (rodando)) then alvos := array_append(alvos, ''::text); end if;
      n_itens := coalesce(array_length(alvos, 1), 0);
      n_fila := (select count(*) from public.rv_ia_lote l
                  where l.vistoria_id = v and l.situacao in ('fila', 'enviado') and coalesce(l.item_id, '') = any (alvos));
      -- estimativa: custo médio por item, limitada ao teto por vistoria (passou dele, o resto vai no modo mínimo, ~1 centavo)
      v_teto := public.rv_ia_teto_vistoria(v);
      v_livre := case when coalesce((v_teto ->> 'teto')::numeric, 0) > 0
                      then greatest(0, (v_teto ->> 'teto')::numeric - coalesce((v_teto ->> 'gasto')::numeric, 0)) end;
      est_agora := n_itens * v_custo;
      est_lote := (n_itens - n_fila) * v_custo / 2;
      if v_livre is not null then
        est_agora := least(est_agora, v_livre + n_itens * 0.01);
        est_lote := least(est_lote, v_livre + (n_itens - n_fila) * 0.01);
      end if;
      if n_itens = 0 then
        motivo := case when coalesce(array_length(rodando, 1), 0) > 0 then 'A NOVA já está corrigindo agora.' else 'A NOVA já corrigiu tudo.' end;
      elsif p_modo = 'lote' then
        n_itens := 0;
        foreach it in array alvos loop
          continue when exists (select 1 from public.rv_ia_lote l
                                 where l.vistoria_id = v and l.item_id is not distinct from nullif(it, '')
                                   and l.situacao in ('fila', 'enviado'));
          insert into public.rv_ia_lote (vistoria_id, item_id) values (v, nullif(it, ''));
          n_itens := n_itens + 1;
        end loop;
        delete from public.rv_ia_urgentes where vistoria_id = v;
        if n_itens = 0 then motivo := 'Já estava na fila do lote.'; end if;
      elsif p_modo = 'agora' then
        -- sai da fila do lote o que ainda não foi enviado (senão seria corrigido duas vezes)
        delete from public.rv_ia_lote where vistoria_id = v and situacao = 'fila';
        insert into public.rv_ia_urgentes (vistoria_id, por) values (v, v_quem)
        on conflict (vistoria_id) do update set pedido_em = now(), por = excluded.por;
      end if;
    end if;
    if motivo is null then
      tot_vist := tot_vist + 1; tot_itens := tot_itens + n_itens; tot_agora := tot_agora + est_agora; tot_lote := tot_lote + est_lote;
    end if;
    res := res || jsonb_build_object('vistoria_id', v, 'itens', n_itens, 'na_fila', n_fila, 'motivo', motivo,
                                     'custo_agora', round(est_agora, 2), 'custo_lote', round(est_lote, 2),
                                     'urgente', coalesce(v_urg, false) or (motivo is null and p_modo = 'agora'));
  end loop;

  if p_modo = 'agora' and tot_vist > 0 then
    begin
      perform public.rv_ia_agora_disparar(); -- começa já, sem esperar o próximo minuto
    exception when others then null;
    end;
  end if;

  return jsonb_build_object(
    'modo', p_modo, 'vistorias', tot_vist, 'itens', tot_itens, 'linhas', res,
    'custo_item', round(v_custo, 4),
    'custo_agora', round(tot_agora, 2), 'custo_lote', round(tot_lote, 2),
    'politica', public.rv_ia_politica() -> 'modo_efetivo');
end $$;
revoke all on function public.rv_correcao_nova(uuid[], text) from public, anon;
grant execute on function public.rv_correcao_nova(uuid[], text) to authenticated;

-- A rotina de 1 em 1 minuto também atende as urgentes, mesmo com a revisão imediata desligada para o resto.
create or replace function public.rv_ia_agora_ha_trabalho()
returns boolean language plpgsql stable security definer set search_path = '' as $$
declare v uuid; s jsonb; v_ativo boolean;
begin
  v_ativo := coalesce((select (a.valor ->> 'ativo')::boolean from public.rv_ajustes a where a.chave = 'ia_agora'), false);
  if not v_ativo and not exists (select 1 from public.rv_ia_urgentes where pedido_em > now() - interval '6 hours') then
    return false;
  end if;
  if coalesce(public.rv_ia_politica() ->> 'modo_efetivo', '') = 'minimo' then
    return false;
  end if;
  for v in select u.vistoria_id from public.rv_ia_urgentes u where u.pedido_em > now() - interval '6 hours'
           union select c from public.rv_ia_lote_candidatas() c where v_ativo loop
    s := public.rv_ia_situacao(v);
    if jsonb_array_length(coalesce(s -> 'itens_pendentes', '[]'::jsonb)) > 0
       or not coalesce((s ->> 'geral_concluida')::boolean, false) then
      return true;
    end if;
  end loop;
  return false;
end $$;

-- O lote não pega o que foi pedido "agora" (seria corrigido duas vezes).
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_ia_lote_enfileirar';
  if position('rv_ia_urgentes' in d) = 0 then
    if position('    s := public.rv_ia_situacao(v);' in d) = 0 then raise exception 'rv_ia_lote_enfileirar: âncora não encontrada'; end if;
    execute replace(d, '    s := public.rv_ia_situacao(v);',
      '    continue when exists (select 1 from public.rv_ia_urgentes u where u.vistoria_id = v and u.pedido_em > now() - interval ''6 hours'');' || chr(10) ||
      '    s := public.rv_ia_situacao(v);');
  end if;
end $$;

-- A fila de correção mostra quem está "na fila agora" e o progresso da NOVA (itens revisados / total).
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_correcao_painel';
  if position('ia_urgente' in d) = 0 then
    if position('''ia_em'', e.ia_em, ''ia_rodando'', e.ia_rodando, ''ia_na_fila'', e.ia_na_fila,' in d) = 0 then
      raise exception 'rv_correcao_painel: âncora não encontrada';
    end if;
    execute replace(d, '''ia_em'', e.ia_em, ''ia_rodando'', e.ia_rodando, ''ia_na_fila'', e.ia_na_fila,',
      '''ia_em'', e.ia_em, ''ia_rodando'', e.ia_rodando, ''ia_na_fila'', e.ia_na_fila,' || chr(10) ||
      '        ''ia_urgente'', exists (select 1 from public.rv_ia_urgentes u where u.vistoria_id = e.id and u.pedido_em > now() - interval ''6 hours''),' || chr(10) ||
      '        ''ia_progresso'', case when e.etapa in (''pendente'', ''correcao'') and (e.ia_na_fila > 0 or e.ia_rodando > 0' || chr(10) ||
      '                                   or exists (select 1 from public.rv_ia_urgentes u where u.vistoria_id = e.id))' || chr(10) ||
      '                          then (select jsonb_build_object(''total'', (s ->> ''itens_total'')::int,' || chr(10) ||
      '                                                          ''faltam'', jsonb_array_length(coalesce(s -> ''itens_pendentes'', ''[]''::jsonb)))' || chr(10) ||
      '                                  from (select public.rv_ia_situacao(e.id) as s) z) end,');
  end if;
end $$;
