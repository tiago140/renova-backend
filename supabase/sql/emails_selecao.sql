-- E-mails só do que o Tiago escolher (26/11/2026): "pare com os e-mails desnecessários; envie somente contestação e
-- alguma coisa importante que eu selecionar". Cada e-mail da fila portal_emails ganha uma categoria; categoria
-- desligada = o e-mail fica registrado com status 'desligado' e nunca sai (o aviso dentro do portal continua).
-- A fila rv_emails (contestação) não passa por aqui: contestação sempre sai.
-- Escolha do Tiago em 26/11/2026: mantém financeiro, mensagens da rescisão, campanhas, resumo da operação e
-- fechamento/repasse do vistoriador; desliga "Vistoria confirmada", "Laudo liberado" e avisos avulsos.
-- Categoria nova que aparecer cai em "avisos" (desligada): só sai o que estiver ligado aqui.

create table if not exists public.rv_email_categorias (
  chave text primary key,
  rotulo text not null,
  ligado boolean not null default false,
  fixo boolean not null default false,   -- não pode ser desligado (contestação)
  atualizado_em timestamptz not null default now()
);
alter table public.rv_email_categorias enable row level security;

insert into public.rv_email_categorias (chave, rotulo, ligado, fixo) values
  ('contestacao', 'Contestação', true, true),
  ('financeiro', 'Financeiro (fechamento, lembretes, cobrança, boleto, pagamento)', true, false),
  ('rescisao', 'Mensagens da rescisão (inquilino/proprietário e partes)', true, false),
  ('campanha', 'Campanhas programadas', true, false),
  ('resumo_operacao', 'Resumo diário da operação', true, false),
  ('vistoriador', 'Vistoriador: fechamento, repasse, demonstrativo', true, false),
  ('teste', 'Teste de envio', true, false),
  ('vistoria_confirmada', 'Vistoria confirmada', false, false),
  ('laudo_liberado', 'Laudo liberado', false, false),
  ('avisos', 'Avisos avulsos e outros', false, false)
on conflict (chave) do update set rotulo = excluded.rotulo, ligado = excluded.ligado, fixo = excluded.fixo,
  atualizado_em = now();

create or replace function public.rv_email_categoria(p_origem text, p_assunto text, p_tab text)
returns text language sql stable set search_path to '' as $$
  select case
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

create or replace function public.rv_tg_email_selecao()
returns trigger language plpgsql security definer set search_path to '' as $$
declare v_cat text; v_lig boolean;
begin
  v_cat := public.rv_email_categoria(new.origem, new.assunto, new.tab);
  select c.ligado or c.fixo into v_lig from public.rv_email_categorias c where c.chave = v_cat;
  if not coalesce(v_lig, false) then
    new.status := 'desligado';
    new.erro := 'categoria desligada: ' || v_cat;
  end if;
  return new;
end $$;

drop trigger if exists rv_email_selecao on public.portal_emails;
create trigger rv_email_selecao before insert on public.portal_emails
  for each row execute function public.rv_tg_email_selecao();

-- o que ainda estava esperando para sair (ou para tentar de novo) e é de categoria desligada não sai mais
update public.portal_emails e
   set status = 'desligado', erro = 'categoria desligada: ' || public.rv_email_categoria(e.origem, e.assunto, e.tab)
 where e.status in ('pendente', 'erro')
   and not exists (select 1 from public.rv_email_categorias c
                    where c.chave = public.rv_email_categoria(e.origem, e.assunto, e.tab) and (c.ligado or c.fixo));

-- 01/12/2026 (Tiago): (1) quem é Financeiro (papel financeiro, ou ADM com a caixa Financeiro) não recebe e-mail
-- operacional (contestação, liberação, vistoria), só o financeiro; (2) imobiliária que não quer e-mail nenhum.
--   rv_email_sem_envio (imob_id, motivo, por, em): lista de quem não recebe nada. Entrou: imobiliaria-schiavinato.
--   rv_imob_emails_base(imob, grupo): a lista por grupo, com a regra nova do operacional (sem cair nos ADMs de reserva).
--   rv_imob_emails(imob, grupo): a mesma, devolvendo vazio para quem está em rv_email_sem_envio.
--   rv_email_bloqueado(email, origem) + gatilho rv_email_zz_sem_envio em portal_emails e rv_emails: trava final,
--     o e-mail fica registrado como 'desligado' (portal_emails) ou 'erro' com 3 tentativas (rv_emails) e não sai.
--   rv_contestacao_emails_enfileirar: a imobiliária recebe por rv_imob_emails(imob, 'operacional').
-- Título: função assuntoPadrao em email-envio ("Renova Vistorias | Assunto | Código", codificado em RFC 2047).
