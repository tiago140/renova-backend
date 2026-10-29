-- Gestor escrevia direto nas tabelas rv_* (as políticas "_gestor" são FOR ALL), passando por cima das RPCs.
-- Conferido no painel (painel/src/dados/real.ts), no portal (plataforma-escolar/gestao, inclusive a cópia
-- do painel em gestao/painel/assets), no app (app/lib) e nas Edge Functions:
--   * o painel AINDA grava direto em rv_locacoes, rv_pessoas, rv_correcoes, rv_refazer, rv_ia_achados e
--     rv_ajustes — essas ficam como estão (a política de gestor continua valendo);
--   * nas demais nenhum cliente logado grava direto (só RPCs SECURITY DEFINER ou a chave de serviço das
--     Edge Functions), então o papel authenticated perde INSERT/UPDATE/DELETE nelas.
-- anon perde tudo nas rv_* (o RLS já barrava; agora nem o privilégio existe). TRUNCATE/TRIGGER/REFERENCES
-- saem de anon e authenticated em todas as rv_* (TRUNCATE ignora RLS).
-- Evidência jurídica: rv_assinaturas, rv_link_acessos e rv_laudos_pdf não aceitam UPDATE nem DELETE, exceto
-- pela chave de serviço (rv_eh_servico). Única exceção: o ON DELETE SET NULL de rv_assinaturas.pessoa_id
-- (apagar a pessoa no cadastro) — o nome, documento, IP e hash da assinatura continuam gravados.
-- Hoje nenhuma função do banco altera ou apaga essas três tabelas (só INSERT); a Edge Function
-- painel-laudo-dados atualiza rv_laudos_pdf.personalizacao_versao com a chave de serviço.
-- Aditivo: REVOKE e trigger novo. Aplicado como migração "rv_escrita_so_por_rpc".

revoke insert, update, delete on table
  public.rv_apontamentos, public.rv_assinaturas, public.rv_contestacoes, public.rv_ia_execucoes,
  public.rv_imoveis, public.rv_laudos_pdf, public.rv_link_acessos, public.rv_links, public.rv_revisoes,
  public.rv_ia_comparar_cache, public.rv_ia_custos, public.rv_ia_foto_veredito, public.rv_ia_lote,
  public.rv_ia_texto_cache, public.rv_ia_uso_usuario, public.rv_personalizacao,
  public.rv_personalizacao_versoes, public.rv_config, public.rv_convites, public.rv_membros
  from authenticated;

do $$
declare t regclass;
begin
  for t in select c.oid::regclass from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'public' and c.relkind = 'r' and c.relname like 'rv\_%' loop
    execute format('revoke all on table %s from anon', t);
    execute format('revoke truncate, trigger, references on table %s from authenticated', t);
  end loop;
end $$;

create or replace function public.rv_evidencia_imutavel()
 returns trigger
 language plpgsql
 set search_path to ''
as $function$
begin
  if public.rv_eh_servico() then
    return coalesce(new, old);
  end if;
  -- Apagar a pessoa do cadastro só desliga a assinatura dela (FK ON DELETE SET NULL); o resto fica igual.
  if tg_op = 'UPDATE' and tg_table_name = 'rv_assinaturas' then
    if (to_jsonb(new) ->> 'pessoa_id') is null
       and (to_jsonb(new) - 'pessoa_id') = (to_jsonb(old) - 'pessoa_id') then
      return new;
    end if;
  end if;
  raise exception 'Registro de evidência (assinatura, acesso ao link ou PDF do laudo) não pode ser alterado nem apagado.'
    using errcode = '42501';
end $function$;
revoke execute on function public.rv_evidencia_imutavel() from public, anon;

create trigger rv_assinaturas_imutavel before update or delete on public.rv_assinaturas
  for each row execute function public.rv_evidencia_imutavel();
create trigger rv_link_acessos_imutavel before update or delete on public.rv_link_acessos
  for each row execute function public.rv_evidencia_imutavel();
create trigger rv_laudos_pdf_imutavel before update or delete on public.rv_laudos_pdf
  for each row execute function public.rv_evidencia_imutavel();
