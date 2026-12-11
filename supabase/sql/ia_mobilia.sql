-- Mobília e planejados detectados pela IA (Fechamentos das imobiliárias, portal).
-- ADITIVO: 1 índice, 1 view, 1 tabela, 2 funções. Nada de DROP/DELETE/TRUNCATE; nenhuma tabela existente é alterada.
-- A cobrança em portal_vistorias (moveis, moveis_tipo) NÃO é gravada aqui: a IA só sugere; o portal grava depois
-- que a equipe confirma (com alerta e desfazer).

-- ===========================================================================
-- A. Vistoria do app de cada linha de portal_vistorias
--    Caminho: uid 'fr-<portal_agenda.id>' → app_vistorias.agenda_id → app_vistorias.id (a entrada mais recente).
--    Linhas 'planilha', 'portal' e 'fechamento' não ligam ao app: vistoria_id fica nulo.
--    security_invoker: a view respeita as regras (RLS) de quem consulta (gestor lê app_vistorias).
-- ===========================================================================
create index if not exists app_vistorias_agenda on public.app_vistorias (agenda_id) where agenda_id is not null;

create or replace view public.portal_vistorias_vid with (security_invoker = true) as
select pv.uid,
       case when pv.origem = 'app' and pv.uid like 'fr-%' then
         (select v.id from public.app_vistorias v
           where v.agenda_id = substr(pv.uid, 4)
           order by v.atualizado_em desc, v.criado_em desc limit 1)
       end as vistoria_id
  from public.portal_vistorias pv;
grant select on public.portal_vistorias_vid to authenticated;

-- ===========================================================================
-- C. Resultado da IA por vistoria (uma linha por vistoria; a função painel-ia grava com a chave de serviço)
-- ===========================================================================
create table if not exists public.rv_ia_mobilia (
  vistoria_id uuid primary key,
  tem_moveis boolean not null default false,
  tem_planejados boolean not null default false,
  confianca numeric(4, 3) not null default 0,
  evidencia jsonb not null default '{}'::jsonb,  -- {ambientes_vistos, fotos, resumo, motivo?, custo_brl?} (sem dados de pessoas)
  chave text,                                    -- cache: SHA-256 das fotos usadas + versão do prompt
  modelo text not null,
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
alter table public.rv_ia_mobilia enable row level security;
drop policy if exists rv_ia_mobilia_equipe_ler on public.rv_ia_mobilia;
create policy rv_ia_mobilia_equipe_ler on public.rv_ia_mobilia for select to authenticated
  using ((select public.app_eh_gestor()));
revoke all on public.rv_ia_mobilia from anon, authenticated;
grant select on public.rv_ia_mobilia to authenticated;

-- ===========================================================================
-- RPC em lote para o portal: uma linha por vistoria do mês (e da imobiliária, se informada), com o resultado da IA.
-- Só a equipe (gestor); roda com as regras de quem chama.
-- ===========================================================================
create or replace function public.rv_ia_mobilia_lote(p_mes text, p_imob_id text default null)
returns table (uid text, vistoria_id uuid, tem_moveis boolean, tem_planejados boolean, confianca numeric,
               ambientes_vistos jsonb, evidencia jsonb, modelo text, criado_em timestamptz)
language plpgsql stable security invoker set search_path = '' as $$
begin
  if not (select public.app_eh_gestor()) then
    raise exception 'Só a equipe Renova pode ver a mobília detectada.' using errcode = '42501';
  end if;
  return query
    select pv.uid, x.vistoria_id, m.tem_moveis, m.tem_planejados, m.confianca,
           coalesce(m.evidencia -> 'ambientes_vistos', '[]'::jsonb), m.evidencia, m.modelo, m.criado_em
      from public.portal_vistorias pv
      join public.portal_vistorias_vid x on x.uid = pv.uid
      left join public.rv_ia_mobilia m on m.vistoria_id = x.vistoria_id
     where pv.mes = p_mes
       and (p_imob_id is null or pv.imob_id = p_imob_id);
end $$;
revoke all on function public.rv_ia_mobilia_lote(text, text) from public, anon;
grant execute on function public.rv_ia_mobilia_lote(text, text) to authenticated;

-- ===========================================================================
-- D. Fila do disparo automático: vistorias do app ligadas ao portal, com fotos no servidor e ainda sem resultado.
--    Só a chave de serviço (a função painel-ia, ação mobilia_rodar).
-- ===========================================================================
create or replace function public.rv_ia_mobilia_pendentes(p_limite integer default 20)
returns table (vistoria_id uuid)
language sql stable security definer set search_path = '' as $$
  select v.id
    from public.portal_vistorias pv
    join public.portal_vistorias_vid x on x.uid = pv.uid
    join public.app_vistorias v on v.id = x.vistoria_id
   where v.fotos_confirmadas > 0
     and not exists (select 1 from public.rv_ia_mobilia m where m.vistoria_id = v.id)
   group by v.id
   order by max(v.atualizado_em) desc
   limit greatest(1, least(coalesce(p_limite, 20), 50))
$$;
revoke all on function public.rv_ia_mobilia_pendentes(integer) from public, anon, authenticated;
grant execute on function public.rv_ia_mobilia_pendentes(integer) to service_role;

-- O agendamento automático (pg_cron chamando a ação mobilia_rodar) NÃO está neste script: precisa do seu "pode aplicar"
-- à parte, depois de testar a função.
