-- Laudo de contestação por e-mail (Tiago, 26/11/2026). Na vistoria, quadro "Laudo de contestação", o botão
-- "Enviar por e-mail" (só a equipe Renova) manda o último laudo CONFIRMADO, com o PDF em anexo, pela suporte@.
-- Destinatários sugeridos: quem contestou (e-mail informado na contestação) e o responsável operacional da
-- imobiliária. O proprietário não entra sozinho quando quem contestou foi o locatário: só se a equipe acrescentar.
-- Cada envio fica registrado (quem, quando, para quem).

alter table public.rv_emails add column if not exists laudo_id uuid references public.rv_contestacao_laudos(id) on delete set null;

create table if not exists public.rv_contestacao_laudo_envios (
  id bigint generated always as identity primary key,
  vistoria_id uuid not null,
  laudo_id uuid not null,
  versao int not null,
  para text[] not null,
  por text,
  criado_em timestamptz not null default now()
);
create index if not exists rv_contestacao_laudo_envios_vist on public.rv_contestacao_laudo_envios (vistoria_id, criado_em desc);
alter table public.rv_contestacao_laudo_envios enable row level security;
revoke all on public.rv_contestacao_laudo_envios from anon, authenticated;

-- Para a janela: o laudo salvo, os destinatários sugeridos e os envios anteriores.
create or replace function public.rv_contestacao_laudo_destinatarios(p_vistoria uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  l public.rv_contestacao_laudos;
  v_imob text;
  v_sug jsonb := '[]'::jsonb;
  v_env jsonb;
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova envia o laudo de contestação.' using errcode = '42501';
  end if;
  select x.* into l from public.rv_contestacao_laudos x
   where x.vistoria_id = p_vistoria and x.confirmado_em is not null order by x.versao desc limit 1;
  if l.id is null then return jsonb_build_object('laudo', null, 'sugeridos', '[]'::jsonb, 'envios', '[]'::jsonb); end if;
  select r.imob_id into v_imob from public.rv_revisoes r where r.vistoria_id = p_vistoria;

  select coalesce(jsonb_agg(s order by s.ordem, s.email), '[]'::jsonb) into v_sug from (
    select distinct on (lower(btrim(i.email)))
           lower(btrim(i.email)) email, 1 ordem,
           (case when c.papel = 'locador' then 'Proprietário' else 'Locatário' end) || ' · quem contestou'
             || coalesce(' · ' || nullif(btrim(coalesce(i.nome, c.nome)), ''), '') quem
      from public.rv_contestacoes c
      join public.rv_contestacao_identidade i on i.contestacao_id = c.id
     where c.vistoria_id = p_vistoria
       and (c.id = any (l.contestacoes) or cardinality(l.contestacoes) = 0)
       and btrim(coalesce(i.email, '')) ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
    union
    select distinct lower(btrim(e)), 2, 'Imobiliária · responsável operacional'
      from public.rv_imob_emails(v_imob, 'operacional') e
     where v_imob is not null and btrim(coalesce(e, '')) ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
  ) s;

  select coalesce(jsonb_agg(jsonb_build_object('em', e.criado_em, 'por', e.por, 'versao', e.versao, 'para', e.para) order by e.criado_em desc), '[]'::jsonb)
    into v_env from (select * from public.rv_contestacao_laudo_envios x where x.vistoria_id = p_vistoria order by x.criado_em desc limit 10) e;

  return jsonb_build_object('laudo', jsonb_build_object('id', l.id, 'versao', l.versao, 'itens', l.itens), 'sugeridos', v_sug, 'envios', v_env);
end $$;
revoke all on function public.rv_contestacao_laudo_destinatarios(uuid) from public, anon;
grant execute on function public.rv_contestacao_laudo_destinatarios(uuid) to authenticated;

-- Põe na fila (rv_emails, tipo contest_laudo). A função email-envio anexa o PDF e manda pela suporte@.
create or replace function public.rv_contestacao_laudo_enviar(p_vistoria uuid, p_emails text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  l public.rv_contestacao_laudos;
  v_para text[];
  v_por text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if not coalesce(public.app_eh_gestor(), false) then
    raise exception 'Só a equipe Renova envia o laudo de contestação.' using errcode = '42501';
  end if;
  select x.* into l from public.rv_contestacao_laudos x
   where x.vistoria_id = p_vistoria and x.confirmado_em is not null order by x.versao desc limit 1;
  if l.id is null then raise exception 'Confirme e salve o laudo de contestação antes de enviar.'; end if;
  select array_agg(distinct e) into v_para from (select lower(btrim(x)) e from unnest(coalesce(p_emails, '{}')) x) t
   where e <> '';
  if coalesce(cardinality(v_para), 0) = 0 then raise exception 'Escolha pelo menos um e-mail.'; end if;
  if cardinality(v_para) > 10 then raise exception 'No máximo 10 e-mails por envio.'; end if;
  if exists (select 1 from unnest(v_para) e where e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') then
    raise exception 'E-mail inválido: %', (select e from unnest(v_para) e where e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' limit 1);
  end if;
  insert into public.rv_emails (tipo, laudo_id, para) select 'contest_laudo', l.id, e from unnest(v_para) e;
  insert into public.rv_contestacao_laudo_envios (vistoria_id, laudo_id, versao, para, por)
  values (p_vistoria, l.id, l.versao, v_para, nullif(v_por, ''));
  return jsonb_build_object('ok', true, 'enviados', cardinality(v_para), 'versao', l.versao);
end $$;
revoke all on function public.rv_contestacao_laudo_enviar(uuid, text[]) from public, anon;
grant execute on function public.rv_contestacao_laudo_enviar(uuid, text[]) to authenticated;

-- A fila passa a trazer também o laudo (caminho do PDF e versão) e a vistoria do laudo.
create or replace function public.rv_emails_pegar(p_limite integer default 20)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v jsonb;
begin
  with ps as (
    select e.id from public.rv_emails e
     where e.status = 'pendente' or (e.status = 'erro' and e.tentativas < 3 and e.criado_em > now() - interval '2 days')
        or (e.status = 'enviando' and e.criado_em < now() - interval '15 minutes' and e.tentativas < 3)
     order by e.id limit least(greatest(coalesce(p_limite, 20), 1), 50) for update skip locked),
  up as (update public.rv_emails e set status = 'enviando', tentativas = e.tentativas + 1 from ps where e.id = ps.id returning e.*)
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', up.id, 'tipo', up.tipo, 'para', up.para, 'setor', up.setor,
           'nome', coalesce(nullif(btrim(i.nome), ''), nullif(btrim(c.nome), '')),
           'papel', c.papel, 'enviada_em', c.enviada_em,
           'codigo', coalesce(r.codigo_rv, v.snapshot -> 'vistoria' ->> 'codigo_rv'),
           'tipo_vistoria', coalesce(v.tipo, ''), 'endereco', coalesce(v.endereco, ''),
           'imob_nome', im.nome, 'imob_whats', im.whatsapp_avisos, 'imob_email', im.email_fin,
           'itens', coalesce(l.itens, (select count(*) from public.rv_apontamentos a where a.contestacao_id = c.id and a.substituido_em is null)),
           'mantidos', (select count(*) from public.rv_apontamentos a where a.contestacao_id = c.id and a.substituido_em is null and a.resposta_situacao in ('mantido', 'improcedente', 'negado')),
           'corrigidos', (select count(*) from public.rv_apontamentos a where a.contestacao_id = c.id and a.substituido_em is null and a.resposta_situacao in ('corrigido', 'procedente', 'aceito', 'alterado')),
           'nps_token', (select n.token from public.rv_nps n where n.origem = 'contestacao' and n.contestacao_id = c.id),
           'vistoria_id', coalesce(c.vistoria_id, l.vistoria_id),
           'laudo_caminho', l.caminho, 'laudo_versao', l.versao) order by up.id), '[]'::jsonb)
    into v
    from up
    left join public.rv_contestacoes c on c.id = up.contestacao_id
    left join public.rv_contestacao_identidade i on i.contestacao_id = c.id
    left join public.rv_contestacao_laudos l on l.id = up.laudo_id
    left join public.app_vistorias v on v.id = coalesce(c.vistoria_id, l.vistoria_id)
    left join public.rv_revisoes r on r.vistoria_id = coalesce(c.vistoria_id, l.vistoria_id)
    left join public.portal_imobiliarias im on im.id = r.imob_id;
  return v;
end $$;
revoke all on function public.rv_emails_pegar(integer) from public, anon, authenticated;
