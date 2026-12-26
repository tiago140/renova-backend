-- Situação do item ajustada no painel (Tiago, 21/12/2026).
--
-- Defeito que originou este script (vistoria de 21/12/2026, 13 itens): o vistoriador marca o item como "igual" à
-- entrada no app; na revisão, o escritório escreve o dano no texto do item por uma correção (rv_correcoes).
-- A correção muda o TEXTO, mas não muda a `situacao` do item no snapshot, e o laudo de saída decide o selo e a
-- lista de reparos pela situação. Resultado: o item saía com o selo verde "Conforme a entrada" e ficava fora dos
-- reparos e das cobranças, com o dano escrito no próprio texto.
-- Palavras do Tiago: "se a correção mudou você precisa manter o que o escritório escreveu, o vistoriador marca
-- errado; então tudo que tiver DANO, você ajusta com pendência vermelha fazer reparo".
--
-- O que este script dá:
--   1. `rv_revisoes.situacoes_itens` ({ id do item: 'igual'|'alterado' }), o ajuste feito no painel;
--   2. `rv_snapshot_com_situacoes_itens` + gatilho, que reaplica o ajuste toda vez que o app regrava o snapshot
--      (mesmo molde de `renomear_item.sql`: o gatilho nunca faz a gravação do app falhar);
--   3. `rv_corrigir_texto_item`: grava a correção de texto E a situação do item NUMA SÓ OPERAÇÃO (é o que o painel
--      chama quando o revisor salva uma correção num item marcado "igual" cujo texto novo aponta dano);
--   4. `rv_definir_situacao_item`: o revisor muda a situação à mão na tela da revisão.
--
-- Quem decide se o texto "aponta dano" NÃO é o banco: a regra fica em um lugar só por lado —
-- Painel-Renova_2027/painel-src/src/dominio/apontaDano.ts (painel) e
-- Painel-Renova_2027/gestao/api/_laudo/aponta_dano.py (laudo, PDF e web). O banco só grava o que o painel mandou.
--
-- Quem pode: a mesma gente que já corrige texto hoje — a equipe Renova (`app_eh_gestor`) e o administrador da
-- imobiliária nas vistorias dele já liberadas (`rv_imob_admin_pode_corrigir`, de edicao_imob_admin.sql).
-- Laudo assinado e revisão fechada: só o ADM master, a mesma trava de `rv_renomear_item`.
--
-- SÓ ADITIVO. Não apaga, não altera e não remove nenhuma coluna, função, política ou dado existente. O único
-- "drop" é o `drop trigger if exists` do gatilho NOVO deste arquivo, para o script poder rodar de novo.

-- ---------------------------------------------------------------- 1. onde o ajuste fica guardado

alter table public.rv_revisoes add column if not exists situacoes_itens jsonb;
comment on column public.rv_revisoes.situacoes_itens is
  'Situação do item ajustada no painel: objeto {id do item: igual|alterado}. Reaplicada no snapshot a cada regravação.';

-- ---------------------------------------------------------------- 2. aplicar no snapshot (e reaplicar sempre)

