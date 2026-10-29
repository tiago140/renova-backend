-- PDF do laudo: a versão passa a ser RESERVADA no banco antes do upload (antes: laudo_pdf.py fazia último+1 no
-- cliente, o upload sobrescrevia com upsert e rv_registrar_laudo_pdf recalculava max+1 — dois pedidos ao mesmo
-- tempo podiam gravar o mesmo arquivo ou registrar a versão errada).
--   * rv_laudos_pdf_reservas (vistoria_id, versao): cada versão é reservada uma vez só.
--   * rv_reservar_versao_laudo_pdf(p_vistoria_id, p_versao_sugerida, p_por) → integer: a sugerida se estiver livre,
--     senão a próxima livre (maior entre PDFs registrados e reservas + 1). Só chave de serviço.
--   * rv_registrar_laudo_pdf_v2(p_vistoria_id, p_versao, p_caminho, p_bytes, p_hash, p_gerado_por,
--     p_personalizacao_versao) → jsonb: só aceita versão reservada e ainda não usada, com caminho
--     "{vistoria}/v{versao}.pdf"; grava já com personalizacao_versao (sem UPDATE depois).
--   * rv_registrar_laudo_pdf (assinatura antiga) passa a ler a versão do caminho e delegar para a v2.
--   * índice único em rv_laudos_pdf(caminho) (conferido: nenhuma linha/duplicata hoje).
-- A Edge Function painel-laudo-dados reserva no upload_url (URL de upload com upsert: false) e registra pela v2.
-- Aditivo: tabela, funções e índice novos; CREATE OR REPLACE da função antiga (mesma assinatura).
-- Aplicado como migração "rv_laudo_pdf_versao_reservada".

create table if not exists public.rv_laudos_pdf_reservas (
  vistoria_id   uuid not null,
  versao        integer not null check (versao between 1 and 100000),
  reservado_em  timestamptz not null default now(),
  reservado_por text,
  usado_em      timestamptz,
  primary key (vistoria_id, versao)
);
alter table public.rv_laudos_pdf_reservas enable row level security;
revoke all on table public.rv_laudos_pdf_reservas from anon, authenticated;

create unique index if not exists rv_laudos_pdf_caminho_unico on public.rv_laudos_pdf (caminho);

create or replace function public.rv_reservar_versao_laudo_pdf(p_vistoria_id uuid, p_versao_sugerida integer default null,
                                                               p_por text default null)
 returns integer
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_prox integer;
  v integer;
begin
  perform public.rv_exigir_servico();
  if not exists (select 1 from public.app_vistorias x where x.id = p_vistoria_id) then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0002';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('rv_laudo|' || p_vistoria_id, 0));
  select greatest(coalesce((select max(l.versao) from public.rv_laudos_pdf l where l.vistoria_id = p_vistoria_id), 0),
                  coalesce((select max(r.versao) from public.rv_laudos_pdf_reservas r where r.vistoria_id = p_vistoria_id), 0)) + 1
    into v_prox;
  v := case when p_versao_sugerida is not null and p_versao_sugerida >= v_prox and p_versao_sugerida <= 100000
            then p_versao_sugerida else v_prox end;
  insert into public.rv_laudos_pdf_reservas (vistoria_id, versao, reservado_por)
  values (p_vistoria_id, v, nullif(p_por, ''));
  return v;
end $function$;
revoke execute on function public.rv_reservar_versao_laudo_pdf(uuid, integer, text) from public, anon, authenticated;
grant execute on function public.rv_reservar_versao_laudo_pdf(uuid, integer, text) to service_role;

create or replace function public.rv_registrar_laudo_pdf_v2(p_vistoria_id uuid, p_versao integer, p_caminho text,
                                                            p_bytes bigint, p_hash text, p_gerado_por text,
                                                            p_personalizacao_versao integer default 0)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_id uuid;
begin
  perform public.rv_exigir_servico();
  if p_caminho is distinct from (p_vistoria_id::text || '/v' || p_versao || '.pdf') then
    raise exception 'Caminho do PDF não confere com a versão reservada.' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('rv_laudo|' || p_vistoria_id, 0));
  update public.rv_laudos_pdf_reservas r set usado_em = now()
   where r.vistoria_id = p_vistoria_id and r.versao = p_versao and r.usado_em is null;
  if not found then
    raise exception 'A versão % do PDF não foi reservada (ou já foi registrada). Gere o PDF de novo.', p_versao
      using errcode = 'P0001';
  end if;
  insert into public.rv_laudos_pdf (vistoria_id, versao, caminho, gerado_por, bytes, hash, personalizacao_versao)
  values (p_vistoria_id, p_versao, p_caminho, coalesce(nullif(p_gerado_por, ''), 'sistema'), p_bytes, p_hash,
          coalesce(p_personalizacao_versao, 0))
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'versao', p_versao, 'caminho', p_caminho);
end $function$;
revoke execute on function public.rv_registrar_laudo_pdf_v2(uuid, integer, text, bigint, text, text, integer) from public, anon, authenticated;
grant execute on function public.rv_registrar_laudo_pdf_v2(uuid, integer, text, bigint, text, text, integer) to service_role;

-- Assinatura antiga: a versão vem do caminho "{vistoria}/v{n}.pdf" e precisa estar reservada.
create or replace function public.rv_registrar_laudo_pdf(p_vistoria_id uuid, p_caminho text, p_bytes bigint, p_hash text, p_gerado_por text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_versao integer := (substring(coalesce(p_caminho, '') from '/v([0-9]{1,6})\.pdf$'))::integer;
begin
  perform public.rv_exigir_servico();
  if v_versao is null then
    raise exception 'Caminho do PDF inválido.' using errcode = '22023';
  end if;
  return public.rv_registrar_laudo_pdf_v2(p_vistoria_id, v_versao, p_caminho, p_bytes, p_hash, p_gerado_por, 0);
end $function$;
