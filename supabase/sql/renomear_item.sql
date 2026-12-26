-- Renomear item que veio do app, pelo painel e pela NOVA (Tiago, 19/12/2026: "trocar item" = renomear item, mudar texto,
-- trocar fotos). Ex.: "Porta" -> "Porta de correr". Mesmo molde de renomear_ambiente.sql. Vale para toda a equipe Renova.
-- O nome novo fica em rv_revisoes.nomes_itens ({ id do item: nome }) e é aplicado no próprio snapshot (nome do item e o
-- campo "item" das fotos dele): laudo, PDF, página web, link público e contestação mostram o mesmo nome.
-- Um gatilho NOVO reaplica o nome sempre que o snapshot é regravado (o app envia de novo). O gatilho nunca faz falhar a
-- gravação do app: qualquer erro devolve o snapshot exatamente como chegou.
-- Item incluído pelo painel continua sendo editado pelo modal do ambiente (rv_ambiente_painel_salvar).
-- Só aditivo. O único "drop" é o "drop trigger if exists" do próprio gatilho novo (rv_nomes_itens_reaplicar), para o
-- script poder rodar de novo sem erro; nenhum gatilho, função ou dado existente é removido.

alter table public.rv_revisoes add column if not exists nomes_itens jsonb;
comment on column public.rv_revisoes.nomes_itens is
  'Nomes de item escolhidos no painel: objeto {id do item: nome}. Reaplicado no snapshot a cada regravação.';

create or replace function public.rv_snapshot_com_nomes_itens(p_snapshot jsonb, p_nomes jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare s jsonb := p_snapshot; k text; v text; antigo text;
begin
  if s is null or p_nomes is null or jsonb_typeof(p_nomes) <> 'object' or p_nomes = '{}'::jsonb
     or jsonb_typeof(s -> 'itens') <> 'array' then return p_snapshot; end if;
  for k, v in select e.key, e.value #>> '{}' from jsonb_each(p_nomes) e loop
    continue when v is null or btrim(v) = '';
    select i.x ->> 'nome' into antigo from jsonb_array_elements(s -> 'itens') i(x)
     where i.x ->> 'id' = k and i.x ->> 'origem' is distinct from 'painel' limit 1;
    continue when antigo is null or antigo = v;
    s := jsonb_set(s, '{itens}', (select jsonb_agg(case when i.x ->> 'id' = k and i.x ->> 'origem' is distinct from 'painel'
                                                        then i.x || jsonb_build_object('nome', v) else i.x end order by i.n)
                                    from jsonb_array_elements(s -> 'itens') with ordinality i(x, n)));
    if jsonb_typeof(s -> 'fotos') = 'array' then
      s := jsonb_set(s, '{fotos}', (select coalesce(jsonb_agg(case when f.x ? 'item' and f.x ->> 'item_id' = k and f.x ->> 'item' = antigo
                                                                    then f.x || jsonb_build_object('item', v) else f.x end order by f.n), '[]'::jsonb)
                                      from jsonb_array_elements(s -> 'fotos') with ordinality f(x, n)));
    end if;
  end loop;
  return s;
end $$;

create or replace function public.rv_nomes_itens_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_nomes jsonb; v_snap jsonb;
begin
  if new.snapshot is null then return new; end if;
  begin
    select r.nomes_itens into v_nomes from public.rv_revisoes r where r.vistoria_id = new.id;
    if v_nomes is null then return new; end if;
    v_snap := public.rv_snapshot_com_nomes_itens(new.snapshot, v_nomes);
  exception when others then
    -- nunca bloquear a gravação do app: fica o snapshot como chegou
    raise warning 'rv_nomes_itens_reaplicar: nomes de item não reaplicados na vistoria % (%)', new.id, sqlstate;
    return new;
  end;
  if v_snap is not null then new.snapshot := v_snap; end if;
  return new;
end $$;
revoke all on function public.rv_nomes_itens_reaplicar_tg() from public, anon, authenticated;

-- ATENÇÃO: único "drop" do script, só do gatilho novo deste arquivo (permite rodar de novo).
drop trigger if exists rv_nomes_itens_reaplicar on public.app_vistorias;
create trigger rv_nomes_itens_reaplicar
  before insert or update of snapshot on public.app_vistorias
  for each row execute function public.rv_nomes_itens_reaplicar_tg();

-- Painel e NOVA (toda a equipe Renova): muda o nome do item que veio do app.
-- Laudo assinado e fechado: só o master, a mesma trava de rv_renomear_ambiente (mantida por consistência; aguardando o
-- Tiago dizer se vale também para o item).
create or replace function public.rv_renomear_item(p_vistoria uuid, p_item text, p_nome text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_nome text := left(btrim(regexp_replace(coalesce(p_nome, ''), '\s+', ' ', 'g')), 80); v_snap jsonb; v_map jsonb; v_antigo text;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova renomeia item.' using errcode = '42501';
  end if;
  if public.rv_laudo_assinado_fechado(p_vistoria) and not coalesce(public.rv_eh_master(), false) then
    raise exception 'Este laudo já foi assinado. Para mudar o nome do item, reabra a revisão da vistoria.' using errcode = 'P0001';
  end if;
  if char_length(v_nome) < 2 then raise exception 'Dê um nome ao item.' using errcode = 'P0001'; end if;
  select x.snapshot into v_snap from public.app_vistorias x where x.id = p_vistoria for update;
  if v_snap is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  select i ->> 'nome' into v_antigo from jsonb_array_elements(coalesce(v_snap -> 'itens', '[]'::jsonb)) i
   where i ->> 'id' = p_item and i ->> 'origem' is distinct from 'painel' limit 1;
  if not found then
    raise exception 'Item não encontrado (os incluídos pelo painel são editados em Editar, no ambiente).' using errcode = 'P0002';
  end if;
  select coalesce(r.nomes_itens, '{}'::jsonb) into v_map from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not found then raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001'; end if;
  v_map := v_map || jsonb_build_object(p_item, v_nome);
  update public.rv_revisoes set nomes_itens = v_map where vistoria_id = p_vistoria;
  update public.app_vistorias set snapshot = public.rv_snapshot_com_nomes_itens(snapshot, v_map), atualizado_em = now() where id = p_vistoria;
  return jsonb_build_object('ok', true, 'nome', v_nome, 'antes', v_antigo);
end $$;
revoke all on function public.rv_renomear_item(uuid, text, text) from public, anon;
grant execute on function public.rv_renomear_item(uuid, text, text) to authenticated;
