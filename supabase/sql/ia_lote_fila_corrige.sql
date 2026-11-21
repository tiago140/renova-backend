-- Fila do lote da NOVA (20/11/2026): rv_ia_lote_enfileirar falhava sempre com "malformed array literal" ao juntar a
-- revisão geral ('') na lista de alvos ("alvos || ''": o texto vazio era lido como array). A rotina de 10 em 10
-- minutos respondia "ok" com zero na fila, e o lote nunca rodou. Mesma função, só com array_append.
create or replace function public.rv_ia_lote_enfileirar()
returns integer language plpgsql security definer set search_path = '' as $function$
declare
  v uuid;
  s jsonb;
  it text;
  n integer := 0;
  alvos text[];
begin
  perform public.rv_exigir_servico();
  if not coalesce((public.rv_ia_lote_config() ->> 'ativo')::boolean, true) then return 0; end if;
  for v in select * from public.rv_ia_lote_candidatas() loop
    s := public.rv_ia_situacao(v);
    alvos := array(select jsonb_array_elements_text(coalesce(s -> 'itens_pendentes', '[]'::jsonb)));
    if not coalesce((s ->> 'geral_concluida')::boolean, false) then alvos := array_append(alvos, ''::text); end if;
    foreach it in array alvos loop
      continue when exists (select 1 from jsonb_array_elements_text(coalesce(s -> 'rodando', '[]'::jsonb)) r where r = it);
      continue when exists (select 1 from public.rv_ia_lote l
                             where l.vistoria_id = v and l.item_id is not distinct from nullif(it, '')
                               and (l.situacao in ('fila', 'enviado')
                                    or (l.situacao = 'concluido' and l.concluido_em > now() - interval '24 hours')
                                    or (l.situacao = 'erro' and coalesce(l.concluido_em, l.criado_em) > now() - interval '6 hours')));
      insert into public.rv_ia_lote (vistoria_id, item_id) values (v, nullif(it, ''));
      n := n + 1;
    end loop;
  end loop;
  return n;
end $function$;
