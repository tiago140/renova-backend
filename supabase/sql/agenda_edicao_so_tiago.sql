-- Agenda inicial (a que vem do arquivo AGENDAMENTOS / planilha): só o Tiago corrige os dados do agendamento
-- (Tiago, 05/11/2026). Complementa agenda_editar_apos_subir.sql (rodar depois dele). Pode rodar mais de uma vez.
--  * Agendamentos que NÃO nasceram no painel novo (origem_painel <> 'rv': arquivo JSON/Excel ou planilha):
--    imobiliária, imóvel/endereço, bairro, cidade, tipo, data, horário, região, metragem e mobília só mudam
--    por quem está em rv_agenda_editores. A equipe continua direcionando o vistoriador e escrevendo observação.
--  * Depois que a vistoria sobe do celular, vale a regra anterior para qualquer agendamento (inclusive vistoriador).
--  * Montar/remontar o dia pelo arquivo (apaga o dia e grava de novo) continua liberado para a equipe.
--  * Rotinas do servidor (planilha AGENDA SEMANAL → portal) não são travadas.

create or replace function public.rv_portal_agenda_trava_subida()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_eu text := lower(btrim(coalesce(public.app_meu_email(), '')));
  v_subiu boolean;
begin
  if v_eu = '' or public.rv_pode_editar_agenda_subida() then return coalesce(new, old); end if; -- servidor ou Tiago
  v_subiu := public.rv_agenda_subiu(old.id);
  if tg_op = 'DELETE' then
    if v_subiu then
      raise exception 'Esta vistoria já subiu do celular. Só o Tiago pode apagar o agendamento.' using errcode = '42501';
    end if;
    return old;
  end if;
  if v_subiu and (new.dia, new.inicio, new.grupo, new.empresa, new.imob_id, new.imovel, new.imovel_id, new.tipo, new.m2,
      new.mobilia, new.mobiliado, new.planejados, new.locacao_id, new.vist_email, new.bairro, new.cidade, new.acompanhada)
     is distinct from
     (old.dia, old.inicio, old.grupo, old.empresa, old.imob_id, old.imovel, old.imovel_id, old.tipo, old.m2,
      old.mobilia, old.mobiliado, old.planejados, old.locacao_id, old.vist_email, old.bairro, old.cidade, old.acompanhada) then
    raise exception 'Esta vistoria já subiu do celular. Só o Tiago pode alterar o agendamento.' using errcode = '42501';
  end if;
  if old.origem_painel is distinct from 'rv'
     and (new.dia, new.inicio, new.grupo, new.empresa, new.imob_id, new.imovel, new.imovel_id, new.tipo, new.m2,
          new.mobilia, new.mobiliado, new.bairro, new.cidade)
     is distinct from
         (old.dia, old.inicio, old.grupo, old.empresa, old.imob_id, old.imovel, old.imovel_id, old.tipo, old.m2,
          old.mobilia, old.mobiliado, old.bairro, old.cidade) then
    raise exception 'Só o Tiago corrige os dados do agendamento (imobiliária, endereço, tipo, horário…). A equipe pode direcionar o vistoriador e escrever a observação.'
      using errcode = '42501';
  end if;
  return new;
end $function$;

drop trigger if exists rv_portal_agenda_trava_subida on public.portal_agenda;
create trigger rv_portal_agenda_trava_subida
  before update or delete on public.portal_agenda
  for each row execute function public.rv_portal_agenda_trava_subida();
