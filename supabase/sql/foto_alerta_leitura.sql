-- Alerta de foto para o revisor (Tiago, 20/12/2026).
-- Os apps guardam toda foto e, quando ela sai escura, vazia, tremida ou com a mão na frente, gravam um sinal em
-- rv_app_desempenho (tipo 'foto_alerta', extra { foto: id da foto, motivo: 'preta' | 'vazia' | 'mao' | 'tremida' }).
-- A tabela não tem leitura para o painel (RLS ligada, sem política, sem grant): esta função entrega só o que a
-- revisão precisa (id da foto, motivo e hora), só a gestor, e só da vistoria pedida. Nada de e-mail nem aparelho.
-- Só aditivo: uma função nova e um índice novo. Não muda tabela, política nem a função de gravação.
-- Observação: rv_app_desempenho guarda 30 dias (app_desempenho.sql); depois disso o selo some da revisão.

create index if not exists rv_app_desempenho_foto_alerta
  on public.rv_app_desempenho (vistoria_id) where tipo = 'foto_alerta';

create or replace function public.rv_foto_alertas(p_vistoria uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('foto', x.foto, 'motivo', x.motivo, 'em', x.em) order by x.em), '[]'::jsonb)
    from (select distinct on (d.extra ->> 'foto') d.extra ->> 'foto' as foto, left(d.extra ->> 'motivo', 20) as motivo, d.em
            from public.rv_app_desempenho d
           where d.tipo = 'foto_alerta' and d.vistoria_id = p_vistoria
             and coalesce(d.extra ->> 'foto', '') <> ''
             and coalesce(public.app_eh_gestor(), false)
           order by d.extra ->> 'foto', d.em desc) x
$$;
revoke all on function public.rv_foto_alertas(uuid) from public, anon;
grant execute on function public.rv_foto_alertas(uuid) to authenticated;
