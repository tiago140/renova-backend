-- Correções empatadas no mesmo horário (17/11/2026).
-- "Aceitar todas" aceitava de uma vez duas correções da IA do mesmo item (a antiga e a nova, as duas ainda
-- 'aplicada'); o gatilho dava o mesmo horário (now()) para as duas e cada lugar escolhia uma: a tela mostrava uma,
-- o Localizar e substituir conferia com a outra e recusava ("o texto mudou desde que a tela abriu").
-- 1) Ao aceitar, se o item já tem correção vigente mais nova, a antiga vira 'substituida' em vez de 'aceita'.
-- 2) Localizar e substituir desempata pela gravada por último.
-- 3) Conserto do que já estava empatado: fica a gravada por último (a que a tela mostra); as outras, 'substituida'.

create or replace function public.rv_correcoes_antes()
returns trigger
language plpgsql
set search_path to ''
as $$
begin
  -- Laudo assinado: o texto que a pessoa assinou não muda sem reabrir a revisão (exceto chave de serviço, as
  -- funções do banco que marcam rv.correcoes_sistema, como o "Refeito" do app, e o ADM master — registrado).
  if not public.rv_eh_servico() and coalesce(current_setting('rv.correcoes_sistema', true), '') <> 'on'
     and public.rv_laudo_assinado_fechado(new.vistoria_id)
     and (tg_op = 'INSERT' and new.situacao in ('aplicada', 'aceita')
          or tg_op = 'UPDATE' and new.situacao is distinct from old.situacao
             and (new.situacao in ('aplicada', 'aceita') or old.situacao in ('aplicada', 'aceita'))) then
    if coalesce(public.rv_eh_master(), false) then
      perform public.rv_master_registrar('corrigir_laudo_assinado', new.vistoria_id,
        jsonb_build_object('operacao', tg_op, 'item_id', new.item_id, 'situacao', new.situacao,
                           'situacao_anterior', to_jsonb(old) ->> 'situacao'));
    else
      raise exception 'Este laudo já foi assinado. Para corrigir o texto, reabra a revisão da vistoria (situação "Em revisão") e corrija de novo; as assinaturas continuam registradas com o texto que foi assinado.'
        using errcode = 'P0001';
    end if;
  end if;
  if tg_op = 'INSERT' then
    if new.por is null or new.por = '' then new.por := coalesce(nullif(public.app_meu_email(), ''), 'IA'); end if;
    return new;
  end if;
  if new.situacao is distinct from old.situacao then
    new.decidido_por := coalesce(nullif(public.app_meu_email(), ''), 'IA');
    new.decidido_em := now();
    if new.situacao = 'aceita' then
      -- já existe correção vigente mais nova neste item: esta ficou para trás, não volta a valer
      if old.situacao = 'aplicada' and exists (select 1 from public.rv_correcoes c
                  where c.vistoria_id = new.vistoria_id and c.item_id = new.item_id and c.id <> new.id
                    and c.situacao in ('aplicada', 'aceita') and c.em > old.em) then
        new.situacao := 'substituida';
      else
        new.em := now();
      end if;
    end if;
  end if;
  return new;
end $$;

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


do $$
begin
  perform set_config('rv.correcoes_sistema', 'on', true);
  with g as (select id, row_number() over (partition by vistoria_id, item_id, em order by ctid desc) k,
                    count(*) over (partition by vistoria_id, item_id, em) q
               from public.rv_correcoes where situacao in ('aplicada', 'aceita'))
  update public.rv_correcoes c set situacao = 'substituida' from g where g.id = c.id and g.q > 1 and g.k > 1;
end $$;
