-- Blindagem 1 (Tiago, 27/11/2026: "blindar o sistema para que ninguém externo mal-intencionado veja nada").
-- 1) Registro de eventos de segurança + alerta por e-mail aos masters (categoria "seguranca", sempre ligada).
-- 2) Limite por IP nas funções abertas sem login que revelam se um e-mail/usuário existe (descoberta de contas).
-- 3) Backup pelo token da planilha: no máximo 1 a cada 5 dias, sempre registrado e com alerta (token vazado não
--    vira cópia do banco a qualquer hora).
-- 4) Funções de gatilho (trigger) sem EXECUTE para anon/authenticated (não precisam: o gatilho roda igual).
-- 5) Catálogo automático da API (/rest/v1/ sem rota) desligado: quem tem a chave pública não lista mais
--    tabelas e funções.

-- 1 ------------------------------------------------------------------------------------------------------------
create table if not exists public.rv_seguranca_eventos (
  id bigserial primary key,
  em timestamptz not null default now(),
  tipo text not null,
  ip text,
  quem text,
  detalhe jsonb
);
create index if not exists rv_seguranca_eventos_em on public.rv_seguranca_eventos (em desc);
alter table public.rv_seguranca_eventos enable row level security;
revoke all on public.rv_seguranca_eventos from anon, authenticated;

create or replace function public.rv_ip()
returns text language plpgsql stable set search_path = '' as $$
begin
  return nullif(split_part(coalesce((current_setting('request.headers', true))::jsonb ->> 'x-forwarded-for', ''), ',', 1), '');
exception when others then return null;
end $$;

-- registra e (alerta = true) manda e-mail aos masters ativos
create or replace function public.rv_seguranca_registrar(p_tipo text, p_detalhe jsonb, p_alerta boolean default false)
returns void language plpgsql security definer set search_path = '' as $$
declare v_ip text := public.rv_ip(); m record;
begin
  insert into public.rv_seguranca_eventos (tipo, ip, quem, detalhe)
  values (p_tipo, v_ip, nullif(lower(coalesce(auth.jwt() ->> 'email', '')), ''), p_detalhe);
  if p_alerta then
    for m in select distinct lower(x.email) email from public.rv_masters x where coalesce(x.ativo, true) and lower(x.email) like '%@renovavistoria.com.br' loop
      insert into public.portal_emails (para, assunto, texto, origem, setor)
      values (m.email, 'Alerta de segurança · ' || p_tipo,
              'Evento: ' || p_tipo || E'\nQuando: ' || to_char(now() at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI')
              || E'\nIP: ' || coalesce(v_ip, '—') || E'\nDetalhe: ' || coalesce(p_detalhe::text, '—')
              || E'\n\nSe não foi você (ou a planilha do Drive), troque o token da integração e as senhas.',
              'seguranca:' || p_tipo, 'suporte');
    end loop;
  end if;
end $$;
revoke all on function public.rv_seguranca_registrar(text, jsonb, boolean) from public, anon, authenticated;

insert into public.rv_email_categorias (chave, rotulo, ligado, fixo) values ('seguranca', 'Alertas de segurança', true, true)
on conflict (chave) do update set ligado = true, fixo = true, rotulo = excluded.rotulo;

create or replace function public.rv_email_categoria(p_origem text, p_assunto text, p_tab text)
returns text language sql stable set search_path to '' as $$
  select case
    when coalesce(p_origem, '') ~ '^seguranca:' then 'seguranca'
    when coalesce(p_origem, '') ~ '^campanha:' then 'campanha'
    when coalesce(p_origem, '') ~ '^operacao:resumo' then 'resumo_operacao'
    when coalesce(p_origem, '') ~ '^teste' then 'teste'
    when coalesce(p_assunto, '') ~* 'contesta' then 'contestacao'
    when coalesce(p_origem, '') = 'resc_parte'
      or coalesce(p_assunto, '') ~* '^(inquilino|propriet[aá]rio) mandou mensagem|^rescis[aã]o' then 'rescisao'
    when coalesce(p_origem, '') ~ '^vist:' then 'vistoriador'
    when coalesce(p_assunto, '') ~* '^(complete o endere|mande o link|pedido de comparativo)' then 'avisos'
    when public.rv_aviso_financeiro(p_tab, p_assunto) then 'financeiro'
    when coalesce(p_assunto, '') ~* '^vistoria confirmada' then 'vistoria_confirmada'
    when coalesce(p_assunto, '') ~* '^laudo liberado' then 'laudo_liberado'
    else 'avisos'
  end
$$;

-- 2 ------------------------------------------------------------------------------------------------------------
-- p_max chamadas por hora por IP (rv_publico_limite, a mesma tabela do cadastro de vistoriador). Devolve false
-- quando passou do limite — sem erro, para a contagem e o alerta ficarem gravados (um erro desfaria tudo).
drop function if exists public.rv_limite_publico(text, int);
create or replace function public.rv_limite_publico(p_prefixo text, p_max int)
returns boolean language plpgsql security definer set search_path = '' as $$
declare v_n int; v_ip text := coalesce(public.rv_ip(), 'sem-ip');
begin
  insert into public.rv_publico_limite as l (chave, janela, n)
  values (p_prefixo || ':ip:' || v_ip, date_trunc('hour', now()), 1)
  on conflict (chave, janela) do update set n = l.n + 1 returning l.n into v_n;
  if v_n = p_max + 1 then
    perform public.rv_seguranca_registrar('muitas_tentativas', jsonb_build_object('funcao', p_prefixo, 'limite_hora', p_max), true);
  end if;
  return v_n <= p_max;
end $$;
revoke all on function public.rv_limite_publico(text, int) from public, anon, authenticated;

create or replace function public.app_email_do_usuario(p_usuario text)
returns text language plpgsql volatile security definer set search_path to '' as $$
begin
  if not public.rv_limite_publico('login_usuario', 30) then return null; end if;   -- passou do limite: "não achei"
  return (select m.email from public.portal_membros m
           where coalesce(m.ativo, true) and coalesce(m.email, '') <> ''
             and char_length(btrim(coalesce(p_usuario, ''))) >= 3
             and public.app_usuario_de(m.nome) = public.app_usuario_de(replace(p_usuario, '.', ' '))
           limit 1);
end $$;

create or replace function public.email_vistoriador_ok(email text)
returns boolean language plpgsql volatile security definer set search_path to '' as $$
declare v text := lower(trim(coalesce(email_vistoriador_ok.email, '')));
begin
  if not public.rv_limite_publico('login_email', 30) then return false; end if;
  return v ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' and v not like '%@pendente.local' and (
    v like '%@renovavistoria.com.br'
    or exists (select 1 from public.portal_agenda a where lower(trim(a.vist_email)) = v)
    or exists (select 1 from public.portal_membros m where lower(trim(m.email)) = v and coalesce(m.ativo, true))
    or exists (select 1 from public.gestores g where lower(trim(g.email)) = v));
