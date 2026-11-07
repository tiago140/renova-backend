-- Rescisão automática: avisos por WhatsApp (Meta) ao locador e ao locatário, e pré-orçamento pela Fixin.
-- Tiago 07/11/2026. Pode rodar mais de uma vez. Rodar DEPOIS de orcamento_devolucao.sql.
--
-- 1) WhatsApp: a função "whatsapp" (Meta Cloud API) já envia a fila portal_whats a cada minuto. Aqui entram os avisos
--    da rescisão, cada um com o botão que abre o link pessoal da parte (o token vai no botão, nunca no texto).
--    Liga/desliga em Configurações › WhatsApp › "Para locador e locatário (rescisão)" (portal_avisos_cfg.whats_resc).
--    Nenhum dado pessoal vai no texto: só o número da rescisão, o nome da imobiliária, a etapa e o prazo.
--    Avisos: link de acompanhamento (uma vez por número), etapa concluída, laudo de saída liberado, mensagem nova da
--    imobiliária ou da Renova, prazo final chegando (7, 3 e 1 dia) e pré-orçamento pronto (só o locatário).
-- 2) Fixin: o pedido de orçamento do locatário vai direto para o App Fixin (função devolucao). Quando o orçamento fica
--    pronto lá, a cada 10 minutos ele volta, vira o pré-orçamento e aparece no link do locatário.

-- ------------------------------------------------------------------ colunas novas
alter table public.portal_whats add column if not exists botao text;            -- sufixo do botão de link (token da parte)
alter table public.portal_avisos_cfg add column if not exists whats_resc boolean not null default false;
alter table public.rv_orcamento_pedidos add column if not exists fixin jsonb;    -- {id, numero, status, status_txt, total, pdf_url…}
alter table public.rv_pre_orcamentos add column if not exists fixin jsonb;

-- ------------------------------------------------------------------ segredo do cron (devolucao › fixin_sincronizar)
do $$ begin
  if not exists (select 1 from vault.secrets where name = 'devolucao_cron') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'devolucao_cron', 'cron → função devolucao (Fixin)');
  end if;
end $$;

-- A função devolucao confere o segredo do cron aqui (só o servidor chama; ninguém lê o valor).
create or replace function public.rv_cron_confere(p_nome text, p_valor text)
 returns boolean language sql stable security definer set search_path to '' as $function$
  select coalesce(p_valor <> '' and p_valor = (select decrypted_secret from vault.decrypted_secrets where name = p_nome limit 1), false)
$function$;
revoke execute on function public.rv_cron_confere(text, text) from public, anon, authenticated;
grant execute on function public.rv_cron_confere(text, text) to service_role;

-- ------------------------------------------------------------------ fila de WhatsApp da rescisão
-- Põe na fila o aviso para as partes de um papel (locatário ou locador): o principal (contato no cofre, com registro
-- de acesso) e as partes extras do mesmo papel. Repetido em menos de p_horas para o mesmo número: não manda de novo.
create or replace function public.rv_resc_whats(p_rid uuid, p_papel text, p_modelo text, p_params jsonb,
                                                p_resumo text, p_horas int default 6)
 returns int language plpgsql security definer set search_path to 'public', 'extensions' as $function$
declare
  c record; r record; d jsonb; tels text[] := '{}'; t text; n int := 0; tok text; v_origem text;
begin
  select whats_ativo, whats_resc into c from public.portal_avisos_cfg where id = 1;
  if not coalesce(c.whats_ativo, false) or not coalesce(c.whats_resc, false) then return 0; end if;
  select id, numero, tok_inq, tok_loc, partes_extra, status into r from public.portal_rescisoes where id = p_rid;
  if not found then return 0; end if;
  tok := case when p_papel = 'locador' then r.tok_loc else r.tok_inq end;
  d := public.portal_pii_servico(p_rid, 'aviso por WhatsApp (' || p_modelo || ') ao ' || case when p_papel = 'locador' then 'proprietário' else 'locatário' end);
  tels := array_append(tels, d ->> case when p_papel = 'locador' then 'loc_whats' else 'inq_whats' end);
  tels := tels || coalesce((select array_agg(e ->> 'whats') from jsonb_array_elements(coalesce(r.partes_extra, '[]'::jsonb)) e
                            where ((e ->> 'papel') = 'locador') = (p_papel = 'locador')), '{}');
  v_origem := 'resc:' || p_rid || ':' || p_modelo;
  foreach t in array tels loop
    t := regexp_replace(coalesce(t, ''), '\D', '', 'g');
    t := regexp_replace(t, '^0+', '');
    if t ~ '^\d{10,11}$' then t := '55' || t; end if;
    continue when t !~ '^55\d{10,11}$';
    continue when exists (select 1 from public.portal_whats w where w.para = t and w.origem = v_origem
                            and w.criado_em > now() - make_interval(hours => p_horas));
    insert into public.portal_whats (para, nome, origem, modelo, params, botao, resumo)
    values (t, case when p_papel = 'locador' then 'Proprietário' else 'Locatário' end || ' · rescisão nº ' || r.numero,
            v_origem, p_modelo, p_params, tok, left(p_resumo, 200));
    n := n + 1;
  end loop;
  return n;
