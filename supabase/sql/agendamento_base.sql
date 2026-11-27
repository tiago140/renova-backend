-- Agendamento em uma tela só com a vistoria base travada (Tiago, 26/11/2026).
--   Saída: entrada obrigatória. Nossa entrada (mesmo imóvel, ou código do contrato + endereço completo com complemento)
--          entra sozinha; senão PDF obrigatório (a imobiliária só manda PDF; o ZIP com as fotos é da Renova).
--   Revistoria: puxa a NOSSA saída pelo mesmo critério. A imobiliária não agenda sem ela; a Renova liga à mão (código
--          REVIST) ou, em último caso, anexa o PDF.
--   Endereço só pela rua e número (sem complemento) aparece como "possível, confira": bloco e apartamento diferentes
--   na mesma rua não entram sozinhos.

alter table public.portal_agenda add column if not exists entrada_zip_path text;

create or replace function public.rv_norm_end(p text)
returns text language sql immutable set search_path = '' as $$
  select regexp_replace(lower(public.app_sem_acento(coalesce(p, ''))), '[^a-z0-9]', '', 'g')
$$;

-- Candidatas para base da saída (entrada/constatação) ou da revistoria (saída), da melhor para a pior.
-- confianca: 'certa' (mesmo imóvel do cadastro, ou código do contrato + endereço completo) | 'confira' (só rua e número)
create or replace function public.rv_origens_candidatas(p_imovel_id uuid, p_tipo text, p_codigo text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  im public.rv_imoveis;
  v_tipos text[];
  v_rua text; v_num text; v_comp text; v_cod text;
  v jsonb;
begin
  select * into im from public.rv_imoveis where id = p_imovel_id;
  if not found then return '[]'::jsonb; end if;
  if not (coalesce(public.app_eh_gestor(), false) or coalesce(im.imob_id in (select public.rv_minhas_imobs()), false)) then
    return '[]'::jsonb;
  end if;
  v_tipos := case when upper(coalesce(p_tipo, '')) like 'SAI%' then array['entrada', 'constatacao']
                  when upper(coalesce(p_tipo, '')) like 'REV%' then array['saida']
                  when upper(coalesce(p_tipo, '')) like 'ENT%' then array['entrada'] end;   -- replicação entrada → entrada
  if v_tipos is null then return '[]'::jsonb; end if;
  v_rua := public.rv_norm_end(im.logradouro);
  v_num := regexp_replace(coalesce(im.numero, ''), '\D', '', 'g');
  v_comp := public.rv_norm_end(im.complemento);
  v_cod := upper(btrim(coalesce(nullif(btrim(p_codigo), ''), im.codigo_imobiliaria, '')));

  select coalesce(jsonb_agg(x.j order by x.ordem, x.data desc), '[]'::jsonb) into v from (
    select jsonb_build_object('id', vi.id, 'tipo', vi.tipo, 'endereco', vi.endereco, 'data', d.data, 'vistoriador', d.vist,
             'codigo_rv', d.codigo_rv, 'codigo_cliente', a.codigo_cliente, 'liberada', coalesce(r.situacao in ('liberada', 'em_contestacao', 'encerrada'), false),
             'confianca', case when m.certa then 'certa' else 'confira' end,
             'por', case when m.mesmo_imovel then 'imovel' when m.certa then 'codigo_endereco' else 'endereco' end) j,
           case when m.mesmo_imovel then 0 when m.certa then 1 else 2 end ordem, d.data
      from public.app_vistorias vi
      left join public.portal_agenda a on a.id = vi.agenda_id
      left join public.rv_revisoes r on r.vistoria_id = vi.id
      cross join lateral (select coalesce(nullif(vi.snapshot -> 'vistoria' ->> 'inicio', '')::timestamptz, vi.criado_em) as data,
                                 coalesce(nullif(vi.snapshot -> 'vistoria' ->> 'vistoriador', ''), vi.vistoriador_email) as vist,
                                 coalesce(a.codigo_rv, r.codigo_rv, vi.snapshot -> 'vistoria' ->> 'codigo_rv') as codigo_rv) d
      cross join lateral (
        select coalesce(a.imovel_id::text, vi.snapshot -> 'vistoria' ->> 'imovel_id') = p_imovel_id::text as mesmo_imovel,
               (length(v_rua) >= 5 and v_num <> '' and public.rv_norm_end(vi.endereco) like '%' || v_rua || '%'
                 and vi.endereco ~ ('(^|\D)' || v_num || '(\D|$)')) as mesma_rua,
               (v_comp = '' or public.rv_norm_end(vi.endereco) like '%' || v_comp || '%') as mesmo_comp,
               (v_cod <> '' and upper(btrim(coalesce(a.codigo_cliente, ''))) = v_cod
                 and (im.imob_id is null or coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)) = im.imob_id)) as mesmo_cod) e
      cross join lateral (select e.mesmo_imovel, (e.mesmo_imovel or (e.mesmo_cod and e.mesma_rua and e.mesmo_comp)) as certa) m
     where vi.tipo = any(v_tipos) and vi.snapshot is not null
       and (m.certa or (e.mesma_rua and e.mesmo_comp) or e.mesmo_cod)
       and (coalesce(public.app_eh_gestor(), false) or m.certa)   -- a imobiliária só vê as certas
     order by ordem, d.data desc
     limit 6
  ) x;
  return v;
