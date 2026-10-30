-- Validação da correção da IA no banco (pedido do Tiago, 30/10/2026). Mesmas regras de
-- backend/supabase/functions/_compartilhado/estado_item.ts (que tem os testes); aqui elas rodam em rv_ia_gravar, por onde
-- passa TODO resultado da IA por item — valem já, sem republicar a Edge Function, e protegem qualquer versão dela.
--
-- 1. rv_manter_mesmo_padrao: "batente no mesmo padrão" / "rodapé no mesmo padrão" do vistoriador NUNCA sai da correção;
--    volta com o item principal ("batente no mesmo padrão da porta", "rodapé no mesmo padrão do piso").
-- 2. rv_pendencias_estado: no texto final do item (entrada e constatação), todo bloco (separado por ";") precisa de
--    estado; o que se testa (lâmpada, tomada, interruptor, fechadura, chave, portão, torneira, descarga, chuveiro…)
--    precisa de funcionamento. O que falta vira ponto de REGRA para o revisor (a IA não inventa estado nem teste).
-- Postgres: \y = limite de palavra (o \b do JavaScript); o texto é comparado sem acento e em minúsculas.

create or replace function public.rv_pendencias_estado(p_texto text, p_contexto text default '')
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  c_estado constant text := '\y(novos?|novas?|em bom estado|bom estado|em otimo estado|em perfeito estado|seminov[oa]s?|'
    || 'com desgastes?|desgastad[oa]s?|danificad[oa]s?|velh[oa]s?|com marcas de uso|marcas de uso|manchad[oa]s?|com manchas?|'
    || 'riscad[oa]s?|com riscos?|trincad[oa]s?|com trincas?|rachad[oa]s?|com rachaduras?|quebrad[oa]s?|lascad[oa]s?|com lascas?|'
    || 'amassad[oa]s?|enferrujad[oa]s?|com ferrugem|oxidad[oa]s?|descascand[oa]|encardid[oa]s?|solt[oa]s?|soltando|faltando|'
    || 'sem (avarias|danos|defeitos)|conservad[oa]s?|com defeitos?|com furos?|furad[oa]s?|empenad[oa]s?|estufad[oa]s?|suj[oa]s?|'
    || 'com sujeira|ressecad[oa]s?|mofad[oa]s?|com mofo|com infiltracao|com umidade|com falhas?|desbotad[oa]s?|fissurad[oa]s?|'
    || 'com fissuras?|com vazamento|vazando|no mesmo padrao|do mesmo padrao|mesmo estado|funcionando|nao funciona|nao funcionam|'
    || 'nao acende|nao acendem|inoperante|sem condicoes de uso|com avarias?|avariad[oa]s?|deteriorad[oa]s?|'
    || 'com pintura (nova|velha|em bom estado)|pintura (nova|velha)|espanad[oa]s?|com cupim|cupim|correndo sem dificuldade|'
    || 'sem dificuldade|abrindo e fechando|abre e fecha|emperrad[oa]s?|travad[oa]s?)\y';
  c_funciona constant text := '\y(funcionando|funciona|funcionam|nao funciona|nao funcionam|em funcionamento|acendendo|acende|'
    || 'acendem|nao acende|nao acendem|sem teste|nao testad[oa]s?|aquecendo|gelando|com vazamento|sem vazamento|vazando|'
    || 'abrindo e fechando|abre e fecha|trancando|nao tranca|inoperante|desligad[oa]s?|sem energia|sem agua|sem gas|'
    || 'em [0-9]{3} ?v|[0-9]{3} ?v\y|correndo|sem dificuldade|espanad[oa]s?|emperrad[oa]s?|travad[oa]s?)\y';
  c_nao_comp constant text := '^(obs|observacao|nota|conforme|ver |vide |sem |nao possui|nao ha|nao tem|ambiente|area de [0-9]|medindo|medida)';
  v_limpo text := btrim(regexp_replace(coalesce(p_texto, ''), '\s+', ' ', 'g'));
  v_sem_estado text[] := '{}';
  v_sem_func text[] := '{}';
  b record;
  s text;
  s2 text;
  t text;
  ts text;
  fim integer;
  i integer;
  corte text;
  nomes text[];
