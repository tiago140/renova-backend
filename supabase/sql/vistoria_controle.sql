-- Controle da vistoria pelo escritório (Tiago, 27/11/2026): Tiago, Luiz e Junno podem
--  1) forçar o celular a mandar tudo agora (mesmo no "só Wi-Fi", pelos dados móveis);
--  2) depois de tudo confirmado no servidor, tirar a vistoria do celular (o vistoriador não edita mais; a correção
--     segue no painel);
--  3) aplicar uma penalidade: aviso no celular dele (notificação) + registro em rv_penalidades (sem desconto).
-- Usa o pedido de reenvio que já existe (rv_reenvio_pedidos / rv_app_reenvios). Pode rodar mais de uma vez.

alter table public.rv_reenvio_pedidos add column if not exists forcar boolean not null default false;
alter table public.rv_reenvio_pedidos add column if not exists remover boolean not null default false;
alter table public.rv_reenvio_pedidos add column if not exists removido_em timestamptz;

insert into public.rv_ajustes (chave, valor)
values ('vistoria_controle', '{"emails": ["tiago@renovavistoria.com.br", "contato@renovavistoria.com.br", "suporte@renovavistoria.com.br"]}'::jsonb)
on conflict (chave) do nothing;

create or replace function public.rv_pode_controle_vistoria()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_ajustes a, jsonb_array_elements_text(coalesce(a.valor -> 'emails', '[]'::jsonb)) e
                  where a.chave = 'vistoria_controle'
                    and lower(e) = lower(btrim(coalesce(public.app_meu_email(), ''))))
     and public.rv_mfa_ok()
$$;

create table if not exists public.rv_penalidades (
  id uuid primary key default gen_random_uuid(),
  vistoriador_email text not null,
  vistoria_id uuid,
  motivo text not null,
  aviso_id uuid,
  criado_por text not null,
  criado_em timestamptz not null default now(),
  cancelada_em timestamptz,
  cancelada_por text
);
create index if not exists rv_penalidades_vist on public.rv_penalidades (lower(vistoriador_email), criado_em desc);
alter table public.rv_penalidades enable row level security;
revoke all on public.rv_penalidades from anon;
do $$ begin
  if not exists (select 1 from pg_policy where polname = 'rv_penalidades_gestor_ler' and polrelid = 'public.rv_penalidades'::regclass) then
    create policy rv_penalidades_gestor_ler on public.rv_penalidades for select to authenticated using ((select public.app_eh_gestor()));
  end if;
end $$;

-- Painel: forçar envio / tirar do celular / penalidade (qualquer combinação).
create or replace function public.rv_painel_vistoria_controle(p_vistoria uuid, p_forcar boolean, p_remover boolean,
                                                             p_penalidade text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v record; v_eu text := lower(coalesce(public.app_meu_email(), '')); v_ped uuid; v_aviso uuid; v_pen uuid;
  v_pen_txt text := nullif(btrim(coalesce(p_penalidade, '')), ''); v_rot text;
begin
  if not public.rv_pode_controle_vistoria() then
    raise exception 'Só Tiago, Luiz e Junno usam este controle (com o código do celular confirmado, se exigido).' using errcode = '42501';
  end if;
  select a.id, a.vistoriador_email, a.agenda_id, a.endereco, coalesce(r.codigo_rv, g.codigo_rv) as codigo
    into v from public.app_vistorias a
    left join public.rv_revisoes r on r.vistoria_id = a.id
    left join public.portal_agenda g on g.id = a.agenda_id
   where a.id = p_vistoria;
  if not found then raise exception 'Vistoria não encontrada.' using errcode = 'P0002'; end if;
  if not coalesce(p_forcar, false) and not coalesce(p_remover, false) and v_pen_txt is null then
    raise exception 'Escolha pelo menos uma ação.' using errcode = '22023';
  end if;
  if v_pen_txt is not null and length(v_pen_txt) < 5 then
    raise exception 'Escreva o motivo da penalidade.' using errcode = '22023';
  end if;
  v_rot := coalesce(v.codigo, left(coalesce(v.endereco, ''), 60));

  if coalesce(p_forcar, false) or coalesce(p_remover, false) then
    update public.rv_reenvio_pedidos set cancelado_em = now()
     where vistoria_id = p_vistoria and feito_em is null and cancelado_em is null;
    insert into public.rv_reenvio_pedidos (vistoria_id, pedido_por, forcar, remover)
    values (p_vistoria, v_eu, true, coalesce(p_remover, false)) returning id into v_ped;
    if v.agenda_id is not null then
      insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por)
      values (v.agenda_id, 'reenvio', case when p_remover then 'Envio forçado e retirada da vistoria do celular pedidos pelo escritório'
                                           else 'Envio forçado pedido pelo escritório' end, v_eu);
    end if;
  end if;

  if v_pen_txt is not null and coalesce(v.vistoriador_email, '') <> '' then
    insert into public.rv_avisos_app (titulo, texto, para, criado_por, expira_em)
    values ('Penalidade · ' || v_rot, v_pen_txt, array[lower(v.vistoriador_email)], v_eu, now() + interval '30 days')
    returning id into v_aviso;
    insert into public.rv_penalidades (vistoriador_email, vistoria_id, motivo, aviso_id, criado_por)
    values (lower(v.vistoriador_email), p_vistoria, v_pen_txt, v_aviso, v_eu) returning id into v_pen;
  end if;

  perform public.rv_master_registrar('vistoria_controle', p_vistoria,
    jsonb_build_object('forcar', coalesce(p_forcar, false), 'remover', coalesce(p_remover, false), 'penalidade', v_pen_txt,
                       'pedido', v_ped, 'penalidade_id', v_pen));
  return jsonb_build_object('pedido', v_ped, 'penalidade', v_pen, 'aviso', v_aviso, 'vistoriador', v.vistoriador_email);
