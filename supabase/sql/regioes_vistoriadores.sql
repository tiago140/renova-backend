-- Vistoriadores por região e lotação da agenda pela equipe (pedido do Tiago, 30/10/2026).
--
-- 1. O vistoriador pode atender MAIS DE UMA região: portal_membros.regiao continua sendo a principal (o portal antigo
--    usa) e portal_membros.regioes_extra guarda as outras. Quem edita: painel › Ajustes › "Vistoriadores por região".
-- 2. Lotação de um horário (vistoria acompanhada, horário fixo) por região da agenda =
--       vistoriadores ativos que atendem a região − folga (rv_ajustes 'folga_por_horario', padrão 1).
--    Ex.: Piracicaba com 6 vistoriadores → até 5 vistorias no mesmo horário. Com 1 vistoriador só → 1 (não dá para ter
--    folga). Sem nenhum vistoriador na região → 0: a agenda trava e pede para falar com o administrador da Renova.
--    Quem atende duas regiões conta nas duas. Agenda sem região: continua o limite fixo antigo ('limite_por_horario').
-- 3. Região do cadastro (texto como nas imobiliárias: "SOROCABA / CAPIVARI", "PAULÍNIA / CAMPINAS"…) e região da
--    agenda (grupo: SOROCABA, PIRACICABA, LIMEIRAPAULINIA, CERQUILHO E TIETÊ) se encontram por rv_grupo_de_regiao.
-- 4. rv_vagas comparava o grupo da agenda com a região da imobiliária sem converter ("SOROCABA / CAPIVARI" ≠
--    "SOROCABA"): o painel mostrava 0 ocupadas em Sorocaba. Agora converte os dois lados.
-- Só os agendamentos feitos pelo painel (origem_painel = 'rv') passam pela trava (rv_portal_agenda_antes); a montagem
-- da agenda pelo arquivo do sistema de vistorias, no portal, não é bloqueada.

alter table public.portal_membros add column if not exists regioes_extra text[] not null default '{}';

-- grupos da agenda que o vistoriador atende (principal + extras), sem repetir
create or replace function public.rv_grupos_do_membro(p_regiao text, p_extra text[])
returns text[] language sql immutable set search_path = '' as $$
  select coalesce(array_agg(distinct x.g) filter (where x.g is not null), '{}')
    from (select public.rv_grupo_de_regiao(r) as g from unnest(array[p_regiao] || coalesce(p_extra, '{}')) r) x
$$;

create or replace function public.rv_rotulo_grupo(p_grupo text)
returns text language sql immutable set search_path = '' as $$
  select case public.rv_grupo_de_regiao(p_grupo)
           when 'SOROCABA' then 'Sorocaba / Capivari'
           when 'PIRACICABA' then 'Piracicaba'
           when 'LIMEIRAPAULINIA' then 'Limeira / Paulínia / Campinas'
           when 'CERQUILHO E TIETÊ' then 'Cerquilho e Tietê'
           else coalesce(p_grupo, 'sem região') end
$$;

create or replace function public.rv_vistoriadores_no_grupo(p_grupo text)
returns integer language sql stable security definer set search_path = '' as $$
  select count(*)::integer from public.portal_membros m
   where m.ativo and coalesce(m.papel, 'vistoriador') = 'vistoriador'
     and public.rv_grupo_de_regiao(p_grupo) = any (public.rv_grupos_do_membro(m.regiao, m.regioes_extra))
$$;
revoke all on function public.rv_vistoriadores_no_grupo(text) from public, anon;

-- vistorias acompanhadas por horário na região (null = sem limite)
create or replace function public.rv_limite_horario(p_grupo text)
returns integer language plpgsql stable security definer set search_path = '' as $$
declare
  n integer;
  f integer := greatest(coalesce(public.rv_ajuste_int('folga_por_horario'), 1), 0);
begin
  if public.rv_grupo_de_regiao(p_grupo) is null then
    return coalesce(public.rv_ajuste_int('limite_por_horario'), 5);
  end if;
  n := public.rv_vistoriadores_no_grupo(p_grupo);
  if n <= 0 then return 0; end if;
  return greatest(n - f, 1);
end $$;
revoke all on function public.rv_limite_horario(text) from public, anon;

