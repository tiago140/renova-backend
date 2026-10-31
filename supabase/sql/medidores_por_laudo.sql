-- Medidores em cima ou embaixo, POR LAUDO (pedido do Tiago, 31/10/2026: "na hora da impressão"). A imobiliária tem o
-- padrão (rv_personalizacao.medidores_posicao, medidores_posicao.sql); aqui a equipe Renova troca só para aquele laudo.
-- null = vale o padrão da imobiliária. Depois de liberado, a troca pede o PDF de novo (rv_laudo_pedir).
-- Aditivo: uma coluna em rv_revisoes e duas funções novas. Não altera nenhuma função existente.
alter table public.rv_revisoes
  add column if not exists medidores_posicao text check (medidores_posicao in ('inicio', 'fim'));
comment on column public.rv_revisoes.medidores_posicao is
  'Posição dos medidores neste laudo: inicio | fim. null = padrão da imobiliária (rv_personalizacao.medidores_posicao).';

-- Valor de hoje: {posicao (a que vale), propria (true se escolhida neste laudo), padrao (da imobiliária)}.
create or replace function public.rv_medidores_do_laudo(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
           'posicao', coalesce(r.medidores_posicao, p.medidores_posicao, 'fim'),
           'propria', r.medidores_posicao is not null,
           'padrao',  coalesce(p.medidores_posicao, 'fim'))
    from public.rv_revisoes r
    left join public.rv_personalizacao p on p.imob_id = r.imob_id
   where r.vistoria_id = p_vistoria and public.app_eh_gestor()
$$;
revoke all on function public.rv_medidores_do_laudo(uuid) from public, anon;
grant execute on function public.rv_medidores_do_laudo(uuid) to authenticated;

-- Escolhe a posição neste laudo ('inicio' | 'fim'; null = voltar ao padrão da imobiliária).
create or replace function public.rv_alterar_medidores(p_vistoria uuid, p_posicao text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_antes text;
  v_situacao text;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova pode escolher a posição dos medidores.' using errcode = '42501';
  end if;
  if p_posicao is not null and p_posicao not in ('inicio', 'fim') then
    raise exception 'Medidores: escolha no início ou no fim do laudo.' using errcode = 'P0001';
  end if;
  select r.medidores_posicao, r.situacao into v_antes, v_situacao
    from public.rv_revisoes r where r.vistoria_id = p_vistoria for update;
  if not found then
    raise exception 'Revisão não encontrada para esta vistoria.' using errcode = 'P0001';
  end if;
  if v_antes is not distinct from p_posicao then
    return jsonb_build_object('ok', true, 'mudou', false);
  end if;
  update public.rv_revisoes set medidores_posicao = p_posicao where vistoria_id = p_vistoria;
  if v_situacao in ('liberada', 'em_contestacao', 'encerrada') then
    begin
      perform public.rv_laudo_pedir(p_vistoria);   -- o PDF sai de novo com a posição nova
    exception when others then
      raise warning 'rv_alterar_medidores: %', sqlerrm;
    end;
  end if;
  return jsonb_build_object('ok', true, 'mudou', true);
end $$;
revoke all on function public.rv_alterar_medidores(uuid, text) from public, anon;
grant execute on function public.rv_alterar_medidores(uuid, text) to authenticated;
