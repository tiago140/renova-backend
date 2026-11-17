-- Localizar e substituir (painel › Revisão), 30/10/2026.
-- Troca o texto de vários itens de uma vez, como correção manual (rv_correcoes origem 'manual', tipo 'escrita'),
-- tudo ou nada. Confere, item por item, que o texto atual ainda é o que a tela mostrou (outro revisor pode ter mexido).
-- Se o texto que vale era uma correção da IA ainda para conferir, ela vira 'substituida' (o revisor corrigiu por cima;
-- não fica pendência escondida segurando a liberação). Desfazer devolve tudo como estava.
-- O laudo assinado continua travado pelo gatilho rv_correcoes_antes (só o ADM master, registrado).
-- Também: dicionário da Renova (rv_dicionario), palavras que a aba Português aceita além do dicionário pt-BR.

create or replace function public.rv_substituir_textos(p_vistoria uuid, p_trocas jsonb)
returns jsonb
language plpgsql
security invoker
set search_path to ''
as $$
declare
  t jsonb;
  v_snap jsonb;
  v_item text;
  v_nome text;
  v_original text;
  v_novo text;
  v_vig_id uuid;
  v_vig_origem text;
  v_vig_situacao text;
  v_vig_texto text;
  v_atual text;
  v_id uuid;
  v_ids uuid[] := '{}';
  v_subst uuid[] := '{}';
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova troca textos em lote.' using errcode = '42501';
  end if;
  if p_trocas is null or jsonb_typeof(p_trocas) <> 'array' or jsonb_array_length(p_trocas) = 0 then
    raise exception 'Nada para trocar.' using errcode = 'P0001';
  end if;
  if jsonb_array_length(p_trocas) > 500 then
    raise exception 'No máximo 500 itens de uma vez.' using errcode = 'P0001';
  end if;
  select v.snapshot into v_snap from public.app_vistorias v where v.id = p_vistoria;
  if v_snap is null then
    raise exception 'Vistoria não encontrada (ou sem acesso).' using errcode = 'P0001';
  end if;

  for t in select x from jsonb_array_elements(p_trocas) x loop
    v_item := t ->> 'item_id';
    v_nome := coalesce(nullif(btrim(concat_ws(' › ', t ->> 'ambiente', t ->> 'item')), ''), 'item');
    v_original := null;
    select coalesce(i ->> 'descricao', '') into v_original
      from jsonb_array_elements(coalesce(v_snap -> 'itens', '[]'::jsonb)) i
     where i ->> 'id' = v_item
     limit 1;
    if v_original is null then
      raise exception 'O item "%" não existe nesta vistoria.', v_nome using errcode = 'P0001';
    end if;

    v_vig_id := null; v_vig_origem := null; v_vig_situacao := null; v_vig_texto := null;
    select c.id, c.origem, c.situacao, c.texto_corrigido
      into v_vig_id, v_vig_origem, v_vig_situacao, v_vig_texto
      from public.rv_correcoes c
     where c.vistoria_id = p_vistoria and c.item_id = v_item and c.situacao in ('aplicada', 'aceita')
     order by c.em desc, c.ctid desc  -- empate de horário: a gravada por último, como a tela mostra
     limit 1;
    v_atual := coalesce(v_vig_texto, v_original);

    if btrim(v_atual) is distinct from btrim(coalesce(t ->> 'texto_antes', '')) then
      raise exception 'O texto de "%" mudou desde que a tela abriu. Atualize a página e confira de novo.', v_nome
        using errcode = 'P0001';
    end if;
    v_novo := btrim(coalesce(t ->> 'texto_novo', ''));
    if v_novo = '' then
      raise exception 'O texto de "%" ficaria vazio.', v_nome using errcode = 'P0001';
    end if;
    continue when v_novo = btrim(v_atual);

    if v_vig_origem = 'ia' and v_vig_situacao = 'aplicada' then
      update public.rv_correcoes set situacao = 'substituida' where id = v_vig_id;
      v_subst := v_subst || v_vig_id;
    end if;

    insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido,
                                     origem, situacao, tipo, alteracoes, em)
    values (p_vistoria, v_item, coalesce(t ->> 'ambiente', ''), coalesce(t ->> 'item', ''), v_original, v_novo,
            'manual', 'aplicada', 'escrita',
            case when jsonb_typeof(t -> 'alteracoes') = 'array' then t -> 'alteracoes' end,
            clock_timestamp())  -- depois de qualquer correção da mesma transação
    returning id into v_id;
    v_ids := v_ids || v_id;
  end loop;

  return jsonb_build_object('ids', to_jsonb(v_ids), 'substituidas', to_jsonb(v_subst), 'itens', coalesce(array_length(v_ids, 1), 0));
