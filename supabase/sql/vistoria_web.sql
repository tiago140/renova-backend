-- Vistoria feita do zero pelo web (Tiago, 18/11/2026): botão "Fazer pelo web" no agendamento.
-- Cria a vistoria vazia ligada ao agendamento (cliente, imóvel, tipo e código vêm dele); a equipe Renova monta os
-- ambientes pelo painel (ambientes_painel.sql), com texto e fotos. A foto fica com a data e a hora do envio.
-- A assinatura do vistoriador não entra (não houve assinatura no celular); a da Renova segue as regras de sempre.
-- O gatilho rv_app_vistorias_revisao cria a revisão (imobiliária, imóvel e código REVIST) como numa vistoria do app.
create or replace function public.rv_vistoria_web_criar(p_agenda text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  g public.portal_agenda;
  v_id uuid; v_tipo text; v_end text; v_nome text; v_agora text := to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"');
begin
  if me = '' or not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova faz vistoria pelo web.' using errcode = '42501';
  end if;
  select * into g from public.portal_agenda x where x.id = p_agenda for update;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  select v.id into v_id from public.app_vistorias v where v.agenda_id = p_agenda order by v.criado_em limit 1;
  if v_id is not null then
    return jsonb_build_object('id', v_id, 'nova', false); -- já existe vistoria deste agendamento (app ou web): abre a que existe
  end if;
  v_tipo := case public.app_sem_acento(lower(coalesce(g.tipo, '')))
              when 'saida' then 'saida' when 'revistoria' then 'revistoria'
              when 'constatacao' then 'constatacao' else 'entrada' end;
  v_end := btrim(concat_ws(', ', nullif(btrim(coalesce(g.imovel, '')), ''), nullif(btrim(coalesce(g.bairro, '')), ''), nullif(btrim(coalesce(g.cidade, '')), '')));
  select coalesce(nullif(btrim(g.vist_nome), ''), (select m.nome from public.portal_membros m where lower(m.email) = me limit 1), me) into v_nome;
  v_id := gen_random_uuid();
  insert into public.app_vistorias (id, tipo, status, endereco, vistoriador_email, agenda_id, snapshot, total_fotos)
  values (v_id, v_tipo, 'finalizadaAguardandoEnvio', v_end, me, p_agenda,
    jsonb_build_object('versao', 1,
      'vistoria', jsonb_build_object(
        'id', v_id, 'tipo', v_tipo, 'status', 'finalizadaAguardandoEnvio', 'endereco', v_end, 'agenda_id', p_agenda,
        'inicio', v_agora, 'fim', v_agora, 'agendada_para', g.inicio, 'solicitante', coalesce(g.empresa, ''),
        'vistoriador', v_nome, 'observacoes', coalesce(g.obs, ''), 'metragem', g.m2, 'tipo_imovel', '',
        'com_chaves', null, 'qtd_chaves', null, 'desc_chaves', '', 'local_chaves', '', 'motivo_sem_chaves', '',
        'faxinado', null, 'entrada_id', null, 'entrada_resumo', '', 'excecao_local', 0, 'origem_remota', null,
        'latitude', null, 'longitude', null, 'raio_m', null, 'distancia_conclusao', null,
        'origem', 'painel', 'criada_por', me),
      'ambientes', '[]'::jsonb, 'itens', '[]'::jsonb, 'fotos', '[]'::jsonb, 'medidores', '[]'::jsonb),
    0);
  perform public.rv_garantir_revisao(v_id);
  update public.rv_revisoes r set assinaturas = coalesce(r.assinaturas, '{}'::jsonb) || '{"vistoriador": false}'::jsonb
   where r.vistoria_id = v_id;
  return jsonb_build_object('id', v_id, 'nova', true);
end $$;
revoke all on function public.rv_vistoria_web_criar(text) from public, anon;
grant execute on function public.rv_vistoria_web_criar(text) to authenticated;
