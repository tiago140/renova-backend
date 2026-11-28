-- Pacote de 28/11/2026 (tarde), já aplicado no banco pelas migrações de mesmo nome (histórico do Supabase):
--   consideracoes_constatacao_objetivo  → rv_personalizacao_padrao(): abertura da constatação com o objetivo da vistoria.
--   constatacao_sem_contestacao         → constatação sem parágrafo de prazo; rv_garantir_links_laudo não cria link de
--                                         contestação em constatação; links de contestação de constatação nunca usados: cancelados.
--   agendar_mesmo_dia_so_renova         → rv_imob_agendar, rv_imob_editar_agendamento e rv_agendar_da_rescisao: quem não é
--                                         do time Renova só agenda a partir de amanhã.
--   vistoria_orcamento_fixin            → tabela rv_vistoria_orcamentos (abaixo).
--   contestacao_entrada_no_app          → rv_contestacao_entrada_texto(ids): texto para a observação do agendamento de saída.

create table if not exists public.rv_vistoria_orcamentos (
  vistoria_id uuid primary key references public.app_vistorias(id) on delete cascade,
  fixin jsonb not null default '{}'::jsonb,   -- {id, numero, status, status_txt, total, pdf_url, prazo_dias, erro, pedido_em, consultado_em}
  itens integer not null default 0,           -- reparos enviados no pedido
  pedido_por text,
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
alter table public.rv_vistoria_orcamentos enable row level security;
-- política rv_vistoria_orcamentos_gestor: select para authenticated quando app_eh_gestor(). Gravação só pela função devolucao.