end $function$;
revoke execute on function public.rv_resc_whats(uuid, text, text, jsonb, text, int) from public, anon, authenticated;

create or replace function public.rv_resc_etapa_nome(k text)
 returns text language sql immutable set search_path to '' as $function$
  select case k when 'agendamento' then 'Vistoria de saída agendada' when 'vistoria' then 'Vistoria de saída'
    when 'reparos' then 'Desocupação, ajustes e reparos' when 'contestacao' then 'Contestações e revistoria'
    when 'contas' then 'Contas e titularidade' when 'calculo' then 'Cálculo da rescisão' when 'acerto' then 'Acerto final'
    when 'chaves' then 'Entrega das chaves' when 'orcamento' then 'Orçamento final dos danos'
    when 'sinistro' then 'Garantia (sinistro)' else null end
$function$;

-- 1) link de acompanhamento: quando o contato chega ao cofre (rescisão nova ou contato incluído depois). Uma vez por número.
create or replace function public.rv_tg_resc_whats_link()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare r record; im text;
begin
  select id, numero, imob_id, status into r from public.portal_rescisoes where id = new.rescisao_id;
  if r.status is distinct from 'ativa' then return null; end if;
  select nome into im from public.portal_imobiliarias where id = r.imob_id;
  perform public.rv_resc_whats(r.id, p, 'renova_resc_link', jsonb_build_array(coalesce(im, 'sua imobiliária'), r.numero::text),
                               'Link de acompanhamento da rescisão nº ' || r.numero, 24 * 365)
    from unnest(array['inquilino', 'locador']) p;
  return null;
end $function$;
drop trigger if exists rv_resc_whats_link on public.portal_resc_pessoais;
create trigger rv_resc_whats_link after insert or update on public.portal_resc_pessoais
  for each row execute function public.rv_tg_resc_whats_link();

-- 2) etapa concluída e 3) laudo de saída liberado
create or replace function public.rv_tg_resc_whats_mudou()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare k text; nome text;
begin
  if new.status is distinct from 'ativa' then return null; end if;
  if new.laudo_liberado_em is not null and old.laudo_liberado_em is null then
    perform public.rv_resc_whats(new.id, p, 'renova_resc_laudo', jsonb_build_array(new.numero::text),
                                 'Laudo de saída liberado · rescisão nº ' || new.numero, 24)
      from unnest(array['inquilino', 'locador']) p;
  end if;
  for k in select key from jsonb_each(coalesce(new.etapas, '{}'::jsonb))
            where key not like '\_%' and (value ->> 'feito_em') is not null
              and (old.etapas -> key ->> 'feito_em') is null loop
    nome := public.rv_resc_etapa_nome(k);
    continue when nome is null;
    perform public.rv_resc_whats(new.id, p, 'renova_resc_etapa', jsonb_build_array(new.numero::text, nome),
                                 'Etapa concluída: ' || nome || ' · rescisão nº ' || new.numero, 1)
      from unnest(array['inquilino', 'locador']) p;
  end loop;
  return null;
end $function$;
drop trigger if exists rv_resc_whats_mudou on public.portal_rescisoes;
create trigger rv_resc_whats_mudou after update of etapas, laudo_liberado_em on public.portal_rescisoes
  for each row execute function public.rv_tg_resc_whats_mudou();

-- 4) mensagem nova da imobiliária ou da Renova (não interna). No máximo um aviso a cada 3 horas por número.
create or replace function public.rv_tg_resc_whats_msg()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare r record; de text;
begin
  if new.interno or new.tipo <> 'mensagem' or new.autor_tipo not in ('renova', 'imobiliaria') then return null; end if;
  select id, numero, imob_id, status into r from public.portal_rescisoes where id = new.rescisao_id;
  if r.status is distinct from 'ativa' then return null; end if;
  de := case when new.autor_tipo = 'renova' then 'Renova Vistorias'
             else coalesce((select nome from public.portal_imobiliarias where id = r.imob_id), 'imobiliária') end;
  perform public.rv_resc_whats(r.id, p, 'renova_resc_mensagem', jsonb_build_array(de, r.numero::text),
                               'Mensagem nova · rescisão nº ' || r.numero, 3)
    from unnest(array['inquilino', 'locador']) p;
  return null;
end $function$;
drop trigger if exists rv_resc_whats_msg on public.portal_rescisao_eventos;
create trigger rv_resc_whats_msg after insert on public.portal_rescisao_eventos
  for each row execute function public.rv_tg_resc_whats_msg();

