-- Inteligência de dados (Tiago, 27/11/2026): "onde tem mais infiltração, problema elétrico, qual região da cidade tem
-- casas com mais problemas, quais prédios têm problemas… por endereço, prédio, bairro, cidade, região e imobiliária,
-- guiando os vistoriadores no que olhar, alimentando a cada vistoria".
--
-- Como funciona
--  1) Toda vistoria LIBERADA entra na fila (rv_intel_pendentes). A função intel-dados (pg_cron a cada 5 min) lê o texto
--     final de cada item (a correção aceita/aplicada mais recente, senão o texto do app) e a NOVA classifica os
--     problemas: categoria (rv_intel_categorias) + gravidade (atencao | danificado) + o trecho do texto. "Sem vazamento"
--     não conta: só problema de verdade. Grava em rv_intel_itens e marca a vistoria em rv_intel_vistorias (com o lugar:
--     endereço, prédio, bairro, cidade, região, imobiliária e coordenadas) — é a base dos denominadores ("X de Y").
--  2) Padrão que não cabe em nenhuma categoria vira sugestão (rv_intel_sugestoes); quem decide transforma em categoria
--     (e todas as vistorias são reclassificadas) ou ignora.
--  3) Tela "Inteligência de dados" no painel (rv_intel_painel / rv_intel_ficha / visões salvas) e aviso "o que olhar"
--     no app (rv_intel_dicas_agenda).
-- Quem vê: rv_ajustes 'intel_dados' {emails: [...]} (Tiago, Luiz e Junno), com o código do celular (rv_mfa_ok).
-- A imobiliária não vê nada daqui (LGPD: dados de imóveis de outras imobiliárias).

insert into public.rv_ajustes (chave, valor)
values ('intel_dados', '{"emails": ["tiago@renovavistoria.com.br", "contato@renovavistoria.com.br", "suporte@renovavistoria.com.br"], "ativo": true}'::jsonb)
on conflict (chave) do nothing;

create or replace function public.rv_pode_intel()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_ajustes a, jsonb_array_elements_text(coalesce(a.valor -> 'emails', '[]'::jsonb)) e
                  where a.chave = 'intel_dados'
                    and lower(e) = lower(btrim(coalesce(public.app_meu_email(), ''))))
     and public.rv_mfa_ok()
$$;
grant execute on function public.rv_pode_intel() to authenticated;

create or replace function public.rv_exigir_intel()
returns void language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.rv_pode_intel() then
    raise exception 'A Inteligência de dados é só para quem tem acesso (Tiago, Luiz e Junno), com o código do celular.'
      using errcode = '42501';
  end if;
end $$;
revoke all on function public.rv_exigir_intel() from public, anon;

-- ---------------------------------------------------------------- tabelas
create table if not exists public.rv_intel_categorias (
  codigo text primary key,
  nome text not null,
  descricao text not null default '',
  cor text not null default '#5E6B7E',
  ordem integer not null default 100,
  ativa boolean not null default true,
  criada_em timestamptz not null default now(),
  criada_por text
);
insert into public.rv_intel_categorias (codigo, nome, descricao, cor, ordem) values
  ('infiltracao', 'Infiltração e umidade', 'infiltração, umidade, mofo, bolor, manchas de água, eflorescência, goteira', '#257de0', 10),
  ('eletrica', 'Elétrica', 'tomada, interruptor, lâmpada, chuveiro elétrico, disjuntor, fiação, ponto sem funcionar, espelho quebrado', '#f47230', 20),
  ('hidraulica', 'Hidráulica e vazamentos', 'vazamento, torneira, registro, sifão, descarga, caixa acoplada, ralo, entupimento, pressão de água', '#00b894', 30),
  ('trincas', 'Trincas e fissuras', 'trinca, rachadura, fissura em parede, teto, piso ou revestimento', '#f2a600', 40),
  ('esquadrias', 'Portas, janelas e fechaduras', 'porta, janela, fechadura, maçaneta, dobradiça, trilho, vidro, persiana, portão emperrado ou quebrado', '#ee7fac', 50),
  ('pintura', 'Pintura', 'pintura velha, descascando, manchada, riscada, com falhas, suja, marcas de móveis', '#008a17', 60),
  ('piso', 'Piso e revestimentos', 'piso ou azulejo quebrado, trincado, solto, oco, lascado, rejunte faltando, rodapé solto', '#6a4ce2', 70),
  ('pragas', 'Pragas', 'cupim, broca, formigas, insetos, ratos, sinais de pragas', '#ec4647', 80),
  ('outros', 'Outros problemas', 'problema real que não cabe nas outras categorias', '#8a8e96', 900)
on conflict (codigo) do nothing;

create table if not exists public.rv_intel_vistorias (
  vistoria_id uuid primary key,
  codigo_rv text,
  tipo text,                 -- ENTRADA | SAIDA | CONSTATACAO | REVISTORIA
  data date,
  endereco text,
  endereco_chave text,       -- logradouro|número|complemento (sem acento, maiúsculas)
  predio_chave text,         -- logradouro|número
  predio_nome text,          -- "Av. Rio das Pedras, 2201"
  complemento text,
  bairro text,
  cidade text,
  regiao text,
  imob_id text,
  imob_nome text,
  tipo_imovel text,
  lat double precision,
  lng double precision,
  itens integer not null default 0,        -- itens lidos
  problemas integer not null default 0,    -- itens com problema
  classificada_em timestamptz not null default now(),
  liberada_em timestamptz,
  modelo text,
  erro text
);
create index if not exists rv_intel_vistorias_data on public.rv_intel_vistorias (data);
create index if not exists rv_intel_vistorias_predio on public.rv_intel_vistorias (predio_chave);
create index if not exists rv_intel_vistorias_bairro on public.rv_intel_vistorias (cidade, bairro);

