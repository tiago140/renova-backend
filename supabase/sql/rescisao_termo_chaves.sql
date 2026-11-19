-- Termo de entrega das chaves assinado pelo link (Tiago, 19/11/2026).
-- A imobiliária (ou a Renova) emite o termo com a data, as chaves e os controles recebidos; o locatário lê e assina
-- pelo link pessoal, com o CPF conferido. A assinatura é eletrônica: nome digitado, aceite, data, hora, IP e o
-- resumo (SHA-256) do texto assinado. Não há desenho de assinatura: é dado pessoal e não é preciso para o aceite.
create table if not exists public.portal_resc_termos (
  id uuid primary key default gen_random_uuid(),
  rescisao_id uuid not null references public.portal_rescisoes(id) on delete cascade,
  tipo text not null default 'chaves' check (tipo in ('chaves')),
  dados jsonb not null default '{}'::jsonb,
  texto text not null,
  texto_sha256 text not null,
  status text not null default 'aguardando' check (status in ('aguardando', 'assinado', 'cancelado')),
  emitido_tipo text not null, emitido_por text not null,
  criado_em timestamptz not null default now(),
  assinado_em timestamptz, assinado_nome text, assinado_ip text, assinado_ua text,
  cancelado_em timestamptz, cancelado_por text
);
create index if not exists portal_resc_termos_resc on public.portal_resc_termos (rescisao_id, criado_em);
alter table public.portal_resc_termos enable row level security;
revoke all on public.portal_resc_termos from anon, authenticated;
grant select on public.portal_resc_termos to authenticated;
drop policy if exists rtermo_gestor on public.portal_resc_termos;
create policy rtermo_gestor on public.portal_resc_termos for select to authenticated using ((select public.portal_gestor()));
drop policy if exists rtermo_imob on public.portal_resc_termos;
create policy rtermo_imob on public.portal_resc_termos for select to authenticated
  using (exists (select 1 from public.portal_rescisoes r where r.id = portal_resc_termos.rescisao_id and r.imob_id = (select public.portal_minha_imob_oper())));

