-- Reenvio forçado de uma vistoria que AINDA NÃO CHEGOU ao servidor (Tiago, 11/12/2026).
-- Caso real: o vistoriador enviou as fotos, mas os dados da vistoria não chegaram (sem linha em app_vistorias).
-- O "Reenviar agora" não funcionava aqui: o painel recusava ("Vistoria não encontrada") e o celular só recebia
-- pedidos de vistorias que o servidor já conhece. O app NÃO muda: ele já procura a vistoria no próprio celular
-- (lib/dados/reenvio_painel.dart), recoloca na fila os dados e as fotos que o servidor não tem e envia.
-- Só acrescenta: 1 coluna, 1 função nova e uma condição a mais (OR) em 2 funções do app. Pode rodar mais de uma vez.

-- 1) De quem é a vistoria, quando o servidor ainda não sabe (e-mail do vistoriador).
alter table public.rv_reenvio_pedidos add column if not exists vistoria_email text;

-- 2) Painel: pedir o reenvio de uma vistoria que não chegou. Exige prova de que ela é daquele e-mail
--    (fotos ou posição já recebidas com esse id), para o pedido não ir para a pessoa errada.
create or replace function public.rv_painel_reenvio_pedir_nao_chegou(p_vistoria uuid, p_email text, p_forcar boolean default true)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_email text := lower(trim(coalesce(p_email, ''))); v_id uuid; v_ag text;
begin
  perform public.rv_exigir_gestor();
  if v_email = '' then raise exception 'Informe o e-mail do vistoriador.' using errcode = '22023'; end if;
  if exists (select 1 from public.app_vistorias where id = p_vistoria) then
    raise exception 'Esta vistoria já chegou ao servidor: use o Reenviar agora normal.' using errcode = '22023';
  end if;
  if not (exists (select 1 from public.app_fotos f where f.vistoria_id = p_vistoria and lower(f.vistoriador_email) = v_email)
       or exists (select 1 from public.rv_posicoes x where x.vistoria_id = p_vistoria and lower(x.email) = v_email)) then
    raise exception 'Nenhuma foto nem posição desta vistoria veio desse e-mail.' using errcode = 'P0002';
  end if;
  select x.agenda_id into v_ag from public.rv_posicoes x where x.vistoria_id = p_vistoria and x.agenda_id is not null order by x.em desc limit 1;
  update public.rv_reenvio_pedidos set cancelado_em = now() where vistoria_id = p_vistoria and feito_em is null and cancelado_em is null;
  insert into public.rv_reenvio_pedidos (vistoria_id, pedido_por, forcar, vistoria_email)
    values (p_vistoria, public.app_meu_email(), coalesce(p_forcar, true), v_email) returning id into v_id;
  if v_ag is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
      values (v_ag, 'reenvio', 'Pedido ao celular para enviar a vistoria que ainda não chegou', public.app_meu_email());
  end if;
  perform public.rv_master_registrar('reenvio_pedido', p_vistoria, jsonb_build_object('nao_chegou', true, 'email', v_email));
  return (select to_jsonb(p) from public.rv_reenvio_pedidos p where p.id = v_id);
end $function$;

-- 3) App: o celular recebe também os pedidos de vistoria que o servidor ainda não tem (pelo e-mail do pedido).
create or replace function public.rv_app_reenvios()
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_eu text := lower(coalesce(public.app_meu_email(), ''));
begin
  if v_eu = '' then return '[]'::jsonb; end if;
  update public.rv_reenvio_pedidos p set visto_em = coalesce(p.visto_em, now())
   where p.feito_em is null and p.cancelado_em is null and p.pedido_em > now() - interval '30 days'
     and (exists (select 1 from public.app_vistorias v where v.id = p.vistoria_id and lower(v.vistoriador_email) = v_eu)
       or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = p.vistoria_id and lower(x.membro_email) = v_eu)
       or lower(coalesce(p.vistoria_email, '')) = v_eu);
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'vistoria_id', p.vistoria_id, 'pedido_em', p.pedido_em,
      'forcar', p.forcar, 'remover', p.remover,
      'fotos', (select coalesce(jsonb_agg(f.id), '[]'::jsonb) from public.app_fotos f where f.vistoria_id = p.vistoria_id)))
    from public.rv_reenvio_pedidos p
    where p.feito_em is null and p.cancelado_em is null and p.pedido_em > now() - interval '30 days'
      and (exists (select 1 from public.app_vistorias v where v.id = p.vistoria_id and lower(v.vistoriador_email) = v_eu)
        or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = p.vistoria_id and lower(x.membro_email) = v_eu)
        or lower(coalesce(p.vistoria_email, '')) = v_eu)), '[]'::jsonb);
end $function$;

-- 4) App: ao terminar, o celular avisa. Aceita o dono do pedido (quando os dados acabaram de chegar, a vistoria
--    já existe e o teste antigo passa; o e-mail do pedido cobre o caso de o aviso vir antes).
create or replace function public.rv_app_reenvio_feito(p_pedido uuid, p_resultado jsonb default null)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_eu text := lower(coalesce(public.app_meu_email(), '')); v_vist uuid; v_pem text; v_ag text;
begin
  select p.vistoria_id, lower(coalesce(p.vistoria_email, '')) into v_vist, v_pem from public.rv_reenvio_pedidos p where p.id = p_pedido;
  if not found then raise exception 'Pedido não encontrado.' using errcode = 'P0002'; end if;
  if not (exists (select 1 from public.app_vistorias v where v.id = v_vist and lower(v.vistoriador_email) = v_eu)
       or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = v_vist and lower(x.membro_email) = v_eu)
       or (v_pem <> '' and v_pem = v_eu)) then
    raise exception 'Sem acesso a esta vistoria.' using errcode = '42501';
  end if;
  update public.rv_reenvio_pedidos set feito_em = now(), feito_por = v_eu, resultado = p_resultado
   where id = p_pedido and feito_em is null;
  select agenda_id into v_ag from public.app_vistorias where id = v_vist;
  if v_ag is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
      values (v_ag, 'reenvio', 'O celular reenviou a vistoria' || coalesce(' · ' || nullif(p_resultado->>'fotos_reenviadas', '0') || ' foto(s) que faltavam', ''), v_eu);
  end if;
end $function$;

-- 5) Acessos (mesmo padrão das outras funções de reenvio).
revoke execute on function public.rv_painel_reenvio_pedir_nao_chegou(uuid, text, boolean) from public, anon;
grant execute on function public.rv_painel_reenvio_pedir_nao_chegou(uuid, text, boolean) to authenticated;
revoke execute on function public.rv_app_reenvios() from public, anon;
grant execute on function public.rv_app_reenvios() to authenticated;
revoke execute on function public.rv_app_reenvio_feito(uuid, jsonb) from public, anon;
grant execute on function public.rv_app_reenvio_feito(uuid, jsonb) to authenticated;
