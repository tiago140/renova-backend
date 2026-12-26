-- Sentinela de riscos (Tiago, 24/12/2026: "crie um sentinela de riscos e me mande e-mail e cada coisa suspeita").
-- Aplicado em 26/12/2026. Só aditivo: tabelas e funções novas; nenhuma tabela existente muda,
-- nenhum gatilho é criado em tabela de produção. Este arquivo NÃO agenda nada e NÃO manda e-mail: nasce desligado.
-- Para ligar (agenda + destinatário), veja sentinela_riscos_ligar.sql.
--
-- Como funciona
--   * rv_sentinela_varrer() roda a cada 10 min pelo agendador do banco e só LÊ as tabelas (auditoria, acessos, filas...).
--     Cada regra roda isolada: se uma falhar, as outras seguem, e a falha vira ocorrência (regra "sentinela_parado").
--   * Cada achado vira uma linha em rv_sentinela_ocorrencias, com chave única por regra: a mesma ocorrência não gera e-mail
--     de novo. Reavisa se a contagem dobrar ou a gravidade subir (no mínimo 1 h depois).
--   * E-mail pelo canal que já existe: portal_emails (origem "seguranca:sentinela", categoria "seguranca", sempre ligada),
--     que a função email-envio despacha a cada minuto. Teto por hora; o que passa do teto sai num único e-mail de excedente.
--   * rv_sentinela_vigiar() roda em agendamento SEPARADO: avisa se a varredura parar e manda o resumo diário. O resumo é o
--     sinal de vida: se ele não chegar, o agendador do banco ou o envio de e-mail parou.
--   * Nada de senha, chave, CPF ou valor de Pix é gravado: para dados bancários e funções guarda-se só uma impressão (hash).
--   * O que já tem aviso próprio por e-mail NÃO foi repetido aqui: gestor entrando de endereço novo (rv_seguranca_sessoes),
--     excesso de tentativas nas telas de login (rv_limite_publico), backup com token inválido (portal_backup).
-- Simulado sobre os 30 dias até 24/12/2026 (só leitura): cerca de 4 e-mails por dia, sem contar as mudanças no banco;
-- cada regra leva de 0 a 83 ms. Testes: supabase/sql/testes/sentinela_riscos_testar.sh.
-- Reaproveita os alertas do painel que hoje não viram e-mail (FOTOS PENDENTES, VISTORIA PERDIDA, NAO SUBIRAM, DEFEITO).

begin;
set local lock_timeout = '3s';

-- 1) Tabelas -----------------------------------------------------------------------------------------------------------
create table if not exists public.rv_sentinela_config (
  id               integer primary key default 1 check (id = 1),
  ligado           boolean not null default false,
  destinatarios    text[] not null default '{}',      -- só no banco, nunca no git
  teto_hora        integer not null default 10 check (teto_hora between 2 and 60),
  resumo_hora      integer not null default 8 check (resumo_hora between 0 and 23),
  ativado_em       timestamptz,
  ultima_varredura timestamptz,
  ultima_ok        timestamptz,
  ultima_ms        integer,
  ultimo_resumo    date,
  ultimo_erro      text
);
insert into public.rv_sentinela_config (id) values (1) on conflict (id) do nothing;

create table if not exists public.rv_sentinela_regras (
  chave          text primary key,
  grupo          text not null check (grupo in ('seguranca', 'dados', 'dinheiro', 'operacao')),
  nome           text not null,
  aviso          text not null default 'na_hora' check (aviso in ('na_hora', 'resumo', 'desligada')),
  gravidade      text not null default 'media' check (gravidade in ('alta', 'media', 'baixa')),
  limite         numeric,
  limite_o_que   text,
  continua       boolean not null default false,      -- situação que persiste: reabre se sumir por mais de 24 h e voltar
  onde           text not null,
  fazer          text not null,
  ultimo_ms      integer,
  erros_seguidos integer not null default 0,
  ultimo_erro    text
);

create table if not exists public.rv_sentinela_ocorrencias (
  id              bigint generated always as identity primary key,
  regra           text not null references public.rv_sentinela_regras (chave),
  chave           text not null,
  gravidade       text not null,
  titulo          text not null,
  detalhe         text,
  quem            text,
  quando          timestamptz,
  primeira_vez    timestamptz not null default now(),
  ultima_vez      timestamptz not null default now(),
  contagem        numeric not null default 1,          -- medida do achado (acessos, falhas, linhas...)
  episodios       integer not null default 1,
  email_em        timestamptz,
  email_contagem  numeric,
  email_gravidade text,
  email_tipo      text,                                -- individual | excedente
  resumo_em       timestamptz,
  unique (regra, chave)
);
create index if not exists rv_sentinela_ocorrencias_ultima on public.rv_sentinela_ocorrencias (ultima_vez desc);
create index if not exists rv_sentinela_ocorrencias_sem_email on public.rv_sentinela_ocorrencias (id) where email_em is null;

create table if not exists public.rv_sentinela_envios (   -- para o teto por hora
  id   bigint generated always as identity primary key,
  em   timestamptz not null default now(),
  tipo text not null check (tipo in ('individual', 'excedente', 'resumo'))
);
create index if not exists rv_sentinela_envios_em on public.rv_sentinela_envios (em desc);

create table if not exists public.rv_sentinela_estado (   -- última fotografia, para comparar
  tipo text not null, objeto text not null, valor text, atualizado_em timestamptz not null default now(),
  primary key (tipo, objeto)
);

alter table public.rv_sentinela_config      enable row level security;
alter table public.rv_sentinela_regras      enable row level security;
alter table public.rv_sentinela_ocorrencias enable row level security;
alter table public.rv_sentinela_envios      enable row level security;
alter table public.rv_sentinela_estado      enable row level security;
revoke all on table public.rv_sentinela_config, public.rv_sentinela_regras, public.rv_sentinela_ocorrencias,
                    public.rv_sentinela_envios, public.rv_sentinela_estado from public, anon, authenticated;

-- 2) Regras ------------------------------------------------------------------------------------------------------------
insert into public.rv_sentinela_regras (chave, grupo, nome, aviso, gravidade, limite, limite_o_que, continua, onde, fazer) values
-- segurança
('papel_gestor','seguranca','Permissão de gestor ou master criada, alterada ou removida','na_hora','alta',null,null,false,
 'Portal, Equipe; registro de alterações do painel','Se não foi você quem pediu, retire a permissão hoje e troque a senha dessa conta.'),
('senha_gestor','seguranca','Pedido de nova senha ou de troca de e-mail em conta de gestor','na_hora','alta',null,null,false,
 'Supabase, Authentication, Users','Confirme com a pessoa se foi ela. Se não foi, troque a senha da conta e do e-mail dela.'),
('conta_sem_vinculo','seguranca','Conta criada sem vínculo com a equipe nem com imobiliária','na_hora','media',null,null,false,
 'Supabase, Authentication, Users','Descubra quem criou. Se ninguém reconhecer, bloqueie a conta.'),
('conta_nova','seguranca','Conta nova com vínculo','resumo','baixa',null,null,false,
 'Portal, Usuários','Confira se a pessoa deveria ter acesso.'),
('conta_desativada','seguranca','Conta desativada ou bloqueada com acesso ativo','na_hora','alta',null,null,false,
 'Portal, Equipe; Supabase, Authentication','Encerre as sessões dessa conta.'),
('equipe_madrugada','seguranca','Equipe usando o portal entre 1h e 5h','na_hora','media',null,null,false,
 'Portal, Acessos','Pergunte à pessoa se foi ela. Se não foi, troque a senha.'),
('link_volume','seguranca','Link de vistoria aberto em volume anormal','na_hora','media',120,'aberturas do mesmo link no dia (ou 8 endereços de internet diferentes)',false,
 'Painel, vistoria, Links','Veja se o link foi repassado a terceiros. Na dúvida, cancele o link e gere outro.'),
('link_varredura','seguranca','Mesmo endereço de internet abrindo muitos links de vistoria','na_hora','alta',8,'links diferentes no dia, fora da equipe',false,
 'Painel, vistoria, Links','Confirme se é uma imobiliária parceira. Se ninguém reconhecer, cancele os links.'),
('chamada_negada','seguranca','Tentativas repetidas recusadas na página pública','na_hora','alta',null,null,false,
 'Painel, vistoria, Links','O sistema já bloqueou por alguns minutos. Se repetir, cancele o link.'),
('dados_pessoais','seguranca','Muitas consultas a dados pessoais de rescisões','na_hora','alta',20,'rescisões diferentes por pessoa no dia',false,
 'Portal, Rescisões','Pergunte o motivo à pessoa.'),
('chave_api','seguranca','Chave de integração criada, alterada ou removida','na_hora','alta',null,null,false,
 'Portal, Integrações','Se ninguém pediu, desative a chave.'),
('banco_alterado','seguranca','Função, política de acesso, permissão, gatilho ou rotina do banco alterada','na_hora','media',null,null,false,
 'Supabase, Database, Migrations','Se você autorizou uma mudança no sistema agora, é ela. Se não autorizou, peça a conferência na hora.'),
('tabela_sem_rls','seguranca','Tabela sem proteção de acesso','na_hora','alta',null,null,true,
 'Supabase, Advisors, Security','Peça para ligar a proteção (RLS) hoje: sem ela, a tabela pode ficar exposta.'),
('funcao_aberta','seguranca','Função com poder total liberada para quem não fez login','na_hora','alta',null,null,false,
 'Supabase, Advisors, Security','Peça a conferência: se não for uma tela pública, a permissão deve ser retirada.'),
('ajuste_sistema','seguranca','Ajuste do sistema alterado','resumo','baixa',null,null,false,
 'Painel, Ajustes','Confira se a mudança foi pedida.'),
-- dados
('exclusao_massa','dados','Exclusão em massa ou tabela esvaziada','na_hora','alta',20,'linhas apagadas entre duas varreduras',false,
 'Supabase, Table Editor','Se ninguém pediu, pare as mudanças e peça a restauração da cópia de segurança.'),