create or replace function public.rv_snapshot_com_situacoes_itens(p_snapshot jsonb, p_situacoes jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare s jsonb := p_snapshot; k text; v text;
begin
  if s is null or p_situacoes is null or jsonb_typeof(p_situacoes) <> 'object' or p_situacoes = '{}'::jsonb
     or jsonb_typeof(s -> 'itens') <> 'array' then return p_snapshot; end if;
  for k, v in select e.key, e.value #>> '{}' from jsonb_each(p_situacoes) e loop
    continue when v is null or v not in ('igual', 'alterado');
    continue when not exists (select 1 from jsonb_array_elements(s -> 'itens') i(x) where i.x ->> 'id' = k);
    s := jsonb_set(s, '{itens}', (select jsonb_agg(case when i.x ->> 'id' = k
                                                        then i.x || jsonb_build_object('situacao', v) else i.x end
                                                   order by i.n)
                                    from jsonb_array_elements(s -> 'itens') with ordinality i(x, n)));
  end loop;
  return s;
end $$;

create or replace function public.rv_situacoes_itens_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_sits jsonb; v_snap jsonb;
begin
  if new.snapshot is null then return new; end if;
  begin
    select r.situacoes_itens into v_sits from public.rv_revisoes r where r.vistoria_id = new.id;
    if v_sits is null then return new; end if;
    v_snap := public.rv_snapshot_com_situacoes_itens(new.snapshot, v_sits);
  exception when others then
    -- nunca bloquear a gravação do app: fica o snapshot como chegou
    raise warning 'rv_situacoes_itens_reaplicar: situações não reaplicadas na vistoria % (%)', new.id, sqlstate;
    return new;
  end;
  if v_snap is not null then new.snapshot := v_snap; end if;
  return new;
end $$;
revoke all on function public.rv_situacoes_itens_reaplicar_tg() from public, anon, authenticated;

-- ATENÇÃO: único "drop" do script, só do gatilho NOVO deste arquivo (permite rodar de novo).
drop trigger if exists rv_situacoes_itens_reaplicar on public.app_vistorias;
create trigger rv_situacoes_itens_reaplicar
  before insert or update of snapshot on public.app_vistorias
  for each row execute function public.rv_situacoes_itens_reaplicar_tg();

-- ---------------------------------------------------------------- 3. quem pode mexer

create or replace function public.rv_pode_corrigir_item(p_vistoria uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(public.app_eh_gestor(), false)
      or coalesce(public.rv_imob_admin_pode_corrigir(p_vistoria), false)
$$;
revoke all on function public.rv_pode_corrigir_item(uuid) from public, anon;
grant execute on function public.rv_pode_corrigir_item(uuid) to authenticated;

create or replace function public.rv_definir_situacao_item(p_vistoria uuid, p_item text, p_situacao text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_sit text := nullif(btrim(lower(coalesce(p_situacao, ''))), ''); v_map jsonb; v_antes text;
begin
  if v_sit is not null and v_sit not in ('igual', 'alterado') then
    raise exception 'Situação do item inválida: use igual ou alterado.' using errcode = 'P0001';
  end if;
  if not coalesce(public.rv_pode_corrigir_item(p_vistoria), false) then
    raise exception 'Sem permissão para mudar a situação do item nesta vistoria.' using errcode = '42501';
  end if;
  if public.rv_laudo_assinado_fechado(p_vistoria) and not coalesce(public.rv_eh_master(), false) then
    raise exception 'Este laudo já foi assinado. Para mudar a situação do item, reabra a revisão da vistoria.'
      using errcode = 'P0001';
  end if;
  select i ->> 'situacao' into v_antes
    from public.app_vistorias x, jsonb_array_elements(coalesce(x.snapshot -> 'itens', '[]'::jsonb)) i
   where x.id = p_vistoria and i ->> 'id' = p_item limit 1;
  if not found then
    raise exception 'Item não encontrado nesta vistoria.' using errcode = 'P0002';
  end if;
  select coalesce(r.situacoes_itens, '{}'::jsonb) into v_map from public.rv_revisoes r
   where r.vistoria_id = p_vistoria for update;
  if not found then raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001'; end if;
  -- situação nula = tirar o ajuste do painel e deixar valer o que o app mandou
  v_map := case when v_sit is null then v_map - p_item else v_map || jsonb_build_object(p_item, v_sit) end;
  update public.rv_revisoes set situacoes_itens = v_map where vistoria_id = p_vistoria;
  if v_sit is not null then
    update public.app_vistorias
       set snapshot = public.rv_snapshot_com_situacoes_itens(snapshot, jsonb_build_object(p_item, v_sit)),
           atualizado_em = now()
     where id = p_vistoria;
  end if;
  return jsonb_build_object('ok', true, 'situacao_antes', coalesce(v_antes, ''), 'situacao', v_sit);
end $$;
revoke all on function public.rv_definir_situacao_item(uuid, text, text) from public, anon;
grant execute on function public.rv_definir_situacao_item(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------- 4. o que o painel chama ao corrigir o texto

-- Correção de texto + situação do item NUMA SÓ OPERAÇÃO (tudo ou nada, na mesma transação). `p_situacao` nulo =
-- só o texto, como antes. `security invoker`: a gravação em rv_correcoes continua passando pelas mesmas políticas
-- de hoje (equipe Renova e administrador da imobiliária), sem nenhum caminho novo para escrever correção.
create or replace function public.rv_corrigir_texto_item(
  p_vistoria uuid, p_item text, p_ambiente text, p_item_nome text,
  p_texto_original text, p_texto_corrigido text, p_situacao text default null)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare v_novo text := btrim(coalesce(p_texto_corrigido, '')); v_id uuid; v_sit jsonb;
begin
  if v_novo = '' then
    raise exception 'O texto do item ficaria vazio.' using errcode = 'P0001';
  end if;
  insert into public.rv_correcoes (vistoria_id, item_id, ambiente, item, texto_original, texto_corrigido,
                                   origem, situacao, tipo)
  values (p_vistoria, p_item, coalesce(p_ambiente, ''), coalesce(p_item_nome, ''),
          coalesce(p_texto_original, ''), v_novo, 'manual', 'aplicada', 'escrita')
  returning id into v_id;
  if nullif(btrim(coalesce(p_situacao, '')), '') is not null then
    v_sit := public.rv_definir_situacao_item(p_vistoria, p_item, p_situacao);
  end if;
  return jsonb_build_object('ok', true, 'correcao_id', v_id,
                            'situacao_antes', coalesce(v_sit ->> 'situacao_antes', ''),
                            'situacao', v_sit ->> 'situacao');
end $$;
revoke all on function public.rv_corrigir_texto_item(uuid, text, text, text, text, text, text) from public, anon;
grant execute on function public.rv_corrigir_texto_item(uuid, text, text, text, text, text, text) to authenticated;
