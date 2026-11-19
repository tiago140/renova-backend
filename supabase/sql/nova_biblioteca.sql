-- Biblioteca da NOVA (Tiago, 19/11/2026): o padrão que a equipe já aprovou, tirado das correções aceitas em todas as
-- vistorias. Montada só com SQL (não gasta IA) e refeita toda madrugada. A revisão do painel recebe, para cada item,
-- os textos aprovados do mesmo tipo de item e as trocas de escrita já aceitas, como referência de forma.
--   tipo 'texto' : texto final aprovado para um tipo de item (os repetidos em 2+ vistorias primeiro; depois exemplos recentes)
--   tipo 'termo' : troca de escrita aceita ("lâmpada led" → "lâmpada de LED"), vista em 3 ou mais vistorias
create table if not exists public.rv_nova_biblioteca (
  id bigint generated always as identity primary key,
  tipo text not null check (tipo in ('texto', 'termo')),
  item_n text not null default '',          -- nome do item sem acento, minúsculo, sem o número final ('' = qualquer item)
  de text not null default '',              -- termo: o que estava escrito (minúsculo)
  para text not null,                       -- termo: como fica; texto: o texto aprovado
  motivo text,
  usos integer not null default 0,
  vistorias integer not null default 0,
  ativa boolean not null default true,
  origem text not null default 'aprendido' check (origem in ('aprendido', 'manual')),
  criado_em timestamptz not null default now(),
  atualizado timestamptz not null default now(),
  unique (tipo, item_n, de, para)
);
alter table public.rv_nova_biblioteca enable row level security;
revoke all on public.rv_nova_biblioteca from anon, authenticated;
grant select on public.rv_nova_biblioteca to authenticated;
drop policy if exists rnb_ler on public.rv_nova_biblioteca;
create policy rnb_ler on public.rv_nova_biblioteca for select to authenticated using ((select public.app_eh_gestor()));

create or replace function public.rv_nova_item_n(p text)
returns text language sql immutable set search_path = '' as $$
  select public.app_sem_acento(lower(regexp_replace(btrim(coalesce(p, '')), '\s+\d+$', '')))
$$;