('vistoria_apagada','dados','Vistoria apagada','na_hora','alta',null,null,false,
 'Painel, registro de vistorias apagadas','Confirme com quem apagou. A lista do que saiu fica no registro.'),
('imobiliaria_apagada','dados','Imobiliária apagada','na_hora','alta',null,null,false,
 'Portal, Imobiliárias','Confirme com quem apagou. O cadastro fica guardado e dá para recuperar.'),
('item_excluido','dados','Muitos itens ou ambientes excluídos na mesma vistoria','na_hora','media',10,'exclusões na mesma vistoria no dia',false,
 'Painel, vistoria, Histórico','Confira com quem revisou. A exclusão pode ser desfeita no painel.'),
('liberada_a_forca','dados','Vistoria liberada com bloqueio grave','na_hora','alta',null,null,false,
 'Painel, vistoria','Confira antes que o cliente use: a vistoria não estava concluída ou tinha defeito grave.'),
('liberada_com_pendencia','dados','Vistorias liberadas com pendências','resumo','baixa',null,null,false,
 'Painel, vistorias liberadas','Acompanhe quem libera com pendências e quantas são.'),
('liberada_alterada','dados','Vistoria já liberada foi alterada','na_hora','media',10,'dias de diferença na data da vistoria',false,
 'Painel, vistoria, Histórico','Confira se a imobiliária foi avisada: o documento que ela já tem pode estar diferente.'),
('liberada_reaberta','dados','Vistoria liberada voltou para revisão','na_hora','media',null,null,false,
 'Painel, vistoria, Histórico','Confira o motivo e avise a imobiliária se o documento já tinha sido enviado.'),
('conteudo_liberada','dados','Conteúdo de vistoria liberada mudou','resumo','baixa',null,null,false,
 'Painel, vistoria, Histórico','Pode ser resposta a questionamento do cliente. Confira as que você não reconhecer.'),
-- dinheiro
('preco_alterado','dinheiro','Preço ou repasse alterado','na_hora','alta',null,null,false,
 'Portal, Imobiliárias, Preços; Portal, Repasses','Confirme se o novo valor foi combinado.'),
('cadastro_financeiro','dinheiro','Dados financeiros de imobiliária ou configuração de recebimento alterados','na_hora','alta',null,null,false,
 'Portal, Imobiliárias; Portal, Financeiro','Confirme por telefone, em número que você já conhecia, antes do próximo pagamento.'),
('pix_alterado','dinheiro','Pix ou dados bancários alterados','na_hora','alta',null,null,false,
 'Portal, Financeiro, Contas; Portal, Equipe, Dados','Confirme por telefone com a pessoa ANTES de pagar.'),
('dinheiro_sem_registro','dinheiro','Preço, repasse ou configuração mudou sem registro de autor','na_hora','alta',null,null,false,
 'Supabase; Portal, Financeiro','A mudança foi feita direto no banco. Se você não autorizou, peça a conferência na hora.'),
('fechamento_alterado','dinheiro','Fechamento já enviado foi alterado','na_hora','alta',null,null,false,
 'Portal, Financeiro, Fechamento','Confira o valor e avise a imobiliária se ela já tinha aprovado.'),
('fechamento_linhas','dinheiro','Vistorias retiradas do fechamento ou alteradas em lote','na_hora','media',10,'linhas alteradas pela mesma pessoa em 1 h',false,
 'Portal, Financeiro, Fechamento','Confira se as vistorias deveriam mesmo sair ou mudar.'),
('fechamento_fora','dinheiro','Fechamento com valor fora do comum','na_hora','media',2,'vezes a média dos 3 meses anteriores (e ao menos 1.000 reais a mais)',false,
 'Portal, Financeiro, Fechamento','Confira as linhas antes de receber.'),
-- operação
('cron_falhando','operacao','Rotina automática falhando','na_hora','alta',3,'falhas em 40 minutos',true,
 'Supabase, Integrations, Cron','Encaminhe este e-mail para o suporte do sistema.'),
('chamada_falhando','operacao','Rotina interna recebendo erro repetido','na_hora','media',3,'erros iguais em 1 h',true,
 'Supabase, Edge Functions, Logs','Encaminhe este e-mail para o suporte do sistema: a rotina roda, mas não faz o trabalho.'),
('email_parado','operacao','Fila de e-mails parada','na_hora','alta',20,'minutos sem sair',true,
 'Supabase, Edge Functions, email-envio','Confira a senha da caixa de e-mail e o envio.'),
('email_recusado','operacao','E-mail recusado pelo destinatário','resumo','baixa',null,null,false,
 'Portal, Imobiliárias, Contatos','Corrija o endereço no cadastro.'),
('integracao_falha','operacao','Integração com erro (planilhas ou recebimentos)','na_hora','media',null,null,true,
 'Portal, Sincronização','Corrija o arquivo indicado ou encaminhe para o suporte do sistema.'),
('custo_ia','operacao','Gasto com inteligência artificial acima do normal','na_hora','media',2,'vezes a média dos 14 dias anteriores (e ao menos 30 reais)',false,
 'Painel, Ajustes, Custo da IA','Veja o que gastou mais. O teto diário e mensal continua valendo.'),
('orcamento_ia','operacao','Orçamento mensal da inteligência artificial perto do fim','na_hora','alta',null,null,true,
 'Painel, Ajustes, Custo da IA','Decida se aumenta o orçamento ou espera o próximo mês.'),
('erro_app','operacao','Erro novo do aplicativo em vários celulares','na_hora','alta',3,'pessoas com o mesmo erro em 24 h, inédito em 14 dias',true,
 'Painel, Erros do aplicativo','Encaminhe para o suporte antes de liberar versão nova.'),
('backup_atrasado','operacao','Cópia de segurança semanal atrasada','na_hora','alta',8,'dias desde a última',true,
 'Google Drive, pasta de backup','Peça para rodar a cópia de segurança hoje.'),
('vistoria_perdida','operacao','Fotos no servidor sem a vistoria','na_hora','alta',null,null,true,
 'Painel, Vistorias','Peça ao vistoriador para abrir o aplicativo com internet e tocar em Sincronizar. Ele não pode desinstalar o aplicativo.'),
('nao_subiram','operacao','Vistorias que não subiram','na_hora','alta',null,null,false,
 'Painel, Vistorias','Ligue para o vistoriador: abrir a vistoria no aplicativo, com internet, e tocar em Sincronizar.'),
('fotos_pendentes','operacao','Vistoria concluída com fotos que não chegaram','na_hora','media',null,null,true,
 'Painel, Vistorias','Peça ao vistoriador para abrir o aplicativo com internet ou use o reenvio.'),
('defeito_vistoria','operacao','Vistoria com item sem foto ou com texto de preenchimento','na_hora','media',null,null,true,
 'Painel, vistoria','Corrija antes de enviar o documento.'),
('sentinela_parado','operacao','O próprio sentinela parou ou tem regra com erro','na_hora','alta',null,null,true,
 'Supabase, Integrations, Cron','Encaminhe este e-mail para o suporte do sistema: enquanto isso, os outros avisos podem não chegar.')
on conflict (chave) do nothing;

-- 3) Apoio -------------------------------------------------------------------------------------------------------------
create or replace function public.rv_sentinela_hora(p timestamptz) returns text
language sql stable set search_path to '' as $$
  select to_char(p at time zone 'America/Sao_Paulo', 'DD/MM/YYYY "às" HH24:MI') $$;

create or replace function public.rv_sentinela_peso(p text) returns integer
language sql immutable set search_path to '' as $$ select case p when 'alta' then 3 when 'media' then 2 else 1 end $$;

-- Erro do app sem as partes que mudam (números, códigos, endereços), para saber se é o mesmo erro.
create or replace function public.rv_sentinela_assinatura(p text) returns text
language sql immutable set search_path to '' as $$
  select left(regexp_replace(regexp_replace(coalesce(p, ''),
         '[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}|https?://\S+|\S+@\S+', '#', 'g'), '[0-9]+', 'N', 'g'), 110) $$;

