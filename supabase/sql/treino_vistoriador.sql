-- Vistorias de TREINO no primeiro acesso ao app (Tiago, 23/11/2026: "Todo primeiro acesso, crie uma vistoria de entrada
-- teste — Renova - Luiza Lopes de Melo Braga 366 (que é fictício) — e uma saída também", Sorocaba, para todos os
-- vistoriadores, inclusive os que já trabalham).
-- Quando o vistoriador busca a agenda no app (função agenda-app), rv_treino_garantir(email):
--   1) cria, uma vez só por pessoa, 2 agendamentos: ENTRADA e SAÍDA de treino (ids "treino-e-…" / "treino-s-…",
--      código TREINO-0001…, empresa "RENOVA (TREINO)", sem imobiliária) e marca portal_membros.extras.treino_em;
--   2) enquanto não começou, traz o treino para hoje (não some da agenda);
--   3) quando a entrada de treino chega concluída, liga a saída de treino a ela (origem_id): a saída nasce dela.
-- O treino não vai para imobiliária, não entra em fechamento/repasse (que vêm das planilhas) e não dispara o aviso
-- "Vistoria enviada"/"Laudo liberado" (rv_avisar_evento ignora agenda "treino-%").
create sequence if not exists public.rv_treino_seq;

create or replace function public.rv_treino_garantir(p_email text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  m public.portal_membros;
  ide text := 'treino-e-' || substr(md5(v_email), 1, 12);
  ids text := 'treino-s-' || substr(md5(v_email), 1, 12);
  hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  criou boolean := false; ent uuid; cod text;
  obs text := 'TREINO: vistoria fictícia para aprender o app (Renova). Não é cobrada e não vai para nenhum cliente.';
begin
  if coalesce(auth.role(), '') <> 'service_role' then raise exception 'sem_permissao'; end if;
  select * into m from public.portal_membros where lower(email) = v_email and coalesce(papel, 'vistoriador') <> 'gestor' and ativo;
  if m.email is null then return jsonb_build_object('treino', false); end if;

  -- cria (ou recria, se a agenda sumiu antes de ser feita) cada vistoria de treino que ainda não foi começada
  cod := coalesce(m.extras ->> 'treino_codigo', 'TREINO-' || lpad(nextval('public.rv_treino_seq')::text, 4, '0'));
  if not exists (select 1 from public.portal_agenda where id = ide) and not exists (select 1 from public.app_vistorias where agenda_id = ide) then
    insert into public.portal_agenda (id, dia, empresa, imovel, tipo, inicio, cidade, vist_email, vist_nome, obs, codigo_rv, mobiliado)
    values (ide, hoje, 'RENOVA (TREINO)', 'Rua Luiza Lopes de Melo Braga, 366', 'ENTRADA', '09:00', 'SOROCABA', m.email, m.nome, obs, cod, false);
    criou := true;
  end if;
  if not exists (select 1 from public.portal_agenda where id = ids) and not exists (select 1 from public.app_vistorias where agenda_id = ids) then
    insert into public.portal_agenda (id, dia, empresa, imovel, tipo, inicio, cidade, vist_email, vist_nome, obs, codigo_rv, mobiliado)
    values (ids, hoje, 'RENOVA (TREINO)', 'Rua Luiza Lopes de Melo Braga, 366', 'SAIDA', '11:00', 'SOROCABA', m.email, m.nome,
            obs || ' Faça primeiro a ENTRADA de treino: a saída nasce dela.', cod || '-S', false);
    criou := true;
  end if;
  if criou or (m.extras ->> 'treino_em') is null then
    update public.portal_membros set extras = coalesce(extras, '{}') || jsonb_build_object('treino_em', coalesce(m.extras ->> 'treino_em', now()::text), 'treino_codigo', cod) where email = m.email;
  end if;

  -- não deixa o treino sumir da agenda enquanto não foi começado
  update public.portal_agenda g set dia = hoje
   where g.id in (ide, ids) and g.dia < hoje
     and not exists (select 1 from public.app_vistorias v where v.agenda_id = g.id);

  -- entrada de treino concluída: a saída de treino nasce dela
  select v.id into ent from public.app_vistorias v
   where v.agenda_id = ide and v.status in ('finalizadaAguardandoEnvio', 'enviada', 'emAjuste', 'liberada')
   order by v.atualizado_em desc nulls last limit 1;
  if ent is not null then
    update public.portal_agenda set origem_id = ent::text where id = ids and origem_id is distinct from ent::text;
  end if;
  return jsonb_build_object('treino', true, 'criou', criou);
end $$;
revoke all on function public.rv_treino_garantir(text) from public, anon, authenticated;
grant execute on function public.rv_treino_garantir(text) to service_role;

-- Avisos: treino não avisa a equipe nem cliente.
do $$ declare d text; begin
  d := pg_get_functiondef('public.rv_avisar_evento(text,uuid,text)'::regprocedure);
  if position('treino-%' in d) = 0 then
    if position(E'begin\n  select coalesce(rv.codigo_rv' in d) = 0 then raise exception 'trecho de rv_avisar_evento não encontrado'; end if;
    execute replace(d, E'begin\n  select coalesce(rv.codigo_rv',
      E'begin\n  if exists (select 1 from public.app_vistorias tv where tv.id = p_vistoria and tv.agenda_id like ''treino-%'') then return; end if;\n  select coalesce(rv.codigo_rv');
  end if;
end $$;
