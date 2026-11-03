-- Contestação: a equipe Renova pode editar o texto que a pessoa escreveu (Tiago, 03/11/2026: "caso venha uma
-- atrocidade de português ou alguém falando coisa indevida"). Cada edição fica registrada (texto antes, texto
-- depois, quem, quando e o motivo) numa tabela que SÓ a equipe Renova lê — a imobiliária vê só o texto já editado.
-- Aditivo: 1 tabela nova, 1 coluna nova, 1 função nova. Rodar de novo não tem problema.
create table if not exists public.rv_apontamentos_edicoes (
  id uuid primary key default gen_random_uuid(),
  apontamento_id uuid not null references public.rv_apontamentos (id) on delete cascade,
  texto_antes text not null,
  texto_depois text not null,
  motivo text not null,
  por text not null,
  em timestamptz not null default now()
);
create index if not exists rv_apontamentos_edicoes_ap on public.rv_apontamentos_edicoes (apontamento_id, em);
alter table public.rv_apontamentos_edicoes enable row level security;
revoke all on public.rv_apontamentos_edicoes from anon;
revoke insert, update, delete on public.rv_apontamentos_edicoes from authenticated;
grant select on public.rv_apontamentos_edicoes to authenticated;
drop policy if exists rv_apontamentos_edicoes_gestor on public.rv_apontamentos_edicoes;
create policy rv_apontamentos_edicoes_gestor on public.rv_apontamentos_edicoes for select to authenticated
  using ((select public.app_eh_gestor()));

-- marca no próprio item (sem o texto original): "editado pela Renova em …"
alter table public.rv_apontamentos add column if not exists texto_editado_em timestamptz;

create or replace function public.rv_editar_apontamento(p_id uuid, p_texto text, p_motivo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  eu text := nullif(public.app_meu_email(), '');
  a public.rv_apontamentos;
  v_texto text := btrim(regexp_replace(coalesce(p_texto, ''), '[ \t]+', ' ', 'g'));
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova edita o texto da contestação.' using errcode = '42501';
  end if;
  if length(v_texto) < 2 then raise exception 'O texto não pode ficar vazio.' using errcode = 'P0001'; end if;
  if length(v_texto) > 5000 then raise exception 'Texto longo demais (máx. 5.000 caracteres).' using errcode = 'P0001'; end if;
  if length(btrim(coalesce(p_motivo, ''))) < 3 then raise exception 'Diga o motivo da edição.' using errcode = 'P0001'; end if;
  select x.* into a from public.rv_apontamentos x where x.id = p_id for update;
  if not found then raise exception 'Item da contestação não encontrado.' using errcode = 'P0002'; end if;
  if v_texto = a.texto then return jsonb_build_object('ok', true, 'mudou', false); end if;
  insert into public.rv_apontamentos_edicoes (apontamento_id, texto_antes, texto_depois, motivo, por)
  values (p_id, a.texto, v_texto, left(btrim(p_motivo), 300), coalesce(eu, '?'));
  update public.rv_apontamentos set texto = v_texto, texto_editado_em = now() where id = p_id;
  return jsonb_build_object('ok', true, 'mudou', true);
end $$;
revoke all on function public.rv_editar_apontamento(uuid, text, text) from public, anon;
grant execute on function public.rv_editar_apontamento(uuid, text, text) to authenticated;
