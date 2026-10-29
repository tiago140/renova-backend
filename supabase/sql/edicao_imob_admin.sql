-- O administrador da imobiliária também corrige o texto do laudo (regra do dono, 27/10:
-- "Além da Renova, o adm da imob também precisa").
--
-- O que ele pode: a mesma "Corrigir texto" do painel (rv_correcoes manual, aplicada, de escrita), só nas
-- vistorias da imobiliária dele que já estão liberadas para ela (rv_vistorias_liberadas_minhas). Quem corrigiu
-- fica gravado em rv_correcoes.por (gatilho rv_correcoes_antes). Liberar, pedir refazer e rodar a IA
-- continuam só com a Renova. O vistoriador segue sem acesso.
-- Aditivo: duas funções novas e uma política nova (só de insert); nada muda nas políticas existentes.

-- Imobiliárias em que o usuário logado é administrador (portal_imob_acessos.papel = 'admin').
create or replace function public.rv_minhas_imobs_admin()
returns setof text language sql stable security definer set search_path = '' as $$
  select a.imob_id from public.portal_imob_acessos a
   where a.user_id = (select auth.uid()) and a.papel = 'admin'
$$;
revoke all on function public.rv_minhas_imobs_admin() from public, anon;
grant execute on function public.rv_minhas_imobs_admin() to authenticated;

-- A vistoria é de uma imobiliária que eu administro e já foi liberada para ela?
create or replace function public.rv_imob_admin_pode_corrigir(p_vistoria uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.rv_revisoes r
                  where r.vistoria_id = p_vistoria
                    and r.situacao in ('liberada', 'em_contestacao', 'encerrada')
                    and r.imob_id in (select public.rv_minhas_imobs_admin()))
$$;
revoke all on function public.rv_imob_admin_pode_corrigir(uuid) from public, anon;
grant execute on function public.rv_imob_admin_pode_corrigir(uuid) to authenticated;

do $$ begin
  if not exists (select 1 from pg_policy where polname = 'rv_correcoes_imob_admin_corrigir'
                  and polrelid = 'public.rv_correcoes'::regclass) then
    create policy rv_correcoes_imob_admin_corrigir on public.rv_correcoes for insert to authenticated
      with check (origem = 'manual' and situacao = 'aplicada' and tipo = 'escrita'
                  and (select public.rv_imob_admin_pode_corrigir(vistoria_id)));
  end if;
end $$;