create table if not exists public.rv_intel_itens (
  id bigint generated always as identity primary key,
  vistoria_id uuid not null references public.rv_intel_vistorias (vistoria_id) on delete cascade,
  item_id text,
  ambiente text,
  item text,
  categoria text not null,
  gravidade text not null default 'atencao' check (gravidade in ('atencao', 'danificado')),
  trecho text,
  criado_em timestamptz not null default now()
);
create index if not exists rv_intel_itens_vist on public.rv_intel_itens (vistoria_id);
create index if not exists rv_intel_itens_cat on public.rv_intel_itens (categoria);

create table if not exists public.rv_intel_sugestoes (
  id bigint generated always as identity primary key,
  nome text not null,                  -- nome sugerido pela NOVA ("Telhado e calhas")
  chave text not null unique,          -- nome normalizado (sem repetir)
  exemplos jsonb not null default '[]'::jsonb,   -- até 5 trechos
  vezes integer not null default 1,
  situacao text not null default 'pendente' check (situacao in ('pendente', 'criada', 'ignorada')),
  criada_em timestamptz not null default now(),
  decidida_em timestamptz,
  decidida_por text
);

create table if not exists public.rv_intel_visoes (
  id bigint generated always as identity primary key,
  dono text not null,
  nome text not null,
  filtros jsonb not null default '{}'::jsonb,
  criada_em timestamptz not null default now()
);

alter table public.rv_intel_categorias enable row level security;
alter table public.rv_intel_vistorias enable row level security;
alter table public.rv_intel_itens enable row level security;
alter table public.rv_intel_sugestoes enable row level security;
alter table public.rv_intel_visoes enable row level security;
revoke all on public.rv_intel_categorias, public.rv_intel_vistorias, public.rv_intel_itens, public.rv_intel_sugestoes,
  public.rv_intel_visoes from anon, authenticated;

-- ---------------------------------------------------------------- lugar de uma vistoria
-- "Avenida Rio das Pedras, 2201 - Bloco 4, apto. 302, Pompéia, Piracicaba" → logradouro, número, complemento, bairro, cidade.
create or replace function public.rv_intel_partes_endereco(p text)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare a text[]; n integer; lg text; num text; comp text := ''; i integer; resto text;
begin
  a := regexp_split_to_array(coalesce(p, ''), '\s*,\s*');
  n := coalesce(array_length(a, 1), 0);
  if n = 0 or btrim(coalesce(p, '')) = '' then return '{}'::jsonb; end if;
  lg := btrim(a[1]);
  if n >= 2 then
    resto := btrim(a[2]);
    num := btrim(split_part(resto, ' - ', 1));
    comp := btrim(substr(resto, length(split_part(resto, ' - ', 1)) + 4));
  end if;
  -- partes do meio (entre o número e o bairro) são complemento: "apto. 302"
  if n >= 5 then
    for i in 3 .. n - 2 loop comp := btrim(concat_ws(', ', nullif(comp, ''), a[i])); end loop;
  end if;
  return jsonb_build_object('logradouro', lg, 'numero', coalesce(num, ''), 'complemento', coalesce(comp, ''),
                            'bairro', case when n >= 4 then btrim(a[n - 1]) else '' end,
                            'cidade', case when n >= 3 then btrim(a[n]) else '' end);
end $$;

-- "01869 - 2229 - RUA HEITOR POMPERMAYER" → "Rua Heitor Pompermayer"; tira vírgulas sobrando no fim
create or replace function public.rv_intel_logradouro(p text)
returns text language sql immutable set search_path = '' as $$
  select nullif(initcap(lower(btrim(regexp_replace(regexp_replace(coalesce(p, ''), '^\s*[0-9]+(\s*-\s*[0-9]+)*\s*-\s*', ''), '[,\s]+$', '')))), '')
$$;

create or replace function public.rv_intel_norm(p text)
returns text language sql immutable set search_path = '' as $$
  select btrim(regexp_replace(upper(public.app_sem_acento(coalesce(p, ''))), '[^A-Z0-9]+', ' ', 'g'))
$$;

-- ---------------------------------------------------------------- fila (serviço)
-- Vistorias liberadas ainda não lidas (ou liberadas de novo depois da leitura) com o texto final de cada item.
create or replace function public.rv_intel_pendentes(p_limite integer default 4)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.rv_exigir_servico();
  with cand as (
    select v.id, v.tipo, v.endereco, v.snapshot, v.agenda_id, r.liberada_em, r.imob_id as r_imob, r.imovel_id, r.codigo_rv as r_cod
      from public.rv_revisoes r
      join public.app_vistorias v on v.id = r.vistoria_id
      left join public.rv_intel_vistorias iv on iv.vistoria_id = v.id
     where r.situacao in ('liberada', 'encerrada')
       and v.snapshot is not null
       and (iv.vistoria_id is null or (r.liberada_em is not null and r.liberada_em > iv.classificada_em))
     order by r.liberada_em desc nulls last
     limit greatest(1, least(coalesce(p_limite, 4), 20))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'vistoria_id', c.id,
           'tipo', upper(public.app_sem_acento(coalesce(c.tipo, c.snapshot -> 'vistoria' ->> 'tipo', ''))),
           'itens', (select coalesce(jsonb_agg(jsonb_build_object(
                        'item_id', it ->> 'id',
                        'ambiente', coalesce(am ->> 'nome', ''),
                        'item', coalesce(it ->> 'nome', ''),
                        'texto', coalesce((select co.texto_corrigido from public.rv_correcoes co
                                            where co.vistoria_id = c.id and co.item_id = it ->> 'id'
                                              and co.situacao in ('aceita', 'aplicada') and nullif(btrim(co.texto_corrigido), '') is not null
                                            order by co.em desc limit 1), it ->> 'descricao', ''))
                        order by (am ->> 'ordem')::numeric nulls last, (it ->> 'ordem')::numeric nulls last), '[]'::jsonb)
                       from jsonb_array_elements(coalesce(c.snapshot -> 'itens', '[]'::jsonb)) it
                       left join lateral (select a from jsonb_array_elements(coalesce(c.snapshot -> 'ambientes', '[]'::jsonb)) a
                                           where a ->> 'id' = it ->> 'ambiente_id' limit 1) x(am) on true
                      where nullif(btrim(coalesce(it ->> 'descricao', '')), '') is not null
                         or exists (select 1 from public.rv_correcoes co2 where co2.vistoria_id = c.id and co2.item_id = it ->> 'id'))
         )), '[]'::jsonb)
    into r
    from cand c;
  return r;
