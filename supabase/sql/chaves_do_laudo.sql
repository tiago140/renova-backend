-- "Alterar chaves" no painel (Tiago 13/11/2026): a equipe Renova corrige as chaves de um laudo, inclusive antigo,
-- sem depender do celular. A correção fica em rv_revisoes.chaves e vale mais que o que o app gravou (o snapshot
-- não é mexido: se o celular reenviar a vistoria, a correção continua). null = vale o que o app gravou.
--   chaves = {"com": true|false, "quantidade": int, "local": text, "motivo": text}
--     com = true  → quantidade (0 = não informada) e local (com quem estão; texto livre)
--     com = false → motivo (texto livre; as mesmas opções do app)
-- Depois de liberado, a troca pede o PDF de novo (rv_laudo_pedir). Aditivo: uma coluna e duas funções novas.
alter table public.rv_revisoes add column if not exists chaves jsonb;
comment on column public.rv_revisoes.chaves is
  'Chaves corrigidas no painel: {com, quantidade, local, motivo}. null = vale o que o app gravou no snapshot.';

-- Valor de hoje: {atual (o que vale), propria (true se corrigido no painel), do_app (o que o vistoriador gravou)}.
create or replace function public.rv_chaves_do_laudo(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  with app as (
    select jsonb_build_object(
             'com', case when v.snapshot -> 'vistoria' ->> 'com_chaves' in ('true', '1') then true
                         when v.snapshot -> 'vistoria' ->> 'com_chaves' in ('false', '0') then false end,
             'quantidade', coalesce(nullif(regexp_replace(coalesce(v.snapshot -> 'vistoria' ->> 'qtd_chaves', ''), '\D', '', 'g'), '')::int, 0),
             'local', coalesce(v.snapshot -> 'vistoria' ->> 'local_chaves', ''),
             'motivo', coalesce(v.snapshot -> 'vistoria' ->> 'motivo_sem_chaves', '')) as j
      from public.app_vistorias v where v.id = p_vistoria
  )
  select jsonb_build_object('atual', coalesce(r.chaves, app.j), 'propria', r.chaves is not null, 'do_app', app.j)
    from public.rv_revisoes r, app
   where r.vistoria_id = p_vistoria and public.app_eh_gestor()
$$;
revoke all on function public.rv_chaves_do_laudo(uuid) from public, anon;
grant execute on function public.rv_chaves_do_laudo(uuid) to authenticated;

-- Grava a correção (p_chaves null = voltar ao que o app gravou).
create or replace function public.rv_alterar_chaves(p_vistoria uuid, p_chaves jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_antes jsonb;
  v_situacao text;
  v_novo jsonb;
  v_com boolean;
  v_qtd int;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova pode alterar as chaves do laudo.' using errcode = '42501';
  end if;
  if p_chaves is not null and jsonb_typeof(p_chaves) <> 'null' then
    if jsonb_typeof(p_chaves) <> 'object' or jsonb_typeof(p_chaves -> 'com') <> 'boolean' then
      raise exception 'Chaves: diga se o imóvel foi vistoriado com ou sem chaves.' using errcode = 'P0001';
    end if;
    v_com := (p_chaves ->> 'com')::boolean;
    v_qtd := greatest(0, least(999, coalesce(nullif(regexp_replace(coalesce(p_chaves ->> 'quantidade', ''), '\D', '', 'g'), '')::int, 0)));
    v_novo := jsonb_build_object(
      'com', v_com,
      'quantidade', case when v_com then v_qtd else 0 end,
      'local', case when v_com then left(btrim(coalesce(p_chaves ->> 'local', '')), 200) else '' end,
      'motivo', case when v_com then '' else left(btrim(coalesce(p_chaves ->> 'motivo', '')), 200) end);
  end if;
  select r.chaves, r.situacao into v_antes, v_situacao
    from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not found then
    raise exception 'Revisão não encontrada para esta vistoria.' using errcode = 'P0001';
  end if;
  if v_antes is not distinct from v_novo then
    return jsonb_build_object('ok', true, 'mudou', false);
  end if;
  update public.rv_revisoes set chaves = v_novo where vistoria_id = p_vistoria;
  if v_situacao in ('liberada', 'em_contestacao', 'encerrada') then
    begin
      perform public.rv_laudo_pedir(p_vistoria);   -- o PDF sai de novo com as chaves corrigidas
    exception when others then
      raise warning 'rv_alterar_chaves: %', sqlerrm;
    end;
  end if;
  return jsonb_build_object('ok', true, 'mudou', true);
end $$;
revoke all on function public.rv_alterar_chaves(uuid, jsonb) from public, anon;
grant execute on function public.rv_alterar_chaves(uuid, jsonb) to authenticated;
