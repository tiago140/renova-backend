-- "Juntar ao aprovar" (Tiago, 23/11/2026): a lista de pedidos de cadastro de vistoriador traz, para cada pedido, os
-- vistoriadores já cadastrados com nome parecido (ex.: "Carlos Miguel" das planilhas para o pedido "Carlos Miguel
-- Ferreira", apelido "Miguel"; "Vinicius Ribeiro" para "Marcos Vinícius", apelido "Vini"). O portal mostra
-- "Parece ser o mesmo" e, ao aprovar, junta os dois (rv_juntar_vistoriador).
-- Regra: o 1º ou 2º nome (ou o apelido) do pedido precisa bater com o 1º/2º nome ou um apelido do cadastro
-- (igual, ou um começa o outro com 4+ letras: Vini/Vinicius). Sobrenome comum sozinho não basta.
create or replace function public.rv_nome_lista(p text)
returns text[] language sql immutable set search_path = '' as $$
  select coalesce(array_agg(t order by o), '{}') from unnest(regexp_split_to_array(
    lower(translate(coalesce(p, ''), 'ÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇáàâãäéèêëíìîïóòôõöúùûüç', 'AAAAAEEEEIIIIOOOOOUUUUCaaaaaeeeeiiiiooooouuuuc')),
    '[^a-z0-9]+')) with ordinality as x(t, o)
  where length(t) >= 3 and t not in ('renova', 'vistoria', 'vistorias', 'dos', 'das', 'de', 'da', 'do', 'sorocaba', 'piracicaba', 'campinas', 'limeira')
$$;

create or replace function public.rv_nome_bate(a text, b text)
returns boolean language sql immutable set search_path = '' as $$
  select a = b or (length(a) >= 4 and length(b) >= 4 and (a like b || '%' or b like a || '%'))
$$;

create or replace function public.rv_cad_vist_parecidos(p_nome text, p_apelido text, p_email text)
returns jsonb language sql stable security definer set search_path = '' as $$
  with alvo as (
    select (public.rv_nome_lista(p_nome))[1:2] || public.rv_nome_lista(p_apelido) prim,
           public.rv_nome_lista(coalesce(p_nome, '') || ' ' || coalesce(p_apelido, '')) todos
  ),
  cand as (
    select m.email, m.nome, m.regiao,
           (select coalesce(array_agg(distinct t), '{}') from (
              select unnest((public.rv_nome_lista(m.nome))[1:2]) t
              union select (public.rv_nome_lista(ap))[1] from unnest(coalesce(m.apelidos, '{}')) ap) z where t is not null) mprim,
           (select coalesce(array_agg(distinct t), '{}') from unnest(public.rv_nome_lista(m.nome || ' ' || array_to_string(coalesce(m.apelidos, '{}'), ' '))) t) mtodos,
           m.email like '%@pendente.local' sem_email,
           exists (select 1 from public.portal_repasses_mes r where r.membro_email = m.email) tem_fechamento
      from public.portal_membros m
     where m.papel = 'vistoriador' and lower(m.email) <> lower(coalesce(p_email, ''))
  ),
  pont as (
    select c.*,
           exists (select 1 from unnest(a.prim) x, unnest(c.mprim) y where public.rv_nome_bate(x, y)) prim_ok,
           (select count(distinct x) from unnest(a.todos) x, unnest(c.mtodos) y where public.rv_nome_bate(x, y)) pontos
      from cand c cross join alvo a
  )
  select coalesce(jsonb_agg(jsonb_build_object('email', email, 'nome', nome, 'regiao', regiao, 'pontos', pontos,
           'sem_email', sem_email, 'tem_fechamento', tem_fechamento, 'forte', pontos >= 2 or sem_email)
           order by pontos desc, sem_email desc, nome), '[]'::jsonb)
    from (select * from pont where prim_ok order by pontos desc, sem_email desc limit 4) c
$$;
revoke all on function public.rv_cad_vist_parecidos(text, text, text) from public, anon, authenticated;

create or replace function public.rv_cad_vist_pedidos_listar(p_situacao text DEFAULT 'pendente'::text)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  if not public.rv_cad_eh_master() then raise exception 'sem_permissao'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', p.id, 'criado_em', p.criado_em, 'email', p.email, 'cpf', p.cpf, 'nome', p.nome, 'dados', p.dados,
      'situacao', p.situacao, 'motivo', p.motivo, 'decidido_por', p.decidido_por, 'decidido_em', p.decidido_em,
      'existente', (select jsonb_build_object('nome', m.nome, 'regiao', m.regiao, 'ativo', m.ativo) from public.portal_membros m where lower(m.email) = lower(p.email)),
      'dados_atuais', (select to_jsonb(d) - 'email' from public.portal_membros_dados d where lower(d.email) = lower(p.email)),
      'tem_login', exists (select 1 from auth.users u where lower(u.email) = lower(p.email)),
      'parecidos', case when p.situacao = 'pendente'
                        then public.rv_cad_vist_parecidos(coalesce(p.dados ->> 'nome_completo', p.nome), p.dados ->> 'apelido', p.email) end
    ) order by p.criado_em desc)
    from public.rv_cad_vist_pedidos p
    where p_situacao = 'todos' or p.situacao = p_situacao), '[]'::jsonb);
end $function$;