end $$;
revoke all on function public.rv_intel_pendentes(integer) from public, anon, authenticated;

-- Grava o resultado de uma vistoria: {vistoria_id, modelo, itens_lidos, problemas:[{item_id, ambiente, item, categoria,
-- gravidade, trecho}], sugestoes:[{nome, trecho}], erro}. Refaz do zero (apaga as linhas antigas da vistoria).
create or replace function public.rv_intel_gravar(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_id uuid := (p ->> 'vistoria_id')::uuid;
  v record; ag record; im record; ib record;
  e jsonb; pe jsonb;
  v_bairro text; v_cidade text; v_log text; v_num text; v_comp text;
  v_cats text[];
  n integer := 0;
  s jsonb; v_chave text;
begin
  perform public.rv_exigir_servico();
  select x.id, x.tipo, x.endereco, x.snapshot, x.agenda_id, r.liberada_em, r.imob_id as r_imob, r.imovel_id, r.codigo_rv as r_cod
    into v
    from public.app_vistorias x left join public.rv_revisoes r on r.vistoria_id = x.id where x.id = v_id;
  if v.id is null then return jsonb_build_object('ok', false, 'erro', 'vistoria não encontrada'); end if;
  select * into ag from public.portal_agenda a where a.id = v.agenda_id;
  select * into im from public.rv_imoveis i where i.id = coalesce(v.imovel_id, ag.imovel_id);
  select * into ib from public.portal_imobiliarias b where b.id = coalesce(v.r_imob, ag.imob_id, im.imob_id);
  pe := public.rv_intel_partes_endereco(coalesce(v.endereco, v.snapshot -> 'vistoria' ->> 'endereco', ag.imovel));
  v_log := public.rv_intel_logradouro(coalesce(nullif(btrim(im.logradouro), ''), pe ->> 'logradouro'));
  v_num := coalesce(nullif(btrim(im.numero), ''), pe ->> 'numero');
  v_comp := coalesce(nullif(btrim(im.complemento), ''), pe ->> 'complemento');
  v_bairro := coalesce(nullif(btrim(im.bairro), ''), nullif(btrim(ag.bairro), ''), nullif(pe ->> 'bairro', ''));
  v_cidade := coalesce(nullif(btrim(im.cidade), ''), nullif(btrim(ag.cidade), ''), nullif(pe ->> 'cidade', ''));
  select array_agg(codigo) into v_cats from public.rv_intel_categorias where ativa;

  delete from public.rv_intel_vistorias where vistoria_id = v_id;
  insert into public.rv_intel_vistorias (vistoria_id, codigo_rv, tipo, data, endereco, endereco_chave, predio_chave, predio_nome,
      complemento, bairro, cidade, regiao, imob_id, imob_nome, tipo_imovel, lat, lng, itens, problemas, classificada_em,
      liberada_em, modelo, erro)
  values (v_id, coalesce(v.r_cod, ag.codigo_rv, v.snapshot -> 'vistoria' ->> 'codigo_rv'),
      upper(public.app_sem_acento(coalesce(v.tipo, v.snapshot -> 'vistoria' ->> 'tipo', ''))),
      coalesce((public.rv_ts(v.snapshot -> 'vistoria' ->> 'inicio') at time zone 'America/Sao_Paulo')::date,
               (public.rv_ts(v.snapshot -> 'vistoria' ->> 'agendada_para') at time zone 'America/Sao_Paulo')::date, ag.dia,
               (v.liberada_em at time zone 'America/Sao_Paulo')::date),
      coalesce(v.endereco, v.snapshot -> 'vistoria' ->> 'endereco'),
      nullif(concat_ws('|', public.rv_intel_norm(v_log), public.rv_intel_norm(v_num), public.rv_intel_norm(v_comp)), '||'),
      nullif(concat_ws('|', public.rv_intel_norm(v_log), public.rv_intel_norm(v_num)), '|'),
      nullif(btrim(concat_ws(', ', nullif(v_log, ''), nullif(v_num, ''))), ''),
      nullif(v_comp, ''),
      nullif(initcap(lower(v_bairro)), ''), nullif(initcap(lower(v_cidade)), ''),
      coalesce(nullif(ag.grupo, ''), nullif(ib.regiao, '')),
      ib.id, ib.nome,
      coalesce(nullif(v.snapshot -> 'vistoria' ->> 'tipo_imovel', ''), im.tipo),
      coalesce(im.lat, ag.geo_lat, nullif(v.snapshot -> 'vistoria' ->> 'latitude', '')::double precision),
      coalesce(im.lng, ag.geo_lng, nullif(v.snapshot -> 'vistoria' ->> 'longitude', '')::double precision),
      coalesce((p ->> 'itens_lidos')::integer, 0), 0, now(), v.liberada_em, p ->> 'modelo', nullif(p ->> 'erro', ''));

  for e in select * from jsonb_array_elements(coalesce(p -> 'problemas', '[]'::jsonb)) loop
    insert into public.rv_intel_itens (vistoria_id, item_id, ambiente, item, categoria, gravidade, trecho)
    values (v_id, e ->> 'item_id', left(e ->> 'ambiente', 120), left(e ->> 'item', 120),
            case when e ->> 'categoria' = any (v_cats) then e ->> 'categoria' else 'outros' end,
            case when e ->> 'gravidade' = 'danificado' then 'danificado' else 'atencao' end,
            left(e ->> 'trecho', 300));
    n := n + 1;
  end loop;
  update public.rv_intel_vistorias
     set problemas = (select count(distinct coalesce(item_id, id::text)) from public.rv_intel_itens where vistoria_id = v_id)
   where vistoria_id = v_id;

  for s in select * from jsonb_array_elements(coalesce(p -> 'sugestoes', '[]'::jsonb)) loop
    v_chave := public.rv_intel_norm(s ->> 'nome');
    continue when v_chave = '' or exists (select 1 from public.rv_intel_categorias c where public.rv_intel_norm(c.nome) = v_chave);
    insert into public.rv_intel_sugestoes (nome, chave, exemplos)
    values (left(btrim(s ->> 'nome'), 60), v_chave, jsonb_build_array(left(s ->> 'trecho', 200)))
    on conflict (chave) do update
      set vezes = public.rv_intel_sugestoes.vezes + 1,
          exemplos = case when jsonb_array_length(public.rv_intel_sugestoes.exemplos) >= 5 then public.rv_intel_sugestoes.exemplos
                          else public.rv_intel_sugestoes.exemplos || jsonb_build_array(left(excluded.exemplos ->> 0, 200)) end;
  end loop;
  return jsonb_build_object('ok', true, 'problemas', n);
end $$;
revoke all on function public.rv_intel_gravar(jsonb) from public, anon, authenticated;

-- Categorias ativas para o prompt (serviço).
create or replace function public.rv_intel_categorias_ativas()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('codigo', codigo, 'nome', nome, 'descricao', descricao) order by ordem), '[]'::jsonb)
    from public.rv_intel_categorias where ativa