-- Fotografia do que se vigia por comparação. Nunca devolve o conteúdo: só impressão (hash) ou contador.
create or replace function public.rv_sentinela_objetos(p_grupo text)
returns table (o_tipo text, o_objeto text, o_valor text)
language plpgsql stable security definer set search_path to '' as $$
begin
  if p_grupo = 'banco' then
    return query
    select 'funcao'::text, p.oid::regprocedure::text,
           md5(p.prosrc || coalesce(p.proconfig::text, '') || p.prosecdef::text || coalesce(p.proacl::text, ''))
      from pg_catalog.pg_proc p where p.pronamespace = 'public'::regnamespace
    union all
    select 'politica', format('%s.%s: %s', po.schemaname, po.tablename, po.policyname),
           md5(coalesce(po.roles::text, '') || po.cmd || po.permissive || coalesce(po.qual, '') || coalesce(po.with_check, ''))
      from pg_catalog.pg_policies po
    union all
    select 'permissao', c.oid::regclass::text, md5(c.relrowsecurity::text || coalesce(c.relacl::text, '') || coalesce(c.reloptions::text, ''))
      from pg_catalog.pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p', 'v', 'm')
    union all
    select 'gatilho', format('%s: %s', t.tgrelid::regclass, t.tgname), md5(t.tgfoid::regproc::text || t.tgtype::text || t.tgenabled::text)
      from pg_catalog.pg_trigger t join pg_catalog.pg_class c on c.oid = t.tgrelid
     where not t.tgisinternal and c.relnamespace = 'public'::regnamespace
    union all
    select 'rotina', coalesce(j.jobname, 'rotina ' || j.jobid), md5(j.schedule || j.command || j.active::text) from cron.job j;
  elsif p_grupo = 'aberta' then
    return query
    select 'aberta'::text, p.oid::regprocedure::text, '1'::text from pg_catalog.pg_proc p
     where p.pronamespace = 'public'::regnamespace and p.prosecdef and pg_catalog.has_function_privilege('anon', p.oid, 'execute');
  elsif p_grupo = 'linhas' then
    return query
    select 'linhas'::text, s.schemaname || '.' || s.relname, s.n_tup_del || '|' || s.n_live_tup
      from pg_catalog.pg_stat_all_tables s
     where (s.schemaname = 'public' and s.relname in ('app_vistorias', 'app_fotos', 'portal_vistorias', 'portal_agenda', 'portal_lotes',
              'portal_imobiliarias', 'portal_imob_acessos', 'portal_membros', 'portal_membros_dados', 'portal_financeiro', 'portal_rescisoes',
              'portal_precos_hist', 'portal_repasse', 'portal_repasses_mes', 'portal_auditoria', 'gestores', 'rv_masters', 'rv_revisoes',
              'rv_correcoes', 'rv_links', 'rv_contestacoes', 'rv_apontamentos', 'rv_pessoas', 'rv_assinaturas', 'rv_auditoria',
              'rv_master_acoes', 'rv_laudos_pdf', 'rv_sentinela_ocorrencias'))
        or (s.schemaname = 'auth' and s.relname = 'users') or (s.schemaname = 'storage' and s.relname = 'objects');
  elsif p_grupo = 'pix' then
    return query
    select 'pix'::text, 'vistoriador ' || lower(d.email),
           md5(concat_ws('|', d.pix_tipo, d.pix_chave, d.banco, d.agencia, d.conta, d.tipo_conta, d.titular))
      from public.portal_membros_dados d
    union all
    select 'pix', 'conta de recebimento ' || coalesce(r.nome || ' ', '') || '(cadastro ' || r.id || ')',   -- o nome pode se repetir
           md5(concat_ws('|', r.banco, r.tipo_chave, r.chave, r.titular, r.ativo, r.padrao)) from public.portal_contas_receb r;
  elsif p_grupo = 'dinheiro' then
    return query
    select 'dinheiro'::text, 'portal_imobiliarias:' || i.id, md5(coalesce(i.precos::text, '') || coalesce(i.moveis::text, '')) from public.portal_imobiliarias i
    union all
    select 'dinheiro', 'portal_cobranca_cfg:' || c.id, md5((to_jsonb(c) - 'conc_em')::text) from public.portal_cobranca_cfg c
    union all
    select 'dinheiro', 'portal_repasse:' || p.id, md5(concat_ws('|', p.membro_email, p.regiao, p.tipo, p.valor, p.ate_m2)) from public.portal_repasse p;
  end if;
end $$;

-- Diferenças entre a última fotografia e agora. Antes da primeira fotografia (rv_sentinela_ligar), nada (evita enxurrada na primeira vez).
create or replace function public.rv_sentinela_diferencas(p_grupo text, p_tipos text[])
returns table (o_tipo text, o_objeto text, o_antes text, o_depois text)
language sql stable security definer set search_path to '' as $$
  select coalesce(n.o_tipo, e.tipo), coalesce(n.o_objeto, e.objeto), e.valor, n.o_valor
    from public.rv_sentinela_objetos(p_grupo) n
    full join (select * from public.rv_sentinela_estado x where x.tipo = any (p_tipos)) e on e.tipo = n.o_tipo and e.objeto = n.o_objeto
   where e.valor is distinct from n.o_valor
     and exists (select 1 from public.rv_sentinela_estado) $$;

create or replace function public.rv_sentinela_fotografar(p_grupo text, p_tipos text[]) returns integer
language plpgsql security definer set search_path to '' as $$
declare n integer;
begin
  insert into public.rv_sentinela_estado as x (tipo, objeto, valor)
  select o.o_tipo, o.o_objeto, o.o_valor from public.rv_sentinela_objetos(p_grupo) o
  on conflict (tipo, objeto) do update set valor = excluded.valor, atualizado_em = now() where x.valor is distinct from excluded.valor;
  get diagnostics n = row_count;
  -- o que deixou de existir fica com valor nulo (nada é apagado)
  update public.rv_sentinela_estado x set valor = null, atualizado_em = now()
   where x.tipo = any (p_tipos) and x.valor is not null
     and not exists (select 1 from public.rv_sentinela_objetos(p_grupo) o where o.o_tipo = x.tipo and o.o_objeto = x.objeto);
  return n;
end $$;

-- 4) Detecção (só leitura). Uma regra por chamada; serve também para simular o passado ----------------------------------
create or replace function public.rv_sentinela_detectar(p_regra text, p_de timestamptz, p_ate timestamptz, p_limite numeric default null)
returns table (o_chave text, o_gravidade text, o_titulo text, o_detalhe text, o_quem text, o_quando timestamptz, o_n numeric)
language plpgsql stable security definer set search_path to '' as $$
declare
  tz constant text := 'America/Sao_Paulo';
  v_dia timestamptz := date_trunc('day', p_de at time zone tz) at time zone tz;
  v_piso bigint;
