-- Links do laudo desde a revisão (29/10/2026). O Tiago abriu a prévia de uma vistoria ainda em revisão e o laudo saiu
-- sem os cartões "Fotos e vídeos" e "Contestação" (sem QR): os links do laudo só nasciam na liberação. Regra
-- definitiva: todo laudo — prévia, PDF ou web, qualquer usuário — sai com o link/QR de fotos e o de contestação.
--
-- rv_garantir_links_laudo agora cria os links para qualquer vistoria que exista (em revisão também). Seguro: a página
-- pública (rv_publico_abrir) responde "em revisão" enquanto a vistoria não é liberada — ninguém vê nada antes.
-- Na liberação, o link de contestação do laudo recomeça o prazo (30 dias a partir da liberação), se nada foi enviado.

create or replace function public.rv_garantir_links_laudo(p_vistoria uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_sit text;
  n_f integer := 0;
  n_c integer := 0;
begin
  if p_vistoria is null or not exists (select 1 from public.app_vistorias v where v.id = p_vistoria) then
    return jsonb_build_object('ok', false, 'motivo', 'vistoria não encontrada');
  end if;
  select r.situacao into v_sit from public.rv_revisoes r where r.vistoria_id = p_vistoria;
  perform pg_advisory_xact_lock(hashtext('rv_links_laudo:' || p_vistoria::text));
  -- fotos: o QR "FOTOS"/"VISTORIA" do laudo; vale 5 anos
  if not exists (select 1 from public.rv_links l where l.vistoria_id = p_vistoria and l.tipo = 'fotos'
                  and l.cancelado_em is null and l.expira_em > now()) then
    insert into public.rv_links (tipo, papel, vistoria_id, expira_em, criado_por, do_laudo)
    values ('fotos', 'imobiliaria', p_vistoria, now() + interval '5 years', 'laudo', true);
    n_f := 1;
  end if;
  -- contestação: uma do laudo por vistoria (vencida continua no QR; o master reinicia se precisar)
  if not exists (select 1 from public.rv_links l where l.vistoria_id = p_vistoria and l.tipo = 'contestacao'
                  and l.cancelado_em is null and (l.do_laudo or l.expira_em > now())) then
    insert into public.rv_links (tipo, papel, vistoria_id, expira_em, criado_por, do_laudo)
    values ('contestacao', 'inquilino', p_vistoria, now() + interval '30 days', 'laudo', true);
    n_c := 1;
  end if;
  return jsonb_build_object('ok', true, 'situacao', coalesce(v_sit, 'sem_revisao'),
                            'fotos_criado', n_f, 'contestacao_criado', n_c);
end $$;
revoke all on function public.rv_garantir_links_laudo(uuid) from public, anon, authenticated;

-- liberação: links do laudo + prazo da contestação contado da liberação + PDF na hora
create or replace function public.rv_links_laudo_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao in ('liberada', 'em_contestacao', 'encerrada')
     and (tg_op = 'INSERT' or old.situacao is distinct from new.situacao) then
    begin
      perform public.rv_garantir_links_laudo(new.vistoria_id);
      if tg_op = 'INSERT' or old.situacao not in ('liberada', 'em_contestacao', 'encerrada') then
        update public.rv_links l set expira_em = now() + interval '30 days'
         where l.vistoria_id = new.vistoria_id and l.tipo = 'contestacao' and l.do_laudo
           and l.cancelado_em is null and l.expira_em < now() + interval '30 days'
           and not exists (select 1 from public.rv_contestacoes c where c.link_id = l.id and c.enviada_em is not null);
        perform public.rv_laudo_pedir(new.vistoria_id);
        perform public.rv_laudo_enviar(new.vistoria_id);
      end if;
    exception when others then
      raise warning 'rv_links_laudo_tg: %', sqlerrm;
    end;
  end if;
  return null;
end $$;

-- vistorias já em revisão: links criados agora (a prévia e o PDF já saem com os QR)
select public.rv_garantir_links_laudo(r.vistoria_id) from public.rv_revisoes r where r.situacao = 'em_revisao';
