-- Parte pode pedir que o CPF saia completo no laudo (cpf_completo). Mexe só na normalização das partes.
CREATE OR REPLACE FUNCTION public.rv_partes_validas(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare
  saida jsonb := '[]'::jsonb;
  x jsonb;
  s jsonb;
  socios jsonb;
  v_papel text;
  v_tipo text;
  v_nome text;
  v_doc text;
  v_item jsonb;
  n int := 0;
  ns int;
begin
  if p is null or jsonb_typeof(p) <> 'array' then return '[]'::jsonb; end if;
  for x in select e from jsonb_array_elements(p) e loop
    exit when n >= 40;
    continue when jsonb_typeof(x) <> 'object';
    v_nome := left(regexp_replace(btrim(coalesce(x ->> 'nome', '')), '\s+', ' ', 'g'), 200);
    continue when v_nome = '';
    v_papel := lower(btrim(coalesce(x ->> 'papel', '')));
    if v_papel not in ('locador', 'locatario', 'fiador', 'caucionante', 'procurador', 'testemunha', 'administradora', 'outro') then
      v_papel := 'outro';
    end if;
    v_tipo := case when lower(coalesce(x ->> 'tipo', '')) = 'pj' then 'pj' else 'pf' end;
    v_doc := left(regexp_replace(coalesce(x ->> 'documento', ''), '\D', '', 'g'), 14);
    v_item := jsonb_build_object('papel', v_papel, 'tipo', v_tipo, 'nome', v_nome);
    if v_papel = 'outro' and nullif(btrim(coalesce(x ->> 'papel_livre', '')), '') is not null then
      v_item := v_item || jsonb_build_object('papel_livre', left(btrim(x ->> 'papel_livre'), 60));
    end if;
    if v_doc <> '' then v_item := v_item || jsonb_build_object('documento', v_doc); end if;
    -- "mostrar o CPF completo no laudo" (pedido do Tiago, 01/11/2026): só vale para CPF (11 dígitos) e só se true
    if v_tipo = 'pf' and length(v_doc) = 11 and (x -> 'cpf_completo') = 'true'::jsonb then
      v_item := v_item || jsonb_build_object('cpf_completo', true);
    end if;
    if nullif(btrim(coalesce(x ->> 'email', '')), '') is not null then
      v_item := v_item || jsonb_build_object('email', left(lower(btrim(x ->> 'email')), 200));
    end if;
    if regexp_replace(coalesce(x ->> 'whats', ''), '\D', '', 'g') <> '' then
      v_item := v_item || jsonb_build_object('whats', left(regexp_replace(x ->> 'whats', '\D', '', 'g'), 20));
    end if;
    if v_papel = 'procurador' and nullif(btrim(coalesce(x ->> 'procurador_de', '')), '') is not null then
      v_item := v_item || jsonb_build_object('procurador_de', left(btrim(x ->> 'procurador_de'), 200));
    end if;
    if v_tipo = 'pj' and jsonb_typeof(x -> 'socios') = 'array' then
      socios := '[]'::jsonb;
      ns := 0;
      for s in select e from jsonb_array_elements(x -> 'socios') e loop
        exit when ns >= 20;
        continue when jsonb_typeof(s) <> 'object' or btrim(coalesce(s ->> 'nome', '')) = '';
        socios := socios || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
          'nome', left(regexp_replace(btrim(s ->> 'nome'), '\s+', ' ', 'g'), 200),
          'documento', nullif(left(regexp_replace(coalesce(s ->> 'documento', ''), '\D', '', 'g'), 14), ''),
          'cargo', nullif(left(btrim(coalesce(s ->> 'cargo', '')), 60), ''),
          -- assina por procuração (p.p.) pela empresa (Tiago, 28/11/2026)
          'pp', case when s ->> 'pp' = 'true' then true end,
          'cpf_completo', case when (s -> 'cpf_completo') = 'true'::jsonb
                                and length(regexp_replace(coalesce(s ->> 'documento', ''), '\D', '', 'g')) = 11
                               then true end)));
        ns := ns + 1;
      end loop;
      if ns > 0 then v_item := v_item || jsonb_build_object('socios', socios); end if;
    end if;
    saida := saida || jsonb_build_array(v_item);
    n := n + 1;
  end loop;
  return saida;
end $function$;
