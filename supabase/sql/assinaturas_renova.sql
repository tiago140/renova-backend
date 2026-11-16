-- Assinaturas da Renova e do(s) vistoriador(es) no laudo (Tiago, 16/11/2026).
-- A folha ASSINATURAS ganha, além das partes do contrato: um bloco por vistoriador (assinado quando ele concluiu a
-- vistoria no app, com a conta dele) e um bloco da Renova Vistorias (assinado na liberação do laudo). É automático.
-- Por laudo, a equipe Renova pode desligar um ou outro: rv_revisoes.assinaturas = {"renova": bool, "vistoriador": bool}
-- (null ou chave ausente = sim). Mudou, o PDF é gerado de novo (entra no hash, painel/api/laudo_pdf.py).

alter table public.rv_revisoes add column if not exists assinaturas jsonb;
comment on column public.rv_revisoes.assinaturas is
  'Assinaturas automáticas no laudo: {"renova": bool, "vistoriador": bool}; null/ausente = sim.';

create or replace function public.rv_assinaturas_do_laudo(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
           'renova', coalesce((r.assinaturas ->> 'renova')::boolean, true),
           'vistoriador', coalesce((r.assinaturas ->> 'vistoriador')::boolean, true))
    from (select 1) x left join public.rv_revisoes r on r.vistoria_id = p_vistoria
   where public.app_eh_gestor()
$$;

create or replace function public.rv_alterar_assinaturas(p_vistoria uuid, p_renova boolean, p_vistoriador boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova pode alterar as assinaturas do laudo.' using errcode = '42501';
  end if;
  update public.rv_revisoes
     set assinaturas = jsonb_build_object('renova', coalesce(p_renova, true), 'vistoriador', coalesce(p_vistoriador, true))
   where vistoria_id = p_vistoria;
  if not found then
    raise exception 'Esta vistoria ainda não tem revisão.' using errcode = 'P0001';
  end if;
  return public.rv_assinaturas_do_laudo(p_vistoria);
end $$;

revoke all on function public.rv_assinaturas_do_laudo(uuid) from public, anon;
revoke all on function public.rv_alterar_assinaturas(uuid, boolean, boolean) from public, anon;
grant execute on function public.rv_assinaturas_do_laudo(uuid) to authenticated;
grant execute on function public.rv_alterar_assinaturas(uuid, boolean, boolean) to authenticated;
