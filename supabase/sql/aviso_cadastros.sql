-- Aviso de cadastro novo (Tiago, 23/11/2026): quando um vistoriador ou um cliente preenche o link aberto, o Master
-- recebe um aviso no sino do portal (e o pop-up com som). Vai só para os Masters ("g:<email>"), nunca por e-mail
-- ou WhatsApp (os gatilhos de e-mail/WhatsApp de portal_notificacoes só tratam "imob:" e "vist:").
create or replace function public.rv_avisar_masters(p_titulo text, p_texto text, p_tab text, p_ref text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
  select distinct 'g:' || lower(btrim(x.email)), p_titulo, p_texto, p_tab, p_ref
    from (select g.email from public.gestores g where g.papel = 'master' or 'master' = any(coalesce(g.papeis, '{}'))) x -- quem aprova no portal
   where coalesce(btrim(x.email), '') <> '';
exception when others then
  raise warning 'rv_avisar_masters: %', sqlerrm; -- aviso nunca derruba o cadastro
end $$;
revoke all on function public.rv_avisar_masters(text, text, text, text) from public, anon, authenticated;

create or replace function public.rv_tg_cad_vist_avisar() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao = 'pendente' then
    perform public.rv_avisar_masters('Novo cadastro de vistoriador',
      coalesce(nullif(btrim(new.nome), ''), new.email) || ' · ' || new.email || ' · aguardando sua aprovação', 'cadastros', 'vist');
  end if;
  return new;
end $$;
drop trigger if exists rv_cad_vist_avisar on public.rv_cad_vist_pedidos;
create trigger rv_cad_vist_avisar after insert on public.rv_cad_vist_pedidos for each row execute function public.rv_tg_cad_vist_avisar();

create or replace function public.rv_tg_cad_cli_avisar() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao = 'pendente' then
    perform public.rv_avisar_masters('Novo cadastro de cliente',
      new.nome || ' · CNPJ ' || regexp_replace(new.cnpj, '^(\d{2})(\d{3})(\d{3})(\d{4})(\d{2})$', '\1.\2.\3/\4-\5') || ' · aguardando sua aprovação', 'cadastros', 'imob');
  end if;
  return new;
end $$;
drop trigger if exists rv_cad_cli_avisar on public.rv_cad_cliente_pedidos;
create trigger rv_cad_cli_avisar after insert on public.rv_cad_cliente_pedidos for each row execute function public.rv_tg_cad_cli_avisar();
