-- Assinatura padrão da Renova em TODOS os laudos com o nome de quem assina pela empresa (Tiago, 26/11/2026).
-- O desenho continua em rv_rubricas (dono 'renova'); aqui ficam o nome e o cargo, que o master preenche em
-- Ajustes > Assinaturas. O laudo mostra: "Renova Vistorias" + "<nome> · <cargo>" + "Assinado digitalmente em …".

create table if not exists public.rv_assinatura_renova_cfg (
  id int primary key default 1 check (id = 1),
  nome text not null default '',
  cargo text not null default '',
  atualizado_em timestamptz not null default now(),
  atualizado_por text
);
alter table public.rv_assinatura_renova_cfg enable row level security;
insert into public.rv_assinatura_renova_cfg (id) values (1) on conflict do nothing;

create or replace function public.rv_assinatura_renova_signatario_salvar(p_nome text, p_cargo text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not coalesce(public.rv_eh_master(), false) then
    raise exception 'Só o administrador master define quem assina pela Renova.' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_nome, ''))) > 80 or length(btrim(coalesce(p_cargo, ''))) > 60 then
    raise exception 'Nome até 80 letras e cargo até 60.' using errcode = '22023';
  end if;
  update public.rv_assinatura_renova_cfg
     set nome = btrim(coalesce(p_nome, '')), cargo = btrim(coalesce(p_cargo, '')), atualizado_em = now(),
         atualizado_por = public.app_meu_email()
   where id = 1;
  return (select jsonb_build_object('nome', c.nome, 'cargo', c.cargo) from public.rv_assinatura_renova_cfg c where c.id = 1);
end $$;

create or replace function public.rv_assinatura_renova()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select jsonb_build_object('tem', true, 'versao', a.versao, 'criada_em', a.criada_em, 'tracos', a.tracos,
                               'por', a.criada_por, 'termo_versao', public.rv_assinatura_termo_versao())
       from public.rv_rubricas a where a.dono = 'renova' and a.ativa and public.app_eh_gestor()),
    jsonb_build_object('tem', false, 'termo_versao', public.rv_assinatura_termo_versao()))
  || coalesce((select jsonb_build_object('nome', c.nome, 'cargo', c.cargo) from public.rv_assinatura_renova_cfg c
                where c.id = 1 and public.app_eh_gestor()), '{}'::jsonb)
$$;

revoke all on function public.rv_assinatura_renova_signatario_salvar(text, text) from public, anon;
grant execute on function public.rv_assinatura_renova_signatario_salvar(text, text) to authenticated;