begin
  if v_limpo = '' then return jsonb_build_object('semEstado', '[]'::jsonb, 'semFuncionamento', '[]'::jsonb); end if;
  if public.app_sem_acento(coalesce(p_contexto, '')) ~ '\ychaves?\y' then
    s := public.app_sem_acento(v_limpo);
    if s !~ c_estado then v_sem_estado := array['chaves']; end if;
    if s !~ c_funciona then v_sem_func := array['chaves']; end if;
    return jsonb_build_object('semEstado', to_jsonb(v_sem_estado), 'semFuncionamento', to_jsonb(v_sem_func));
  end if;
  for b in select btrim(x) as bloco, o from regexp_split_to_table(v_limpo, ';|\.\s+(?=[A-ZÁÉÍÓÚÂÊÔÃÕÇ])') with ordinality r(x, o)
            where length(btrim(x)) > 1 order by o loop
    s := public.app_sem_acento(b.bloco);
    continue when s ~ c_nao_comp;
    if s !~ c_estado then
      -- nome curto do bloco: sem número/artigo do começo, cortado no primeiro qualificador
      t := regexp_replace(btrim(b.bloco), '^[,.\s]+|[,.\s]+$', '', 'g');
      t := regexp_replace(t, '^(um|uma|uns|umas|o|a|os|as|dois|duas|tr[eê]s|quatro|cinco|seis|sete|oito|nove|dez|[0-9]+)\s+', '', 'i');
      ts := public.app_sem_acento(t);
      fim := length(t);
      foreach corte in array array[' na cor', ' com ', ' em ', ' sem ', ',', ' complet', ' posicionad', ' no mesmo'] loop
        i := strpos(ts, corte) - 1;
        if i > 2 and i < fim then fim := i; end if;
      end loop;
      t := left(btrim(left(t, fim)), 48);
      if t <> '' and not t = any(v_sem_estado) then v_sem_estado := v_sem_estado || t; end if;
    end if;
    if s !~ c_funciona then
      s2 := regexp_replace(s, '\ysem (a |as )?lampadas?\y', ' ', 'g'); -- "sem lâmpada" não é lâmpada a testar
      select coalesce(array_agg(x.nome order by x.ord), '{}') into nomes from (values
        (1, '\ylampadas?\y', 'lâmpada', false), (2, '\y(plafon|plafons|plafonier|plafoniers)\y', 'plafon', true),
        (3, '\yluminarias?\y', 'luminária', true), (4, '\yarandelas?\y', 'arandela', true), (5, '\yspots?\y', 'spot', true),
        (6, '\ylustres?\y', 'lustre', true), (7, '\yrefletor(es)?\y', 'refletor', true), (8, '\ypendentes?\y', 'pendente', true),
        (9, '\ytomadas?\y', 'tomada', false), (10, '\yinterruptor(es)?\y', 'interruptor', false),
        (11, '\yfechaduras?\y', 'fechadura', false), (12, '\ychaves?\y(?! (de fenda|geral|disjuntora))', 'chave', false),
        (13, '\ycadeados?\y', 'cadeado', false), (14, '\yportao\y|\yportoes\y', 'portão', false), (15, '\ymotor(es)?\y', 'motor', false),
        (16, '\ycontroles?\y', 'controle', false), (17, '\ytorneiras?\y', 'torneira', false), (18, '\yregistros?\y', 'registro', false),
        (19, '\ydescargas?\y|\ycaixa acoplada\y|\yvalvula de descarga\y', 'descarga', false), (20, '\ychuveiros?\y', 'chuveiro', false),
        (21, '\yduchas?\y', 'ducha', false), (22, '\yaquecedor(es)?\y', 'aquecedor', false),
        (23, '\yar[- ]?condicionados?\y', 'ar-condicionado', false), (24, '\ycampainhas?\y', 'campainha', false),
        (25, '\yinterfones?\y|\yporteiro eletronico\y', 'interfone', false), (26, '\yventiladores?\y', 'ventilador', false),
        (27, '\yexaustor(es)?\y|\ycoifas?\y|\ydepurador(es)?\y', 'exaustor', false),
        (28, '\yfogao\y|\yfogoes\y|\ycooktops?\y|\yfornos?\y', 'fogão', false),
        (29, '\ygeladeiras?\y|\yrefrigerador(es)?\y|\yfreezers?\y', 'geladeira', false),
        (30, '\ymaquinas? de lavar\y|\ylava[- ]?loucas\y|\ymicro[- ]?ondas\y', 'eletrodoméstico', false),
        (31, '\ybombas?\y', 'bomba', false), (32, '\ysifao\y|\ysifoes\y', 'sifão', false), (33, '\ysensor(es)?\y', 'sensor', false)
      ) x(ord, re, nome, luminaria)
       where s2 ~ x.re and not (x.luminaria and s ~ '\ysem (a |as )?lampadas?\y');
      foreach t in array nomes loop
        if not t = any(v_sem_func) then v_sem_func := v_sem_func || t; end if;
      end loop;
    end if;
  end loop;
  return jsonb_build_object('semEstado', to_jsonb(v_sem_estado), 'semFuncionamento', to_jsonb(v_sem_func));
