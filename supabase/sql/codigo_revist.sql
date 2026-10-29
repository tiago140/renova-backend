-- Código das vistorias passa de RV-AAAA-NNNNN para REVIST-AAAA-NNNNN (pedido do dono, 28/10: outra empresa já usa "RV").
-- Mesma sequência (rv_codigo_seq); os códigos já gerados foram trocados (UPDATE, nada apagado).
-- Aplicado como migração "rv_codigo_revist" (projeto xzpgufkdhtsyfiljvosi).
CREATE OR REPLACE FUNCTION public.rv_gerar_codigo_rv(p_dia date)
 RETURNS text
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select 'REVIST-' || to_char(coalesce(p_dia, current_date), 'YYYY') || '-' || lpad(nextval('public.rv_codigo_seq')::text, 5, '0')
$function$;

update public.portal_agenda set codigo_rv = 'REVIST-' || substr(codigo_rv, 4) where codigo_rv like 'RV-%';
update public.rv_revisoes set codigo_rv = 'REVIST-' || substr(codigo_rv, 4) where codigo_rv like 'RV-%';