begin
  case p_regra
  ---------------------------------------------------------------- segurança
  when 'papel_gestor' then
    return query
    select 'p' || a.id, null::text,
           case a.op when 'insert' then 'Novo gestor cadastrado' when 'delete' then 'Gestor removido' else 'Permissão de acesso alterada' end,
           format('Conta: %s. Antes: %s. Depois: %s.', a.chave,
                  coalesce(nullif(concat_ws(', ', a.antes ->> 'papel', nullif(a.antes ->> 'papeis', '[]')), ''), 'sem permissão'),
                  coalesce(nullif(concat_ws(', ', a.depois ->> 'papel', nullif(a.depois ->> 'papeis', '[]')), ''), 'sem permissão')),
           a.quem, a.em, 1::numeric
      from public.portal_auditoria a
     where a.em >= p_de and a.em < p_ate
       and (a.tabela = 'gestores' and (a.op <> 'update' or a.campos && array['papel', 'papeis', 'email'])
            or a.tabela = 'portal_membros' and a.op = 'update' and 'papel' = any (a.campos))
    union all
    select 'r' || a.id, null,
           case a.op when 'insert' then 'Novo acesso master ou de equipe' when 'delete' then 'Acesso master ou de equipe removido'
                     else 'Acesso master ou de equipe alterado' end,
           format('Conta: %s. Campos: %s.', a.chave, coalesce(array_to_string(a.campos, ', '), 'cadastro inteiro')), a.quem, a.em, 1
      from public.rv_auditoria a
     where a.em >= p_de and a.em < p_ate and a.tabela in ('rv_masters', 'rv_membros');

  when 'senha_gestor' then
    return query
    select u.id || ':' || x.tipo || ':' || extract(epoch from x.em)::bigint, null::text,
           case x.tipo when 'senha' then 'Pedido de nova senha em conta de gestor' else 'Pedido de troca de e-mail em conta de gestor' end,
           'Conta: ' || lower(u.email) || '. O sistema registra o pedido, não se a senha foi mesmo trocada.', lower(u.email::text), x.em, 1::numeric
      from auth.users u cross join lateral (values ('senha', u.recovery_sent_at), ('e-mail', u.email_change_sent_at)) x (tipo, em)
     where x.em >= p_de and x.em < p_ate
       and (exists (select 1 from public.gestores g where lower(g.email) = lower(u.email))
            or exists (select 1 from public.rv_masters m where m.ativo and lower(m.email) = lower(u.email)));

  when 'conta_sem_vinculo', 'conta_nova' then
    -- espera 1 h: o vínculo é gravado logo depois da conta
    return query
    select u.id::text, null::text,
           case when p_regra = 'conta_nova' then 'Conta nova criada' else 'Conta criada sem vínculo com ninguém' end,
           'Conta: ' || coalesce(lower(u.email), '(sem e-mail)') || '.', null::text, u.created_at, 1::numeric
      from auth.users u
      cross join lateral (select exists (select 1 from public.portal_imob_acessos a where a.user_id = u.id)
                              or exists (select 1 from public.portal_membros m where lower(m.email) = lower(u.email))
                              or exists (select 1 from public.gestores g where lower(g.email) = lower(u.email))
                              or exists (select 1 from public.saud_usuarios s where s.user_id = u.id) as tem) v
     where u.created_at >= p_de - interval '1 hour' and u.created_at < p_ate - interval '1 hour' and v.tem = (p_regra = 'conta_nova');

  when 'conta_desativada' then
    return query
    select u.id || ':' || (max(x.em) at time zone tz)::date, null::text, 'Conta desativada continua com acesso',
           'Conta: ' || lower(u.email) || '. Ela está desativada ou bloqueada, mas a sessão continuou em uso.', lower(u.email::text), max(x.em), count(*)::numeric
      from auth.users u join auth.sessions s on s.user_id = u.id
      cross join lateral (select greatest(s.created_at, s.refreshed_at at time zone 'UTC') as em) x
     where x.em >= p_de and x.em < p_ate
       and (coalesce(u.banned_until > x.em, false) or u.deleted_at is not null
            -- ex-master que continua vistoriador ou gestor ativo é uso normal
            or ((exists (select 1 from public.rv_masters m where not m.ativo and lower(m.email) = lower(u.email))
                 or exists (select 1 from public.portal_membros m where not coalesce(m.ativo, true) and lower(m.email) = lower(u.email)))
                and not exists (select 1 from public.portal_membros m where coalesce(m.ativo, true) and lower(m.email) = lower(u.email))
                and not exists (select 1 from public.portal_imob_acessos i where i.user_id = u.id)
                and not exists (select 1 from public.rv_masters m where m.ativo and lower(m.email) = lower(u.email))
                and not exists (select 1 from public.gestores g where lower(g.email) = lower(u.email))))
     group by u.id, u.email;

  when 'equipe_madrugada' then
    return query
    select md5(lower(a.email)) || ':' || (a.em at time zone tz)::date, null::text, 'Uso do portal de madrugada',
           format('%s ações entre 1h e 5h, de %s até %s.', count(*), public.rv_sentinela_hora(min(a.em)), public.rv_sentinela_hora(max(a.em))),
           lower(a.email), min(a.em), 1::numeric
      from public.portal_acessos a
     where a.em >= p_de and a.em < p_ate and a.papel = 'equipe' and extract(hour from a.em at time zone tz) between 1 and 4
     group by lower(a.email), (a.em at time zone tz)::date;

  when 'link_volume' then
    return query
    with d as (
      select a.link_id, (a.em at time zone tz)::date as dia, count(*) as n, count(distinct a.ip) as ips, max(a.em) as u
        from public.rv_link_acessos a
       where a.em >= v_dia and a.em < p_ate
         and a.link_id in (select b.link_id from public.rv_link_acessos b where b.em >= p_de and b.em < p_ate)
       group by 1, 2 having count(*) >= p_limite or count(distinct a.ip) >= 8)
    select d.link_id || ':' || d.dia, case when d.n >= 2 * p_limite then 'alta' end, 'Link de vistoria aberto vezes demais',
           format('Vistoria %s. O link de %s foi aberto %s vezes no dia %s, de %s endereço(s) de internet.', coalesce(r.codigo_rv, 'sem código'),
                  case when l.tipo = 'contestacao' then 'contestação' else coalesce(l.tipo, 'acesso') end
                    || case l.papel when 'inquilino' then ' do locatário' when 'proprietario' then ' do proprietário' when 'imobiliaria' then ' da imobiliária' else '' end,
                  d.n, to_char(d.dia, 'DD/MM/YYYY'), d.ips),
           'quem tem o link (sem login)', d.u, d.n::numeric
      from d left join public.rv_links l on l.id = d.link_id left join public.rv_revisoes r on r.vistoria_id = l.vistoria_id;

  when 'link_varredura' then
    return query
    with d as (
      select a.ip, (a.em at time zone tz)::date as dia, count(distinct a.link_id) as n, max(a.em) as u
        from public.rv_link_acessos a where a.em >= v_dia and a.em < p_ate and a.ip is not null
       group by 1, 2 having count(distinct a.link_id) >= p_limite and max(a.em) >= p_de)
    select md5(d.ip) || ':' || d.dia, null::text, 'Um mesmo lugar abriu muitos links de vistoria',
           format('%s links diferentes abertos no dia %s pelo endereço de internet %s, que não é da equipe.', d.n, to_char(d.dia, 'DD/MM/YYYY'), d.ip),
           'desconhecido (sem login)', d.u, d.n::numeric
      from d where not exists (select 1 from public.portal_acessos p where p.ip = d.ip and p.papel = 'equipe');

  when 'chamada_negada' then
    -- mesmos limites da função painel-publico; o contador guarda só o último dia
    return query
    select md5(l.chave) || ':' || (l.janela at time zone tz)::date, null::text,
           case when l.chave like 'consulta:%' then 'Tentativas repetidas de CPF em link de vistoria' else 'Excesso de chamadas na página pública' end,
           format('%s tentativas em 10 minutos (limite atingido e chamadas recusadas).', max(l.n)), 'desconhecido (sem login)', max(l.janela), max(l.n)::numeric
      from public.rv_publico_limite l
     where l.janela >= p_de - interval '10 minutes' and l.janela < p_ate
       and l.n > case split_part(l.chave, ':', 1) when 'consulta' then 15 when 'identificar' then 20 when 'preparar' then 40
                                                 when 'link' then 200 when 'ip' then 600 else 1000000 end
     group by l.chave, (l.janela at time zone tz)::date;

  when 'dados_pessoais' then
    return query
    select md5(lower(a.email)) || ':' || (a.em at time zone tz)::date, null::text, 'Muitas consultas a dados pessoais',
           format('Dados de %s rescisões diferentes consultados no mesmo dia.', count(distinct a.rescisao_id)), lower(a.email), max(a.em), count(distinct a.rescisao_id)::numeric
      from public.portal_pii_acessos a where a.em >= v_dia and a.em < p_ate and a.acao <> 'servico'
     group by lower(a.email), (a.em at time zone tz)::date having count(distinct a.rescisao_id) >= p_limite and max(a.em) >= p_de;

  when 'chave_api' then
    return query
    select 'r' || a.id, null::text,
           case a.op when 'insert' then 'Chave de integração criada' when 'delete' then 'Chave de integração removida' else 'Chave de integração alterada' end,
           format('Campos: %s.', coalesce(array_to_string(a.campos, ', '), 'cadastro inteiro')), a.quem, a.em, 1::numeric
      from public.rv_auditoria a where a.em >= p_de and a.em < p_ate and a.tabela = 'rv_api_chaves';

  when 'banco_alterado' then
    return query
    select 'hora:' || to_char(p_ate at time zone tz, 'YYYY-MM-DD HH24'), null::text,
           case when count(*) = 1 then '1 alteração na estrutura do banco' else count(*) || ' alterações na estrutura do banco' end,
           string_agg(format('%s %s: %s', case d.o_tipo when 'funcao' then 'função' when 'politica' then 'política de acesso' when 'permissao' then 'permissão da tabela' else d.o_tipo end,
                             case when d.o_antes is null then 'nova' when d.o_depois is null then 'removida' else 'alterada' end, d.o_objeto), E'\n' order by d.rn) filter (where d.rn <= 15)
             || case when count(*) > 15 then E'\n' || format('e mais %s.', count(*) - 15) else '' end,
           'acesso direto ao banco', p_ate, count(*)::numeric
      from (select x.*, row_number() over (order by case x.o_tipo when 'politica' then 0 when 'permissao' then 1 when 'rotina' then 2 when 'gatilho' then 3 else 4 end, x.o_objeto) as rn
              from public.rv_sentinela_diferencas('banco', array['funcao', 'politica', 'permissao', 'gatilho', 'rotina']) x) d
    having count(*) > 0;

  when 'tabela_sem_rls' then
    return query
    select c.oid::regclass::text, null::text, 'Tabela sem proteção de acesso', 'Tabela: ' || c.oid::regclass::text || '.', null::text, p_ate, 1::numeric
      from pg_catalog.pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p') and not c.relrowsecurity;

  when 'funcao_aberta' then
    return query
    select d.o_objeto, null::text, 'Função aberta para quem não fez login', 'Função: ' || d.o_objeto || '.', 'acesso direto ao banco', p_ate, 1::numeric
      from public.rv_sentinela_diferencas('aberta', array['aberta']) d where d.o_antes is null and d.o_depois = '1';

  when 'ajuste_sistema' then
    return query
    select 'r' || a.id, null::text, 'Ajuste do sistema alterado', 'Ajuste: ' || a.chave || '.', a.quem, a.em, 1::numeric
      from public.rv_auditoria a where a.em >= p_de and a.em < p_ate and a.tabela = 'rv_ajustes';

  ---------------------------------------------------------------- dados
  when 'exclusao_massa' then
    return query
    select d.o_objeto || ':' || to_char(p_ate at time zone tz, 'YYYY-MM-DD HH24'), null::text,
           case when x.vazia then 'Tabela esvaziada' else 'Exclusão em massa' end,
           case when x.vazia then format('A tabela %s tinha cerca de %s linhas e está vazia.', d.o_objeto, x.vivas)
                else format('%s linhas apagadas na tabela %s em poucos minutos.', x.apagadas, d.o_objeto) end,
           'não identificado', p_ate, greatest(x.apagadas, case when x.vazia then x.vivas else 0 end)
      from public.rv_sentinela_diferencas('linhas', array['linhas']) d
      cross join lateral (select split_part(d.o_depois, '|', 1)::numeric - split_part(d.o_antes, '|', 1)::numeric as apagadas,
                                 split_part(d.o_antes, '|', 2)::numeric as vivas,
                                 split_part(d.o_antes, '|', 2)::numeric > 0 and pg_catalog.pg_relation_size(pg_catalog.to_regclass(d.o_objeto)) = 0 as vazia) x
     where d.o_antes is not null and d.o_depois is not null and (x.apagadas >= p_limite or x.vazia);

  when 'vistoria_apagada' then
    return query
    select md5(l.por) || ':' || to_char(l.apagado_em at time zone tz, 'YYYY-MM-DD HH24'), null::text,
           case when count(*) = 1 then 'Vistoria apagada' else count(*) || ' vistorias apagadas' end,
           left(string_agg(coalesce(l.codigo, 'sem código') || ' · ' || coalesce(l.endereco, 'sem endereço'), E'\n' order by l.id), 1500), l.por, max(l.apagado_em), count(*)::numeric
      from public.rv_vistorias_apagadas_log l
     where l.apagado_em >= date_trunc('hour', p_de) and l.apagado_em < p_ate
     group by l.por, to_char(l.apagado_em at time zone tz, 'YYYY-MM-DD HH24') having max(l.apagado_em) >= p_de;

  when 'imobiliaria_apagada' then
    return query
    select i.imob_id || ':' || extract(epoch from i.apagada_em)::bigint, null::text, 'Imobiliária apagada', 'Imobiliária: ' || coalesce(i.nome, i.imob_id) || '.', i.por, i.apagada_em, 1::numeric
      from public.rv_imobs_apagadas i where i.apagada_em >= p_de and i.apagada_em < p_ate;

  when 'item_excluido' then
    return query
    select e.vistoria_id || ':' || (e.em at time zone tz)::date, null::text, 'Muitos itens excluídos da mesma vistoria',
           format('Vistoria %s: %s itens ou ambientes excluídos no dia.', coalesce(max(r.codigo_rv), 'sem código'), count(*)), max(e.por), max(e.em), count(*)::numeric
      from public.rv_exclusoes e left join public.rv_revisoes r on r.vistoria_id = e.vistoria_id
     where e.em >= v_dia and e.em < p_ate and e.desfeito_em is null
     group by e.vistoria_id, (e.em at time zone tz)::date having count(*) >= p_limite and max(e.em) >= p_de;

  when 'liberada_a_forca' then
    return query
    select 'm' || a.id, null::text, 'Vistoria liberada com bloqueio grave · ' || coalesce(r.codigo_rv, 'sem código'),
           case when a.detalhe -> 'bloqueios' @> '[{"codigo":"qualidade_grave"}]' then 'Havia item sem foto visível ou com texto de preenchimento.'
                else 'A vistoria ainda não estava concluída no aplicativo.' end, a.email, a.em, 1::numeric
      from public.rv_master_acoes a left join public.rv_revisoes r on r.vistoria_id = a.vistoria_id
     where a.em >= p_de and a.em < p_ate and a.acao = 'liberar_forcado'
       and (a.detalhe -> 'bloqueios' @> '[{"codigo":"nao_concluida"}]' or a.detalhe -> 'bloqueios' @> '[{"codigo":"qualidade_grave"}]');

  when 'liberada_com_pendencia' then
    return query
    select md5(a.email) || ':' || (a.em at time zone tz)::date, null::text, 'Vistorias liberadas com pendências',
           format('%s vistoria(s) liberada(s) com pendências no dia %s.', count(*), to_char((a.em at time zone tz)::date, 'DD/MM')), a.email, max(a.em), count(*)::numeric
      from public.rv_master_acoes a
     where a.em >= v_dia and a.em < p_ate and a.acao = 'liberar_forcado'
     group by a.email, (a.em at time zone tz)::date having max(a.em) >= p_de;

  when 'liberada_alterada' then
    return query
    with x as (
      select a.id, a.em, a.quem, a.chave, a.campos, a.depois ->> 'codigo_rv' as codigo, a.depois ->> 'data_laudo' as nova,
             abs((a.depois ->> 'data_laudo')::date - coalesce((a.antes ->> 'data_laudo')::date, ((a.antes ->> 'liberada_em')::timestamptz at time zone tz)::date)) as dias
        from public.rv_auditoria a
       where a.em >= v_dia and a.em < p_ate and a.tabela = 'rv_revisoes' and a.op = 'update'
         and a.antes ->> 'situacao' = 'liberada' and a.depois ->> 'situacao' = 'liberada'),
    y as (
      select x.*, m.rotulo from x cross join lateral unnest(x.campos) c (campo)
       cross join lateral (select case c.campo when 'ambientes_painel' then 'ambientes e itens' when 'situacoes_itens' then 'situação de itens'
                                    when 'nomes_ambientes' then 'nome de ambientes' when 'nomes_itens' then 'nome de itens' when 'ordem_ambientes' then 'ordem dos ambientes'
                                    when 'chaves' then 'chaves' when 'garantia' then 'garantia' when 'medidores' then 'medidores'
                                    when 'data_laudo' then case when x.nova is null then 'data da vistoria (retirada)'
                                                                when x.dias >= p_limite then 'data da vistoria (' || x.dias || ' dias de diferença)' end end as rotulo) m
       where m.rotulo is not null)
    select y.chave || ':' || (y.em at time zone tz)::date, null::text, 'Vistoria já liberada foi alterada · ' || coalesce(max(y.codigo), 'sem código'),
           'O que mudou: ' || string_agg(distinct y.rotulo, ', ') || '.', string_agg(distinct y.quem, ', '), max(y.em), count(distinct y.id)::numeric
      from y group by y.chave, (y.em at time zone tz)::date having max(y.em) >= p_de;

  when 'liberada_reaberta' then
    return query
    select 'r' || a.id, null::text, 'Vistoria liberada voltou para revisão · ' || coalesce(a.depois ->> 'codigo_rv', 'sem código'),
           'Tinha sido liberada em ' || coalesce(public.rv_sentinela_hora((a.antes ->> 'liberada_em')::timestamptz), 'data não registrada') || '.', a.quem, a.em, 1::numeric
      from public.rv_auditoria a
     where a.em >= p_de and a.em < p_ate and a.tabela = 'rv_revisoes' and a.op = 'update'
       and a.antes ->> 'situacao' = 'liberada' and a.depois ->> 'situacao' = 'em_revisao';

  when 'conteudo_liberada' then
    return query
    select 'b' || b.id, null::text, 'Conteúdo de vistoria liberada mudou · ' || coalesce(r.codigo_rv, 'sem código'), 'A cópia anterior está guardada.', null::text, b.criado_em, 1::numeric
      from public.rv_laudo_backups b left join public.rv_revisoes r on r.vistoria_id = b.vistoria_id
     where b.criado_em >= p_de and b.criado_em < p_ate and b.motivo = 'diario'
       and exists (select 1 from public.rv_laudo_backups c where c.vistoria_id = b.vistoria_id and c.criado_em < b.criado_em - interval '1 hour');

  ---------------------------------------------------------------- dinheiro
  when 'preco_alterado' then
    return query
    select 'p' || a.id, null::text, case when a.tabela like 'portal_repasse%' then 'Repasse de vistoriador alterado' else 'Preço de imobiliária alterado' end,
           case a.tabela when 'portal_imobiliarias' then 'Imobiliária: ' || coalesce(a.depois ->> 'nome', a.chave) else 'Registro: ' || coalesce(a.chave, '') end
             || case when a.op = 'delete' then ' (removido)' when a.op = 'insert' then ' (novo)' else '' end
             || case when a.tabela = 'portal_repasse' then format('. Antes: %s. Depois: %s', coalesce(a.antes ->> 'valor', 'nenhum'), coalesce(a.depois ->> 'valor', 'nenhum')) else '' end || '.', a.quem, a.em, 1::numeric
      from public.portal_auditoria a
     where a.em >= p_de and a.em < p_ate
       and (a.tabela = 'portal_imobiliarias' and a.op = 'update' and a.campos && array['precos', 'moveis']
            or a.tabela = 'portal_precos_hist'
            or a.tabela = 'portal_repasse' and (a.op <> 'update' or a.campos && array['valor', 'ate_m2', 'tipo', 'regiao']))
    union all
    select 't:' || t.regiao || ':' || extract(epoch from t.atualizado)::bigint, null, 'Preço de telhado alterado', 'Região: ' || t.regiao || '.', t.por, t.atualizado, 1
      from public.portal_telhado_precos t where t.atualizado >= p_de and t.atualizado < p_ate;

  when 'cadastro_financeiro' then
    return query
    select 'p' || a.id, null::text, case a.tabela when 'portal_imobiliarias' then 'Dados financeiros de imobiliária alterados' else 'Configuração de recebimento alterada' end,
           case a.tabela when 'portal_imobiliarias' then 'Imobiliária: ' || coalesce(a.depois ->> 'nome', a.chave) || '. ' else '' end
             || 'Campos: ' || coalesce((select string_agg(case c when 'email_fin' then 'e-mail financeiro' when 'cnpj' then 'CNPJ' when 'asaas_cliente' then 'cadastro de recebimento' when 'modo_cobranca' then 'forma de pagamento' else c end, ', ')
                 from unnest(a.campos) c where a.tabela <> 'portal_imobiliarias' or c in ('cnpj', 'email_fin', 'asaas_cliente', 'modo_cobranca')), 'cadastro inteiro') || '.', a.quem, a.em, 1::numeric
      from public.portal_auditoria a
     where a.em >= p_de and a.em < p_ate
       and (a.tabela = 'portal_imobiliarias' and a.op = 'update' and a.campos && array['cnpj', 'email_fin', 'asaas_cliente', 'modo_cobranca'] or a.tabela = 'portal_cobranca_cfg');

  when 'pix_alterado' then
    return query
    select md5(d.o_objeto) || ':' || to_char(p_ate at time zone tz, 'YYYY-MM-DD HH24'), null::text, 'Pix ou conta bancária alterada',
           format('Cadastro %s: %s.', case when d.o_antes is null then 'novo' when d.o_depois is null then 'removido' else 'alterado' end, d.o_objeto),
           coalesce((select m.atualizado_por from public.portal_membros_dados m where 'vistoriador ' || lower(m.email) = d.o_objeto), 'não identificado'), p_ate, 1::numeric
      from public.rv_sentinela_diferencas('pix', array['pix']) d;

  when 'dinheiro_sem_registro' then
    return query
    select md5(d.o_objeto) || ':' || to_char(p_ate at time zone tz, 'YYYY-MM-DD HH24'), null::text, 'Preço ou configuração mudou sem registro de autor',
           'Registro: ' || d.o_objeto || '.', 'acesso direto ao banco ou rotina automática', p_ate, 1::numeric
      from public.rv_sentinela_diferencas('dinheiro', array['dinheiro']) d
     where d.o_antes is not null
       and not exists (select 1 from public.portal_auditoria a where a.em >= p_de - interval '1 hour' and a.tabela = split_part(d.o_objeto, ':', 1));

  when 'fechamento_alterado' then
    return query
    select a.chave || ':' || (a.em at time zone tz)::date, case when bool_or((a.antes ->> 'aprovado')::boolean) then 'alta' else 'media' end,
           case when bool_or((a.antes ->> 'aprovado')::boolean) then 'Fechamento já aprovado foi alterado' else 'Fechamento já enviado foi alterado' end,
           format('Fechamento %s, imobiliária %s. %s alteração(ões) no dia. Total antes: %s reais. Total agora: %s reais.', split_part(a.chave, '|', 1), split_part(a.chave, '|', 2), count(*),
                  coalesce((array_agg(a.antes ->> 'total' order by a.em, a.id))[1], 'sem valor'), coalesce((array_agg(a.depois ->> 'total' order by a.em desc, a.id desc))[1], 'sem valor')),
           string_agg(distinct a.quem, ', '), max(a.em), count(*)::numeric
      from public.portal_auditoria a
     where a.em >= v_dia and a.em < p_ate and a.tabela = 'portal_lotes'
       and (a.op = 'delete' or a.op = 'update' and a.campos && array['total', 'desconto_valor', 'desconto_portal', 'desconto_pct', 'pix', 'vencimento', 'cobranca'])
       and (coalesce((a.antes ->> 'liberado')::boolean, false) or coalesce((a.antes ->> 'aprovado')::boolean, false))
     group by a.chave, (a.em at time zone tz)::date having max(a.em) >= p_de;

  when 'fechamento_linhas' then
    return query
    select h.op || ':' || md5(coalesce(h.quem, '')) || ':' || to_char(h.em at time zone tz, 'YYYY-MM-DD HH24'), null::text,
           case h.op when 'delete' then 'Vistoria retirada do fechamento' else 'Muitas linhas do fechamento alteradas' end,
           format('%s linha(s). Mês: %s. Imobiliária: %s.', count(*), string_agg(distinct h.mes, ', '), string_agg(distinct h.imob_id, ', ')), h.quem, max(h.em), count(*)::numeric
      from public.portal_vistorias_hist h
     where h.em >= date_trunc('hour', p_de) and h.em < p_ate
     group by h.op, h.quem, to_char(h.em at time zone tz, 'YYYY-MM-DD HH24') having max(h.em) >= p_de and (h.op = 'delete' or count(*) >= p_limite);

  when 'fechamento_fora' then
    return query
    select l.mes || '|' || l.imob_id, null::text, 'Fechamento com valor fora do comum',
           format('Fechamento %s, imobiliária %s: %s reais. A média dos meses anteriores é %s reais.', l.mes, l.imob_id, l.total, round(m.media)), l.fechado_por, l.fechado_em, 1::numeric
      from public.portal_lotes l
      cross join lateral (select avg(a.total) as media, count(*) as n from public.portal_lotes a
                           where a.imob_id = l.imob_id and a.mes < l.mes and a.total > 0 and a.mes >= to_char((l.mes || '-01')::date - interval '3 months', 'YYYY-MM')) m
     where l.fechado_em >= p_de and l.fechado_em < p_ate and m.n >= 2 and l.total >= p_limite * m.media and l.total - m.media >= 1000;

  ---------------------------------------------------------------- operação
  when 'cron_falhando' then
    -- a tabela não tem índice por data: anda pelo número da execução (cerca de 20 mil por dia)
    select max(d.runid) - greatest(3000, ceil(extract(epoch from now() - p_de) / 86400 * 30000))::bigint into v_piso from cron.job_run_details d;
    return query
    with e as (
      select coalesce(j.jobname, 'rotina ' || d.jobid) as nome, count(*) as total, count(*) filter (where d.status = 'failed') as falhas,
             (array_agg(d.status order by d.runid desc))[1] as ultima, max(d.start_time) filter (where d.status = 'failed') as em,
             (array_agg(left(split_part(d.return_message, E'\n', 1), 160) order by d.runid desc) filter (where d.status = 'failed'))[1] as msg
        from cron.job_run_details d left join cron.job j on j.jobid = d.jobid
       where d.runid > v_piso and d.start_time >= p_de and d.start_time < p_ate and d.status in ('failed', 'succeeded')
       group by 1),
    f as (select * from e where e.falhas >= p_limite or (e.falhas > 0 and e.total <= 2 and e.ultima = 'failed'))
    select f.nome, null::text, 'Rotina automática falhando · ' || f.nome, format('%s falha(s) em %s execuções. Erro: %s', f.falhas, f.total, coalesce(f.msg, 'sem mensagem')), 'agendador do banco', f.em, f.falhas::numeric
      from f where (select count(*) from f) < 5
    union all
    select 'geral', null, 'Várias rotinas automáticas falhando ao mesmo tempo', format('%s rotinas: %s.', count(*), string_agg(f.nome, ', ' order by f.nome)), 'agendador do banco', max(f.em), count(*)
      from f having count(*) >= 5;

  when 'chamada_falhando' then
    -- o banco guarda as respostas por cerca de 6 h e não guarda o endereço chamado
    return query
    select md5(h.cod || h.msg), null::text, 'Rotina interna recebendo erro repetido',
           format('%s respostas com erro %s em 1 hora. Resposta: %s', count(*), h.cod, h.msg), 'rotina automática', max(h.created), count(*)::numeric
      from (select x.created, coalesce(x.status_code::text, 'sem resposta') as cod, coalesce(nullif(left(x.content, 80), ''), left(x.error_msg, 80), 'vazia') as msg
              from net._http_response x where x.created >= p_ate - interval '1 hour' and x.created < p_ate and (x.status_code >= 400 or x.status_code is null)) h
     group by h.cod, h.msg having count(*) >= p_limite;

  when 'email_parado' then
    return query
    with p as (
      select e.criado_em from public.portal_emails e where e.status in ('pendente', 'enviando') and e.criado_em < p_ate - make_interval(mins => p_limite::integer) and e.criado_em > p_ate - interval '7 days'
      union all
      select e.criado_em from public.rv_emails e where e.status in ('pendente', 'enviando') and e.criado_em < p_ate - make_interval(mins => p_limite::integer) and e.criado_em > p_ate - interval '7 days')
    select 'fila', null::text, 'Fila de e-mails parada', format('%s e-mail(s) esperando desde %s.', count(*), public.rv_sentinela_hora(min(p.criado_em))), 'envio de e-mail', min(p.criado_em), count(*)::numeric
      from p having count(*) > 0;

  when 'email_recusado' then
    return query
    select md5(lower(e.para)) || ':' || (max(e.criado_em) at time zone tz)::date, null::text, 'E-mail recusado', format('%s tentativa(s) para %s.', count(*), lower(e.para)), null::text, max(e.criado_em), count(*)::numeric
      from (select a.para, a.criado_em from public.portal_emails a where a.status = 'erro' and a.tentativas >= 3 and a.criado_em >= p_de - interval '1 hour' and a.criado_em < p_ate
            union all
            select a.para, a.criado_em from public.rv_emails a where a.status = 'erro' and a.tentativas >= 3 and a.erro !~ 'não recebe e-mails' and a.criado_em >= p_de - interval '1 hour' and a.criado_em < p_ate) e
     group by lower(e.para);

  when 'integracao_falha' then
    return query
    select md5(s.origem || s.destino || s.assunto || coalesce(s.detalhe ->> 'arquivo', '') || coalesce(left(s.detalhe ->> 'erro', 60), '')), null::text,
           'Integração com erro · ' || coalesce(s.detalhe ->> 'arquivo', s.origem || ' para ' || s.destino),
           format('%s ocorrência(s). Assunto: %s. Erro: %s', count(*), s.assunto, coalesce(left(s.detalhe ->> 'erro', 60), 'sem detalhe')), s.origem, max(s.em), 1::numeric
      from public.portal_sync_log s where s.em >= p_de and s.em < p_ate and s.ok = false
     group by s.origem, s.destino, s.assunto, s.detalhe ->> 'arquivo', left(s.detalhe ->> 'erro', 60);

  when 'custo_ia' then
    return query
    with g as (select (c.em at time zone tz)::date as dia, sum(c.custo_brl) as brl from public.rv_ia_custos c where c.em >= v_dia - interval '14 days' and c.em < p_ate group by 1)
    select 'dia:' || h.dia, null::text, 'Gasto com inteligência artificial acima do normal',
           format('Dia %s: %s reais. A média dos 14 dias anteriores é %s reais por dia.', to_char(h.dia, 'DD/MM/YYYY'), to_char(h.brl, 'FM999990D00'), to_char(m.media, 'FM999990D00')), 'uso do sistema', least(p_ate, now()), round(h.brl)
      from g h cross join lateral (select avg(a.brl) as media, count(*) as n from g a where a.dia < h.dia and a.dia >= h.dia - 14 and a.brl >= 1) m
     where h.dia >= (p_de at time zone tz)::date and m.n >= 5 and h.brl >= 30 and h.brl >= p_limite * m.media;

  when 'orcamento_ia' then
    return query
    select a.chave, a.gravidade, 'Orçamento mensal da inteligência artificial perto do fim', replace(a.texto, 'R$ ', ''), 'uso do sistema', now(), 1::numeric from public.rv_ia_orcamento_alertas() a;

  when 'erro_app' then
    return query
    with e as (
      select public.rv_sentinela_assinatura(x.erro) as ass, lower(coalesce(x.email, x.aparelho, '?')) as pessoa, x.versao, x.criado_em
        from public.app_erros x
       where x.criado_em >= p_ate - interval '15 days' and x.criado_em < p_ate and x.erro !~* '^(telemetria|sem internet|sem conex|sem login|o painel demorou|handshake|sem token)')
    select md5(e.ass), null::text, 'Erro novo do aplicativo em vários celulares', format('%s pessoas em 24 h. Versões: %s. Erro: %s', count(distinct e.pessoa), string_agg(distinct e.versao, ', '), e.ass), 'aplicativo', max(e.criado_em), count(distinct e.pessoa)::numeric
      from e where e.criado_em >= p_ate - interval '24 hours'
     group by e.ass
    having count(distinct e.pessoa) >= p_limite and not exists (select 1 from e v where v.ass = e.ass and v.criado_em < p_ate - interval '24 hours');

  when 'backup_atrasado' then
    return query
    select 'backup', null::text, 'Cópia de segurança semanal atrasada', 'Última cópia: ' || coalesce(public.rv_sentinela_hora(max(s.em)), 'nenhuma registrada') || '.', 'rotina do Google Drive', max(s.em), 1::numeric
      from public.rv_seguranca_eventos s where s.tipo = 'backup_semanal' and s.em < p_ate
    having coalesce(max(s.em), '-infinity') < p_ate - make_interval(days => p_limite::integer);

  when 'vistoria_perdida', 'fotos_pendentes', 'defeito_vistoria' then
    -- reaproveita os alertas do painel, que hoje aparecem só no sino do portal
    return query
    select n.ref, null::text,
           case p_regra when 'vistoria_perdida' then 'Fotos no servidor sem a vistoria' when 'fotos_pendentes' then 'Fotos de vistoria não chegaram' else 'Vistoria com item sem foto ou texto de preenchimento' end
             || coalesce(' · ' || max(r.codigo_rv), ''),
           case p_regra when 'vistoria_perdida' then coalesce(substring(max(n.texto) from '([0-9]+ fotos)'), 'As fotos') || ' chegaram, mas os dados da vistoria continuam só no celular.'
                        when 'fotos_pendentes' then coalesce(substring(max(n.texto) from '^([0-9]+ de [0-9]+)'), 'Algumas') || ' fotos ainda não chegaram. Endereço: ' || coalesce(max(v.endereco), 'não informado') || '.'
                        else 'Endereço: ' || coalesce(max(v.endereco), 'não informado') || '.' end,
           coalesce(max(v.vistoriador_email), max(f.email)), max(n.criado_em), 1::numeric
      from public.portal_notificacoes n
      cross join lateral (select case when n.ref ~ '^[0-9a-f]{8}-[0-9a-f-]{27}$' then n.ref::uuid end as id) u
      left join public.app_vistorias v on v.id = u.id
      left join public.rv_revisoes r on r.vistoria_id = u.id
      left join lateral (select x.vistoriador_email as email from public.app_fotos x where p_regra = 'vistoria_perdida' and x.vistoria_id = u.id limit 1) f on true
     where n.criado_em >= p_de and n.criado_em < p_ate and n.para = 'equipe'
       and case p_regra when 'vistoria_perdida' then n.titulo like 'VISTORIA PERDIDA%' or n.titulo like 'FOTOS SEM VISTORIA%' when 'fotos_pendentes' then n.titulo like 'FOTOS PENDENTES%' else n.titulo like 'DEFEITO NO LAUDO%' end
     group by n.ref;

  when 'nao_subiram' then
    return query
    select 'dia:' || (n.criado_em at time zone tz)::date, null::text, max(substring(n.titulo from '^[0-9]+')::integer) || ' vistoria(s) não subiram',
           left((array_agg(split_part(n.texto, E'\n\n', 2) order by n.id desc))[1], 3000), 'ver a lista', max(n.criado_em), max(substring(n.titulo from '^[0-9]+')::numeric)
      from public.portal_notificacoes n
     where n.criado_em >= v_dia and n.criado_em < p_ate and n.para = 'equipe' and n.titulo like '% NAO SUBIRAM'
     group by (n.criado_em at time zone tz)::date having max(n.criado_em) >= p_de;

  when 'sentinela_parado' then
    return query
    select 'regra:' || r.chave, 'media'::text, 'Regra do sentinela com erro · ' || r.nome, 'A regra falhou ' || r.erros_seguidos || ' vezes seguidas. Erro: ' || coalesce(left(r.ultimo_erro, 200), '') , 'sentinela', p_ate, 1::numeric
      from public.rv_sentinela_regras r where r.erros_seguidos >= 3;
  else
    raise exception 'Regra desconhecida: %', p_regra;
  end case;