$$;
revoke all on function public.rv_intel_categorias_ativas() from public, anon;
grant execute on function public.rv_intel_categorias_ativas() to authenticated;

-- ---------------------------------------------------------------- painel
-- Filtros: {cidade, regiao, bairro, imob, predio, endereco, categoria, tipo, gravidade}. Período de/até (máx. 3 anos).
create or replace function public.rv_intel_painel(p_de date default null, p_ate date default null, p_filtros jsonb default '{}'::jsonb)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  f jsonb := coalesce(p_filtros, '{}'::jsonb);
  v_ate date := coalesce(p_ate, (now() at time zone 'America/Sao_Paulo')::date);
  v_de date := coalesce(p_de, (select min(data) from public.rv_intel_vistorias), v_ate - 364);
  v_pde date; v_pate date;
  v_cid text := nullif(btrim(f ->> 'cidade'), '');
  v_reg text := nullif(btrim(f ->> 'regiao'), '');
  v_bai text := nullif(btrim(f ->> 'bairro'), '');
  v_imb text := nullif(btrim(f ->> 'imob'), '');
  v_pre text := nullif(btrim(f ->> 'predio'), '');
  v_end text := nullif(btrim(f ->> 'endereco'), '');
  v_cat text := nullif(btrim(f ->> 'categoria'), '');
  v_tip text := nullif(upper(btrim(f ->> 'tipo')), '');
  v_grv text := nullif(btrim(f ->> 'gravidade'), '');
  r jsonb;