end $$;
revoke all on function public.rv_origens_candidatas(uuid, text, text) from public, anon;
grant execute on function public.rv_origens_candidatas(uuid, text, text) to authenticated;

-- Renova liga à mão pelo código REVIST (último recurso antes do PDF).
create or replace function public.rv_origem_por_codigo(p_codigo text, p_tipo text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v jsonb; v_tipos text[];
begin
  if not coalesce(public.app_eh_gestor(), false) then raise exception 'Só a equipe Renova.' using errcode = '42501'; end if;
  v_tipos := case when upper(coalesce(p_tipo, '')) like 'SAI%' then array['entrada', 'constatacao']
                  when upper(coalesce(p_tipo, '')) like 'REV%' then array['saida']
                  when upper(coalesce(p_tipo, '')) like 'ENT%' then array['entrada'] end;
  select jsonb_build_object('id', vi.id, 'tipo', vi.tipo, 'endereco', vi.endereco, 'codigo_rv', coalesce(r.codigo_rv, a.codigo_rv),
           'data', coalesce(nullif(vi.snapshot -> 'vistoria' ->> 'inicio', '')::timestamptz, vi.criado_em),
           'vistoriador', coalesce(nullif(vi.snapshot -> 'vistoria' ->> 'vistoriador', ''), vi.vistoriador_email),
           'liberada', coalesce(r.situacao in ('liberada', 'em_contestacao', 'encerrada'), false), 'confianca', 'certa', 'por', 'codigo_rv')
    into v
    from public.app_vistorias vi
    left join public.rv_revisoes r on r.vistoria_id = vi.id
    left join public.portal_agenda a on a.id = vi.agenda_id
   where upper(btrim(coalesce(r.codigo_rv, a.codigo_rv, vi.snapshot -> 'vistoria' ->> 'codigo_rv', ''))) = upper(btrim(p_codigo))
     and vi.tipo = any(v_tipos) and vi.snapshot is not null
   limit 1;
  return v;
end $$;
revoke all on function public.rv_origem_por_codigo(text, text) from public, anon;
grant execute on function public.rv_origem_por_codigo(text, text) to authenticated;

-- Liga a base escolhida ao agendamento (equipe ou a imobiliária do agendamento; a imobiliária só uma base "certa").
create or replace function public.rv_agenda_definir_origem(p_agenda text, p_origem uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare a public.portal_agenda; vi public.app_vistorias; v_ok boolean;
begin
  if not coalesce(public.rv_pode_arquivo_agenda(p_agenda), false) then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  select x.* into a from public.portal_agenda x where x.id = p_agenda for update;
  if p_origem is null then update public.portal_agenda set origem_id = null where id = p_agenda; return; end if;
  select x.* into vi from public.app_vistorias x where x.id = p_origem;
  if vi.id is null then raise exception 'Vistoria base não encontrada.' using errcode = 'P0002'; end if;
  if not ((upper(a.tipo) like 'SAI%' and vi.tipo in ('entrada', 'constatacao')) or (upper(a.tipo) like 'REV%' and vi.tipo = 'saida')
          or (upper(a.tipo) like 'ENT%' and vi.tipo = 'entrada')) then
    raise exception 'Essa vistoria não serve de base para este tipo.' using errcode = '22023';
  end if;
  if not coalesce(public.app_eh_gestor(), false) then
    select exists (select 1 from jsonb_array_elements(public.rv_origens_candidatas(a.imovel_id, a.tipo, a.codigo_cliente)) c
                    where c ->> 'id' = p_origem::text and c ->> 'confianca' = 'certa') into v_ok;
    if not v_ok then raise exception 'Essa vistoria não é deste imóvel.' using errcode = '42501'; end if;
  end if;
  update public.portal_agenda set origem_id = p_origem::text where id = p_agenda;
end $$;
revoke all on function public.rv_agenda_definir_origem(text, uuid) from public, anon;
grant execute on function public.rv_agenda_definir_origem(text, uuid) to authenticated;

-- ZIP com as fotos da entrada (só a Renova). O arquivo sobe em rescisoes/agenda/<agenda>/...zip.
create or replace function public.rv_agenda_entrada_zip(p_agenda text, p_path text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not coalesce(public.app_eh_gestor(), false) then raise exception 'Só a equipe Renova anexa as fotos da entrada.' using errcode = '42501'; end if;
  if p_path is not null and (split_part(p_path, '/', 1) <> 'agenda' or split_part(p_path, '/', 2) <> p_agenda or p_path !~* '\.zip$') then
    raise exception 'Arquivo inválido.' using errcode = '22023';
  end if;
  update public.portal_agenda set entrada_zip_path = p_path where id = p_agenda;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
end $$;
revoke all on function public.rv_agenda_entrada_zip(text, text) from public, anon;
grant execute on function public.rv_agenda_entrada_zip(text, text) to authenticated;

-- Imóveis › última vistoria de cada imóvel (Tiago 26/11/2026, pedido do ADM: agendar a partir do imóvel, como na Guess).
create or replace function public.rv_imoveis_ultima_vistoria(p_ids uuid[])
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_object_agg(x.imovel_id, jsonb_build_object('tipo', x.tipo, 'data', x.dia, 'codigo_rv', x.codigo_rv, 'liberada', x.liberada)), '{}'::jsonb)
    from (
      select distinct on (a.imovel_id) a.imovel_id::text as imovel_id, coalesce(v.tipo, lower(a.tipo)) as tipo, a.dia, a.codigo_rv,
             coalesce(r.situacao in ('liberada', 'em_contestacao', 'encerrada'), false) as liberada
        from public.portal_agenda a
        join public.rv_imoveis im on im.id = a.imovel_id
        left join public.app_vistorias v on v.agenda_id = a.id
        left join public.rv_revisoes r on r.vistoria_id = v.id
       where a.imovel_id = any (p_ids)
         and a.dia <= (now() at time zone 'America/Sao_Paulo')::date
         and (coalesce(public.app_eh_gestor(), false) or im.imob_id in (select public.rv_minhas_imobs()))
       order by a.imovel_id, a.dia desc, a.inicio desc
    ) x
$$;
revoke all on function public.rv_imoveis_ultima_vistoria(uuid[]) from public, anon;
grant execute on function public.rv_imoveis_ultima_vistoria(uuid[]) to authenticated;
