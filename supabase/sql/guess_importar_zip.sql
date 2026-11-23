-- Entrada da Guess pelo ZIP (Tiago, 23/11/2026).
-- A Guess exporta cada vistoria num ZIP: um JSON (JSON-API-Agendamento-…json) e as fotos em pastas por ambiente.
-- O painel (Vistorias › Importar entrada da Guess) abre o ZIP no navegador, sobe as fotos para o bucket 'vistorias'
-- (em <vistoria>/painel/<foto>.jpg, com .mini.jpg e .ia.jpg ao lado) e chama rv_guess_importar com o "retrato"
-- (snapshot, mesmo formato das vistorias feitas no app). A vistoria entra com status 'importada': não vai para a
-- Revisão, a Correção, o laudo nem a cobrança. Serve de ENTRADA para a saída do mesmo imóvel: a agenda-app acha
-- pelo código do imóvel + imobiliária (snapshot.vistoria.solicitante = empresa da agenda) e o app mostra as fotos
-- por ambiente e item na saída.
--
-- Funções (só gestor):
--   rv_guess_imoveis(p_codigo)          → imóveis com esse código (agenda, cobrança e vistorias do app) para escolher
--   rv_guess_importar(p_snapshot, p_fotos) → grava (ou regrava) a vistoria importada e as fotos
--   rv_guess_importadas(p_limite)       → as últimas importadas
-- Rastro: rv_ext_vistorias (parceiro 'guess', situacao 'importada') — a mesma tabela da integração por API.

create or replace function public.rv_guess_imoveis(p_codigo text)
returns table (empresa text, imovel text, ultima date, fonte text, vezes bigint)
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_cod text := lpad(regexp_replace(coalesce(p_codigo, ''), '\D', '', 'g'), 5, '0');
begin
  if not public.app_eh_gestor() then raise exception 'sem_permissao'; end if;
  if v_cod = '00000' then return; end if;
  return query
  with c as (
    select g.empresa as emp, g.imovel as imo, g.dia as quando, 'agenda'::text as fonte
      from public.portal_agenda g where split_part(g.imovel, ' - ', 1) = v_cod
    union all
    select v.empresa, v.imovel, nullif(left(v.inicio, 10), '')::date, 'cobrança'
      from public.portal_vistorias v
     where split_part(v.imovel, ' - ', 1) = v_cod and coalesce(v.ativo, true) and left(v.inicio, 10) ~ '^\d{4}-\d{2}-\d{2}$'
    union all
    select coalesce(g.empresa, a.snapshot->'vistoria'->>'solicitante'), a.endereco, a.criado_em::date, 'app'
      from public.app_vistorias a left join public.portal_agenda g on g.id = a.agenda_id
     where split_part(a.endereco, ' - ', 1) = v_cod
  )
  select c.emp, (array_agg(c.imo order by c.quando desc nulls last))[1], max(c.quando),
         string_agg(distinct c.fonte, ', '), count(*)
    from c where coalesce(c.emp, '') <> ''
   group by upper(c.emp), c.emp
   order by max(c.quando) desc nulls last
   limit 20;
end $$;

