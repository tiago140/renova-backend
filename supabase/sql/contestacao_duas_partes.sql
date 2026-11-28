-- Contestação: locador e locatário pelo MESMO link (Tiago, 28/11/2026).
-- Já aplicado no banco pelas migrações (histórico do Supabase):
--   contestacao_duas_partes_um_link         → rv_links.link_mae; rv_publico_link_da_parte(link, cpf, declarado, criar);
--                                             rv_publico_declarar_parte(link, parte); parte_origem aceita 'declarado'.
--   contestacao_duas_partes_emails_e_prazo  → o que está abaixo.
-- Como funciona: o link do laudo é o único que circula. Quando a segunda parte se identifica (CPF conferido com as partes
-- do laudo, ou ela se declara locador/locatário), o servidor cria uma "irmã" escondida (rv_links.link_mae = link do laudo,
-- do_laudo = false) com a contestação dela. Cada um vê só a própria, pelo CPF. A Renova e a imobiliária veem as duas.
-- O ADM corrige a parte com rv_contestacao_definir_parte(id, parte).

-- e-mails (rv_emails_pegar): campo 'link' = painel_url || '/l/' || token do link do laudo (nunca o da irmã);
--   'papel' segue rv_contestacoes.parte. rv_contestacao_emails_enfileirar e rv_contestacao_avisar idem.
-- rv_imob_links: não lista a irmã. rv_publico_link_consulta: link vencido abre para consulta se qualquer parte já enviou.

create or replace function public.rv_links_irmas_tg() returns trigger
language plpgsql security definer set search_path to '' as $$
begin
  if new.link_mae is null and (new.expira_em is distinct from old.expira_em or new.cancelado_em is distinct from old.cancelado_em) then
    update public.rv_links k set expira_em = new.expira_em, cancelado_em = new.cancelado_em where k.link_mae = new.id;
  end if;
  return null;
end $$;
revoke all on function public.rv_links_irmas_tg() from public, anon, authenticated;
drop trigger if exists rv_links_irmas on public.rv_links;
create trigger rv_links_irmas after update of expira_em, cancelado_em on public.rv_links
  for each row execute function public.rv_links_irmas_tg();