end $$;

-- 5) Gravação das ocorrências --------------------------------------------------------------------------------------------
create or replace function public.rv_sentinela_registrar(p_regra text, p_chave text, p_gravidade text, p_titulo text, p_detalhe text, p_quem text, p_quando timestamptz, p_n numeric)
returns void language sql security definer set search_path to '' as $$
  insert into public.rv_sentinela_ocorrencias as o (regra, chave, gravidade, titulo, detalhe, quem, quando, contagem)
  select r.chave, p_chave, coalesce(p_gravidade, r.gravidade), left(p_titulo, 200), left(p_detalhe, 4000), left(p_quem, 300), p_quando, coalesce(p_n, 1)
    from public.rv_sentinela_regras r where r.chave = p_regra
  on conflict (regra, chave) do update set
    -- situação contínua que sumiu por mais de 24 h e voltou: episódio novo, com e-mail novo
    episodios       = o.episodios + case when (select r.continua from public.rv_sentinela_regras r where r.chave = o.regra) and o.ultima_vez < now() - interval '24 hours' then 1 else 0 end,
    email_em        = case when (select r.continua from public.rv_sentinela_regras r where r.chave = o.regra) and o.ultima_vez < now() - interval '24 hours' then null else o.email_em end,
    contagem        = case when (select r.continua from public.rv_sentinela_regras r where r.chave = o.regra) and o.ultima_vez < now() - interval '24 hours' then excluded.contagem else greatest(o.contagem, excluded.contagem) end,
    gravidade       = case when public.rv_sentinela_peso(excluded.gravidade) > public.rv_sentinela_peso(o.gravidade) then excluded.gravidade else o.gravidade end,
    titulo = excluded.titulo, detalhe = excluded.detalhe, quem = coalesce(excluded.quem, o.quem), quando = excluded.quando, ultima_vez = now() $$;

