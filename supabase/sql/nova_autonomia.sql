-- Autonomia da NOVA (Tiago, 21/11/2026): "se for uma coisa que ela tem certeza, ela corrige e já altera".
-- rv_ajustes.nova_autonomia:
--   escrita   (true)       aceita sozinha as correções de escrita/padrão (99,9% eram aceitas pela equipe)
--   fato      (true)       aceita sozinha os defeitos que ela escreveu a partir das fotos (94% eram aceitos)
--   fotos     (true)       o que a análise das fotos viu com certeza e o texto não cita vira texto no laudo (painel-ia)
--   escopo    ("entrada")  onde fato e fotos valem: "entrada" (entrada e constatação) ou "todas" (também saída/revistoria)
--   conf_min  (0.9)        confiança mínima da foto para escrever no laudo
-- O que ela aceitou sozinha fica no histórico como "Aceita pela NOVA (com certeza)" e dá para desfazer como antes.
-- Liberar continua com a equipe (ou com a liberação automática por imobiliária, que é outro ajuste).

insert into public.rv_ajustes (chave, valor)
values ('nova_autonomia', '{"escrita": true, "fato": true, "fotos": true, "escopo": "entrada", "conf_min": 0.9}'::jsonb)
on conflict (chave) do nothing;

create or replace function public.rv_nova_autonomia_ler()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(public.rv_ajuste_json('nova_autonomia', '{}'::jsonb), '{}'::jsonb)
         || jsonb_build_object('pode_mudar', coalesce(public.rv_eh_master(), false))
$$;
revoke all on function public.rv_nova_autonomia_ler() from public, anon;
grant execute on function public.rv_nova_autonomia_ler() to authenticated, service_role;

create or replace function public.rv_nova_autonomia_salvar(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  if not coalesce(public.rv_eh_master(), false) then
    raise exception 'Só o master muda a autonomia da NOVA.' using errcode = '42501';
  end if;
  v := jsonb_build_object(
    'escrita', coalesce((p ->> 'escrita')::boolean, true),
    'fato', coalesce((p ->> 'fato')::boolean, true),
    'fotos', coalesce((p ->> 'fotos')::boolean, true),
    'escopo', case when p ->> 'escopo' = 'todas' then 'todas' else 'entrada' end,
    'conf_min', least(0.99, greatest(0.7, coalesce((p ->> 'conf_min')::numeric, 0.9))));
  insert into public.rv_ajustes (chave, valor) values ('nova_autonomia', v)
  on conflict (chave) do update set valor = excluded.valor;
  return v;
end $$;
revoke all on function public.rv_nova_autonomia_salvar(jsonb) from public, anon;
grant execute on function public.rv_nova_autonomia_salvar(jsonb) to authenticated;

-- Aplica a autonomia numa correção recém-gravada pela NOVA (chamada por rv_ia_gravar).
create or replace function public.rv_nova_autonomia_aplicar(p_correcao uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  cfg jsonb := public.rv_ajuste_json('nova_autonomia', '{}'::jsonb);
  c public.rv_correcoes;
  v_tipo text;
  v_entrada boolean;
begin
  if p_correcao is null then return false; end if;
  select x.* into c from public.rv_correcoes x where x.id = p_correcao;
  if not found or c.origem <> 'ia' or c.situacao <> 'aplicada' then return false; end if;
  select public.app_sem_acento(lower(coalesce(v.tipo, ''))) into v_tipo from public.app_vistorias v where v.id = c.vistoria_id;
  v_entrada := coalesce(v_tipo, '') !~ '^(saida|revist)';
  if (c.tipo = 'escrita' and coalesce((cfg ->> 'escrita')::boolean, false))
     or (c.tipo = 'fato' and coalesce((cfg ->> 'fato')::boolean, false)
         and (v_entrada or cfg ->> 'escopo' = 'todas')) then
    update public.rv_correcoes set situacao = 'aceita', decidido_por = 'NOVA', decidido_em = now() where id = c.id;
    return true;
  end if;
  return false;
end $$;
revoke all on function public.rv_nova_autonomia_aplicar(uuid) from public, anon, authenticated;

-- rv_ia_gravar: depois de gravar a correção do item, aplica a autonomia (antes de tentar liberar).
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_ia_gravar';
  if position('rv_nova_autonomia_aplicar' in d) = 0 then
    if position('  v_lib := public.rv_ia_tentar_liberar(e.vistoria_id);' in d) = 0 then
      raise exception 'rv_ia_gravar: âncora não encontrada';
    end if;
    execute replace(d, '  v_lib := public.rv_ia_tentar_liberar(e.vistoria_id);',
      '  perform public.rv_nova_autonomia_aplicar(v_corr); -- nova_autonomia.sql' || chr(10) ||
      '  v_lib := public.rv_ia_tentar_liberar(e.vistoria_id);');
  end if;
end $$;

-- Histórico da Correção: o que a NOVA aceitou sozinha aparece como tal.
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_correcao_historico';
  if position('Aceita pela NOVA' in d) = 0 then
    if position('case when c.situacao = ''desfeita'' then ''Desfez correções da NOVA'' else ''Aceitou correções da NOVA'' end' in d) = 0 then
      raise exception 'rv_correcao_historico: âncora não encontrada';
    end if;
    execute replace(d, 'case when c.situacao = ''desfeita'' then ''Desfez correções da NOVA'' else ''Aceitou correções da NOVA'' end',
      'case when c.situacao = ''desfeita'' then ''Desfez correções da NOVA'' when c.decidido_por = ''NOVA'' then ''Aceita pela NOVA (com certeza)'' else ''Aceitou correções da NOVA'' end');
  end if;
end $$;
