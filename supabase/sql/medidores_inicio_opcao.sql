-- Medidores no início da vistoria como OPÇÃO (pedido do Tiago, 30/10/2026). Ligado (padrão, como era desde 27/10):
-- com a vistoria em andamento, os ambientes só abrem depois dos medidores (2 fotos, nº e leitura, ou "Não possui" /
-- "Sem acesso" com o motivo). Desligado: os ambientes abrem logo, e os medidores continuam obrigatórios para enviar
-- a vistoria. A equipe Renova liga/desliga em Ajustes; o app lê em rv_app_perfil e guarda a última resposta.
insert into public.rv_ajustes (chave, valor) values ('medidores_no_inicio', 'true'::jsonb)
on conflict (chave) do nothing;

create or replace function public.rv_app_perfil()
returns jsonb language sql stable security definer set search_path to '' as $$
  select jsonb_build_object(
    'email', nullif(public.app_meu_email(), ''),
    'master', public.rv_eh_master(),
    'gestor', coalesce(public.app_eh_gestor(), false),
    'pode_criar_vistoria', public.rv_eh_master(),
    'medidores_no_inicio', coalesce((select a.valor = 'true'::jsonb from public.rv_ajustes a
                                      where a.chave = 'medidores_no_inicio' and jsonb_typeof(a.valor) = 'boolean'), true))
$$;
