-- Avaliação do vistoriador na hora de imprimir ou baixar o laudo (Tiago 12/11/2026).
-- Quem abre o laudo no painel (equipe Renova ou imobiliária) dá de 1 a 5 estrelas, com comentário opcional.
-- Uma avaliação por pessoa e por vistoria (pode mudar depois). "Agora não" não grava nada.
--   rv_avaliar_vistoriador(p_vistoria uuid, p_nota int, p_comentario text default null) → jsonb {ok, nota}
--   rv_minha_avaliacao_vistoriador(p_vistoria uuid) → int (null = ainda não avaliou)
--   rv_avaliacoes_vistoriadores(p_desde date default null) → só gestor: média e quantidade por vistoriador
-- Aditivo: tabela e funções novas. Leitura da tabela só pelas funções (RLS ligada, sem política).

create table if not exists public.rv_avaliacoes_vistoriador (
  id uuid primary key default gen_random_uuid(),
  vistoria_id uuid not null references public.app_vistorias(id) on delete cascade,
  vistoriador_email text,
  nota int not null check (nota between 1 and 5),
  comentario text,
  por_email text not null,
  papel text not null check (papel in ('renova', 'imobiliaria')),
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  unique (vistoria_id, por_email)
);
create index if not exists rv_avaliacoes_vistoriador_vist on public.rv_avaliacoes_vistoriador (vistoriador_email);
alter table public.rv_avaliacoes_vistoriador enable row level security;
revoke all on public.rv_avaliacoes_vistoriador from anon, authenticated;

create or replace function public.rv_pode_avaliar_vistoria(p_vistoria uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(public.app_eh_gestor(), false)
      or p_vistoria in (select public.rv_vistorias_liberadas_minhas())
$$;
revoke execute on function public.rv_pode_avaliar_vistoria(uuid) from public, anon;
grant execute on function public.rv_pode_avaliar_vistoria(uuid) to authenticated;

create or replace function public.rv_avaliar_vistoriador(p_vistoria uuid, p_nota int, p_comentario text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_email text := lower(coalesce(public.app_meu_email(), ''));
  v_vist text;
begin
  if v_email = '' then raise exception 'Entre no painel para avaliar.' using errcode = '42501'; end if;
  if p_nota is null or p_nota < 1 or p_nota > 5 then
    raise exception 'A nota vai de 1 a 5.' using errcode = '22023';
  end if;
  if not public.rv_pode_avaliar_vistoria(p_vistoria) then
    raise exception 'Vistoria não encontrada.' using errcode = 'P0002';
  end if;
  select lower(v.vistoriador_email) into v_vist from public.app_vistorias v where v.id = p_vistoria;
  insert into public.rv_avaliacoes_vistoriador (vistoria_id, vistoriador_email, nota, comentario, por_email, papel)
  values (p_vistoria, v_vist, p_nota, nullif(left(btrim(coalesce(p_comentario, '')), 1000), ''), v_email,
          case when coalesce(public.app_eh_gestor(), false) then 'renova' else 'imobiliaria' end)
  on conflict (vistoria_id, por_email) do update
     set nota = excluded.nota, comentario = excluded.comentario, vistoriador_email = excluded.vistoriador_email,
         atualizado_em = now();
  return jsonb_build_object('ok', true, 'nota', p_nota);
end $$;
revoke execute on function public.rv_avaliar_vistoriador(uuid, int, text) from public, anon;
grant execute on function public.rv_avaliar_vistoriador(uuid, int, text) to authenticated;

create or replace function public.rv_minha_avaliacao_vistoriador(p_vistoria uuid)
returns int language sql stable security definer set search_path = '' as $$
  select a.nota from public.rv_avaliacoes_vistoriador a
   where a.vistoria_id = p_vistoria and a.por_email = lower(coalesce(public.app_meu_email(), ''))
$$;
revoke execute on function public.rv_minha_avaliacao_vistoriador(uuid) from public, anon;
grant execute on function public.rv_minha_avaliacao_vistoriador(uuid) to authenticated;

create or replace function public.rv_avaliacoes_vistoriadores(p_desde date default null)
returns table (vistoriador_email text, avaliacoes bigint, media numeric, da_imobiliaria bigint, media_imobiliaria numeric)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return query
    select a.vistoriador_email, count(*), round(avg(a.nota), 2),
           count(*) filter (where a.papel = 'imobiliaria'),
           round(avg(a.nota) filter (where a.papel = 'imobiliaria'), 2)
      from public.rv_avaliacoes_vistoriador a
     where a.vistoriador_email is not null and (p_desde is null or a.criado_em >= p_desde)
     group by a.vistoriador_email
     order by 3 desc, 2 desc;
end $$;
revoke execute on function public.rv_avaliacoes_vistoriadores(date) from public, anon;
grant execute on function public.rv_avaliacoes_vistoriadores(date) to authenticated;