end $$;

-- Painel: situação do controle (último pedido) e penalidades do vistoriador desta vistoria.
create or replace function public.rv_painel_vistoria_controle_situacao(p_vistoria uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_email text;
begin
  perform public.rv_exigir_gestor();
  select lower(vistoriador_email) into v_email from public.app_vistorias where id = p_vistoria;
  return jsonb_build_object(
    'pode', public.rv_pode_controle_vistoria(),
    'vistoriador', v_email,
    'vistoriador_nome', (select m.nome from public.portal_membros m where lower(m.email) = v_email limit 1),
    'pedido', (select to_jsonb(p) from public.rv_reenvio_pedidos p where p.vistoria_id = p_vistoria and p.cancelado_em is null
               order by p.pedido_em desc limit 1),
    'penalidades', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'motivo', x.motivo, 'criado_em', x.criado_em,
                                    'criado_por', x.criado_por, 'vistoria_id', x.vistoria_id) order by x.criado_em desc)
                             from public.rv_penalidades x where lower(x.vistoriador_email) = v_email and x.cancelada_em is null), '[]'::jsonb));
end $$;

-- App: o pedido traz forcar/remover.
create or replace function public.rv_app_reenvios()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_eu text := lower(coalesce(public.app_meu_email(), ''));
begin
  if v_eu = '' then return '[]'::jsonb; end if;
  update public.rv_reenvio_pedidos p set visto_em = coalesce(p.visto_em, now())
   where p.feito_em is null and p.cancelado_em is null and p.pedido_em > now() - interval '30 days'
     and (exists (select 1 from public.app_vistorias v where v.id = p.vistoria_id and lower(v.vistoriador_email) = v_eu)
       or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = p.vistoria_id and lower(x.membro_email) = v_eu));
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'vistoria_id', p.vistoria_id, 'pedido_em', p.pedido_em,
      'forcar', p.forcar, 'remover', p.remover,
      'fotos', (select coalesce(jsonb_agg(f.id), '[]'::jsonb) from public.app_fotos f where f.vistoria_id = p.vistoria_id)))
    from public.rv_reenvio_pedidos p
    where p.feito_em is null and p.cancelado_em is null and p.pedido_em > now() - interval '30 days'
      and (exists (select 1 from public.app_vistorias v where v.id = p.vistoria_id and lower(v.vistoriador_email) = v_eu)
        or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = p.vistoria_id and lower(x.membro_email) = v_eu))), '[]'::jsonb);
end $$;

-- App: avisa que tirou a vistoria do celular.
create or replace function public.rv_app_reenvio_removido(p_pedido uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v_eu text := lower(coalesce(public.app_meu_email(), '')); v_vist uuid; v_ag text;
begin
  select p.vistoria_id into v_vist from public.rv_reenvio_pedidos p where p.id = p_pedido and p.remover;
  if not found then raise exception 'Pedido não encontrado.' using errcode = 'P0002'; end if;
  if not (exists (select 1 from public.app_vistorias v where v.id = v_vist and lower(v.vistoriador_email) = v_eu)
       or exists (select 1 from public.app_vistorias_partes x where x.vistoria_id = v_vist and lower(x.membro_email) = v_eu)) then
    raise exception 'Sem acesso a esta vistoria.' using errcode = '42501';
  end if;
  update public.rv_reenvio_pedidos set removido_em = coalesce(removido_em, now()) where id = p_pedido;
  select agenda_id into v_ag from public.app_vistorias where id = v_vist;
  if v_ag is not null then
    insert into public.rv_agenda_eventos (agenda_id, tipo, texto, por) values (v_ag, 'reenvio', 'Vistoria retirada do celular do vistoriador', v_eu);
  end if;
end $$;

revoke all on function public.rv_pode_controle_vistoria() from public, anon;
revoke all on function public.rv_painel_vistoria_controle(uuid, boolean, boolean, text) from public, anon;
revoke all on function public.rv_painel_vistoria_controle_situacao(uuid) from public, anon;
revoke all on function public.rv_app_reenvio_removido(uuid) from public, anon;
grant execute on function public.rv_pode_controle_vistoria() to authenticated;
grant execute on function public.rv_painel_vistoria_controle(uuid, boolean, boolean, text) to authenticated;
grant execute on function public.rv_painel_vistoria_controle_situacao(uuid) to authenticated;
grant execute on function public.rv_app_reenvio_removido(uuid) to authenticated;
