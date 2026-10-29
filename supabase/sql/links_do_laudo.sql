-- Todo laudo liberado sai com o link/QR de fotos e o de contestação (29/10/2026, regra definitiva do Tiago:
-- não muda por tipo de usuário — equipe, imobiliária ou link público — e não depende de alguém gerar link).
--   rv_links.do_laudo: links criados para o laudo (fotos: 5 anos; contestação: 30 dias, o master reinicia se preciso).
--   rv_garantir_links_laudo(vistoria): cria os que faltarem (só liberada/em contestação/encerrada).
--   Gatilho rv_links_laudo em rv_revisoes: ao liberar. painel-laudo-dados também chama antes de montar o laudo e,
--   sem link ativo, usa o do laudo mesmo vencido (o QR continua no laudo; a página avisa que o prazo acabou).
alter table public.rv_links add column if not exists do_laudo boolean not null default false;
alter table public.rv_links drop constraint if exists rv_links_validade;
alter table public.rv_links add constraint rv_links_validade check (
  expira_em > criado_em and (
    expira_em <= criado_em + interval '10 days'
    or (reaberto_em is not null and expira_em <= reaberto_em + interval '30 days')
    or (do_laudo and expira_em <= criado_em + interval '5 years 1 day')));

create or replace function public.rv_garantir_links_laudo(p_vistoria uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_sit text;
  n_f integer := 0;
  n_c integer := 0;
begin
  select r.situacao into v_sit from public.rv_revisoes r where r.vistoria_id = p_vistoria;
  if v_sit is null or v_sit not in ('liberada', 'em_contestacao', 'encerrada') then
    return jsonb_build_object('ok', false, 'motivo', 'não liberada');
  end if;
  perform pg_advisory_xact_lock(hashtext('rv_links_laudo:' || p_vistoria::text));
  if not exists (select 1 from public.rv_links l where l.vistoria_id = p_vistoria and l.tipo = 'fotos'
                  and l.cancelado_em is null and l.expira_em > now()) then
    insert into public.rv_links (tipo, papel, vistoria_id, expira_em, criado_por, do_laudo)
    values ('fotos', 'imobiliaria', p_vistoria, now() + interval '5 years', 'laudo', true);
    n_f := 1;
  end if;
  if not exists (select 1 from public.rv_links l where l.vistoria_id = p_vistoria and l.tipo = 'contestacao'
                  and l.cancelado_em is null and (l.do_laudo or l.expira_em > now())) then
    insert into public.rv_links (tipo, papel, vistoria_id, expira_em, criado_por, do_laudo)
    values ('contestacao', 'inquilino', p_vistoria, now() + interval '30 days', 'laudo', true);
    n_c := 1;
  end if;
  return jsonb_build_object('ok', true, 'fotos_criado', n_f, 'contestacao_criado', n_c);
end $$;
revoke all on function public.rv_garantir_links_laudo(uuid) from public, anon, authenticated;

create or replace function public.rv_links_laudo_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.situacao in ('liberada', 'em_contestacao', 'encerrada')
     and (tg_op = 'INSERT' or old.situacao is distinct from new.situacao) then
    begin
      perform public.rv_garantir_links_laudo(new.vistoria_id);
    exception when others then
      raise warning 'rv_links_laudo_tg: %', sqlerrm;
    end;
  end if;
  return null;
end $$;
revoke all on function public.rv_links_laudo_tg() from public, anon, authenticated;
drop trigger if exists rv_links_laudo on public.rv_revisoes;
create trigger rv_links_laudo after insert or update of situacao on public.rv_revisoes
  for each row execute function public.rv_links_laudo_tg();

select public.rv_garantir_links_laudo(r.vistoria_id) from public.rv_revisoes r
 where r.situacao in ('liberada', 'em_contestacao', 'encerrada');
