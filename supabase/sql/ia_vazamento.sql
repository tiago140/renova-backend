-- Sifão e encanamento (pedido do Tiago, 30/10/2026): o texto do item precisa dizer se vaza ("sem vazamento",
-- "com vazamento em…" ou "sem teste" + motivo). Mesma regra de _compartilhado/estado_item.ts (semVazamento, com testes);
-- o sifão sai da lista de "funciona" (o que se cobra dele é o vazamento). rv_ia_gravar já usa estas duas funções.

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
  c_vaza constant text := '\y(sem vazamentos?|com vazamentos?|vazamentos?|vazando|vaza|vazam|gotejando|goteja|gotejamento|'
    || 'pingando|sem teste|nao testad[oa]s?)\y';
  c_nao_comp constant text := '^(obs|observacao|nota|conforme|ver |vide |sem |nao possui|nao ha|nao tem|ambiente|area de [0-9]|medindo|medida)';
  v_limpo text := btrim(regexp_replace(coalesce(p_texto, ''), '\s+', ' ', 'g'));
  v_sem_estado text[] := '{}';
  v_sem_func text[] := '{}';
  v_sem_vaza text[] := '{}';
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
  if v_limpo = '' then return jsonb_build_object('semEstado', '[]'::jsonb, 'semFuncionamento', '[]'::jsonb, 'semVazamento', '[]'::jsonb); end if;
  if public.app_sem_acento(coalesce(p_contexto, '')) ~ '\ychaves?\y' then
    s := public.app_sem_acento(v_limpo);
    if s !~ c_estado then v_sem_estado := array['chaves']; end if;
    if s !~ c_funciona then v_sem_func := array['chaves']; end if;
    return jsonb_build_object('semEstado', to_jsonb(v_sem_estado), 'semFuncionamento', to_jsonb(v_sem_func), 'semVazamento', '[]'::jsonb);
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
        (31, '\ybombas?\y', 'bomba', false), (33, '\ysensor(es)?\y', 'sensor', false)
      ) x(ord, re, nome, luminaria)
       where s2 ~ x.re and not (x.luminaria and s ~ '\ysem (a |as )?lampadas?\y');
      foreach t in array nomes loop
        if not t = any(v_sem_func) then v_sem_func := v_sem_func || t; end if;
      end loop;
    end if;
  end loop;
  -- sifão e encanamento: o item inteiro precisa dizer se vaza
  s := public.app_sem_acento(v_limpo);
  if s !~ c_vaza then
    select coalesce(array_agg(x.nome order by x.ord), '{}') into v_sem_vaza from (values
      (1, '\ysifao\y|\ysifoes\y', 'sifão'), (2, '\yflexive(l|is)\y', 'flexível'), (3, '\yengates?\y', 'engate'),
      (4, '\ycanos?\y|\yencanamentos?\y|\ytubulac(ao|oes)\y|\ytubos? de (pvc|cobre|agua|esgoto)\y', 'encanamento')
    ) x(ord, re, nome) where s ~ x.re;
  end if;
  return jsonb_build_object('semEstado', to_jsonb(v_sem_estado), 'semFuncionamento', to_jsonb(v_sem_func), 'semVazamento', to_jsonb(v_sem_vaza));
end $$;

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
     where jsonb_array_length(coalesce(p -> 'semEstado', '[]'::jsonb)) > 0
    union all
    select jsonb_build_object('tipo', 'faltou_descrever', 'componentes', p -> 'semVazamento',
             'descricao', 'Falta dizer se vaza: ' || public.rv_lista_e(array(select jsonb_array_elements_text(p -> 'semVazamento')))
                          || ' (sem vazamento, com vazamento ou sem teste, com o motivo).')
     where jsonb_array_length(coalesce(p -> 'semVazamento', '[]'::jsonb)) > 0) x
$$;
