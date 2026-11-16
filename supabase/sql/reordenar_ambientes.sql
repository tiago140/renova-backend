-- Reordenar os ambientes da vistoria pelo painel (Tiago, 16/11/2026), principalmente nas vistorias em equipe, em que
-- cada vistoriador cria os seus ambientes e a ordem final sai misturada.
-- A ordem escolhida fica em rv_revisoes.ordem_ambientes (lista de ids) e é aplicada no próprio snapshot (campo
-- "ordem" de cada ambiente): assim o laudo, a página web, o link público e a contestação seguem a mesma ordem, sem
-- mudar cada leitor. Um gatilho reaplica a ordem sempre que o snapshot é regravado (o app envia de novo, ou a equipe
-- é juntada outra vez), no mesmo molde de rv_midias_reaplicar. Nada do conteúdo dos ambientes ou dos itens muda.

alter table public.rv_revisoes add column if not exists ordem_ambientes jsonb;
comment on column public.rv_revisoes.ordem_ambientes is
  'Ordem dos ambientes escolhida no painel: lista de ids. Reaplicada no snapshot a cada regravação.';

-- Snapshot com a ordem aplicada: os ambientes da lista ganham ordem 1..n; os demais (novos, fora da lista) vêm
-- depois, na ordem que já tinham.
create or replace function public.rv_snapshot_com_ordem(p_snapshot jsonb, p_ordem jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select case
    when p_snapshot is null or jsonb_typeof(p_snapshot -> 'ambientes') <> 'array'
      or p_ordem is null or jsonb_typeof(p_ordem) <> 'array' or jsonb_array_length(p_ordem) = 0 then p_snapshot
    else jsonb_set(p_snapshot, '{ambientes}', coalesce((
      select jsonb_agg(a.x || jsonb_build_object('ordem',
                 coalesce(o.pos, 100000 + coalesce(nullif(a.x ->> 'ordem', '')::numeric::int, a.n::int))) order by a.n)
        from jsonb_array_elements(p_snapshot -> 'ambientes') with ordinality a(x, n)
        left join (select t.v #>> '{}' as id, min(t.pos)::int as pos
                     from jsonb_array_elements(p_ordem) with ordinality t(v, pos) group by 1) o on o.id = a.x ->> 'id'
    ), '[]'::jsonb))
  end
$$;

create or replace function public.rv_ordem_ambientes_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_ordem jsonb;
begin
  if new.snapshot is null then return new; end if;
  select r.ordem_ambientes into v_ordem from public.rv_revisoes r where r.vistoria_id = new.id;
  if v_ordem is not null then
    new.snapshot := public.rv_snapshot_com_ordem(new.snapshot, v_ordem);
  end if;
  return new;
end $$;
revoke all on function public.rv_ordem_ambientes_reaplicar_tg() from public, anon, authenticated;

drop trigger if exists rv_ordem_ambientes_reaplicar on public.app_vistorias;
create trigger rv_ordem_ambientes_reaplicar
  before insert or update of snapshot on public.app_vistorias
  for each row execute function public.rv_ordem_ambientes_reaplicar_tg();

-- Painel (equipe Renova): grava a ordem. [p_ids] = ids dos ambientes, na ordem nova. Lista vazia = volta à ordem do app
-- (a ordem original não é guardada: os ambientes ficam como estão no momento).
create or replace function public.rv_reordenar_ambientes(p_vistoria uuid, p_ids text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_ids jsonb := to_jsonb(coalesce(p_ids, '{}'::text[]));
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova reordena os ambientes.' using errcode = '42501';
  end if;
  update public.rv_revisoes set ordem_ambientes = case when jsonb_array_length(v_ids) = 0 then null else v_ids end
   where vistoria_id = p_vistoria;
  if not found then
    raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001';
  end if;
  -- regrava o snapshot: o gatilho acima aplica a ordem (e os outros gatilhos pedem o PDF novo)
  update public.app_vistorias set snapshot = public.rv_snapshot_com_ordem(snapshot, v_ids), atualizado_em = now()
   where id = p_vistoria;
  return jsonb_build_object('ok', true, 'ambientes', jsonb_array_length(v_ids));
end $$;
revoke all on function public.rv_reordenar_ambientes(uuid, text[]) from public, anon;
grant execute on function public.rv_reordenar_ambientes(uuid, text[]) to authenticated;
