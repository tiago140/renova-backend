-- Padrão de escrita por imobiliária (Tiago, 15/11/2026).
-- Algumas imobiliárias têm um jeito próprio de escrever os itens do laudo (ex.: Miguel Imóveis, na entrada). O texto
-- gravado aqui vai junto com o pedido para a IA (botão "Corrigir" do app, função descrever-item; revisão do painel,
-- função painel-ia) e vale mais que a FORMA do padrão Renova. Os limites de fato continuam: a IA não inventa nem
-- remove informação. Um texto por imobiliária e por tipo de vistoria; sem texto = padrão Renova.
-- Leitura e gravação só pela equipe Renova (funções abaixo); as funções da IA leem com a service role.

create table if not exists public.rv_padrao_escrita (
  imob_id text not null,                          -- portal_imobiliarias.id
  tipo text not null check (tipo in ('entrada', 'saida', 'constatacao', 'revistoria')),
  texto text not null check (char_length(texto) between 1 and 6000),
  atualizado_em timestamptz not null default now(),
  atualizado_por text,
  primary key (imob_id, tipo)
);
alter table public.rv_padrao_escrita enable row level security;
revoke all on public.rv_padrao_escrita from anon, authenticated;

-- {entrada: texto|null, saida: ..., constatacao: ..., revistoria: ...}
create or replace function public.rv_padrao_escrita_ler(p_imob_id text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object('entrada', null, 'saida', null, 'constatacao', null, 'revistoria', null)
    || coalesce((select jsonb_object_agg(x.tipo, x.texto) from public.rv_padrao_escrita x where x.imob_id = p_imob_id),
                '{}'::jsonb);
end $$;

-- Texto vazio ou null = volta ao padrão Renova naquele tipo.
create or replace function public.rv_padrao_escrita_salvar(p_imob_id text, p_tipo text, p_texto text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_txt text := nullif(btrim(coalesce(p_texto, '')), '');
  v_por text;
begin
  perform public.rv_exigir_gestor();
  if not exists (select 1 from public.portal_imobiliarias i where i.id = p_imob_id) then
    raise exception 'Imobiliária não encontrada.' using errcode = 'P0002';
  end if;
  if p_tipo is null or p_tipo not in ('entrada', 'saida', 'constatacao', 'revistoria') then
    raise exception 'Tipo de vistoria inválido.' using errcode = '22023';
  end if;
  if char_length(coalesce(v_txt, '')) > 6000 then
    raise exception 'Padrão de escrita: no máximo 6000 caracteres.' using errcode = '22023';
  end if;
  v_por := coalesce(nullif(auth.jwt() ->> 'email', ''), 'gestor');
  if v_txt is null then
    delete from public.rv_padrao_escrita where imob_id = p_imob_id and tipo = p_tipo;
  else
    insert into public.rv_padrao_escrita as x (imob_id, tipo, texto, atualizado_por)
    values (p_imob_id, p_tipo, v_txt, v_por)
    on conflict (imob_id, tipo) do update set texto = excluded.texto, atualizado_em = now(), atualizado_por = v_por;
  end if;
  return public.rv_padrao_escrita_ler(p_imob_id);
end $$;

-- Para as funções da IA (service role): o padrão que vale para a vistoria ou para o agendamento, no tipo dado.
-- Imobiliária: a da revisão (rv_revisoes.imob_id); senão a do agendamento (portal_agenda.imob_id).
create or replace function public.rv_padrao_escrita_de(p_vistoria uuid, p_agenda text, p_tipo text)
returns text language sql stable security definer set search_path = '' as $$
  with imob as (
    select coalesce(
      (select r.imob_id from public.rv_revisoes r where p_vistoria is not null and r.vistoria_id = p_vistoria),
      (select a.imob_id from public.portal_agenda a
        where a.id::text = coalesce(nullif(p_agenda, ''),
                                    (select v.agenda_id::text from public.app_vistorias v where v.id = p_vistoria)))
    ) as id
  )
  select x.texto from public.rv_padrao_escrita x, imob
   where x.imob_id = imob.id and x.tipo = lower(coalesce(p_tipo, ''))
$$;

revoke all on function public.rv_padrao_escrita_ler(text) from public, anon;
revoke all on function public.rv_padrao_escrita_salvar(text, text, text) from public, anon;
revoke all on function public.rv_padrao_escrita_de(uuid, text, text) from public, anon, authenticated;
grant execute on function public.rv_padrao_escrita_ler(text) to authenticated, service_role;
grant execute on function public.rv_padrao_escrita_salvar(text, text, text) to authenticated, service_role;
grant execute on function public.rv_padrao_escrita_de(uuid, text, text) to service_role;
