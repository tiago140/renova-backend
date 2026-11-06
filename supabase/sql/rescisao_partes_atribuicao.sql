-- Rescisão completa + atribuição pela Renova — Tiago 06/11/2026. Pode rodar mais de uma vez.
--
-- 1) Rescisão: m², mobília, planejados e mais de um locador/locatário (como na impressão do laudo).
--    O 1º locador e o 1º locatário continuam nos campos de sempre (link, CPF no cofre); os demais ficam em
--    portal_rescisoes.partes_extra. Ao agendar a saída pela rescisão, tudo vai para o agendamento
--    (portal_agenda.m2/mobilia/planejados/partes) e para o cadastro do imóvel (só o que estiver vazio lá).
-- 2) Atribuição: o sistema só SUGERE o vistoriador (modo 'sugerida'); a equipe confere e aperta
--    "Atribuir aos vistoriadores" (rv_atribuir_sugeridas_dia), que envia de uma vez para os celulares.
--    Enquanto não é atribuída, a imobiliária vê "A definir" (o painel não mostra a sugestão para ela).

-- ---------------------------------------------------------------- 1) rescisão
alter table public.portal_rescisoes add column if not exists m2 numeric;
alter table public.portal_rescisoes add column if not exists mobilia text;
alter table public.portal_rescisoes add column if not exists planejados boolean;
alter table public.portal_rescisoes add column if not exists partes_extra jsonb not null default '[]'::jsonb;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'portal_rescisoes_mobilia_chk') then
    alter table public.portal_rescisoes add constraint portal_rescisoes_mobilia_chk
      check (mobilia is null or mobilia in ('sem', 'semi', 'mobiliado'));
  end if;
end $$;

-- CPF (11) ou CNPJ (14) só com dígitos; mascarado/incompleto vira null (nunca grava pedaço de documento).
create or replace function public.rv_doc_valido(t text)
 returns text language sql immutable set search_path to '' as $function$
  select case when length(regexp_replace(coalesce(t, ''), '\D', '', 'g')) in (11, 14) and coalesce(t, '') !~ '[*•xX]'
              then regexp_replace(t, '\D', '', 'g') end
$function$;

-- Partes da rescisão no formato do laudo (Parte: papel, tipo, nome, documento, email, whats).
create or replace function public.rv_partes_da_rescisao(p_rescisao uuid)
 returns jsonb
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select coalesce(jsonb_agg(p order by o), '[]'::jsonb) from (
    select 1 as o, jsonb_strip_nulls(jsonb_build_object('papel', 'locador',
             'tipo', case when length(regexp_replace(coalesce(r.loc_cpf, ''), '\D', '', 'g')) = 14 then 'pj' else 'pf' end,
             'nome', r.loc_nome, 'documento', public.rv_doc_valido(r.loc_cpf),
             'email', nullif(r.loc_email, ''), 'whats', nullif(regexp_replace(coalesce(r.loc_whats, ''), '\D', '', 'g'), ''))) as p
      from public.portal_rescisoes r where r.id = p_rescisao and nullif(btrim(r.loc_nome), '') is not null
    union all
    select 2, jsonb_strip_nulls(jsonb_build_object('papel', 'locatario', 'tipo', 'pf', 'nome', r.inq_nome,
             'documento', public.rv_doc_valido(r.inq_cpf),
             'email', nullif(r.inq_email, ''), 'whats', nullif(regexp_replace(coalesce(r.inq_whats, ''), '\D', '', 'g'), '')))
      from public.portal_rescisoes r where r.id = p_rescisao and nullif(btrim(r.inq_nome), '') is not null
    union all
    select 3 + case when e ->> 'papel' = 'locador' then 0 else 1 end, jsonb_strip_nulls(jsonb_build_object(
             'papel', case when e ->> 'papel' = 'locador' then 'locador' else 'locatario' end,
             'tipo', case when length(regexp_replace(coalesce(e ->> 'documento', ''), '\D', '', 'g')) = 14 then 'pj' else 'pf' end,
             'nome', btrim(e ->> 'nome'), 'documento', public.rv_doc_valido(e ->> 'documento'),
             'email', nullif(btrim(coalesce(e ->> 'email', '')), ''), 'whats', nullif(regexp_replace(coalesce(e ->> 'whats', ''), '\D', '', 'g'), '')))
      from public.portal_rescisoes r, jsonb_array_elements(coalesce(r.partes_extra, '[]'::jsonb)) e
     where r.id = p_rescisao and nullif(btrim(e ->> 'nome'), '') is not null
  ) x