begin
  perform public.rv_exigir_intel();
  if v_de > v_ate then v_de := v_ate; end if;
  if v_ate - v_de > 1100 then v_de := v_ate - 1100; end if;
  v_pate := v_de - 1;
  v_pde := v_de - (v_ate - v_de + 1);

  with base as (
    select * from public.rv_intel_vistorias v
     where (v_cid is null or v.cidade = v_cid) and (v_reg is null or v.regiao = v_reg) and (v_bai is null or v.bairro = v_bai)
       and (v_imb is null or v.imob_id = v_imb) and (v_pre is null or v.predio_chave = v_pre) and (v_end is null or v.endereco_chave = v_end)
       and (v_tip is null or v.tipo = v_tip)
  ),
  itn as (
    select i.*, b.data, b.cidade, b.regiao, b.bairro, b.imob_id, b.imob_nome, b.predio_chave, b.predio_nome, b.endereco_chave,
           b.endereco, b.tipo, b.lat, b.lng, b.codigo_rv
      from public.rv_intel_itens i join base b on b.vistoria_id = i.vistoria_id
     where (v_cat is null or i.categoria = v_cat) and (v_grv is null or i.gravidade = v_grv)
  ),
  cur as (select * from base where data between v_de and v_ate),
  ant as (select * from base where data between v_pde and v_pate),
  icur as (select * from itn where data between v_de and v_ate),
  iant as (select * from itn where data between v_pde and v_pate),
  cats as (select * from public.rv_intel_categorias c0 where c0.ativa or exists (select 1 from icur where icur.categoria = c0.codigo))
  select jsonb_build_object(
    'periodo', jsonb_build_object('de', v_de, 'ate', v_ate, 'anterior_de', v_pde, 'anterior_ate', v_pate),
    'categorias', (select coalesce(jsonb_agg(jsonb_build_object('codigo', codigo, 'nome', nome, 'cor', cor, 'ativa', ativa) order by ordem), '[]'::jsonb) from cats),
    'resumo', jsonb_build_object(
       'vistorias', (select count(*) from cur),
       'com_problema', (select count(distinct vistoria_id) from icur),
       'itens_problema', (select count(*) from icur),
       'danificados', (select count(*) from icur where gravidade = 'danificado'),
       'vistorias_ant', (select count(*) from ant),
       'com_problema_ant', (select count(distinct vistoria_id) from iant),
       'ultima_leitura', (select max(classificada_em) from public.rv_intel_vistorias),
       'pendentes', (select count(*) from public.rv_revisoes rr join public.app_vistorias av on av.id = rr.vistoria_id
                      left join public.rv_intel_vistorias iv on iv.vistoria_id = rr.vistoria_id
                     where rr.situacao in ('liberada', 'encerrada') and av.snapshot is not null
                       and (iv.vistoria_id is null or rr.liberada_em > iv.classificada_em)),
       'sugestoes', (select count(*) from public.rv_intel_sugestoes where situacao = 'pendente')),
    'por_categoria', (select coalesce(jsonb_agg(x order by (x ->> 'vistorias')::int desc), '[]'::jsonb) from (
       select jsonb_build_object('codigo', c.codigo, 'nome', c.nome, 'cor', c.cor,
                'vistorias', (select count(distinct vistoria_id) from icur where categoria = c.codigo),
                'itens', (select count(*) from icur where categoria = c.codigo),
                'danificados', (select count(*) from icur where categoria = c.codigo and gravidade = 'danificado'),
                'vistorias_ant', (select count(distinct vistoria_id) from iant where categoria = c.codigo)) x
         from cats c) q where (x ->> 'vistorias')::int > 0 or (x ->> 'vistorias_ant')::int > 0),
    -- linha do tempo: mês a mês (vistorias do mês e, por categoria, quantas tiveram o problema)
    'serie', (select coalesce(jsonb_agg(jsonb_build_object('mes', to_char(m, 'YYYY-MM'),
                'vistorias', (select count(*) from cur where date_trunc('month', data) = m),
                'com_problema', (select count(distinct vistoria_id) from icur where date_trunc('month', data) = m),
                'itens', (select count(*) from icur where date_trunc('month', data) = m),
                'danificados', (select count(*) from icur where date_trunc('month', data) = m and gravidade = 'danificado'),
                'cats', (select coalesce(jsonb_object_agg(categoria, n), '{}'::jsonb) from (
                           select categoria, count(distinct vistoria_id) n from icur where date_trunc('month', data) = m group by 1) z))
                order by m), '[]'::jsonb)
                from generate_series(date_trunc('month', v_de::timestamp), date_trunc('month', v_ate::timestamp), interval '1 month') m),
    -- rankings por camada: vistorias, com problema, % e as 3 categorias que mais aparecem
    'camadas', (select jsonb_object_agg(dim, lista) from (
       select d.dim, coalesce((
         select jsonb_agg(row_to_json(t)::jsonb order by t.com_problema desc, t.vistorias desc) from (
           select g.chave, max(g.nome) as nome, count(*) as vistorias,
                  count(*) filter (where exists (select 1 from icur i where i.vistoria_id = g.vistoria_id)) as com_problema,
                  (select count(*) from icur i where i.vistoria_id = any (array_agg(g.vistoria_id))) as itens,
                  (select coalesce(jsonb_agg(jsonb_build_object('categoria', categoria, 'n', n) order by n desc), '[]'::jsonb)
                     from (select i.categoria, count(distinct i.vistoria_id) n from icur i
                            where i.vistoria_id = any (array_agg(g.vistoria_id)) group by 1 order by 2 desc limit 20) tc) as top,
                  max(g.cidade) as cidade, avg(g.lat) as lat, avg(g.lng) as lng
             from (select c.*, case d.dim when 'cidade' then c.cidade when 'regiao' then c.regiao
                                          when 'bairro' then concat_ws(' · ', c.bairro, c.cidade)
                                          when 'imob' then c.imob_id when 'predio' then c.predio_chave
                                          when 'endereco' then c.endereco_chave end as chave,
                          case d.dim when 'cidade' then c.cidade when 'regiao' then c.regiao
                                     when 'bairro' then c.bairro when 'imob' then c.imob_nome
                                     when 'predio' then c.predio_nome
                                     when 'endereco' then concat_ws(' · ', c.predio_nome, c.complemento) end as nome
                     from cur c) g
            where g.chave is not null and g.chave <> '' and (d.dim <> 'bairro' or g.bairro is not null)
            group by g.chave
            -- prédio: só onde houve mais de uma unidade (ou mais de uma vistoria) — senão é o próprio endereço
            having d.dim <> 'predio' or count(distinct g.endereco_chave) > 1 or count(*) > 1
            order by 4 desc, 3 desc limit 60) t), '[]'::jsonb) as lista
         from (values ('cidade'), ('regiao'), ('bairro'), ('imob'), ('predio'), ('endereco')) d(dim)) q2),
    -- entrada × saída: o que aparece mais na saída (piorou durante a locação)
    'entrada_saida', (select coalesce(jsonb_agg(jsonb_build_object('codigo', c.codigo, 'nome', c.nome, 'cor', c.cor,
                         'entrada', (select count(distinct i.vistoria_id) from icur i where i.categoria = c.codigo and i.tipo = 'ENTRADA'),
                         'saida', (select count(distinct i.vistoria_id) from icur i where i.categoria = c.codigo and i.tipo = 'SAIDA')) order by c.ordem), '[]'::jsonb)
                       from cats c),
    'base_tipos', jsonb_build_object('ENTRADA', (select count(*) from cur where tipo = 'ENTRADA'), 'SAIDA', (select count(*) from cur where tipo = 'SAIDA')),
    -- mapa: um ponto por vistoria com problema (categoria que mais apareceu nela)
    'pontos', (select coalesce(jsonb_agg(jsonb_build_object('lat', lat, 'lng', lng, 'vistoria_id', vistoria_id, 'codigo', codigo_rv,
                  'endereco', endereco, 'categoria', categoria, 'n', n, 'danificado', danif)), '[]'::jsonb) from (
                 select distinct on (i.vistoria_id) i.vistoria_id, i.lat, i.lng, i.codigo_rv, i.endereco, i.categoria,
                        count(*) over (partition by i.vistoria_id) n,
                        bool_or(i.gravidade = 'danificado') over (partition by i.vistoria_id) danif
                   from icur i where i.lat is not null and i.lng is not null
                  order by i.vistoria_id, i.gravidade desc) p),
    'opcoes', jsonb_build_object(
       'cidades', (select coalesce(jsonb_agg(distinct cidade), '[]'::jsonb) from public.rv_intel_vistorias where cidade is not null),
       'regioes', (select coalesce(jsonb_agg(distinct regiao), '[]'::jsonb) from public.rv_intel_vistorias where regiao is not null),
       'bairros', (select coalesce(jsonb_agg(distinct bairro), '[]'::jsonb) from public.rv_intel_vistorias
                    where bairro is not null and (v_cid is null or cidade = v_cid)),
       'imobs', (select coalesce(jsonb_agg(jsonb_build_object('id', imob_id, 'nome', nome) order by nome), '[]'::jsonb)
                   from (select imob_id, max(imob_nome) nome from public.rv_intel_vistorias where imob_id is not null group by 1) z))
  ) into r;
  return r;