-- 6) E-mail --------------------------------------------------------------------------------------------------------------
create or replace function public.rv_sentinela_email(p_assunto text, p_texto text, p_tipo text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  insert into public.portal_emails (para, assunto, texto, origem, setor)
  select d, left(p_assunto, 200), p_texto, 'seguranca:sentinela', 'suporte'
    from (select distinct lower(btrim(x)) as d from public.rv_sentinela_config c, unnest(c.destinatarios) x where c.id = 1) t;
  insert into public.rv_sentinela_envios (tipo) values (p_tipo);
end $$;

create or replace function public.rv_sentinela_texto(p_id bigint) returns text
language sql stable security definer set search_path to '' as $$
  select 'O QUE HOUVE' || E'\n' || o.titulo || E'\n' || coalesce(o.detalhe, '')
      || E'\n\nQUANDO\n' || public.rv_sentinela_hora(coalesce(o.quando, o.primeira_vez))
      || E'\n\nQUEM\n' || coalesce(o.quem, 'não identificado')
      || E'\n\nONDE CONFERIR\n' || r.onde
      || E'\n\nO QUE FAZER\n' || r.fazer
      || case when o.email_em is not null then E'\n\nEste aviso já tinha sido enviado em ' || public.rv_sentinela_hora(o.email_em) || ' e a situação piorou: de ' || coalesce(o.email_contagem, 0) || ' para ' || o.contagem || '.' else '' end
      || E'\n\nOcorrência nº ' || o.id || ', gravidade ' || case o.gravidade when 'media' then 'média' else o.gravidade end
      || '. A mesma ocorrência não gera outro e-mail, a menos que piore.'
    from public.rv_sentinela_ocorrencias o join public.rv_sentinela_regras r on r.chave = o.regra where o.id = p_id $$;

create or replace function public.rv_sentinela_enviar() returns integer
language plpgsql security definer set search_path to '' as $$
declare c public.rv_sentinela_config; o record; v_vagas integer; v_n integer := 0; v_ids bigint[]; v_lista text; v_total integer;
begin
  select * into c from public.rv_sentinela_config where id = 1;
  if not c.ligado or cardinality(c.destinatarios) = 0 then return 0; end if;
  -- guarda 1 vaga para o e-mail de excedente
  select c.teto_hora - 1 - count(*) into v_vagas from public.rv_sentinela_envios e where e.em > now() - interval '1 hour' and e.tipo = 'individual';
  for o in
    select x.id, x.titulo, x.gravidade from public.rv_sentinela_ocorrencias x join public.rv_sentinela_regras r on r.chave = x.regra
     where r.aviso = 'na_hora'
       and (x.email_em is null
            or x.email_em < now() - interval '1 hour' and x.ultima_vez >= now() - interval '1 hour'
               and (x.contagem >= 2 * x.email_contagem and x.contagem >= x.email_contagem + 2
                    or public.rv_sentinela_peso(x.gravidade) > public.rv_sentinela_peso(x.email_gravidade)))
     order by public.rv_sentinela_peso(x.gravidade) desc, x.id
  loop
    if v_n < v_vagas then
      perform public.rv_sentinela_email(
        'Sentinela · ' || case o.gravidade when 'alta' then 'ALTA' when 'media' then 'MÉDIA' else 'BAIXA' end || ' · ' || o.titulo, public.rv_sentinela_texto(o.id), 'individual');
      update public.rv_sentinela_ocorrencias x set email_em = now(), email_contagem = x.contagem, email_gravidade = x.gravidade, email_tipo = 'individual' where x.id = o.id;
      v_n := v_n + 1;
    else
      v_ids := array_append(v_ids, o.id);
    end if;
  end loop;
  if v_ids is not null and not exists (select 1 from public.rv_sentinela_envios e where e.em > now() - interval '1 hour' and e.tipo = 'excedente') then
    v_total := cardinality(v_ids);
    select string_agg(format('%s) [%s] %s · %s · %s', t.k, upper(x.gravidade), x.titulo, public.rv_sentinela_hora(coalesce(x.quando, x.primeira_vez)), coalesce(x.quem, 'não identificado')), E'\n' order by t.k)
      into v_lista from unnest(v_ids[1:50]) with ordinality t (id, k) join public.rv_sentinela_ocorrencias x on x.id = t.id;
    perform public.rv_sentinela_email('Sentinela · mais ' || v_total || ' ocorrências nesta hora',
      'Houve mais ocorrências do que o limite de ' || c.teto_hora || ' e-mails por hora. Para o provedor não bloquear o envio, as demais estão reunidas aqui, das mais graves para as menos graves:'
      || E'\n\n' || v_lista || case when v_total > 50 then E'\n' || format('e mais %s, que estão registradas no banco.', v_total - 50) else '' end
      || E'\n\nMuitas ocorrências juntas costumam ter a mesma causa. Comece pela primeira da lista.', 'excedente');
    update public.rv_sentinela_ocorrencias x set email_em = now(), email_contagem = x.contagem, email_gravidade = x.gravidade, email_tipo = 'excedente' where x.id = any (v_ids);
    v_n := v_n + 1;
  end if;
  return v_n;
end $$;

-- 7) Varredura (agendada) ------------------------------------------------------------------------------------------------
create or replace function public.rv_sentinela_varrer() returns jsonb
language plpgsql security definer set search_path to '' as $$
declare c public.rv_sentinela_config; r record; o record; v_de timestamptz; v_t timestamptz; v_ini timestamptz := clock_timestamp();
        v_achados integer := 0; v_emails integer := 0; v_erros integer := 0; v_parou boolean := false; v_grupo text; v_tipos text[];
