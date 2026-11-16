-- Vistoria em equipe: trocar o vistoriador do agendamento troca o líder da equipe (Tiago, 16/11/2026).
-- Antes, o líder só era definido quando a equipe era salva (rv_equipe_definir): trocar o vistoriador do agendamento
-- depois deixava a equipe presa ao líder antigo, e o painel não tinha como acertar.
-- Regra: enquanto ninguém começou a vistoria no app (nenhuma parte enviada, nada juntado), o novo vistoriador do
-- agendamento vira o líder e o antigo sai da equipe; quem era ajudante continua. Se sobrar só o líder, a equipe é
-- desfeita (situacao 'cancelada', como em rv_equipe_definir com lista vazia).
-- Vistoria já começada: a equipe NÃO muda (para não perder trabalho) e o painel avisa a diferença. O agendamento
-- nunca é barrado por este gatilho.

create or replace function public.rv_equipe_segue_vistoriador_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_novo text := lower(trim(coalesce(new.vist_email, '')));
  e public.rv_equipe_vistoria%rowtype;
  v_membros text[];
begin
  if v_novo = '' then return new; end if;
  select * into e from public.rv_equipe_vistoria x where x.agenda_id = new.id and x.situacao = 'ativa';
  if not found or e.lider_email = v_novo or e.juntada_em is not null then return new; end if;
  if exists (select 1 from public.app_vistorias_partes p where p.vistoria_id = e.vistoria_id) then return new; end if;
  v_membros := array[v_novo] || array(select m from unnest(e.membros) m where m <> e.lider_email and m <> v_novo);
  update public.rv_equipe_vistoria
     set lider_email = v_novo, membros = v_membros,
         situacao = case when cardinality(v_membros) < 2 then 'cancelada' else situacao end, atualizado_em = now()
   where vistoria_id = e.vistoria_id;
  return new;
end $$;

revoke all on function public.rv_equipe_segue_vistoriador_tg() from public, anon, authenticated;

drop trigger if exists rv_equipe_segue_vistoriador on public.portal_agenda;
create trigger rv_equipe_segue_vistoriador
  after update of vist_email on public.portal_agenda
  for each row when (old.vist_email is distinct from new.vist_email)
  execute function public.rv_equipe_segue_vistoriador_tg();