create or replace function public.rv_guess_importar(p_snapshot jsonb, p_fotos jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v jsonb := p_snapshot->'vistoria';
  v_id uuid;
  v_status text;
  v_email text := 'integracao.guess@renovavistoria.com.br';
  v_n int;
begin
  if not public.app_eh_gestor() then raise exception 'sem_permissao'; end if;
  if coalesce((p_snapshot->>'versao')::int, 0) <> 1 or v is null then raise exception 'snapshot_invalido'; end if;
  v_id := (v->>'id')::uuid;
  if coalesce(v->>'origem_externa', '') <> 'guess' or coalesce(v->>'vistoria_ext', '') = '' then raise exception 'nao_e_guess'; end if;
  if coalesce(v->>'tipo', '') not in ('entrada', 'constatacao', 'saida') then raise exception 'tipo_invalido'; end if;
  if split_part(coalesce(v->>'endereco', ''), ' - ', 1) !~ '^\d{3,}$' or coalesce(v->>'solicitante', '') = '' then
    raise exception 'imovel_sem_codigo';
  end if;
  if jsonb_typeof(p_fotos) <> 'array' or jsonb_array_length(p_fotos) = 0 then raise exception 'sem_fotos'; end if;
  -- Fotos só da própria pasta da vistoria (o navegador sobe em <vistoria>/painel/…).
  if exists (select 1 from jsonb_array_elements(p_fotos) f where f->>'storage_path' not like v_id::text || '/painel/%') then
    raise exception 'foto_fora_da_pasta';
  end if;

  select a.status into v_status from public.app_vistorias a where a.id = v_id;
  if v_status is not null and v_status <> 'importada' then raise exception 'ja_existe_vistoria_do_app'; end if;

  insert into public.app_vistorias (id, tipo, status, endereco, vistoriador_email, agenda_id, entrada_id, snapshot,
                                    snapshot_hash, total_fotos, atualizado_em)
  values (v_id, v->>'tipo', 'importada', v->>'endereco', v_email, null, null, p_snapshot,
          encode(extensions.digest(p_snapshot::text, 'sha256'), 'hex'), jsonb_array_length(p_fotos), now())
  on conflict (id) do update set tipo = excluded.tipo, endereco = excluded.endereco, snapshot = excluded.snapshot,
    snapshot_hash = excluded.snapshot_hash, total_fotos = excluded.total_fotos, atualizado_em = now()
  where public.app_vistorias.status = 'importada';

  insert into public.app_fotos (id, vistoria_id, item_id, storage_path, sha256, bytes, midia, origem, capturada_em,
                                confirmada, confirmada_em, vistoriador_email)
  select (f->>'id')::uuid, v_id, f->>'item_id', f->>'storage_path', f->>'sha256', (f->>'bytes')::bigint,
         coalesce(f->>'midia', 'foto'), 'guess', coalesce((f->>'capturada_em')::timestamptz, now()), true, now(), v_email
    from jsonb_array_elements(p_fotos) f
  on conflict (id) do update set item_id = excluded.item_id, storage_path = excluded.storage_path,
    sha256 = excluded.sha256, bytes = excluded.bytes, confirmada = true, confirmada_em = now();
  get diagnostics v_n = row_count;

  insert into public.rv_ext_vistorias (parceiro, vistoria_ext, vistoria_id, imobiliaria_ext, codigo_imovel, tipo,
                                       versao_ext, situacao, tentativas, importada_em, total_fotos, fotos_ok, erro, atualizado_em)
  values ('guess', v->>'vistoria_ext', v_id, v->>'imobiliaria_ext', split_part(v->>'endereco', ' - ', 1),
          upper(v->>'tipo'), null, 'importada', 0, now(), jsonb_array_length(p_fotos), v_n, null, now())
  on conflict (parceiro, vistoria_ext) do update set vistoria_id = excluded.vistoria_id,
    codigo_imovel = excluded.codigo_imovel, situacao = 'importada', importada_em = now(),
    total_fotos = excluded.total_fotos, fotos_ok = excluded.fotos_ok, erro = null, atualizado_em = now();

  return jsonb_build_object('id', v_id, 'fotos', v_n, 'regravada', v_status is not null);
end $$;

create or replace function public.rv_guess_importadas(p_limite int default 50)
returns table (id uuid, endereco text, imobiliaria text, tipo text, feita_em text, fotos int, importada_em timestamptz)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not public.app_eh_gestor() then raise exception 'sem_permissao'; end if;
  return query
  select a.id, a.endereco, a.snapshot->'vistoria'->>'solicitante', a.tipo, a.snapshot->'vistoria'->>'inicio',
         a.total_fotos, coalesce(x.importada_em, a.atualizado_em)
    from public.app_vistorias a
    left join public.rv_ext_vistorias x on x.parceiro = 'guess' and x.vistoria_id = a.id
   where a.status = 'importada' and a.snapshot->'vistoria'->>'origem_externa' = 'guess'
   order by coalesce(x.importada_em, a.atualizado_em) desc
   limit greatest(1, least(coalesce(p_limite, 50), 500));
end $$;

revoke all on function public.rv_guess_imoveis(text) from public, anon;
revoke all on function public.rv_guess_importar(jsonb, jsonb) from public, anon;
revoke all on function public.rv_guess_importadas(int) from public, anon;
grant execute on function public.rv_guess_imoveis(text) to authenticated;
grant execute on function public.rv_guess_importar(jsonb, jsonb) to authenticated;
grant execute on function public.rv_guess_importadas(int) to authenticated;

-- ===================================================================== Destino da entrada (Tiago, 23/11/2026)
-- Uma vistoria por vez: o painel sobe o ZIP e o PDF da Guess (o nome do PDF traz imobiliária, código e endereço),
-- confere o endereço e decide: (a) já tem SAÍDA agendada com o mesmo código → liga a entrada a ela (origem_id) e
-- atribui o vistoriador; (b) não tem → a entrada fica guardada, ligada ao imóvel do cadastro (snapshot.vistoria.imovel_id),
-- e "Agendar saída" abre o agendamento com o imóvel; a vistoria inicial (rv_origem_sugerida) já acha esta entrada.

-- Saídas agendadas (de 7 dias atrás em diante) com o mesmo código do imóvel.
create or replace function public.rv_guess_saidas(p_codigo text)
returns table (id text, dia date, inicio text, empresa text, imovel text, bairro text, cidade text,
               vist_email text, vist_nome text, origem_id text)
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_cod text := lpad(regexp_replace(coalesce(p_codigo, ''), '\D', '', 'g'), 5, '0');
begin
  if not public.app_eh_gestor() then raise exception 'sem_permissao'; end if;
  return query
  select g.id, g.dia, g.inicio, g.empresa, g.imovel, g.bairro, g.cidade,
         coalesce(nullif(btrim(g.vist_email), ''), nullif(btrim(at.vist_email), '')),
         coalesce(nullif(btrim(g.vist_nome), ''), nullif(btrim(at.vist_nome), '')), g.origem_id
    from public.portal_agenda g
    left join public.rv_agenda_atribuicoes at on at.agenda_id = g.id
   where upper(coalesce(g.tipo, '')) like 'SAI%'
     and split_part(g.imovel, ' - ', 1) = v_cod
     and g.dia >= (now() at time zone 'America/Sao_Paulo')::date - 7
   order by g.dia, g.inicio
   limit 20;
end $$;

-- Liga a entrada importada à saída agendada (a saída do app nasce dela). Não troca uma vistoria inicial
-- já escolhida que não seja da Guess, a menos que p_trocar = true.
create or replace function public.rv_guess_ligar_saida(p_agenda text, p_vistoria uuid, p_trocar boolean default false)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  a public.portal_agenda;
  v_atual_guess boolean;
begin
  if not public.app_eh_gestor() then raise exception 'sem_permissao'; end if;
  if not exists (select 1 from public.app_vistorias v where v.id = p_vistoria and v.status = 'importada') then
    raise exception 'entrada_nao_importada';
  end if;
  select * into a from public.portal_agenda g where g.id = p_agenda;
  if not found then raise exception 'agendamento_nao_encontrado'; end if;
  if upper(coalesce(a.tipo, '')) not like 'SAI%' then raise exception 'nao_e_saida'; end if;
  if coalesce(a.origem_id, '') <> '' and a.origem_id <> p_vistoria::text and not coalesce(p_trocar, false) then
    select exists (select 1 from public.app_vistorias v where v.id::text = a.origem_id and v.status = 'importada') into v_atual_guess;
    if not coalesce(v_atual_guess, false) then raise exception 'saida_ja_tem_inicial'; end if;
  end if;
  update public.portal_agenda set origem_id = p_vistoria::text, atualizado = now() where id = p_agenda;
  return jsonb_build_object('agenda', p_agenda, 'vistoria', p_vistoria);
end $$;

-- Liga a entrada importada a um imóvel do cadastro (para a vistoria inicial do agendamento achar).
create or replace function public.rv_guess_definir_imovel(p_vistoria uuid, p_imovel uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.app_eh_gestor() then raise exception 'sem_permissao'; end if;
  if not exists (select 1 from public.rv_imoveis i where i.id = p_imovel) then raise exception 'imovel_nao_encontrado'; end if;
  update public.app_vistorias
     set snapshot = jsonb_set(snapshot, '{vistoria,imovel_id}', to_jsonb(p_imovel::text)), atualizado_em = now()
   where id = p_vistoria and status = 'importada';
  if not found then raise exception 'entrada_nao_importada'; end if;
end $$;

revoke all on function public.rv_guess_saidas(text) from public, anon;
revoke all on function public.rv_guess_ligar_saida(text, uuid, boolean) from public, anon;
revoke all on function public.rv_guess_definir_imovel(uuid, uuid) from public, anon;
grant execute on function public.rv_guess_saidas(text) to authenticated;
grant execute on function public.rv_guess_ligar_saida(text, uuid, boolean) to authenticated;
grant execute on function public.rv_guess_definir_imovel(uuid, uuid) to authenticated;

-- rv_origem_sugerida (vistoria_inicial.sql) também acha a entrada importada pelo imóvel ligado a ela.
do $$
declare d text := pg_get_functiondef('public.rv_origem_sugerida(uuid, text)'::regprocedure);
        n int;
begin
  if position('vistoria'' ->> ''imovel_id''' in d) > 0 then return; end if; -- já aplicado
  n := (length(d) - length(replace(d, 'a.imovel_id = p_imovel_id', ''))) / length('a.imovel_id = p_imovel_id');
  if n <> 3 then raise exception 'rv_origem_sugerida mudou (achei % trechos, esperava 3): revisar o patch', n; end if;
  execute replace(d, 'a.imovel_id = p_imovel_id',
                  'coalesce(a.imovel_id::text, vi.snapshot -> ''vistoria'' ->> ''imovel_id'') = p_imovel_id::text');
end $$;