end $$;
revoke all on function public.rv_intel_painel(date, date, jsonb) from public, anon;
grant execute on function public.rv_intel_painel(date, date, jsonb) to authenticated;

-- Ficha de uma camada (prédio, endereço, bairro, cidade, região ou imobiliária): cada vistoria com os problemas.
create or replace function public.rv_intel_ficha(p_tipo text, p_chave text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.rv_exigir_intel();
  with vs as (
    select * from public.rv_intel_vistorias v
     where (p_tipo = 'predio' and v.predio_chave = p_chave) or (p_tipo = 'endereco' and v.endereco_chave = p_chave)
        or (p_tipo = 'bairro' and concat_ws(' · ', v.bairro, v.cidade) = p_chave)
        or (p_tipo = 'cidade' and v.cidade = p_chave) or (p_tipo = 'regiao' and v.regiao = p_chave)
        or (p_tipo = 'imob' and v.imob_id = p_chave)
  )
  select jsonb_build_object(
    'tipo', p_tipo, 'chave', p_chave,
    'nome', (select case p_tipo when 'predio' then max(predio_nome) when 'endereco' then max(concat_ws(' · ', predio_nome, complemento))
                                 when 'bairro' then max(concat_ws(' · ', bairro, cidade)) when 'imob' then max(imob_nome) else p_chave end from vs),
    'resumo', (select coalesce(jsonb_agg(jsonb_build_object('categoria', categoria, 'n', n, 'danificados', d) order by n desc), '[]'::jsonb) from (
                 select i.categoria, count(distinct i.vistoria_id) n, count(*) filter (where i.gravidade = 'danificado') d
                   from public.rv_intel_itens i join vs on vs.vistoria_id = i.vistoria_id group by 1) z),
    'vistorias', (select coalesce(jsonb_agg(jsonb_build_object(
                    'vistoria_id', v.vistoria_id, 'codigo', v.codigo_rv, 'tipo', v.tipo, 'data', v.data, 'endereco', v.endereco,
                    'complemento', v.complemento, 'imob', v.imob_nome, 'itens', v.itens,
                    'problemas', (select coalesce(jsonb_agg(jsonb_build_object('ambiente', i.ambiente, 'item', i.item, 'categoria', i.categoria,
                                    'gravidade', i.gravidade, 'trecho', i.trecho) order by i.id), '[]'::jsonb)
                                    from public.rv_intel_itens i where i.vistoria_id = v.vistoria_id)) order by v.data desc), '[]'::jsonb)
                    from (select * from vs order by data desc limit 200) v)
  ) into r;
  return r;
end $$;
revoke all on function public.rv_intel_ficha(text, text) from public, anon;
grant execute on function public.rv_intel_ficha(text, text) to authenticated;

-- ---------------------------------------------------------------- visões salvas e sugestões
create or replace function public.rv_intel_visoes_listar()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_intel();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'nome', nome, 'filtros', filtros, 'dono', dono,
            'minha', lower(dono) = lower(public.app_meu_email())) order by nome), '[]'::jsonb) from public.rv_intel_visoes);
end $$;
create or replace function public.rv_intel_visao_salvar(p_nome text, p_filtros jsonb)
returns bigint language plpgsql volatile security definer set search_path = '' as $$
declare v bigint;
begin
  perform public.rv_exigir_intel();
  if nullif(btrim(p_nome), '') is null then raise exception 'Dê um nome à visão.' using errcode = '22023'; end if;
  insert into public.rv_intel_visoes (dono, nome, filtros) values (lower(public.app_meu_email()), left(btrim(p_nome), 80), coalesce(p_filtros, '{}'::jsonb))
  returning id into v;
  return v;
end $$;
create or replace function public.rv_intel_visao_apagar(p_id bigint)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform public.rv_exigir_intel();
  delete from public.rv_intel_visoes where id = p_id;
end $$;
create or replace function public.rv_intel_sugestoes_listar()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_intel();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'nome', nome, 'exemplos', exemplos, 'vezes', vezes) order by vezes desc), '[]'::jsonb)
            from public.rv_intel_sugestoes where situacao = 'pendente');
