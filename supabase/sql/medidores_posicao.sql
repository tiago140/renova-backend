-- Medidores no começo ou no fim do laudo, por imobiliária (pedido do Tiago, 31/10/2026: "a imob escolher em cima ou
-- embaixo"). Fica na Personalização do laudo: medidores_posicao = 'inicio' (antes dos ambientes) | 'fim' (padrão,
-- como era). Vale para o PDF de entrada/saída e para o laudo na web. Aditivo: uma coluna com padrão 'fim' e o campo
-- novo em rv_personalizacao (leitura), rv_personalizacao_padrao e rv_salvar_personalizacao. As três funções são
-- reescritas a partir da definição que está no banco (pg_get_functiondef), trocando só os trechos do campo novo; se
-- um trecho não for achado exatamente uma vez, a migração para sem alterar nada.
alter table public.rv_personalizacao
  add column if not exists medidores_posicao text not null default 'fim'
  check (medidores_posicao in ('inicio', 'fim'));

create or replace function pg_temp.trocar_unico(p_def text, p_de text, p_para text)
returns text language plpgsql as $$
begin
  if (length(p_def) - length(replace(p_def, p_de, ''))) / length(p_de) <> 1 then
    raise exception 'Trecho não encontrado exatamente uma vez: %', p_de;
  end if;
  return replace(p_def, p_de, p_para);
end $$;

do $$
declare d text;
begin
  d := pg_get_functiondef('public.rv_personalizacao(text)'::regprocedure);
  d := pg_temp.trocar_unico(d, E'    ''mostrar_sugestao_reparos'', coalesce(r.mostrar_sugestao_reparos, true),\n',
       E'    ''mostrar_sugestao_reparos'', coalesce(r.mostrar_sugestao_reparos, true),\n    ''medidores_posicao'', coalesce(r.medidores_posicao, ''fim''),\n');
  execute d;

  d := pg_get_functiondef('public.rv_personalizacao_padrao()'::regprocedure);
  d := pg_temp.trocar_unico(d, E'    ''mostrar_sugestao_reparos'', true,\n',
       E'    ''mostrar_sugestao_reparos'', true,\n    ''medidores_posicao'', ''fim'',\n');
  execute d;

  d := pg_get_functiondef('public.rv_salvar_personalizacao(text, jsonb)'::regprocedure);
  d := pg_temp.trocar_unico(d, E'  if v_logo is not null and (v_logo not like',
       E'  if p_dados ? ''medidores_posicao'' and jsonb_typeof(p_dados -> ''medidores_posicao'') <> ''null''\n'
       || E'     and (p_dados ->> ''medidores_posicao'') not in (''inicio'', ''fim'') then\n'
       || E'    v_err := v_err || ''Medidores: escolha no início ou no fim do laudo.''::text;\n  end if;\n'
       || E'  if v_logo is not null and (v_logo not like');
  d := pg_temp.trocar_unico(d, 'rodape, atualizado_em, atualizado_por)', 'medidores_posicao, rodape, atualizado_em, atualizado_por)');
  d := pg_temp.trocar_unico(d, E'nullif(btrim(coalesce(p_dados ->> ''rodape'', '''')), ''''), now(), v_por)',
       E'coalesce(nullif(p_dados ->> ''medidores_posicao'', ''''), ''fim''),\n          nullif(btrim(coalesce(p_dados ->> ''rodape'', '''')), ''''), now(), v_por)');
  d := pg_temp.trocar_unico(d, 'rodape = excluded.rodape,', 'medidores_posicao = excluded.medidores_posicao, rodape = excluded.rodape,');
  execute d;
end $$;
