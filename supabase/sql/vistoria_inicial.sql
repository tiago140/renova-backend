-- Vistoria inicial no agendamento (Tiago 08/11/2026).
-- Saída ← entrada (ou constatação); revistoria ← saída. Vale no Novo agendamento do painel e no agendamento pela rescisão.
--   1) rv_origem_sugerida: o painel mostra a vistoria do sistema que o app vai usar (mesmo imóvel do cadastro,
--      mesmo código do cliente na mesma imobiliária, ou mesma rua e número) e grava em portal_agenda.origem_id.
--   2) PDF da vistoria inicial anexado direto no agendamento: bucket "rescisoes", pasta agenda/<agenda_id>/.
--      A função entrada-agenda lê com a IA e o app recebe pronto ("Montar pelo PDF" ou "Abrir o PDF").
--   3) rv_entrada_agenda_pdf: na revistoria, procura o PDF da SAÍDA anexado na rescisão (categoria vist_saida).
--   4) Revistoria agendada pela rescisão: liga sozinha a saída feita pela Renova (origem_id).
-- Pode rodar de novo sem problema (idempotente).

-- 1) Vistoria do sistema que serve de origem para um agendamento novo.
create or replace function public.rv_origem_sugerida(p_imovel_id uuid, p_tipo text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  im public.rv_imoveis;
  v_tipos text[];
  v_rua text;
  v_num text;
  v jsonb;
begin
  select * into im from public.rv_imoveis where id = p_imovel_id;
  if not found then return null; end if;
  if not (coalesce(public.app_eh_gestor(), false)
          or coalesce(im.imob_id in (select public.rv_minhas_imobs()), false)) then
    return null;
  end if;
  v_tipos := case when upper(coalesce(p_tipo, '')) like 'SAI%' then array['entrada', 'constatacao']
                  when upper(coalesce(p_tipo, '')) like 'REV%' then array['saida'] end;
  if v_tipos is null then return null; end if;
  v_rua := btrim(public.app_sem_acento(coalesce(im.logradouro, '')));
  v_num := regexp_replace(coalesce(im.numero, ''), '\D', '', 'g');

  select jsonb_build_object('id', x.id, 'tipo', x.tipo, 'endereco', x.endereco, 'data', x.data,
                            'vistoriador', x.vist, 'codigo_rv', x.codigo_rv, 'por', x.por)
    into v
    from (
      select vi.id, vi.tipo, vi.endereco,
             coalesce(nullif(vi.snapshot -> 'vistoria' ->> 'inicio', '')::timestamptz, vi.criado_em) as data,
             coalesce(nullif(vi.snapshot -> 'vistoria' ->> 'vistoriador', ''), vi.vistoriador_email) as vist,
             coalesce(a.codigo_rv, vi.snapshot -> 'vistoria' ->> 'codigo_rv') as codigo_rv,
             case when a.imovel_id = p_imovel_id then 'imovel'
                  when nullif(btrim(im.codigo_imobiliaria), '') is not null
                       and upper(btrim(a.codigo_cliente)) = upper(btrim(im.codigo_imobiliaria)) then 'codigo'
                  else 'endereco' end as por
        from public.app_vistorias vi
        left join public.portal_agenda a on a.id = vi.agenda_id
       where vi.tipo = any(v_tipos)
         and vi.snapshot is not null
         and (a.imovel_id = p_imovel_id
              or (nullif(btrim(im.codigo_imobiliaria), '') is not null
                  and upper(btrim(a.codigo_cliente)) = upper(btrim(im.codigo_imobiliaria))
                  and (im.imob_id is null or coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)) = im.imob_id))
              or (length(v_rua) >= 6 and v_num <> ''
                  and public.app_sem_acento(vi.endereco) like '%' || v_rua || '%'
                  and vi.endereco ~ ('(^|\D)' || v_num || '(\D|$)')))
       order by case when a.imovel_id = p_imovel_id then 0
                     when upper(btrim(a.codigo_cliente)) = upper(btrim(im.codigo_imobiliaria)) then 1
                     else 2 end,
                data desc
       limit 1
    ) x;
  return v;
end $$;
revoke all on function public.rv_origem_sugerida(uuid, text) from public, anon;
grant execute on function public.rv_origem_sugerida(uuid, text) to authenticated;

-- 2) PDF da vistoria inicial no próprio agendamento: rescisoes/agenda/<agenda_id>/<arquivo>.pdf
-- Corrigido em 09/11/2026 ("Não foi possível carregar as fotos agora"):
-- As políticas resc_arq_agenda_* (vistoria_inicial.sql, 08/11) chamavam public.rv_imob_por_nome, que o usuário logado
-- não pode executar. O Storage avalia todas as políticas de leitura de storage.objects, então a assinatura das fotos
-- (bucket vistorias) falhava com "permission denied for function rv_imob_por_nome".
-- Agora a checagem fica numa função própria (security definer) que o usuário logado pode chamar. Pode rodar de novo.

