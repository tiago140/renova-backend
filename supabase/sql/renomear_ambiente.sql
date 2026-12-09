-- Renomear ambiente que veio do app, pelo painel (Tiago, 09/12/2026). Ex.: "Área gourmet" -> "Área de piscina".
-- O nome novo fica em rv_revisoes.nomes_ambientes ({ id do ambiente: nome }) e é aplicado no próprio snapshot (nome do
-- ambiente e o campo "ambiente" das fotos dele): laudo, PDF, página web, link público e contestação mostram o mesmo nome.
-- Um gatilho reaplica o nome sempre que o snapshot é regravado (o app envia de novo), no molde de rv_ordem_ambientes_reaplicar.
-- Ambiente incluído pelo painel continua sendo editado pelo modal próprio (rv_ambiente_painel_salvar).

alter table public.rv_revisoes add column if not exists nomes_ambientes jsonb;
comment on column public.rv_revisoes.nomes_ambientes is
  'Nomes de ambiente escolhidos no painel: objeto {id do ambiente: nome}. Reaplicado no snapshot a cada regravação.';

create or replace function public.rv_snapshot_com_nomes(p_snapshot jsonb, p_nomes jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare s jsonb := p_snapshot; k text; v text; antigo text; ids jsonb;
begin
  if s is null or p_nomes is null or jsonb_typeof(p_nomes) <> 'object' or p_nomes = '{}'::jsonb
     or jsonb_typeof(s -> 'ambientes') <> 'array' then return p_snapshot; end if;
  for k, v in select e.key, e.value #>> '{}' from jsonb_each(p_nomes) e loop
    select a.x ->> 'nome' into antigo from jsonb_array_elements(s -> 'ambientes') a(x)
     where a.x ->> 'id' = k and a.x ->> 'origem' is distinct from 'painel' limit 1;
    continue when antigo is null or antigo = v;
    s := jsonb_set(s, '{ambientes}', (select jsonb_agg(case when a.x ->> 'id' = k then a.x || jsonb_build_object('nome', v) else a.x end order by a.n)
                                         from jsonb_array_elements(s -> 'ambientes') with ordinality a(x, n)));
    if jsonb_typeof(s -> 'itens') = 'array' and jsonb_typeof(s -> 'fotos') = 'array' then
      select coalesce(jsonb_agg(i.x ->> 'id'), '[]'::jsonb) into ids from jsonb_array_elements(s -> 'itens') i(x) where i.x ->> 'ambiente_id' = k;
      s := jsonb_set(s, '{fotos}', (select coalesce(jsonb_agg(case when f.x ? 'ambiente' and ids ? (f.x ->> 'item_id') and f.x ->> 'ambiente' = antigo
                                                                    then f.x || jsonb_build_object('ambiente', v) else f.x end order by f.n), '[]'::jsonb)
                                      from jsonb_array_elements(s -> 'fotos') with ordinality f(x, n)));
    end if;
  end loop;
  return s;
end $$;

create or replace function public.rv_nomes_ambientes_reaplicar_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_nomes jsonb;
begin
  if new.snapshot is null then return new; end if;
  select r.nomes_ambientes into v_nomes from public.rv_revisoes r where r.vistoria_id = new.id;
  if v_nomes is not null then new.snapshot := public.rv_snapshot_com_nomes(new.snapshot, v_nomes); end if;
  return new;
end $$;
revoke all on function public.rv_nomes_ambientes_reaplicar_tg() from public, anon, authenticated;

drop trigger if exists rv_nomes_ambientes_reaplicar on public.app_vistorias;
create trigger rv_nomes_ambientes_reaplicar
  before insert or update of snapshot on public.app_vistorias
  for each row execute function public.rv_nomes_ambientes_reaplicar_tg();

-- Painel (equipe Renova): muda o nome do ambiente que veio do app. Laudo assinado e fechado só o master mexe.
create or replace function public.rv_renomear_ambiente(p_vistoria uuid, p_ambiente text, p_nome text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_nome text := left(btrim(regexp_replace(coalesce(p_nome, ''), '\s+', ' ', 'g')), 80); v_snap jsonb; v_map jsonb;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova renomeia ambiente.' using errcode = '42501';
  end if;
  if public.rv_laudo_assinado_fechado(p_vistoria) and not coalesce(public.rv_eh_master(), false) then
    raise exception 'Este laudo já foi assinado. Para mudar o nome do ambiente, reabra a revisão da vistoria.' using errcode = 'P0001';
  end if;
  if char_length(v_nome) < 2 then raise exception 'Dê um nome ao ambiente.' using errcode = 'P0001'; end if;
  if public.app_sem_acento(lower(v_nome)) ~ '^chaves?$' then raise exception '"Chaves" não é ambiente: use o quadro de chaves.' using errcode = 'P0001'; end if;
  select x.snapshot into v_snap from public.app_vistorias x where x.id = p_vistoria for update;
  if v_snap is null then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  if not exists (select 1 from jsonb_array_elements(coalesce(v_snap -> 'ambientes', '[]'::jsonb)) a
                  where a ->> 'id' = p_ambiente and a ->> 'origem' is distinct from 'painel') then
    raise exception 'Ambiente não encontrado (os incluídos pelo painel são editados em Editar).' using errcode = 'P0002';
  end if;
  select coalesce(r.nomes_ambientes, '{}'::jsonb) into v_map from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not found then raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001'; end if;
  v_map := v_map || jsonb_build_object(p_ambiente, v_nome);
  update public.rv_revisoes set nomes_ambientes = v_map where vistoria_id = p_vistoria;
  update public.app_vistorias set snapshot = public.rv_snapshot_com_nomes(snapshot, v_map), atualizado_em = now() where id = p_vistoria;
  return jsonb_build_object('ok', true, 'nome', v_nome);
end $$;
revoke all on function public.rv_renomear_ambiente(uuid, text, text) from public, anon;
grant execute on function public.rv_renomear_ambiente(uuid, text, text) to authenticated;
