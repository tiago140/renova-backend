-- Aplicado no projeto xzpgufkdhtsyfiljvosi (migração app_equipe_e_historico_imovel).

-- Lista da equipe para o gestor trocar senhas pelo app ("Acessos da equipe").
create or replace function public.app_listar_equipe()
returns table(nome text, email text, usuario text)
language sql
stable security definer
set search_path to ''
as $$
  select m.nome, m.email, public.app_usuario_de(m.nome) as usuario
    from public.portal_membros m
   where public.app_eh_gestor()
     and coalesce(m.ativo, true)
     and coalesce(m.email, '') <> ''
   order by m.nome
$$;

-- Histórico do imóvel: vistorias do servidor com endereço parecido.
-- Gestor vê tudo; vistoriador vê as suas + entradas/constatações.
create or replace function public.app_historico_imovel(busca text)
returns table(id uuid, tipo text, status text, endereco text, data timestamp with time zone,
              vistoriador text, ambientes integer, tem_snapshot boolean)
language sql
stable security definer
set search_path to ''
as $$
  select v.id, v.tipo, v.status, v.endereco,
         coalesce(nullif(v.snapshot -> 'vistoria' ->> 'inicio', '')::timestamptz,
                  nullif(v.snapshot -> 'vistoria' ->> 'agendada_para', '')::timestamptz,
                  v.criado_em) as data,
         coalesce(nullif(v.snapshot -> 'vistoria' ->> 'vistoriador', ''), v.vistoriador_email) as vistoriador,
         coalesce(jsonb_array_length(case when jsonb_typeof(v.snapshot -> 'ambientes') = 'array'
                                          then v.snapshot -> 'ambientes' end), 0) as ambientes,
         v.snapshot is not null as tem_snapshot
    from public.app_vistorias v
   where public.app_pode_baixar()
     and char_length(trim(coalesce(busca, ''))) >= 4
     and (public.app_eh_gestor()
          or v.vistoriador_email = public.app_meu_email()
          or v.tipo in ('entrada', 'constatacao'))
     and public.app_sem_acento(v.endereco) like '%' || public.app_sem_acento(trim(coalesce(busca, ''))) || '%'
   order by data desc
   limit 30
$$;

grant execute on function public.app_listar_equipe() to authenticated;
grant execute on function public.app_historico_imovel(text) to authenticated;