create or replace function public.rv_conferir_capacidade(p_dia date, p_grupo text, p_inicio text, p_ignorar_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_slot text := public.rv_slot_de(p_inicio);
  v_grupo text := public.rv_grupo_de_regiao(p_grupo);
  v_lim integer;
  v_n integer;
  v_vist integer;
begin
  if v_slot is null or p_dia is null then return; end if;
  v_lim := case when v_slot in ('Manhã', 'Tarde') then public.rv_ajuste_int('limite_por_periodo')
                else public.rv_limite_horario(p_grupo) end;
  if v_lim is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended('rv_agenda|' || p_dia || '|' || coalesce(v_grupo, '') || '|' || v_slot, 0));
  select count(*) into v_n from public.portal_agenda a
   where a.dia = p_dia and public.rv_grupo_de_regiao(a.grupo) is not distinct from v_grupo
     and public.rv_slot_de(a.inicio) = v_slot and a.id is distinct from p_ignorar_id;
  if v_n >= v_lim then
    if v_slot in ('Manhã', 'Tarde') then
      raise exception 'Período % de % já tem % vistorias na região %. Escolha outro período ou dia.',
        v_slot, to_char(p_dia, 'DD/MM'), v_n, public.rv_rotulo_grupo(v_grupo) using errcode = 'P0001';
    end if;
    if v_lim = 0 then
      raise exception 'Não há vistoriador cadastrado na região % para vistoria acompanhada. Fale com o administrador da Renova.',
        public.rv_rotulo_grupo(v_grupo) using errcode = 'P0001';
    end if;
    v_vist := public.rv_vistoriadores_no_grupo(v_grupo);
    raise exception 'Horário % de % lotado na região %: já tem % vistorias acompanhadas e a região tem % vistoriador(es) (limite de % por horário). Escolha outro horário ou fale com o administrador da Renova.',
      v_slot, to_char(p_dia, 'DD/MM'), public.rv_rotulo_grupo(v_grupo), v_n, v_vist, v_lim using errcode = 'P0001';
  end if;
end $$;

create or replace function public.rv_vagas(p_dia date, p_regiao text)
returns table(slot text, tipo text, ocupadas integer, limite integer, livre integer)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_grupo text := public.rv_grupo_de_regiao(p_regiao);
  v_lh integer := public.rv_limite_horario(p_regiao);
  v_lp integer := public.rv_ajuste_int('limite_por_periodo');
begin
  if not (coalesce(public.app_eh_gestor(), false) or public.rv_eh_imob()) then
    raise exception 'Sem acesso ao painel Renova.' using errcode = '42501';
  end if;
  return query
  with s as (
    select h as slot, 'horario'::text as tipo, o as ordem from unnest(public.rv_horarios()) with ordinality x(h, o)
    union all select 'Manhã', 'periodo', 7 union all select 'Tarde', 'periodo', 8),
  c as (select public.rv_slot_de(a.inicio) as slot, count(*)::integer as n from public.portal_agenda a
         where a.dia = p_dia and public.rv_grupo_de_regiao(a.grupo) is not distinct from v_grupo group by 1)
  select s.slot, s.tipo, coalesce(c.n, 0),
         case when s.tipo = 'horario' then v_lh else v_lp end,
         case when (case when s.tipo = 'horario' then v_lh else v_lp end) is null then null
              else greatest(0, (case when s.tipo = 'horario' then v_lh else v_lp end) - coalesce(c.n, 0)) end
    from s left join c on c.slot = s.slot order by s.ordem;
end $$;

-- limite por grupo da agenda (Agenda semanal do painel: barras de ocupação)
create or replace function public.rv_limites_horario()
returns table(grupo text, rotulo text, vistoriadores integer, limite integer)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not (coalesce(public.app_eh_gestor(), false) or public.rv_eh_imob()) then
    raise exception 'Sem acesso ao painel Renova.' using errcode = '42501';
  end if;
  return query
  select g, public.rv_rotulo_grupo(g), public.rv_vistoriadores_no_grupo(g), public.rv_limite_horario(g)
    from unnest(array['PIRACICABA', 'SOROCABA', 'LIMEIRAPAULINIA', 'CERQUILHO E TIETÊ']) g;
end $$;
revoke all on function public.rv_limites_horario() from public, anon;
grant execute on function public.rv_limites_horario() to authenticated;

-- Quem pode mudar a região dos vistoriadores: master ou equipe administrativa (mesmo nível que cadastra vistoriadores no portal)
create or replace function public.rv_pode_editar_equipe()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(public.app_eh_gestor(), false) and (
    public.rv_eh_master()
    or exists (select 1 from public.gestores g
                where lower(g.email) = lower(btrim(coalesce(public.app_meu_email(), '')))
                  and (g.papel in ('master', 'administrativo') or g.papeis && array['master', 'administrativo'])))
$$;

