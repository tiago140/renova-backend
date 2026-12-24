-- Selo do laudo de entrada lido no PDF: diz se a vistoria foi feita pela Renova (Tiago, 24/12/2026).
-- ADITIVO: 3 colunas novas (nulas) em app_laudos_lidos e 2 funções novas. Nada de DROP/DELETE/TRUNCATE; leitura antiga
-- fica sem selo.
--
--   renova         layout padrão E (código do imóvel + dia do laudo num registro da Renova, OU o laudo cita a Renova)
--   layout_padrao  layout padrão, sem registro da Renova (selo_motivo diz se o laudo é anterior aos registros)
--   outro          outro layout (lido por IA)
-- O nome da imobiliária na capa nunca tira o selo. Só o código não basta: ele se repete entre imobiliárias.
alter table public.app_laudos_lidos add column if not exists leitor text;       -- padrao | ia
alter table public.app_laudos_lidos add column if not exists selo text;         -- renova | layout_padrao | outro
alter table public.app_laudos_lidos add column if not exists selo_motivo text;  -- frase curta para a tela

-- Calcula e grava o selo de uma leitura. Só a chave de serviço (função entrada-agenda).
create or replace function public.rv_laudo_marcar(p_id uuid, p_padrao boolean, p_cita_renova boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  l public.app_laudos_lidos;
  v_cod text; v_dia date; v_desde date; v_selo text; v_motivo text;
begin
  select * into l from public.app_laudos_lidos where id = p_id;
  if not found then return null; end if;
  if not coalesce(p_padrao, false) then
    v_selo := 'outro'; v_motivo := 'Laudo em outro layout';
  else
    if l.codigo_imovel ~ '^\d{1,6}$' then v_cod := ltrim(l.codigo_imovel, '0'); end if;
    begin
      v_dia := to_date(substring(l.data_laudo from '^\d{2}/\d{2}/\d{4}'), 'DD/MM/YYYY');
    exception when others then v_dia := null;
    end;
    if coalesce(v_cod, '') <> '' and v_dia is not null and (
         exists (select 1 from public.portal_vistorias v
                  where left(v.inicio, 10) = to_char(v_dia, 'YYYY-MM-DD') and not coalesce(v.frustrada, false)
                    and ltrim(split_part(v.imovel, ' - ', 1), '0') = v_cod)
      or exists (select 1 from public.portal_agenda a
                  where a.dia = v_dia and ltrim(split_part(a.imovel, ' - ', 1), '0') = v_cod)) then
      v_selo := 'renova'; v_motivo := 'Vistoria encontrada nos registros da Renova';
    elsif coalesce(p_cita_renova, false) then
      v_selo := 'renova'; v_motivo := 'O laudo traz o nome da Renova';
    else
      v_selo := 'layout_padrao';
      select min(left(v.inicio, 10))::date into v_desde from public.portal_vistorias v where left(v.inicio, 10) ~ '^\d{4}-\d{2}-\d{2}$';
      v_motivo := case when v_dia < v_desde then 'Laudo anterior aos registros do sistema (' || to_char(v_desde, 'MM/YYYY') || ')'
                       else 'Sem registro da Renova com este código e dia' end;
    end if;
  end if;
  update public.app_laudos_lidos
     set leitor = case when coalesce(p_padrao, false) then 'padrao' else 'ia' end, selo = v_selo, selo_motivo = v_motivo
   where id = p_id;
  return jsonb_build_object('selo', v_selo, 'motivo', v_motivo);
end $$;
revoke all on function public.rv_laudo_marcar(uuid, boolean, boolean) from public, anon, authenticated;
grant execute on function public.rv_laudo_marcar(uuid, boolean, boolean) to service_role;

-- Selos para a tela do portal: uma linha por agendamento que tem leitura com selo. Só a equipe Renova.
create or replace function public.rv_agenda_laudo_selos(p_agendas text[])
returns table (agenda_id text, selo text, motivo text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova vê o selo do laudo.' using errcode = '42501';
  end if;
  return query
    select a.id, l.selo, l.selo_motivo
      from public.portal_agenda a join public.app_laudos_lidos l on l.id = a.entrada_laudo_lido
     where a.id = any (p_agendas) and l.selo is not null;
end $$;
revoke all on function public.rv_agenda_laudo_selos(text[]) from public, anon;
grant execute on function public.rv_agenda_laudo_selos(text[]) to authenticated;
