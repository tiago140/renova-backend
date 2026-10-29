-- Agenda no app de vistoria (projeto Painel Gestão: xzpgufkdhtsyfiljvosi).
--
-- Só cria UMA função nova. Não altera tabelas nem RLS existentes.
--
-- public.email_vistoriador_ok(email) responde true/false para a pergunta
-- "este e-mail pode receber o código de login do app?". O app chama ANTES de
-- pedir o código (signInWithOtp), para não criar conta nem gastar e-mail com
-- quem não é da Renova. Não devolve nenhum dado além do booleano.
--
-- Permitidos:
--   * e-mail que aparece em portal_agenda.vist_email (o mesmo do painel);
--   * vistoriador ativo cadastrado em portal_membros (mesmo sem agenda ainda);
--   * gestor cadastrado em public.gestores;
--   * qualquer e-mail @renovavistoria.com.br.
-- Recusados sempre: e-mails provisórios do painel (@pendente.local), que não
-- recebem mensagem nenhuma.

create or replace function public.email_vistoriador_ok(email text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  with e as (
    select lower(trim(coalesce(email_vistoriador_ok.email, ''))) as v
  )
  select
    e.v ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
    and e.v not like '%@pendente.local'
    and (
      e.v like '%@renovavistoria.com.br'
      or exists (select 1 from public.portal_agenda a
                  where lower(trim(a.vist_email)) = e.v)
      or exists (select 1 from public.portal_membros m
                  where lower(trim(m.email)) = e.v and coalesce(m.ativo, true))
      or exists (select 1 from public.gestores g
                  where lower(trim(g.email)) = e.v)
    )
  from e;
$$;

comment on function public.email_vistoriador_ok(text) is
  'App de vistoria: true se o e-mail pode pedir código de login (vistoriador da agenda/membros, gestor ou @renovavistoria.com.br). Só devolve booleano.';

revoke all on function public.email_vistoriador_ok(text) from public;
grant execute on function public.email_vistoriador_ok(text) to anon, authenticated;