begin
  select * into c from public.rv_sentinela_config where id = 1;
  if not coalesce(c.ligado, false) then return jsonb_build_object('ligado', false); end if;
  if not pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended('rv_sentinela', 0)) then return jsonb_build_object('ocupado', true); end if;
  -- volta 30 min para não perder nada gravado no meio da varredura anterior; nunca antes de ter sido ligado
  v_de := greatest(c.ativado_em, coalesce(c.ultima_ok, c.ativado_em) - interval '30 minutes');
  for r in select * from public.rv_sentinela_regras x where x.aviso <> 'desligada' order by (x.chave = 'sentinela_parado'), x.chave loop
    if clock_timestamp() - v_ini > interval '15 seconds' then v_parou := true; exit; end if;   -- nunca pesa no banco
    v_t := clock_timestamp();
    begin
      for o in select * from public.rv_sentinela_detectar(r.chave, v_de, now(), r.limite) loop
        perform public.rv_sentinela_registrar(r.chave, o.o_chave, o.o_gravidade, o.o_titulo, o.o_detalhe, o.o_quem, o.o_quando, o.o_n);
        v_achados := v_achados + 1;
      end loop;
      v_grupo := case r.chave when 'banco_alterado' then 'banco' when 'funcao_aberta' then 'aberta' when 'exclusao_massa' then 'linhas' when 'pix_alterado' then 'pix' when 'dinheiro_sem_registro' then 'dinheiro' end;
      if v_grupo is not null then
        v_tipos := case v_grupo when 'banco' then array['funcao', 'politica', 'permissao', 'gatilho', 'rotina'] else array[v_grupo] end;
        perform public.rv_sentinela_fotografar(v_grupo, v_tipos);
      end if;
      update public.rv_sentinela_regras x set ultimo_ms = (extract(epoch from clock_timestamp() - v_t) * 1000)::integer, erros_seguidos = 0, ultimo_erro = null where x.chave = r.chave;
    exception when query_canceled or others then
      v_erros := v_erros + 1;
      update public.rv_sentinela_regras x set erros_seguidos = x.erros_seguidos + 1, ultimo_erro = left(sqlerrm, 300) where x.chave = r.chave;
    end;
  end loop;
  begin
    v_emails := public.rv_sentinela_enviar();
    -- fila de e-mail parada: o próprio aviso por e-mail não sairia; avisa também no sino do portal, 1 vez a cada 6 h
    if exists (select 1 from public.rv_sentinela_ocorrencias x where x.regra = 'email_parado' and x.ultima_vez >= now() - interval '1 minute')
       and not exists (select 1 from public.portal_notificacoes n where n.ref = 'sentinela:email_parado' and n.criado_em > now() - interval '6 hours') then
      perform public.rv_avisar_masters('Sentinela: fila de e-mails parada', 'Os e-mails não estão saindo, nem os avisos do sentinela. Encaminhe para o suporte do sistema.', 'avisos', 'sentinela:email_parado');
    end if;
  exception when query_canceled or others then
    v_erros := v_erros + 1;
    update public.rv_sentinela_config set ultimo_erro = left('envio: ' || sqlerrm, 300) where id = 1;
  end;
  update public.rv_sentinela_config set ultima_varredura = now(), ultima_ok = case when v_parou then ultima_ok else now() end,
         ultima_ms = (extract(epoch from clock_timestamp() - v_ini) * 1000)::integer, ultimo_erro = case when v_parou then 'varredura demorou demais e parou no meio' when v_erros = 0 then null else ultimo_erro end where id = 1;
  return jsonb_build_object('achados', v_achados, 'emails', v_emails, 'erros', v_erros, 'incompleta', v_parou);