-- Emite o termo (texto montado e congelado aqui). Um termo aguardando assinatura é substituído pelo novo.
create or replace function public.portal_resc_termo_emitir(p_rid uuid, p_dados jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r public.portal_rescisoes;
  v_gestor boolean := coalesce(public.portal_gestor(), false);
  v_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_imob text; v_data date; v_qtd int; v_ctrl text; v_outros text; v_rec text; v_obs text; v_txt text; t public.portal_resc_termos;
begin
  select x.* into r from public.portal_rescisoes x where x.id = p_rid for update;
  if not found then raise exception 'Rescisão não encontrada.' using errcode = 'P0002'; end if;
  if not v_gestor and r.imob_id is distinct from public.portal_minha_imob_oper() then
    raise exception 'Sem acesso a esta rescisão.' using errcode = '42501';
  end if;
  if exists (select 1 from public.portal_resc_termos x where x.rescisao_id = p_rid and x.status = 'assinado') then
    raise exception 'O termo de entrega das chaves desta rescisão já foi assinado.' using errcode = 'P0001';
  end if;
  begin v_data := nullif(p_dados ->> 'data_entrega', '')::date; exception when others then v_data := null; end;
  if v_data is null then raise exception 'Informe a data da entrega das chaves.' using errcode = 'P0001'; end if;
  if v_data > (now() at time zone 'America/Sao_Paulo')::date then raise exception 'A data da entrega não pode ser no futuro.' using errcode = 'P0001'; end if;
  begin v_qtd := nullif(p_dados ->> 'qtd_chaves', '')::int; exception when others then v_qtd := null; end;
  if v_qtd is null or v_qtd < 0 or v_qtd > 200 then raise exception 'Informe quantas chaves foram entregues.' using errcode = 'P0001'; end if;
  v_ctrl := left(btrim(coalesce(p_dados ->> 'controles', '')), 200);
  v_outros := left(btrim(coalesce(p_dados ->> 'outros', '')), 300);
  v_rec := left(btrim(coalesce(p_dados ->> 'recebido_por', '')), 120);
  v_obs := left(btrim(coalesce(p_dados ->> 'obs', '')), 600);
  if char_length(v_rec) < 3 then raise exception 'Informe quem recebeu as chaves.' using errcode = 'P0001'; end if;
  select i.nome into v_imob from public.portal_imobiliarias i where i.id = r.imob_id;
  v_txt := 'TERMO DE ENTREGA DE CHAVES' || E'\n'
    || 'Rescisão nº ' || r.numero || ' · ' || coalesce(v_imob, 'Imobiliária') || E'\n\n'
    || 'Imóvel: ' || r.imovel || coalesce(' · ' || nullif(r.cidade, ''), '') || coalesce(E'\nContrato nº ' || nullif(r.contrato, ''), '') || E'\n'
    || 'Locatário: ' || coalesce(r.inq_nome, '') || coalesce(', CPF ' || nullif(r.pii_mask ->> 'inq_cpf', ''), '') || E'\n\n'
    || '1. Em ' || to_char(v_data, 'DD/MM/YYYY') || ', o locatário entregou à imobiliária as chaves do imóvel acima: '
    || v_qtd || case when v_qtd = 1 then ' chave' else ' chaves' end
    || case when v_ctrl <> '' then '; controles e tags: ' || v_ctrl else '' end
    || case when v_outros <> '' then '; outros itens: ' || v_outros else '' end || '.' || E'\n'
    || '2. Recebido por ' || v_rec || ', em nome de ' || coalesce(v_imob, 'imobiliária') || '.' || E'\n'
    || '3. A partir desta data o locatário deixa a posse do imóvel. A data vale para o cálculo do aluguel proporcional e dos encargos.' || E'\n'
    || '4. A entrega das chaves não é quitação. Aluguel, encargos, contas de consumo e reparos apontados na vistoria de saída continuam sendo apurados conforme o contrato de locação e o laudo.'
    || case when v_obs <> '' then E'\n' || '5. Observações: ' || v_obs else '' end || E'\n\n'
    || 'Assinatura eletrônica: o locatário assina pelo seu link pessoal de acompanhamento, com o CPF conferido. Ficam registrados o nome, a data, a hora e o endereço de internet (IP) da assinatura.';
  update public.portal_resc_termos x set status = 'cancelado', cancelado_em = now(), cancelado_por = v_email
   where x.rescisao_id = p_rid and x.status = 'aguardando';
  insert into public.portal_resc_termos (rescisao_id, dados, texto, texto_sha256, emitido_tipo, emitido_por)
  values (p_rid, jsonb_build_object('data_entrega', v_data, 'qtd_chaves', v_qtd, 'controles', v_ctrl, 'outros', v_outros, 'recebido_por', v_rec, 'obs', v_obs),
          v_txt, encode(extensions.digest(convert_to(v_txt, 'UTF8'), 'sha256'), 'hex'),
          case when v_gestor then 'renova' else 'imobiliaria' end, v_email)
  returning * into t;
  update public.portal_rescisoes x set data_desocupacao = v_data, atualizado = now() where x.id = p_rid;
  insert into public.portal_rescisao_eventos (rescisao_id, tipo, autor_tipo, autor_nome, texto)
  values (p_rid, 'aviso', case when v_gestor then 'renova' else 'imobiliaria' end, v_email,
          'Termo de entrega das chaves emitido (entrega em ' || to_char(v_data, 'DD/MM/YYYY') || '). Aguardando a assinatura do locatário pelo link.');
  perform public.rv_resc_whats(p_rid, 'inquilino', 'renova_resc_termo', jsonb_build_array(r.numero::text),
                               'Termo de entrega das chaves para assinar · rescisão nº ' || r.numero, 1);
  return to_jsonb(t);
end $$;
revoke all on function public.portal_resc_termo_emitir(uuid, jsonb) from public, anon;
grant execute on function public.portal_resc_termo_emitir(uuid, jsonb) to authenticated;

create or replace function public.portal_resc_termo_cancelar(p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare t public.portal_resc_termos; r public.portal_rescisoes; v_gestor boolean := coalesce(public.portal_gestor(), false);
  v_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  select x.* into t from public.portal_resc_termos x where x.id = p_id for update;
  if not found then raise exception 'Termo não encontrado.' using errcode = 'P0002'; end if;
  select x.* into r from public.portal_rescisoes x where x.id = t.rescisao_id;
  if not v_gestor and r.imob_id is distinct from public.portal_minha_imob_oper() then
    raise exception 'Sem acesso a esta rescisão.' using errcode = '42501';
  end if;
  if t.status = 'assinado' then raise exception 'Termo já assinado não pode ser cancelado.' using errcode = 'P0001'; end if;
  if t.status = 'cancelado' then return; end if;
  update public.portal_resc_termos x set status = 'cancelado', cancelado_em = now(), cancelado_por = v_email where x.id = p_id;
  insert into public.portal_rescisao_eventos (rescisao_id, tipo, autor_tipo, autor_nome, texto)
  values (t.rescisao_id, 'aviso', case when v_gestor then 'renova' else 'imobiliaria' end, v_email, 'Termo de entrega das chaves cancelado antes da assinatura.');
end $$;
revoke all on function public.portal_resc_termo_cancelar(uuid) from public, anon;
grant execute on function public.portal_resc_termo_cancelar(uuid) to authenticated;

-- Aviso à equipe e à imobiliária quando o locatário assina (o gatilho dos eventos ganha o texto certo).
do $$
declare d text := pg_get_functiondef('public.portal_tg_resc_evento()'::regprocedure);
  a constant text := 'when ''evidencia'' then '' enviou evidência''';
begin
  if position('''termo''' in d) = 0 then
    if position(a in d) = 0 then raise exception 'portal_tg_resc_evento: ponto de emenda não encontrado'; end if;
    execute replace(d, a, a || ' when ''termo'' then '' assinou o termo de entrega das chaves''');
  end if;
end $$;
