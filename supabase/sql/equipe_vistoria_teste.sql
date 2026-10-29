-- Teste da vistoria em equipe: 3 membros simulados (JWT por set_config), tudo
-- dentro de um bloco que SEMPRE termina em exceção — nada fica gravado.
-- Resultado esperado: ERROR "EQUIPE_OK: ..." (qualquer outra mensagem = falhou).
do $teste$
declare
  ag text := 'teste-equipe-' || gen_random_uuid();
  a text := 'ana.teste@exemplo.test';
  b text := 'bruno.teste@exemplo.test';
  c text := 'carla.teste@exemplo.test';
  g text := 'gestor.teste@renovavistoria.com.br';
  vid uuid;
  sala text := gen_random_uuid()::text;
  coz text := gen_random_uuid()::text;
  dorm text := gen_random_uuid()::text;
  it_sala text := gen_random_uuid()::text;
  it_coz_b text := gen_random_uuid()::text;
  it_coz_c text := gen_random_uuid()::text;
  it_dorm text := gen_random_uuid()::text;
  r jsonb;
  est jsonb;
  snap jsonb;
  log text := '';
begin
  -- quem é quem: só muda o e-mail do JWT (app_meu_email lê auth.jwt()).
  perform set_config('request.jwt.claims', json_build_object('email', g, 'role', 'authenticated')::text, true);

  insert into public.portal_agenda (id, dia, tipo, imovel, vist_email)
  values (ag, current_date, 'ENTRADA', 'Rua do Teste da Equipe, 1', a);

  -- 1) gestor define a equipe (Ana líder + Bruno + Carla); 4º membro é recusado.
  begin
    perform public.rv_equipe_definir(ag, array[b, c, 'dani@exemplo.test']);
    raise exception 'devia recusar 4 membros';
  exception when others then
    if sqlerrm not like '%no máximo 3%' then raise; end if;
  end;
  r := public.rv_equipe_definir(ag, array[b, c]);
  vid := (r ->> 'vistoria_id')::uuid;
  if r ->> 'lider' <> a or jsonb_array_length(r -> 'membros') <> 3 then raise exception 'equipe errada: %', r; end if;
  log := log || 'definir ok; ';

  -- não-membro e não-gestor não vê nem grava.
  perform set_config('request.jwt.claims', json_build_object('email', 'intruso@exemplo.test')::text, true);
  if public.rv_pode_gravar_pasta_equipe(vid::text) then raise exception 'intruso podia gravar a pasta'; end if;
  begin
    perform public.rv_equipe_pegar(vid, sala);
    raise exception 'intruso pegou ambiente';
  exception when others then
    if sqlerrm not like 'Sem acesso%' then raise; end if;
  end;

  -- 2) Ana (líder) publica a estrutura; Bruno acrescenta um ambiente.
  perform set_config('request.jwt.claims', json_build_object('email', a)::text, true);
  if not public.rv_pode_gravar_pasta_equipe(vid::text) then raise exception 'líder sem acesso à pasta'; end if;
  est := public.rv_equipe_publicar_estrutura(vid, jsonb_build_array(
    jsonb_build_object('chave', sala, 'nome', 'Sala', 'ordem', 0),
    jsonb_build_object('chave', coz, 'nome', 'Cozinha', 'ordem', 1)));
  perform set_config('request.jwt.claims', json_build_object('email', b)::text, true);
  est := public.rv_equipe_publicar_estrutura(vid, jsonb_build_array(
    jsonb_build_object('chave', dorm, 'nome', 'Dormitório', 'ordem', 0),
    jsonb_build_object('chave', sala, 'nome', 'Sala renomeada pelo Bruno', 'ordem', 9)));
  if jsonb_array_length(est) <> 3 then raise exception 'estrutura: %', est; end if;
  if est -> 0 ->> 'nome' <> 'Sala' or est -> 2 ->> 'chave' <> dorm then raise exception 'ordem/nome mudou sem ser líder: %', est; end if;
  log := log || 'estrutura ok; ';

  -- 3) pegar: Ana pega a Sala, Bruno a Cozinha; Carla tenta a Cozinha (recusa) e pega o Dormitório.
  perform set_config('request.jwt.claims', json_build_object('email', a)::text, true);
  r := public.rv_equipe_pegar(vid, sala);
  if not (r ->> 'ok')::boolean then raise exception 'Ana não pegou a sala: %', r; end if;
  perform set_config('request.jwt.claims', json_build_object('email', b)::text, true);
  r := public.rv_equipe_pegar(vid, coz);
  if not (r ->> 'ok')::boolean then raise exception 'Bruno não pegou a cozinha: %', r; end if;
  perform set_config('request.jwt.claims', json_build_object('email', c)::text, true);
  r := public.rv_equipe_pegar(vid, coz);
  if (r ->> 'ok')::boolean or r ->> 'responsavel' <> b then raise exception 'Carla levou a cozinha do Bruno: %', r; end if;
  r := public.rv_equipe_pegar(vid, dorm);
  if not (r ->> 'ok')::boolean then raise exception 'Carla não pegou o dormitório: %', r; end if;
  -- Carla não libera o que é do Bruno; a líder pode forçar e depois devolve.
  r := public.rv_equipe_liberar(vid, coz);
  if (r ->> 'ok')::boolean then raise exception 'Carla liberou a cozinha do Bruno'; end if;
  perform set_config('request.jwt.claims', json_build_object('email', a)::text, true);
  r := public.rv_equipe_pegar(vid, coz, true);
  if not (r ->> 'ok')::boolean or r ->> 'de' <> b then raise exception 'líder não forçou: %', r; end if;
  r := public.rv_equipe_liberar(vid, coz);
  perform set_config('request.jwt.claims', json_build_object('email', b)::text, true);
  r := public.rv_equipe_pegar(vid, coz);
  if not (r ->> 'ok')::boolean then raise exception 'Bruno não pegou de volta: %', r; end if;
  -- abandono: 2 h sem sinal do Bruno → Carla pode pegar.
  update public.rv_equipe_divisao set atualizado_em = now() - interval '2 hours' where vistoria_id = vid and ambiente_chave = coz;
  perform set_config('request.jwt.claims', json_build_object('email', c)::text, true);
  r := public.rv_equipe_pegar(vid, coz);
  if not (r ->> 'ok')::boolean then raise exception 'abandono não liberou: %', r; end if;
  -- volta para o Bruno (líder força), para a junção.
  perform set_config('request.jwt.claims', json_build_object('email', a)::text, true);
  perform public.rv_equipe_liberar(vid, coz);
  perform set_config('request.jwt.claims', json_build_object('email', b)::text, true);
  perform public.rv_equipe_pegar(vid, coz);
  log := log || 'pegar/liberar/abandono ok; ';

  -- 4) partes. Bruno: cozinha (texto + foto). Carla: dormitório e TAMBÉM mexeu na cozinha offline (conflito).
  snap := jsonb_build_object('versao', 1,
    'vistoria', jsonb_build_object('id', vid, 'tipo', 'entrada', 'status', 'emAndamento', 'endereco', 'Rua do Teste da Equipe, 1'),
    'ambientes', jsonb_build_array(
      jsonb_build_object('id', sala, 'nome', 'Sala', 'ordem', 0),
      jsonb_build_object('id', coz, 'nome', 'Cozinha', 'ordem', 1)),
    'itens', jsonb_build_array(
      jsonb_build_object('id', gen_random_uuid(), 'ambiente_id', sala, 'nome', 'Piso', 'ordem', 0, 'descricao', ''),
      jsonb_build_object('id', it_coz_b, 'ambiente_id', coz, 'nome', 'Pia', 'ordem', 0, 'descricao', 'Pia de granito sem avarias')),
    'medidores', '[]'::jsonb,
    'fotos', jsonb_build_array(
      jsonb_build_object('id', gen_random_uuid(), 'item_id', it_coz_b, 'vistoria_id', vid, 'capturada_em', '2026-10-26T10:00:00Z')));
  r := public.rv_equipe_enviar_parte(vid, snap, 'hb', false);
  if r ->> 'juntada_em' is not null then raise exception 'juntou cedo demais'; end if;

  perform set_config('request.jwt.claims', json_build_object('email', c)::text, true);
  snap := jsonb_build_object('versao', 1,
    'vistoria', jsonb_build_object('id', vid, 'tipo', 'entrada', 'status', 'emAndamento'),
    'ambientes', jsonb_build_array(
      jsonb_build_object('id', coz, 'nome', 'Cozinha', 'ordem', 1),
      jsonb_build_object('id', dorm, 'nome', 'Dormitório', 'ordem', 2)),
    'itens', jsonb_build_array(
      jsonb_build_object('id', it_coz_c, 'ambiente_id', coz, 'nome', 'Pia', 'ordem', 0, 'descricao', 'Pia com mancha'),
      jsonb_build_object('id', it_dorm, 'ambiente_id', dorm, 'nome', 'Paredes', 'ordem', 0, 'descricao', 'Pintura nova')),
    'medidores', '[]'::jsonb,
    'fotos', jsonb_build_array(
      jsonb_build_object('id', gen_random_uuid(), 'item_id', it_dorm, 'vistoria_id', vid, 'capturada_em', '2026-10-26T10:05:00Z'),
      jsonb_build_object('id', gen_random_uuid(), 'item_id', it_coz_c, 'vistoria_id', vid, 'capturada_em', '2026-10-26T10:06:00Z')));
  -- parte de outra vistoria é recusada
  begin
    perform public.rv_equipe_enviar_parte(gen_random_uuid(), snap, 'x', false);
    raise exception 'aceitou parte de outra vistoria';
  exception when others then
    if sqlerrm not like 'Você não está%' then raise; end if;
  end;
  perform public.rv_equipe_enviar_parte(vid, snap, 'hc', true);  -- Carla conclui a parte dela

  -- 5) Ana (líder) envia a parte dela concluída (medidor + sala) → junta sozinho (gatilho).
  perform set_config('request.jwt.claims', json_build_object('email', a)::text, true);
  snap := jsonb_build_object('versao', 1,
    'vistoria', jsonb_build_object('id', vid, 'tipo', 'entrada', 'status', 'finalizadaAguardandoEnvio', 'endereco', 'Rua do Teste da Equipe, 1',
                                   'agenda_id', ag),
    'ambientes', jsonb_build_array(
      jsonb_build_object('id', sala, 'nome', 'Sala', 'ordem', 0),
      jsonb_build_object('id', coz, 'nome', 'Cozinha', 'ordem', 1),
      jsonb_build_object('id', dorm, 'nome', 'Dormitório', 'ordem', 2)),
    'itens', jsonb_build_array(
      jsonb_build_object('id', it_sala, 'ambiente_id', sala, 'nome', 'Piso', 'ordem', 0, 'descricao', 'Porcelanato bege'),
      jsonb_build_object('id', gen_random_uuid(), 'ambiente_id', coz, 'nome', 'Pia', 'ordem', 0, 'descricao', ''),
      jsonb_build_object('id', gen_random_uuid(), 'ambiente_id', dorm, 'nome', 'Paredes', 'ordem', 0, 'descricao', '')),
    'medidores', jsonb_build_array(jsonb_build_object('vistoria_id', vid, 'tipo', 'agua', 'numero', '123')),
    'fotos', jsonb_build_array(
      jsonb_build_object('id', gen_random_uuid(), 'item_id', it_sala, 'vistoria_id', vid, 'capturada_em', '2026-10-26T09:00:00Z'),
      jsonb_build_object('id', gen_random_uuid(), 'item_id', 'medidor:' || vid || ':agua', 'vistoria_id', vid, 'capturada_em', '2026-10-26T09:01:00Z')));
  r := public.rv_equipe_enviar_parte(vid, snap, 'ha', true);
  if r ->> 'juntada_em' is null then raise exception 'não juntou quando a líder concluiu: %', r; end if;

  -- 6) resultado da junção
  select v.snapshot into snap from public.app_vistorias v where v.id = vid;
  if snap is null then raise exception 'app_vistorias não recebeu a vistoria juntada'; end if;
  if (select vistoriador_email from public.app_vistorias where id = vid) <> a then raise exception 'dono da juntada não é a líder'; end if;
  if jsonb_array_length(snap -> 'ambientes') <> 3 then raise exception 'ambientes: %', snap -> 'ambientes'; end if;
  if snap -> 'ambientes' -> 0 ->> 'id' <> sala or snap -> 'ambientes' -> 2 ->> 'id' <> dorm then raise exception 'ordem dos ambientes'; end if;
  -- cozinha = versão do Bruno (responsável); dormitório = Carla; sala = Ana.
  if not exists (select 1 from jsonb_array_elements(snap -> 'itens') i where i ->> 'id' = it_coz_b and i ->> 'autor_email' = b) then
    raise exception 'cozinha não veio do Bruno: %', snap -> 'itens'; end if;
  if exists (select 1 from jsonb_array_elements(snap -> 'itens') i where i ->> 'id' = it_coz_c) then
    raise exception 'versão da Carla da cozinha entrou junto (devia ir para o conflito)'; end if;
  if not exists (select 1 from jsonb_array_elements(snap -> 'itens') i where i ->> 'id' = it_dorm and i ->> 'autor_email' = c) then
    raise exception 'dormitório não veio da Carla'; end if;
  if not exists (select 1 from jsonb_array_elements(snap -> 'itens') i where i ->> 'id' = it_sala and i ->> 'autor_email' = a) then
    raise exception 'sala não veio da Ana'; end if;
  -- fotos: sala(Ana) + medidor(Ana) + cozinha(Bruno) + dormitório(Carla) = 4 (a da Carla na cozinha fica no conflito)
  if jsonb_array_length(snap -> 'fotos') <> 4 then raise exception 'fotos: %', snap -> 'fotos'; end if;
  if jsonb_array_length(snap -> 'medidores') <> 1 then raise exception 'medidores da líder'; end if;

  r := (select relatorio from public.rv_equipe_vistoria where vistoria_id = vid);
  if jsonb_array_length(r -> 'conflitos') <> 1 or r -> 'conflitos' -> 0 ->> 'membro' <> c or r -> 'conflitos' -> 0 ->> 'ambiente_chave' <> coz then
    raise exception 'conflito esperado (Carla na cozinha): %', r -> 'conflitos';
  end if;
  -- revisão aberta pelo fluxo normal (status de concluída)
  if not exists (select 1 from public.rv_revisoes where vistoria_id = vid) then
    log := log || 'aviso: rv_revisoes não criada; ';
  else
    log := log || 'rv_revisoes criada; ';
  end if;
  log := log || format('junção ok (%s ambientes, %s itens, %s fotos, %s conflito); ',
                       r ->> 'ambientes', r ->> 'itens', r ->> 'fotos', jsonb_array_length(r -> 'conflitos'));

  -- 7) estado para o app (Carla vê progresso de todos) e "Juntar agora" restrito.
  perform set_config('request.jwt.claims', json_build_object('email', c)::text, true);
  r := public.rv_equipe_estado(vid);
  if jsonb_array_length(r -> 'partes') <> 3 or jsonb_array_length(r -> 'divisao') <> 3 then raise exception 'estado: %', r; end if;
  begin
    perform public.rv_juntar_vistoria(vid);
    raise exception 'Carla juntou sem ser líder';
  exception when others then
    if sqlerrm not like 'Só o líder%' then raise; end if;
  end;
  perform set_config('request.jwt.claims', json_build_object('email', g)::text, true);
  r := public.rv_juntar_vistoria(vid);
  if not (r ->> 'ok')::boolean then raise exception 'gestor não juntou: %', r; end if;
  log := log || 'estado/juntar ok';

  raise exception 'EQUIPE_OK: %', log;
end
$teste$;