end $$;

-- "a, b e c"
create or replace function public.rv_lista_e(p text[])
returns text language sql immutable set search_path = '' as $$
  select case when coalesce(array_length(p, 1), 0) <= 1 then coalesce(p[1], '')
              else array_to_string(p[1:array_length(p, 1) - 1], ', ') || ' e ' || p[array_length(p, 1)] end
$$;

-- Pontos de regra a partir das pendências: [{tipo, descricao, componentes}]
create or replace function public.rv_achados_pendencias(p jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(x.a), '[]'::jsonb) from (
    select jsonb_build_object('tipo', 'faltou_descrever', 'componentes', p -> 'semFuncionamento',
             'descricao', 'Falta dizer se funciona: ' || public.rv_lista_e(array(select jsonb_array_elements_text(p -> 'semFuncionamento')))
                          || ' (funcionando, não funciona ou sem teste, com o motivo).') as a
     where jsonb_array_length(coalesce(p -> 'semFuncionamento', '[]'::jsonb)) > 0
    union all
    select jsonb_build_object('tipo', 'estado', 'componentes', p -> 'semEstado',
             'descricao', 'Falta o estado de: ' || public.rv_lista_e(array(select '"' || e || '"' from jsonb_array_elements_text(p -> 'semEstado') e))
                          || ' (em bom estado, novo, com desgastes, danificado…).')
     where jsonb_array_length(coalesce(p -> 'semEstado', '[]'::jsonb)) > 0) x
$$;

create or replace function public.rv_manter_mesmo_padrao(p_original text, p_corrigido text, p_item text)
returns text language plpgsql immutable set search_path = '' as $$
declare
  n text := btrim(public.app_sem_acento(coalesce(p_item, '')));
  compl text;
  t text := p_corrigido;
  m text[];
  achou text[];
  sujeito text;
  frase text;
  re_trecho text;
begin
  if coalesce(p_original, '') = '' or coalesce(p_corrigido, '') = '' or p_original !~* 'mesmo padr[aã]o' then return p_corrigido; end if;
  -- pontuação que sobrou de um trecho apagado ("com chave, ." / "chave, ;")
  t := regexp_replace(regexp_replace(t, '\s*[,;]\s*\.\s*$', '.'), '[,;]\s*(?=[,;])', '', 'g');
  compl := case when n ~ '^portao' then 'do portão' when n ~ '^port' then 'da porta' when n ~ '^piso' then 'do piso'
                when n ~ '^janel' then 'da janela' when n ~ '^parede' then 'da parede' when n ~ '^(teto|forro)' then 'do teto'
                when n ~ '^armari' then 'do armário' when n ~ '^bancad' then 'da bancada' when n ~ '^box' then 'do box'
                when n ~ '^escad' then 'da escada' else '' end;
  for m in select regexp_matches(p_original, '(?<![a-zà-ú])([a-zà-ú]+)\s+(?:no|do)\s+mesmo\s+padr[aã]o(\s+d[oa]s?\s+[a-zà-ú]+)?', 'gi') loop
    sujeito := m[1];
    frase := sujeito || ' no mesmo padrão' || coalesce(m[2], case when compl <> '' then ' ' || compl else '' end);
    achou := regexp_match(t, '(?<![a-zà-ú])' || sujeito || '\s+(?:no|do)\s+mesmo\s+padr[aã]o(\s+d[oa]s?\s+[a-zà-ú]+)?', 'i');
    if achou is not null then
      -- ficou: só acrescenta o item principal se faltar
      if achou[1] is null and compl <> '' then
        t := regexp_replace(t, '((?<![a-zà-ú])' || sujeito || '\s+(?:no|do)\s+mesmo\s+padr[aã]o)', '\1 ' || compl, 'i');
      end if;
      continue;
    end if;
    -- saiu ou foi trocado: o trecho do sujeito ("batente", "com rodapé de porcelanato…") vira a frase
    re_trecho := '(^|[;,]\s*)(?:com\s+)?' || sujeito || '(?![a-zà-ú])[^;]*?(?=\s*[;.]?\s*$|\s*;)';
    if t ~* re_trecho then
      t := regexp_replace(t, re_trecho, '\1' || frase, 'i');
    else
      t := regexp_replace(t, '\s*\.?\s*$', '; ' || frase || '.');
    end if;
  end loop;
  t := btrim(t);
  if t !~ '[.!?]$' then t := t || '.'; end if;
  return t;
