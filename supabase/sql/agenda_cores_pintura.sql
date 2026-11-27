-- Cores da pintura definidas pelo locador (Tiago, 27/11/2026), principalmente para a ENTRADA: quem agenda (Renova ou
-- imobiliária) informa teto, paredes, portas e janelas (opcional). O que ficar vazio sai da observação (o servidor lê).
-- O app mostra ao vistoriador na observação; a NOVA usa a cor no texto do laudo.
alter table public.portal_agenda add column if not exists cores_pintura jsonb;

create or replace function public.rv_agenda_cores_salvar(p_id text, p_cores jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a record; v jsonb := '{}'::jsonb; k text; x text;
begin
  select g.id, g.imob_id into a from public.portal_agenda g where g.id = p_id;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if not coalesce(public.app_eh_gestor(), false)
     and not coalesce(a.imob_id in (select public.rv_minhas_imobs()), false) then
    raise exception 'Sem acesso a este agendamento.' using errcode = '42501';
  end if;
  foreach k in array array['teto', 'paredes', 'portas', 'janelas', 'outros'] loop
    x := left(btrim(regexp_replace(coalesce(p_cores ->> k, ''), '\s+', ' ', 'g')), case when k = 'outros' then 200 else 60 end);
    if x <> '' then v := v || jsonb_build_object(k, x); end if;
  end loop;
  update public.portal_agenda g set cores_pintura = nullif(v, '{}'::jsonb) where g.id = p_id;
  return coalesce(nullif(v, '{}'::jsonb), 'null'::jsonb);
end $$;
revoke all on function public.rv_agenda_cores_salvar(text, jsonb) from public, anon;
grant execute on function public.rv_agenda_cores_salvar(text, jsonb) to authenticated;
