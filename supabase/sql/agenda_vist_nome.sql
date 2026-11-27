-- Nome do vistoriador sempre junto do e-mail no agendamento (Tiago, 26/11/2026: "atribuí ao vistoriador, mas
-- não foi pra ele"). A atribuição chegava ao app (e o vistoriador aceitou), mas algumas telas gravavam só o
-- vist_email; a visão da imobiliária (rv_imob_agenda) lê o vist_nome e mostrava "A definir".
-- Agora o nome vem do cadastro (portal_membros) sempre que o e-mail muda ou o nome está vazio.

create or replace function public.rv_tg_agenda_vist_nome()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.vist_email is null or btrim(new.vist_email) = '' then
    new.vist_nome := null;
  elsif tg_op = 'INSERT' or new.vist_nome is null or btrim(new.vist_nome) = ''
        or lower(new.vist_email) is distinct from lower(old.vist_email) and new.vist_nome is not distinct from old.vist_nome then
    new.vist_nome := coalesce((select m.nome from public.portal_membros m where lower(m.email) = lower(new.vist_email)
                                order by m.nome limit 1), nullif(btrim(new.vist_nome), ''), new.vist_email);
  end if;
  return new;
end $$;

drop trigger if exists rv_agenda_vist_nome on public.portal_agenda;
create trigger rv_agenda_vist_nome before insert or update of vist_email, vist_nome on public.portal_agenda
  for each row execute function public.rv_tg_agenda_vist_nome();

-- os que já estão sem nome (de hoje em diante; um por vez: linha travada é pulada)
do $$
declare r record;
begin
  for r in select a.id from public.portal_agenda a
            where a.dia >= current_date - 1 and a.vist_email is not null and btrim(a.vist_email) <> ''
              and (a.vist_nome is null or btrim(a.vist_nome) = '') loop
    begin
      update public.portal_agenda a
         set vist_nome = coalesce((select m.nome from public.portal_membros m where lower(m.email) = lower(a.vist_email)
                                    order by m.nome limit 1), a.vist_email)
       where a.id = r.id;
    exception when others then null;
    end;
  end loop;
end $$;