end $$;

-- 8) Vigia do sentinela e resumo diário (agendamento separado) -------------------------------------------------------------
create or replace function public.rv_sentinela_vigiar() returns jsonb
language plpgsql security definer set search_path to '' as $$
declare c public.rv_sentinela_config; v_agora timestamp := now() at time zone 'America/Sao_Paulo'; v_parado boolean; v_resumo text; v_abertas text; v_qtd integer; v_fez boolean := false;
begin
  select * into c from public.rv_sentinela_config where id = 1;
  if not coalesce(c.ligado, false) then return jsonb_build_object('ligado', false); end if;
  v_parado := coalesce(c.ultima_ok, c.ativado_em) < now() - interval '45 minutes';
  if v_parado then
    perform public.rv_sentinela_registrar('sentinela_parado', 'varredura', 'alta', 'O sentinela parou de vigiar',
      'Última varredura completa: ' || coalesce(public.rv_sentinela_hora(c.ultima_ok), 'nenhuma') || '. ' || coalesce('Erro: ' || c.ultimo_erro || '. ', '') || 'Enquanto isso, os outros avisos podem não chegar.', 'sentinela', now(), 1);
    perform public.rv_sentinela_enviar();
  end if;
  if extract(hour from v_agora) >= c.resumo_hora and c.ultimo_resumo is distinct from v_agora::date and cardinality(c.destinatarios) > 0 then
    select count(*), string_agg(t.linha, E'\n' order by t.peso desc, t.n desc) into v_qtd, v_resumo
      from (select format('%s: %s', r.nome, count(*)) || case when r.aviso = 'resumo' then format(' (total medido: %s)', sum(o.contagem)) else '' end as linha, max(public.rv_sentinela_peso(o.gravidade)) as peso, count(*) as n
              from public.rv_sentinela_ocorrencias o join public.rv_sentinela_regras r on r.chave = o.regra
             where o.ultima_vez > now() - interval '24 hours' and (not r.continua or o.primeira_vez > now() - interval '24 hours') and (r.aviso <> 'resumo' or o.resumo_em is null) group by r.chave, r.nome, r.aviso) t;
    select string_agg(format('%s (desde %s)', o.titulo, public.rv_sentinela_hora(o.primeira_vez)), E'\n' order by o.id) into v_abertas
      from public.rv_sentinela_ocorrencias o join public.rv_sentinela_regras r on r.chave = o.regra where r.continua and o.ultima_vez > now() - interval '24 hours';
    perform public.rv_sentinela_email('Sentinela · resumo de ' || to_char(v_agora, 'DD/MM/YYYY'),
      case when v_parado then 'ATENÇÃO: o sentinela está parado. Última varredura completa: ' || coalesce(public.rv_sentinela_hora(c.ultima_ok), 'nenhuma') || '.' else 'O sentinela está funcionando. Última varredura: ' || public.rv_sentinela_hora(c.ultima_ok) || '.' end
      || E'\n\nNAS ÚLTIMAS 24 HORAS\n' || coalesce(v_resumo, 'Nada suspeito.') || E'\n\nAINDA EM ABERTO\n' || coalesce(v_abertas, 'Nada em aberto.')
      || E'\n\nEste resumo chega todo dia. Se um dia ele não chegar, o sentinela ou o envio de e-mail parou: avise o suporte do sistema.', 'resumo');
    update public.rv_sentinela_ocorrencias o set resumo_em = now() where o.resumo_em is null;
    update public.rv_sentinela_config set ultimo_resumo = v_agora::date where id = 1;
    v_fez := true;
  end if;
  return jsonb_build_object('parado', v_parado, 'resumo', v_fez);
end $$;

-- 9) Ligar (só pelo banco) e leitura para gestor -----------------------------------------------------------------------------
create or replace function public.rv_sentinela_ligar(p_destinatarios text[]) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare g record;
begin
  if coalesce(cardinality(p_destinatarios), 0) = 0 or exists (select 1 from unnest(p_destinatarios) x where x is null or btrim(x) !~ '^[^@\s<>]+@[^@\s<>]+\.[^@\s<>]+$') then
    raise exception 'Informe ao menos um e-mail válido.';
  end if;
  -- fotografa o estado de agora: só o que mudar daqui em diante vira aviso
  for g in select * from (values ('banco', array['funcao', 'politica', 'permissao', 'gatilho', 'rotina']), ('aberta', array['aberta']), ('linhas', array['linhas']), ('pix', array['pix']), ('dinheiro', array['dinheiro'])) x (grupo, tipos) loop
    perform public.rv_sentinela_fotografar(g.grupo, g.tipos);
  end loop;
  update public.rv_sentinela_config set destinatarios = p_destinatarios, ligado = true, ativado_em = now(), ultima_ok = null, ultimo_erro = null where id = 1;
  return jsonb_build_object('ligado', true, 'destinatarios', cardinality(p_destinatarios), 'regras', (select count(*) from public.rv_sentinela_regras where aviso <> 'desligada'));
end $$;

create or replace function public.rv_sentinela_lista(p_dias integer default 7, p_limite integer default 200) returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object(
    'situacao', (select jsonb_build_object('ligado', c.ligado, 'ultima_varredura', c.ultima_varredura, 'ultima_ok', c.ultima_ok, 'ultimo_erro', c.ultimo_erro) from public.rv_sentinela_config c where c.id = 1),
    'ocorrencias', coalesce((select jsonb_agg(to_jsonb(t) order by t.ultima_vez desc) from (
        select o.id, o.regra, r.grupo, r.nome, o.gravidade, o.titulo, o.detalhe, o.quem, o.quando, o.primeira_vez, o.ultima_vez, o.contagem, o.episodios, o.email_em, r.onde, r.fazer
          from public.rv_sentinela_ocorrencias o join public.rv_sentinela_regras r on r.chave = o.regra
         where o.ultima_vez > now() - make_interval(days => least(greatest(coalesce(p_dias, 7), 1), 365)) order by o.ultima_vez desc limit least(greatest(coalesce(p_limite, 200), 1), 1000)) t), '[]'::jsonb));
end $$;

-- 10) Permissões: ninguém executa pela API, menos a leitura por gestor (a própria função confere) ----------------------------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as s from pg_catalog.pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'rv\_sentinela\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role', f.s);
  end loop;
end $$;
grant execute on function public.rv_sentinela_lista(integer, integer) to authenticated;

commit;