$function$;

-- Agendar a saída pela rescisão (versão com garantia, a que o painel chama): depois de criar o agendamento,
-- leva m², mobília, planejados e TODAS as partes da rescisão.
create or replace function public.rv_agendar_da_rescisao(p_rescisao_id uuid, p_dia date, p_inicio text,
                                                         p_vistoriador_email text, p_obs text, p_garantia text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_gar text := public.rv_garantia_codigo(p_garantia);
  r jsonb;
  x public.portal_rescisoes;
  v_partes jsonb;
begin
  r := public.rv_agendar_da_rescisao(p_rescisao_id, p_dia, p_inicio, p_vistoriador_email, p_obs);
  if v_gar is not null then
    update public.portal_agenda a set garantia = v_gar where a.id = r ->> 'agenda_id';
    update public.rv_locacoes l set garantia = v_gar where l.id = (r ->> 'locacao_id')::uuid;
  end if;
  select * into x from public.portal_rescisoes where id = p_rescisao_id;
  -- imóvel: o que a rescisão informou vale para o agendamento; no cadastro do imóvel só preenche o vazio
  if x.m2 is not null or x.mobilia is not null or x.planejados is not null then
    update public.portal_agenda a set
      m2 = coalesce(x.m2, a.m2),
      mobilia = coalesce(x.mobilia, a.mobilia),
      mobiliado = case when coalesce(x.mobilia, a.mobilia) is null then a.mobiliado else coalesce(x.mobilia, a.mobilia) <> 'sem' end,
      planejados = coalesce(x.planejados, a.planejados)
     where a.id = r ->> 'agenda_id';
    update public.rv_imoveis i set
      m2 = coalesce(i.m2, x.m2), mobilia = coalesce(i.mobilia, x.mobilia), planejados = coalesce(i.planejados, x.planejados),
      atualizado_em = now()
     where i.id = (r ->> 'imovel_id')::uuid;
  end if;
  v_partes := public.rv_partes_da_rescisao(p_rescisao_id);
  if jsonb_array_length(v_partes) > 0 then
    update public.portal_agenda a set partes = v_partes where a.id = r ->> 'agenda_id';
  end if;
  return r || jsonb_build_object('garantia', v_gar, 'partes', jsonb_array_length(v_partes));
end $function$;

-- ---------------------------------------------------------------- 2) atribuição pela Renova
-- O sistema passa a só sugerir (a equipe aprova). Para voltar ao automático: troque 'sugerida' por 'automatica'.
update public.rv_ajustes set valor = coalesce(valor, '{}'::jsonb) || '{"modo": "sugerida"}'::jsonb where chave = 'atribuicao';