end $$;
-- Virar categoria: cria e manda reclassificar todas as vistorias (a fila refaz aos poucos, a cada 5 min).
create or replace function public.rv_intel_sugestao_decidir(p_id bigint, p_acao text, p_nome text default null)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare s record; v_cod text;
begin
  perform public.rv_exigir_intel();
  select * into s from public.rv_intel_sugestoes where id = p_id and situacao = 'pendente';
  if s.id is null then raise exception 'Sugestão não encontrada.' using errcode = 'P0002'; end if;
  if p_acao = 'criar' then
    v_cod := left(lower(regexp_replace(public.app_sem_acento(coalesce(nullif(btrim(p_nome), ''), s.nome)), '[^A-Za-z0-9]+', '_', 'g')), 40);
    insert into public.rv_intel_categorias (codigo, nome, descricao, ordem, criada_por)
    values (v_cod, left(coalesce(nullif(btrim(p_nome), ''), s.nome), 60),
            (select string_agg(x, '; ') from jsonb_array_elements_text(s.exemplos) x), 800, lower(public.app_meu_email()))
    on conflict (codigo) do update set ativa = true;
    update public.rv_intel_sugestoes set situacao = 'criada', decidida_em = now(), decidida_por = lower(public.app_meu_email()) where id = p_id;
    update public.rv_intel_vistorias set classificada_em = '2000-01-01';   -- reclassifica tudo com a categoria nova
  else
    update public.rv_intel_sugestoes set situacao = 'ignorada', decidida_em = now(), decidida_por = lower(public.app_meu_email()) where id = p_id;
  end if;
end $$;
revoke all on function public.rv_intel_visoes_listar(), public.rv_intel_visao_salvar(text, jsonb), public.rv_intel_visao_apagar(bigint),
  public.rv_intel_sugestoes_listar(), public.rv_intel_sugestao_decidir(bigint, text, text) from public, anon;
grant execute on function public.rv_intel_visoes_listar(), public.rv_intel_visao_salvar(text, jsonb), public.rv_intel_visao_apagar(bigint),
  public.rv_intel_sugestoes_listar(), public.rv_intel_sugestao_decidir(bigint, text, text) to authenticated;

-- ---------------------------------------------------------------- aviso "o que olhar" (app e agendamento)
-- Para um agendamento: o que já apareceu no mesmo endereço, no mesmo prédio e no bairro. Só categorias, contagens e
-- trechos curtos do próprio endereço/prédio (nada de nome de pessoa). Vistoriador da agenda ou equipe Renova.
create or replace function public.rv_intel_dicas_agenda(p_agenda_id text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  ag record; im record; pe jsonb;
  v_pre text; v_end text; v_bai text; v_cid text; v_comp text;
  r jsonb;
begin
  select * into ag from public.portal_agenda a where a.id = p_agenda_id;
  if ag.id is null then return null; end if;
  if not (public.app_eh_gestor() or lower(coalesce(ag.vist_email, '')) = lower(coalesce(public.app_meu_email(), ''))) then
    return null;
  end if;
  if not coalesce((select (a.valor ->> 'ativo')::boolean from public.rv_ajustes a where a.chave = 'intel_dados'), true) then return null; end if;
  select * into im from public.rv_imoveis i where i.id = ag.imovel_id;
  pe := public.rv_intel_partes_endereco(ag.imovel);
  v_comp := coalesce(nullif(btrim(im.complemento), ''), pe ->> 'complemento');
  v_pre := nullif(concat_ws('|', public.rv_intel_norm(public.rv_intel_logradouro(coalesce(nullif(im.logradouro, ''), pe ->> 'logradouro'))),
                                 public.rv_intel_norm(coalesce(nullif(im.numero, ''), pe ->> 'numero'))), '|');
  v_end := nullif(concat_ws('|', public.rv_intel_norm(public.rv_intel_logradouro(coalesce(nullif(im.logradouro, ''), pe ->> 'logradouro'))),
                                 public.rv_intel_norm(coalesce(nullif(im.numero, ''), pe ->> 'numero')), public.rv_intel_norm(v_comp)), '||');
  v_bai := nullif(initcap(lower(coalesce(nullif(btrim(im.bairro), ''), nullif(btrim(ag.bairro), ''), pe ->> 'bairro'))), '');
  v_cid := nullif(initcap(lower(coalesce(nullif(btrim(im.cidade), ''), nullif(btrim(ag.cidade), ''), pe ->> 'cidade'))), '');

  with nivel as (
    select 'endereco' as nivel, 1 as ord, v.vistoria_id from public.rv_intel_vistorias v where v_end is not null and v.endereco_chave = v_end
    union all
    select 'predio', 2, v.vistoria_id from public.rv_intel_vistorias v where v_pre is not null and v.predio_chave = v_pre
       and v.endereco_chave is distinct from v_end
    union all
    select 'bairro', 3, v.vistoria_id from public.rv_intel_vistorias v where v_bai is not null and v.bairro = v_bai and v.cidade = v_cid
       and v.predio_chave is distinct from v_pre
  ),
  base as (select nivel, ord, count(*) as vistorias from nivel group by 1, 2),
  cats as (
    select n.nivel, n.ord, i.categoria, c.nome, count(distinct i.vistoria_id) as n,
           (array_agg(concat_ws(': ', nullif(i.ambiente, ''), i.trecho) order by i.id desc))[1:2] as exemplos
      from nivel n join public.rv_intel_itens i on i.vistoria_id = n.vistoria_id
      join public.rv_intel_categorias c on c.codigo = i.categoria
     group by 1, 2, 3, 4
  )
  select jsonb_build_object(
    'endereco', ag.imovel, 'bairro', v_bai, 'cidade', v_cid,
    'niveis', (select coalesce(jsonb_agg(jsonb_build_object('nivel', b.nivel, 'vistorias', b.vistorias,
                 'categorias', (select coalesce(jsonb_agg(jsonb_build_object('categoria', c.categoria, 'nome', c.nome, 'n', c.n,
                                  'pct', round(100.0 * c.n / b.vistorias),
                                  'exemplos', case when b.nivel = 'bairro' then '[]'::jsonb else to_jsonb(c.exemplos) end)
                                  order by c.n desc), '[]'::jsonb)
                                  from (select * from cats c where c.nivel = b.nivel
                                          -- bairro: só o que aparece em pelo menos 25% (e 2+) das vistorias
                                          and (b.nivel <> 'bairro' or (c.n >= 2 and c.n * 4 >= b.vistorias))
                                        order by c.n desc limit 4) c)) order by b.ord), '[]'::jsonb)
                 from base b)
  ) into r;
  if jsonb_array_length(r -> 'niveis') = 0
     or not exists (select 1 from jsonb_array_elements(r -> 'niveis') x where jsonb_array_length(x -> 'categorias') > 0) then
    return null;
  end if;
  return r;
end $$;
revoke all on function public.rv_intel_dicas_agenda(text) from public, anon;
grant execute on function public.rv_intel_dicas_agenda(text) to authenticated;

-- ---------------------------------------------------------------- cron: chama a intel-dados enquanto houver fila
create or replace function public.rv_intel_disparar()
returns void language plpgsql security definer set search_path = '' as $$
declare s text; a text;
begin
  if not coalesce((select (x.valor ->> 'ativo')::boolean from public.rv_ajustes x where x.chave = 'intel_dados'), true) then return; end if;
  if not exists (select 1 from public.rv_revisoes rr join public.app_vistorias av on av.id = rr.vistoria_id
                   left join public.rv_intel_vistorias iv on iv.vistoria_id = rr.vistoria_id
                  where rr.situacao in ('liberada', 'encerrada') and av.snapshot is not null
                    and (iv.vistoria_id is null or rr.liberada_em > iv.classificada_em)) then
    return;
  end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_ia_segredo';
  select decrypted_secret into a from vault.decrypted_secrets where name = 'rv_anon_jwt';
  if s is null or nullif(btrim(a), '') is null then return; end if;
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/intel-dados',
    body := jsonb_build_object('acao', 'rodar', 'origem', 'cron'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-ia-segredo', s,
                                  'Authorization', 'Bearer ' || btrim(a), 'apikey', btrim(a)),
    timeout_milliseconds := 150000);
