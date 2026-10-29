-- Revistoria no app: o vistoriador também pode buscar/baixar a SAÍDA feita em
-- outro celular (para montar a revistoria), e o painel pode indicar a vistoria
-- de origem exata de uma saída/revistoria agendada (portal_agenda.origem_id).
-- Depende de nuvem_app.sql. Pode rodar de novo sem problema (idempotente).

-- Origem indicada pelo painel (id de public.app_vistorias); vazio = o agenda-app
-- procura pelo endereço.
alter table public.portal_agenda add column if not exists origem_id text;

-- Busca por endereço filtrando os tipos pedidos (entrada, constatacao, saida).
-- Vistoriador da Renova vê esses tipos de todos; dono e gestor veem as suas
-- de qualquer tipo pedido.
create or replace function public.app_buscar_vistorias(busca text, tipos text[])
returns table (id uuid, tipo text, endereco text, data timestamptz, vistoriador text, ambientes integer)
language sql stable security definer set search_path = '' as $$
  select v.id, v.tipo, v.endereco,
         coalesce(nullif(v.snapshot -> 'vistoria' ->> 'inicio', '')::timestamptz,
                  nullif(v.snapshot -> 'vistoria' ->> 'agendada_para', '')::timestamptz,
                  v.criado_em) as data,
         coalesce(nullif(v.snapshot -> 'vistoria' ->> 'vistoriador', ''), v.vistoriador_email) as vistoriador,
         coalesce(jsonb_array_length(case when jsonb_typeof(v.snapshot -> 'ambientes') = 'array'
                                          then v.snapshot -> 'ambientes' end), 0) as ambientes
    from public.app_vistorias v
   where v.tipo = any(coalesce(tipos, array['entrada', 'constatacao']))
     and v.snapshot is not null
     and (public.app_pode_baixar()
          and v.tipo in ('entrada', 'constatacao', 'saida')
          or v.vistoriador_email = public.app_meu_email()
          or public.app_eh_gestor())
     and public.app_sem_acento(v.endereco) like '%' || public.app_sem_acento(trim(coalesce(busca, ''))) || '%'
   order by data desc
   limit 50
$$;

-- Snapshot completo: dono, gestor, ou vistoriador baixando entrada/constatação/saída.
create or replace function public.app_baixar_vistoria(p_id uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select v.snapshot from public.app_vistorias v
   where v.id = p_id
     and (v.vistoriador_email = public.app_meu_email()
          or public.app_eh_gestor()
          or (v.tipo in ('entrada', 'constatacao', 'saida') and public.app_pode_baixar()))
$$;

-- Fotos da pasta: idem (a revistoria compara com as fotos da saída).
create or replace function public.app_pode_ler_pasta(p_pasta text)
returns boolean language sql stable security definer set search_path = '' as $$
  select public.app_eh_gestor()
      or exists (select 1 from public.app_vistorias v where v.id::text = p_pasta
                 and (v.vistoriador_email = public.app_meu_email()
                      or (v.tipo in ('entrada', 'constatacao', 'saida') and public.app_pode_baixar())))
      or exists (select 1 from public.app_fotos f where f.vistoria_id::text = p_pasta
                 and f.vistoriador_email = public.app_meu_email())
$$;

-- Sem login a função não acha nada (e-mail vazio), mas fica fechada também.
revoke all on function public.app_buscar_vistorias(text, text[]) from public, anon;
grant execute on function public.app_buscar_vistorias(text, text[]) to authenticated;
grant execute on function public.app_baixar_vistoria(uuid) to authenticated;
grant execute on function public.app_pode_ler_pasta(text) to authenticated;