-- Refaz a parte aprendida. Entradas manuais e as que alguém desligou (ativa = false) ficam como estão.
create or replace function public.rv_nova_biblioteca_atualizar()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n_texto int; n_termo int;
begin
  -- 1) textos aprovados: o texto final que ficou valendo, igual em 2+ vistorias para o mesmo tipo de item
  with base as (
    select public.rv_nova_item_n(c.item) item_n, btrim(c.texto_corrigido) txt, c.vistoria_id,
           regexp_replace(public.app_sem_acento(lower(btrim(c.texto_corrigido))), '[\s.,;]+', ' ', 'g') chave
      from public.rv_correcoes c
     where c.situacao in ('aceita', 'aplicada') and char_length(btrim(coalesce(c.texto_corrigido, ''))) between 15 and 400
       and btrim(c.texto_corrigido) !~* '^sem apontamento'),
  g as (select item_n, chave, count(*) usos, count(distinct vistoria_id) vist, mode() within group (order by txt) txt
          from base where item_n <> '' group by 1, 2 having count(distinct vistoria_id) >= 2)
  insert into public.rv_nova_biblioteca (tipo, item_n, de, para, usos, vistorias)
  select 'texto', item_n, '', txt, usos, vist from g
  on conflict (tipo, item_n, de, para) do update set usos = excluded.usos, vistorias = excluded.vistorias, atualizado = now();
  get diagnostics n_texto = row_count;

  -- 1b) exemplos por tipo de item: para os tipos vistos em 3+ vistorias, os 3 textos aprovados mais recentes de
  --     tamanho típico (entre o 1º e o 3º quartil). Entram com vistorias = 1, atrás dos textos repetidos.
  delete from public.rv_nova_biblioteca where tipo = 'texto' and origem = 'aprendido' and ativa and vistorias < 2;
  with base as (
    select public.rv_nova_item_n(c.item) item_n, btrim(c.texto_corrigido) txt, c.vistoria_id, c.em,
           char_length(btrim(c.texto_corrigido)) tam
      from public.rv_correcoes c
     where c.situacao in ('aceita', 'aplicada') and char_length(btrim(coalesce(c.texto_corrigido, ''))) between 25 and 400),
  tipos as (select item_n, percentile_cont(0.25) within group (order by tam) q1, percentile_cont(0.75) within group (order by tam) q3
              from base where item_n <> '' group by 1 having count(distinct vistoria_id) >= 3),
  cand as (select distinct on (b.item_n, b.vistoria_id) b.item_n, b.txt, b.em
             from base b join tipos t using (item_n) where b.tam between t.q1 and t.q3
            order by b.item_n, b.vistoria_id, b.em desc),
  r as (select item_n, txt, row_number() over (partition by item_n order by em desc) n from cand)
  insert into public.rv_nova_biblioteca (tipo, item_n, de, para, usos, vistorias)
  select 'texto', item_n, '', txt, 1, 1 from r where n <= 3
  on conflict (tipo, item_n, de, para) do nothing;

  -- 2) trocas de escrita aceitas em 3+ vistorias (curtas: até 5 palavras), nunca desfeitas
  with alt as (
    select lower(btrim(a ->> 'de')) de, btrim(a ->> 'para') para, a ->> 'motivo' motivo, c.vistoria_id, c.situacao
      from public.rv_correcoes c,
           jsonb_array_elements(case when jsonb_typeof(c.alteracoes) = 'array' then c.alteracoes else '[]'::jsonb end) a
     where c.origem = 'ia' and a ->> 'tipo' = 'escrita'),
  g as (select de, lower(para) para_n, mode() within group (order by para) para, mode() within group (order by motivo) motivo,
               count(*) usos, count(distinct vistoria_id) vist
          from alt
         where char_length(de) between 2 and 45 and char_length(para) between 1 and 60
           and coalesce(array_length(string_to_array(de, ' '), 1), 0) <= 5
         group by 1, 2
        having count(distinct vistoria_id) >= 3 and count(*) filter (where situacao = 'desfeita') = 0)
  insert into public.rv_nova_biblioteca (tipo, item_n, de, para, motivo, usos, vistorias)
  select 'termo', '', de, para, motivo, usos, vist from g
  on conflict (tipo, item_n, de, para) do update set usos = excluded.usos, vistorias = excluded.vistorias, motivo = excluded.motivo, atualizado = now();
  get diagnostics n_termo = row_count;
  return jsonb_build_object('textos', n_texto, 'termos', n_termo, 'total', (select count(*) from public.rv_nova_biblioteca where ativa));
end $$;
revoke all on function public.rv_nova_biblioteca_atualizar() from public, anon, authenticated;

-- Teto de gasto de IA por vistoria (rv_ajustes.ia_orcamento.por_vistoria_brl). Passou do teto: os itens que faltam
-- vão no modo mínimo (texto no modelo barato, fotos críticas para o revisor olhar).
create or replace function public.rv_ia_teto_vistoria(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'teto', nullif(public.rv_ajuste_json('ia_orcamento', '{}'::jsonb) ->> 'por_vistoria_brl', '')::numeric,
    'gasto', coalesce((select sum(c.custo_brl) from public.rv_ia_custos c where c.vistoria_id = p_vistoria), 0))
$$;
revoke all on function public.rv_ia_teto_vistoria(uuid) from public, anon, authenticated;
grant execute on function public.rv_ia_teto_vistoria(uuid) to service_role;

-- Toda madrugada (02h40 de Brasília) a biblioteca é refeita com o que a equipe aprovou no dia.
select cron.schedule('renova-nova-biblioteca', '40 5 * * *', $c$select public.rv_nova_biblioteca_atualizar()$c$);
-- Teto padrão: R$ 1,50 de IA por vistoria.
update public.rv_ajustes set valor = valor || '{"por_vistoria_brl": 1.5}'::jsonb
 where chave = 'ia_orcamento' and not (valor ? 'por_vistoria_brl');
select public.rv_nova_biblioteca_atualizar();