end $$;

-- 3 ------------------------------------------------------------------------------------------------------------
create or replace function public.portal_backup(p_token text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v jsonb := jsonb_build_object('gerado_em', now(), 'versao', 1); t text;
  tabs text[] := array['portal_imobiliarias','portal_lotes','portal_vistorias','portal_membros','portal_repasse','portal_repasses_mes','portal_garantias','portal_precos_hist','portal_envios','portal_comentarios','portal_agenda','portal_imob_acessos','portal_treinos','portal_avisos_cfg','crm_contas','crm_propostas','crm_contratos','crm_atividades','crm_metas','crm_config'];
  r jsonb; v_ult timestamptz;
begin
  if p_token is null or not exists (select 1 from portal_integracao where token = p_token) then
    perform public.rv_seguranca_registrar('backup_token_invalido', null, true);
    return jsonb_build_object('erro', 'token inválido');   -- sem raise: o registro e o alerta ficam gravados
  end if;
  select max(em) into v_ult from public.rv_seguranca_eventos where tipo = 'backup_semanal';
  if v_ult is not null and v_ult > now() - interval '5 days' then
    perform public.rv_seguranca_registrar('backup_bloqueado', jsonb_build_object('ultimo', v_ult), true);
    return jsonb_build_object('erro', 'Backup já feito em ' || to_char(v_ult at time zone 'America/Sao_Paulo', 'DD/MM HH24:MI') || ': o próximo só daqui a 5 dias.');
  end if;
  foreach t in array tabs loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]'') from %I x', t) into r;
    v := v || jsonb_build_object(t, r);
  end loop;
  insert into portal_sync_log (origem, destino, assunto, detalhe, ok)
  values ('portal', 'drive', 'backup semanal', jsonb_build_object('tabelas', array_length(tabs, 1), 'vistorias', jsonb_array_length(v->'portal_vistorias')), true);
  perform public.rv_seguranca_registrar('backup_semanal', jsonb_build_object('tabelas', array_length(tabs, 1)), true);
  return v;
end $function$;

-- 4 ------------------------------------------------------------------------------------------------------------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prorettype = 'trigger'::regtype loop
    begin
      execute format('revoke execute on function %s from public, anon, authenticated', f.sig);
    exception when others then null;   -- função de extensão (outro dono): fica como está
    end;
  end loop;
end $$;

-- 5 ------------------------------------------------------------------------------------------------------------
do $$
begin
  execute 'alter role authenticator set pgrst.openapi_mode = ''disabled''';
exception when others then
  raise notice 'openapi_mode não alterado: %', sqlerrm;   -- sem permissão: o resto da blindagem vale igual
end $$;
notify pgrst, 'reload config';