create or replace function public.rv_pode_arquivo_agenda(p_agenda text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(public.app_eh_gestor(), false)
      or exists (select 1 from public.portal_agenda a
                  where a.id = p_agenda
                    and coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)) in (select public.rv_minhas_imobs()))
$$;
revoke all on function public.rv_pode_arquivo_agenda(text) from public, anon;
grant execute on function public.rv_pode_arquivo_agenda(text) to authenticated;

drop policy if exists resc_arq_agenda_criar on storage.objects;
create policy resc_arq_agenda_criar on storage.objects for insert to authenticated
  with check (bucket_id = 'rescisoes' and split_part(name, '/', 1) = 'agenda'
              and public.rv_pode_arquivo_agenda(split_part(name, '/', 2)));
drop policy if exists resc_arq_agenda_ler on storage.objects;
create policy resc_arq_agenda_ler on storage.objects for select to authenticated
  using (bucket_id = 'rescisoes' and split_part(name, '/', 1) = 'agenda'
         and public.rv_pode_arquivo_agenda(split_part(name, '/', 2)));

-- 3) Qual PDF serve de vistoria inicial: saída ← entrada anexada na rescisão; revistoria ← saída anexada na rescisão;
--    senão o PDF anexado direto no agendamento (portal_agenda.entrada_pdf_path).
create or replace function public.rv_entrada_agenda_pdf(p_agenda text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare a public.portal_agenda; v_path text; v_nome text; v_rev boolean;
begin
  select * into a from public.portal_agenda where id = p_agenda;
  if not found then raise exception 'Agendamento não encontrado.' using errcode = 'P0002'; end if;
  if not (coalesce(public.app_eh_gestor(), false)
          or coalesce(coalesce(a.imob_id, public.rv_imob_por_nome(a.empresa)) in (select public.rv_minhas_imobs()), false)) then
    raise exception 'Sem acesso a este agendamento.' using errcode = '42501';
  end if;
  v_rev := upper(coalesce(a.tipo, '')) like 'REV%';
  if v_rev then
    select x.path, x.nome into v_path, v_nome from public.portal_resc_docs x
      join public.portal_rescisoes r on r.id = x.rescisao_id
     where r.etapas -> '_revistoria' ->> 'agenda_id' = p_agenda and x.categoria = 'vist_saida'
       and (x.tipo ilike '%pdf%' or x.nome ilike '%.pdf')
     order by x.criado_em desc limit 1;
  else
    select x.path, x.nome into v_path, v_nome from public.portal_resc_docs x
      join public.portal_rescisoes r on r.id = x.rescisao_id
     where r.agenda_id = p_agenda and x.categoria = 'vist_entrada' and (x.tipo ilike '%pdf%' or x.nome ilike '%.pdf')
     order by x.criado_em desc limit 1;
  end if;
  v_path := coalesce(v_path, a.entrada_pdf_path);
  return jsonb_build_object('path', v_path, 'nome', v_nome, 'imovel', a.imovel, 'empresa', a.empresa,
                            'tipo', upper(coalesce(a.tipo, '')), 'origem_id', a.origem_id,
                            'ja_lido', a.entrada_laudo_lido is not null and v_path is not distinct from a.entrada_pdf_path);
end $$;

-- 4) Revistoria agendada pela rescisão: a saída da Renova dessa rescisão vira a origem (o app monta sozinho).
create or replace function public.rv_resc_revistoria_origem_tg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_ag text := nullif(new.etapas -> '_revistoria' ->> 'agenda_id', ''); v_saida uuid;
begin
  if v_ag is null or new.agenda_id is null then return null; end if;
  select v.id into v_saida from public.app_vistorias v
   where v.agenda_id = new.agenda_id and v.tipo = 'saida' and v.snapshot is not null
   order by v.atualizado_em desc limit 1;
  if v_saida is not null then
    update public.portal_agenda set origem_id = v_saida::text
     where id = v_ag and coalesce(origem_id, '') = '';
  end if;
  return null;
end $$;
drop trigger if exists rv_resc_revistoria_origem on public.portal_rescisoes;
create trigger rv_resc_revistoria_origem after insert or update of etapas, agenda_id on public.portal_rescisoes
  for each row execute function public.rv_resc_revistoria_origem_tg();

-- Revistorias de rescisão já agendadas e ainda sem origem: liga agora.
update public.portal_agenda a set origem_id = s.id::text
  from public.portal_rescisoes r
  join lateral (select v.id from public.app_vistorias v
                 where v.agenda_id = r.agenda_id and v.tipo = 'saida' and v.snapshot is not null
                 order by v.atualizado_em desc limit 1) s on true
 where a.id = r.etapas -> '_revistoria' ->> 'agenda_id'
   and coalesce(a.origem_id, '') = '';