end $$;

create or replace function public.rv_desfazer_substituicao(p_vistoria uuid, p_ids uuid[], p_restaurar uuid[] default '{}')
returns integer
language plpgsql
security invoker
set search_path to ''
as $$
declare
  n integer;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova desfaz troca em lote.' using errcode = '42501';
  end if;
  update public.rv_correcoes set situacao = 'desfeita'
   where vistoria_id = p_vistoria and id = any(coalesce(p_ids, '{}')) and origem = 'manual' and situacao = 'aplicada';
  get diagnostics n = row_count;
  -- a correção da IA que estava para conferir volta, se nada mais novo entrou no item
  update public.rv_correcoes c set situacao = 'aplicada'
   where c.vistoria_id = p_vistoria and c.id = any(coalesce(p_restaurar, '{}')) and c.situacao = 'substituida' and c.origem = 'ia'
     and not exists (select 1 from public.rv_correcoes x
                      where x.vistoria_id = c.vistoria_id and x.item_id = c.item_id
                        and x.situacao in ('aplicada', 'aceita') and x.em > c.em);
  return n;
end $$;

revoke all on function public.rv_substituir_textos(uuid, jsonb) from public, anon;
revoke all on function public.rv_desfazer_substituicao(uuid, uuid[], uuid[]) from public, anon;
grant execute on function public.rv_substituir_textos(uuid, jsonb) to authenticated;
grant execute on function public.rv_desfazer_substituicao(uuid, uuid[], uuid[]) to authenticated;

-- Dicionário da Renova: palavras do dia a dia da vistoria que o dicionário pt-BR não traz (plafon, vitrô…).
create table if not exists public.rv_dicionario (
  palavra text primary key check (palavra = lower(btrim(palavra)) and palavra <> '' and length(palavra) <= 60),
  por text not null default coalesce(nullif(public.app_meu_email(), ''), 'sistema'),
  em timestamptz not null default now()
);
alter table public.rv_dicionario enable row level security;
drop policy if exists rv_dicionario_ler on public.rv_dicionario;
create policy rv_dicionario_ler on public.rv_dicionario for select to authenticated using ((select public.app_eh_gestor()));
drop policy if exists rv_dicionario_incluir on public.rv_dicionario;
create policy rv_dicionario_incluir on public.rv_dicionario for insert to authenticated with check ((select public.app_eh_gestor()));
drop policy if exists rv_dicionario_tirar on public.rv_dicionario;
create policy rv_dicionario_tirar on public.rv_dicionario for delete to authenticated using ((select public.app_eh_gestor()));
grant select, insert, delete on public.rv_dicionario to authenticated;

-- Dicionário inicial (palavras do laudo que o VERO não traz; aplicado em 30/10/2026).
insert into public.rv_dicionario (palavra, por)
select w, 'Renova (dicionário inicial)' from unnest(string_to_array('plafon spot spots cooktop cooktops drywall deck decks rack racks grafiato closet closets blindex boiler boilers revistoria revistorias vitrô vitrôs maxim-ar cumaru monocomando cimentício cimentícia cimentícios cimentícias granilite rolô rolôs blackout voil puff hi-wall off-white premium standard shower led leds mdf hdf wi-fi pergolado splits rodameio rodateto', ' ')) w
on conflict (palavra) do nothing;