-- Tela: vistoriadores ativos com as regiões, opções de região e a lotação resultante por região da agenda
create or replace function public.rv_equipe_regioes()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.rv_exigir_gestor();
  return jsonb_build_object(
    'pode_editar', public.rv_pode_editar_equipe(),
    'folga', greatest(coalesce(public.rv_ajuste_int('folga_por_horario'), 1), 0),
    'vistoriadores', coalesce((
      select jsonb_agg(jsonb_build_object(
               'email', lower(m.email), 'nome', m.nome,
               'regioes', to_jsonb(array_remove(array[nullif(btrim(m.regiao), '')] || coalesce(m.regioes_extra, '{}'), null)),
               'tem_login', exists (select 1 from auth.users u where lower(u.email) = lower(m.email)))
             order by m.nome)
        from public.portal_membros m
       where m.ativo and coalesce(m.papel, 'vistoriador') = 'vistoriador'), '[]'::jsonb),
    'opcoes', coalesce((
      select jsonb_agg(r order by r) from (
        select distinct btrim(i.regiao) as r from public.portal_imobiliarias i where nullif(btrim(i.regiao), '') is not null
        union select distinct btrim(m.regiao) from public.portal_membros m where m.ativo and nullif(btrim(m.regiao), '') is not null
        union select distinct btrim(x) from public.portal_membros m, unnest(m.regioes_extra) x where m.ativo and nullif(btrim(x), '') is not null
        union select 'CERQUILHO / TIETÊ') o), '[]'::jsonb),
    'regioes', coalesce((
      select jsonb_agg(jsonb_build_object('grupo', l.grupo, 'rotulo', l.rotulo, 'vistoriadores', l.vistoriadores, 'limite', l.limite))
        from public.rv_limites_horario() l), '[]'::jsonb));
end $$;
revoke all on function public.rv_equipe_regioes() from public, anon;
grant execute on function public.rv_equipe_regioes() to authenticated;

create or replace function public.rv_definir_regioes_vistoriador(p_email text, p_regioes text[])
returns void language plpgsql security definer set search_path = '' as $$
declare
  v text[];
  v_atual text;
  v_princ text;
begin
  if not public.rv_pode_editar_equipe() then
    raise exception 'Só o administrador da Renova muda a região dos vistoriadores.' using errcode = '42501';
  end if;
  select array_agg(r order by o) into v from (
    select distinct on (upper(btrim(x))) btrim(x) as r, o
      from unnest(coalesce(p_regioes, '{}')) with ordinality t(x, o)
     where nullif(btrim(x), '') is not null
     order by upper(btrim(x)), o) d;
  v := coalesce(v, '{}');
  select m.regiao into v_atual from public.portal_membros m where lower(m.email) = lower(btrim(p_email));
  if not found then raise exception 'Vistoriador não encontrado.' using errcode = 'P0002'; end if;
  -- a principal (a que o portal antigo usa) fica a mesma se continuar marcada; senão, a primeira
  v_princ := case when v_atual is not null and upper(btrim(v_atual)) = any (select upper(x) from unnest(v) x) then v_atual else v[1] end;
  update public.portal_membros m
     set regiao = v_princ,
         regioes_extra = coalesce(array(select x from unnest(v) x where upper(x) is distinct from upper(btrim(coalesce(v_princ, '')))), '{}')
   where lower(m.email) = lower(btrim(p_email));
end $$;
revoke all on function public.rv_definir_regioes_vistoriador(text, text[]) from public, anon;
grant execute on function public.rv_definir_regioes_vistoriador(text, text[]) to authenticated;

insert into public.rv_ajustes (chave, valor, atualizado_por) values ('folga_por_horario', '1'::jsonb, 'sistema (migração regioes_vistoriadores)')
on conflict (chave) do nothing;

-- Atribuição automática: "mesma região" vale para qualquer região que o vistoriador atende (principal ou extra)
do $$
declare d text := pg_get_functiondef('public.rv_sugerir_vistoriador_interno(text)'::regprocedure);
begin
  if d like '%rv_grupos_do_membro%' then return; end if;
  d := replace(d, $x$public.rv_grupo_de_regiao(pm.regiao) as gr
      from public.portal_membros pm$x$, $x$public.rv_grupo_de_regiao(pm.regiao) as gr,
           public.rv_grupos_do_membro(pm.regiao, pm.regioes_extra) as grs
      from public.portal_membros pm$x$);
  d := replace(d, $x$case when v_grupo is null or m.gr = v_grupo then 'mesma' when m.gr is null then 'sem' else 'outra' end as reg$x$,
                  $x$case when v_grupo is null or v_grupo = any (m.grs) then 'mesma' when cardinality(m.grs) = 0 then 'sem' else 'outra' end as reg$x$);
  d := replace(d, $x$where not c_reg or v_grupo is null or m.gr is null or m.gr = v_grupo$x$,
                  $x$where not c_reg or v_grupo is null or cardinality(m.grs) = 0 or v_grupo = any (m.grs)$x$);
  if d not like '%v_grupo = any (m.grs) then%' or d not like '%cardinality(m.grs) = 0 or v_grupo%' or d not like '%as grs%' then
    raise exception 'rv_sugerir_vistoriador_interno: trecho não encontrado';
  end if;
  execute d;
end $$;

-- 30/11/2026 (Tiago): o grupo LIMEIRAPAULINIA foi separado em PAULINIA (Paulínia / Campinas / Cosmópolis / Valinhos) e
-- LIMEIRA. Aplicado no banco: rv_grupo_de_regiao, rv_grupo_da_imob, rv_rotulo_grupo, rv_limites_horario, rv_regioes e os
-- agendamentos existentes (portal_agenda.grupo), pela região da imobiliária.
