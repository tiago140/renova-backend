-- Nova garantia locatícia: Credaluga e Garantidora (pedido do Tiago, 31/10/2026). Códigos: fianca | caucao | fiador | titulo | credaluga | garantidora | sem.
alter table public.portal_agenda drop constraint if exists portal_agenda_garantia_codigo;
alter table public.portal_agenda add constraint portal_agenda_garantia_codigo
  check (garantia is null or garantia in ('fianca', 'caucao', 'fiador', 'titulo', 'credaluga', 'loft', 'credpago', 'garantidora', 'sem'));
alter table public.rv_locacoes drop constraint if exists rv_locacoes_garantia_codigo;
alter table public.rv_locacoes add constraint rv_locacoes_garantia_codigo
  check (garantia is null or garantia in ('fianca', 'caucao', 'fiador', 'titulo', 'credaluga', 'loft', 'credpago', 'garantidora', 'sem'));

create or replace function public.rv_garantia_codigo(p text)
returns text language plpgsql immutable set search_path = '' as $$
declare v text := nullif(lower(btrim(coalesce(p, ''))), '');
begin
  if v is null or v in ('fianca', 'caucao', 'fiador', 'titulo', 'credaluga', 'loft', 'credpago', 'garantidora', 'sem') then return v; end if;
  raise exception 'Garantia inválida (use fianca, caucao, fiador, titulo, credaluga, garantidora ou sem).' using errcode = '22023';
end $$;