-- 5) pré-orçamento enviado ao locatário
create or replace function public.rv_tg_resc_whats_orc()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare num bigint;
begin
  if new.situacao <> 'enviado' or new.rescisao_id is null then return null; end if;
  if tg_op = 'UPDATE' and old.situacao = 'enviado' then return null; end if;
  select numero into num from public.portal_rescisoes where id = new.rescisao_id;
  perform public.rv_resc_whats(new.rescisao_id, 'inquilino', 'renova_resc_orcamento',
    jsonb_build_array(num::text, translate(to_char(new.total, 'FM999,999,990.00'), ',.', '.,')), 'Pré-orçamento pronto · rescisão nº ' || num, 1);
  return null;
end $function$;
drop trigger if exists rv_resc_whats_orc on public.rv_pre_orcamentos;
create trigger rv_resc_whats_orc after insert or update of situacao on public.rv_pre_orcamentos
  for each row execute function public.rv_tg_resc_whats_orc();

-- 6) prazo final chegando: 7, 3 e 1 dia antes, para o locatário, enquanto as chaves não foram entregues.
create or replace function public.rv_resc_whats_prazos()
 returns int language plpgsql security definer set search_path to 'public' as $function$
declare r record; n int := 0; dias int;
begin
  for r in select id, numero, data_limite, etapas from public.portal_rescisoes
            where status = 'ativa' and (data_limite - current_date) in (7, 3, 1)
              and (etapas -> 'chaves' ->> 'feito_em') is null and (etapas -> 'desocupacao' ->> 'feito_em') is null loop
    dias := r.data_limite - current_date;
    n := n + public.rv_resc_whats(r.id, 'inquilino', 'renova_resc_prazo',
           jsonb_build_array(dias::text, r.numero::text, to_char(r.data_limite, 'DD/MM/YYYY')),
           'Faltam ' || dias || ' dia(s) · rescisão nº ' || r.numero, 20);
  end loop;
  return n;
end $function$;
revoke execute on function public.rv_resc_whats_prazos() from public, anon, authenticated;

-- ------------------------------------------------------------------ cron
create or replace function public.rv_devolucao_cron()
 returns void language plpgsql security definer set search_path to 'public', 'extensions' as $function$
begin
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/devolucao',
    headers := jsonb_build_object('Content-Type', 'application/json'),
    body := jsonb_build_object('acao', 'fixin_sincronizar',
              'cron', (select decrypted_secret from vault.decrypted_secrets where name = 'devolucao_cron' limit 1)),
    timeout_milliseconds := 30000);
end $function$;
revoke execute on function public.rv_devolucao_cron() from public, anon, authenticated;

do $$ begin
  perform cron.unschedule(jobid) from cron.job where jobname in ('renova-resc-prazos', 'renova-devolucao-fixin');
  perform cron.schedule('renova-resc-prazos', '0 11 * * *', 'select public.rv_resc_whats_prazos()');   -- 8h em Brasília
  perform cron.schedule('renova-devolucao-fixin', '*/10 * * * *', 'select public.rv_devolucao_cron()');
end $$;

-- ------------------------------------------------------------------ painel: pedidos com a situação na Fixin
create or replace function public.rv_orcamentos_painel()
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object(
    'pedidos', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'rescisao_id', p.rescisao_id, 'numero', r.numero,
                 'imovel', r.imovel, 'imobiliaria', i.nome, 'nome', p.nome, 'texto', p.texto, 'fotos', jsonb_array_length(p.fotos),
                 'situacao', p.situacao, 'criado_em', p.criado_em, 'termo_aceito_em', p.termo_aceito_em, 'apagar_em', p.apagar_em,
                 'termo_versao', p.termo_versao, 'fixin', p.fixin)
                 order by p.criado_em desc), '[]'::jsonb)
                  from public.rv_orcamento_pedidos p join public.portal_rescisoes r on r.id = p.rescisao_id
                  left join public.portal_imobiliarias i on i.id = r.imob_id where p.situacao <> 'apagado'),
    'rescisoes', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'numero', r.numero, 'imovel', r.imovel,
                 'imobiliaria', i.nome, 'status', r.status, 'agenda_id', r.agenda_id,
                 'vistoria_saida', (select v.id from public.app_vistorias v where v.agenda_id = r.agenda_id and v.tipo = 'saida'
                                     and v.snapshot is not null order by v.atualizado_em desc limit 1))
                 order by r.criado_em desc), '[]'::jsonb)
                  from public.portal_rescisoes r left join public.portal_imobiliarias i on i.id = r.imob_id where r.status = 'ativa'),
    'pre_orcamentos', (select coalesce(jsonb_agg(to_jsonb(o) order by o.criado_em desc), '[]'::jsonb) from public.rv_pre_orcamentos o));
end $function$;
revoke execute on function public.rv_orcamentos_painel() from public, anon;
grant execute on function public.rv_orcamentos_painel() to authenticated;
