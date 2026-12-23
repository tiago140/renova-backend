-- Quem está com qual versão do app (22/12/2026). Lê o que os celulares já informam; não muda nada neles. Só aditivo.
create or replace function public.rv_painel_versoes_app() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  perform public.rv_exigir_gestor();
  return (
    with sinais as (
      select lower(btrim(s.email)) e, s.versao_app v, s.atualizado_em em from public.app_sync_estado s
      union all
      select lower(btrim(d.email)), d.versao, max(d.em) from public.rv_app_desempenho d
       where d.em > now() - interval '30 days' group by 1, 2
      union all
      select lower(btrim(x.email)), x.versao, max(x.ocorrido_em) from public.app_erros x
       where x.ocorrido_em > now() - interval '30 days' group by 1, 2
    ),
    ultimo as (
      select distinct on (e) e, v, em from sinais
       where e like '%@%' and v ~ '^(apk-|iphone-v|v)[0-9]+$' order by e, em desc
    ),
    agenda as (
      select lower(btrim(g.vist_email)) e, max(g.vist_nome) nome from public.portal_agenda g
       where g.vist_email like '%@%' and left(g.inicio::text, 10) >= to_char(now() - interval '15 days', 'YYYY-MM-DD') group by 1
    )
    select jsonb_build_object(
      'loja', (select (a.valor ->> 'versao')::int from public.rv_ajustes a where a.chave = 'app_versao_loja'),
      'itens', coalesce(jsonb_agg(jsonb_build_object(
          'nome', coalesce(nullif(btrim(agenda.nome), ''), agenda.e),
          'sistema', case when u.v like 'apk-%' then 'Android' when u.v is not null then 'iPhone' end,
          'versao', substring(u.v from '[0-9]+$')::int, 'visto_em', u.em) order by agenda.nome), '[]'::jsonb))
      from agenda left join ultimo u using (e));
end $$;

create or replace function public.rv_painel_versao_loja_salvar(p_versao int) returns void
language plpgsql security definer set search_path to '' as $$
begin
  perform public.rv_exigir_gestor();
  if p_versao is null or p_versao < 1 then raise exception 'Informe o número da versão.' using errcode = '22023'; end if;
  insert into public.rv_ajustes (chave, valor, atualizado_em, atualizado_por)
  values ('app_versao_loja', jsonb_build_object('versao', p_versao), now(), public.app_meu_email())
  on conflict (chave) do update set valor = excluded.valor, atualizado_em = excluded.atualizado_em, atualizado_por = excluded.atualizado_por;
end $$;

revoke all on function public.rv_painel_versoes_app(), public.rv_painel_versao_loja_salvar(int) from public, anon;
grant execute on function public.rv_painel_versoes_app(), public.rv_painel_versao_loja_salvar(int) to authenticated;