end $$;
revoke all on function public.rv_intel_disparar() from public, anon, authenticated;

select cron.schedule('renova-intel-dados', '*/2 * * * *', $$select public.rv_intel_disparar()$$);

-- ---------------------------------------------------------------- aviso no app (sem APK novo)
-- O núcleo das dicas (sem conferir quem chama) e o texto curto por agendamento, que a agenda-app põe no começo da
-- observação dos agendamentos do vistoriador: "OLHAR COM ATENÇÃO (histórico) — neste imóvel: infiltração (2 de 3) · …".
do $$
declare d text;
begin
  d := pg_get_functiondef('public.rv_intel_dicas_agenda(text)'::regprocedure);
  d := replace(d, 'FUNCTION public.rv_intel_dicas_agenda(p_agenda_id text)', 'FUNCTION public.rv_intel_dicas_nucleo(p_agenda_id text)');
  d := replace(d, $x$  if not (public.app_eh_gestor() or lower(coalesce(ag.vist_email, '')) = lower(coalesce(public.app_meu_email(), ''))) then
    return null;
  end if;
$x$, '');
  if d like '%app_eh_gestor%' or d not like '%rv_intel_dicas_nucleo%' then raise exception 'nucleo: troca falhou'; end if;
  execute d;
end $$;
revoke all on function public.rv_intel_dicas_nucleo(text) from public, anon, authenticated;

create or replace function public.rv_intel_dicas_agenda(p_agenda_id text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_vist text;
begin
  select vist_email into v_vist from public.portal_agenda where id = p_agenda_id;
  if not (public.app_eh_gestor() or lower(coalesce(v_vist, '')) = lower(coalesce(public.app_meu_email(), ''))) then return null; end if;
  return public.rv_intel_dicas_nucleo(p_agenda_id);
end $$;
revoke all on function public.rv_intel_dicas_agenda(text) from public, anon;
grant execute on function public.rv_intel_dicas_agenda(text) to authenticated;

create or replace function public.rv_intel_dicas_texto(p_ids text[])
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare i text; r jsonb := '{}'::jsonb; d jsonb; t text;
begin
  perform public.rv_exigir_servico();
  foreach i in array coalesce(p_ids, '{}'::text[]) loop
    d := public.rv_intel_dicas_nucleo(i);
    continue when d is null;
    select string_agg(parte, ' · ') into t from (
      select case n ->> 'nivel' when 'endereco' then 'neste imóvel' when 'predio' then 'no prédio' else 'no bairro' end || ': ' ||
             string_agg(lower(c ->> 'nome') || ' (' || (c ->> 'n') || ' de ' || (n ->> 'vistorias') || ')', ', ' order by (c ->> 'n')::int desc) as parte
        from jsonb_array_elements(d -> 'niveis') n, jsonb_array_elements(n -> 'categorias') c
       where c ->> 'categoria' <> 'outros'
       group by n ->> 'nivel', n ->> 'vistorias'
       order by min(case n ->> 'nivel' when 'endereco' then 1 when 'predio' then 2 else 3 end)) z;
    if t is not null then r := r || jsonb_build_object(i, 'OLHAR COM ATENÇÃO (histórico) — ' || t); end if;
  end loop;
  return r;
end $$;
revoke all on function public.rv_intel_dicas_texto(text[]) from public, anon, authenticated;
