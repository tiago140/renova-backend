-- Depois do laudo liberado, só o adm master (rv_masters) e a equipe interna (app_eh_gestor) alteram a vistoria.
--
-- Regra do dono (27/10): "Somente o ADM master e todos Renova (adm e operacional) podem editar, menos o
-- vistoriador: ele nem pode acessar a tela de edição, quem dirá alterar algo."
-- O app já não abre a vistoria liberada para o vistoriador padrão (travadaAposLiberar); esta trava vale também
-- para um app antigo. A política de update (app_vistorias_alterar) não muda.
--
-- Como: gatilho BEFORE UPDATE. Quando quem grava é um usuário logado que não é gestor/master, a revisão está
-- liberada / em contestação / encerrada e não há pedido de refazer pendente, a linha fica como estava (sem erro,
-- para o app não ficar reenviando para sempre). Só a contagem de fotos confirmadas continua subindo
-- (app_contar_fotos), para as fotos que ainda chegam. Chave de serviço (sem e-mail) não é afetada.
-- Aditivo: função e gatilho novos.

create or replace function public.rv_app_vistorias_travar_liberada()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_fotos integer;
begin
  if public.app_meu_email() = '' or public.app_eh_gestor() then return new; end if;
  if not exists (select 1 from public.rv_revisoes r
                  where r.vistoria_id = old.id and r.situacao in ('liberada', 'em_contestacao', 'encerrada')) then
    return new;
  end if;
  if exists (select 1 from public.rv_refazer f where f.vistoria_id = old.id and f.situacao = 'pendente') then
    return new;
  end if;
  v_fotos := new.fotos_confirmadas;
  new := old;
  new.fotos_confirmadas := v_fotos;
  return new;
end $$;
revoke all on function public.rv_app_vistorias_travar_liberada() from public, anon, authenticated;

create or replace trigger rv_app_vistorias_travar_liberada before update on public.app_vistorias
  for each row execute function public.rv_app_vistorias_travar_liberada();