end $$;

-- Liga as duas regras em rv_ia_gravar (patch por trecho, como em ia_intervencao.sql): o "no mesmo padrão" volta antes de
-- gravar a correção; a validação roda no texto final do item (entrada/constatação) e grava pontos de REGRA (média).
do $$
declare d text := pg_get_functiondef('public.rv_ia_gravar(uuid,jsonb)'::regprocedure);
begin
  if d like '%rv_manter_mesmo_padrao%' then return; end if;
  d := replace(d, E'  v_fato boolean := false;\nbegin', E'  v_fato boolean := false;\n  v_tipo_vist text;\nbegin');
  d := replace(d, E'      v_texto := btrim(v_texto);\n    end if;',
    E'      v_texto := btrim(v_texto);\n'
    || E'      -- "no mesmo padrão" do vistoriador nunca sai: volta com o item principal (ia_validar_estado.sql)\n'
    || E'      v_texto := public.rv_manter_mesmo_padrao(v_original, v_texto, p_resultado ->> ''item'');\n'
    || E'    end if;');
  d := replace(d, E'  update public.rv_ia_execucoes x\n     set concluido_em = now(), avisos = p_resultado -> ''avisos'',',
    E'  -- Validação do texto final (entrada/constatação): estado em tudo, funcionamento no que se testa (ia_validar_estado.sql)\n'
    || E'  if v_escopo = ''item'' and coalesce(btrim(v_original), '''') <> '''' then\n'
    || E'    select public.app_sem_acento(coalesce(v.tipo, '''')) into v_tipo_vist from public.app_vistorias v where v.id = e.vistoria_id;\n'
    || E'    if coalesce(v_tipo_vist, '''') !~ ''^(saida|revist)'' then\n'
    || E'      for a in select * from jsonb_array_elements(public.rv_achados_pendencias(public.rv_pendencias_estado(\n'
    || E'                 coalesce(nullif(v_texto, ''''), btrim(v_original)),\n'
    || E'                 coalesce(p_resultado ->> ''ambiente'', '''') || '' › '' || coalesce(p_resultado ->> ''item'', '''')))) loop\n'
    || E'        if exists (select 1 from public.rv_ia_achados x\n'
    || E'                    where x.vistoria_id = e.vistoria_id and x.substituido_em is null and x.situacao in (''resolvido'', ''ignorado'')\n'
    || E'                      and x.item_id is not distinct from e.item_id and x.tipo = a ->> ''tipo'' and x.descricao = a ->> ''descricao'') then\n'
    || E'          continue;\n'
    || E'        end if;\n'
    || E'        insert into public.rv_ia_achados (vistoria_id, execucao_id, escopo, ambiente_id, item_id, origem, tipo,\n'
    || E'                                          gravidade, descricao, evidencia)\n'
    || E'        values (e.vistoria_id, e.id, ''item'', p_resultado ->> ''ambiente_id'', e.item_id, ''regra'', a ->> ''tipo'', ''media'',\n'
    || E'                left(a ->> ''descricao'', 2000), jsonb_build_object(''componentes'', a -> ''componentes'', ''validacao'', ''estado''));\n'
    || E'        v_ach := v_ach + 1;\n'
    || E'      end loop;\n'
    || E'    end if;\n'
    || E'  end if;\n\n'
    || E'  update public.rv_ia_execucoes x\n     set concluido_em = now(), avisos = p_resultado -> ''avisos'',');
  if d not like '%rv_manter_mesmo_padrao%' or d not like '%rv_achados_pendencias%' or d not like '%v_tipo_vist text;%' then
    raise exception 'rv_ia_gravar: trecho não encontrado';
  end if;
  execute d;
end $$;