-- "Atribuir aos vistoriadores": aprova de uma vez as sugestões do dia (e as que a equipe escolheu na tela)
-- e envia para os celulares. Devolve quantas foram atribuídas e quantas ficaram sem vistoriador.
create or replace function public.rv_atribuir_sugeridas_dia(p_dia date default null, p_ids text[] default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare a record; n integer := 0; sem integer := 0;
begin
  perform public.rv_exigir_gestor();
  if p_dia is null and p_ids is null then raise exception 'Informe o dia ou as vistorias.' using errcode = '22023'; end if;
  for a in
    select g.id, t.sugerido_email
      from public.portal_agenda g
      left join public.rv_agenda_atribuicoes t on t.agenda_id = g.id
     where (p_dia is null or g.dia = p_dia) and g.vist_email is null and (p_ids is null or g.id = any (p_ids))
  loop
    if nullif(btrim(a.sugerido_email), '') is null then sem := sem + 1; continue; end if;
    perform public.rv_atribuir_vistoriador(a.id, lower(a.sugerido_email));
    n := n + 1;
  end loop;
  return jsonb_build_object('atribuidas', n, 'sem_vistoriador', sem);
end $function$;
revoke execute on function public.rv_atribuir_sugeridas_dia(date, text[]) from public, anon;
grant execute on function public.rv_atribuir_sugeridas_dia(date, text[]) to authenticated;
revoke execute on function public.rv_partes_da_rescisao(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------- 3) entrada em PDF ligada ao agendamento
-- O PDF da entrada anexado na rescisão (categoria vist_entrada) vai para o agendamento da saída; a Nova lê no servidor
-- (função entrada-agenda) e o app recebe pronto: "Montar pelo PDF" ou "Abrir o PDF".
alter table public.portal_agenda add column if not exists entrada_pdf_path text;      -- bucket rescisoes
alter table public.portal_agenda add column if not exists entrada_laudo_lido uuid;    -- app_laudos_lidos.id

-- Dados extras da rescisão para a tela de agendar (o que rv_listar_rescisoes não traz) + o PDF da entrada, se houver.
create or replace function public.rv_rescisao_extras(p_id uuid)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to ''
as $function$
declare r public.portal_rescisoes; d record;
begin
  select * into r from public.portal_rescisoes where id = p_id;
  if not found then return null; end if;
  if not (coalesce(public.app_eh_gestor(), false) or coalesce(r.imob_id in (select public.rv_minhas_imobs()), false)) then
    raise exception 'Sem acesso a esta rescisão.' using errcode = '42501';
  end if;
  select x.nome, x.path, x.bytes into d from public.portal_resc_docs x
   where x.rescisao_id = p_id and x.categoria = 'vist_entrada' and (x.tipo ilike '%pdf%' or x.nome ilike '%.pdf')
   order by x.criado_em desc limit 1;
  return jsonb_build_object('m2', r.m2, 'mobilia', r.mobilia, 'planejados', r.planejados,
    'partes_extra', (select coalesce(jsonb_agg(jsonb_build_object('papel', e ->> 'papel', 'nome', e ->> 'nome')), '[]'::jsonb)
                       from jsonb_array_elements(coalesce(r.partes_extra, '[]'::jsonb)) e),
    'entrada', case when d.path is null then null else jsonb_build_object('nome', d.nome, 'path', d.path, 'bytes', d.bytes) end);
end $function$;

-- PDF da entrada de um agendamento (para a função entrada-agenda). Quem pode: gestor ou a imobiliária do agendamento.
create or replace function public.rv_entrada_agenda_pdf(p_agenda text)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to ''
as $function$
declare a public.portal_agenda; v_path text; v_nome text;
begin
  select * into a from public.portal_agenda where id = p_agenda;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if not (coalesce(public.app_eh_gestor(), false)
          or coalesce(coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)) in (select public.rv_minhas_imobs()), false)) then
    raise exception 'Sem acesso a este agendamento.' using errcode = '42501';
  end if;
  select x.path, x.nome into v_path, v_nome from public.portal_resc_docs x
    join public.portal_rescisoes r on r.id = x.rescisao_id
   where r.agenda_id = p_agenda and x.categoria = 'vist_entrada' and (x.tipo ilike '%pdf%' or x.nome ilike '%.pdf')
   order by x.criado_em desc limit 1;
  v_path := coalesce(v_path, a.entrada_pdf_path);
  return jsonb_build_object('path', v_path, 'nome', v_nome, 'imovel', a.imovel, 'empresa', a.empresa,
                            'ja_lido', a.entrada_laudo_lido is not null and v_path is not distinct from a.entrada_pdf_path);
end $function$;

revoke execute on function public.rv_rescisao_extras(uuid), public.rv_entrada_agenda_pdf(text) from public, anon;
grant execute on function public.rv_rescisao_extras(uuid), public.rv_entrada_agenda_pdf(text) to authenticated;
