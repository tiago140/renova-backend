-- Vistoria inicial em PDF no agendamento: da RENOVA (layout padrão, montada sem IA) ou PDF de TERCEIROS (só guardado e
-- aberto no app, sem montagem). Tiago, 24/12/2026.
-- ADITIVO: 1 coluna nova (nula), 1 ajuste novo (desligado) e a fila de releitura passa a pular o PDF de terceiros.
-- Nada de DROP/DELETE/TRUNCATE.
--   entrada_pdf_selo: 'renova' | 'terceiros' | null (ainda não lido ou lido antes desta mudança)
alter table public.portal_agenda add column if not exists entrada_pdf_selo text;

-- Montar PDF de terceiros com IA: desligado até o Tiago liberar (true liga; vale para entrada-agenda e ler-laudo).
insert into public.rv_ajustes (chave, valor, atualizado_por) values ('laudo_terceiros_ia', 'false'::jsonb, 'sistema')
on conflict (chave) do nothing;

-- Igual à que estava no ar, mais a linha do selo.
create or replace function public.rv_entrada_leitura_pendente()
returns table (agenda_id text, path text, imovel text, tipo text, dono uuid)
language plpgsql security definer set search_path to '' as $function$
#variable_conflict use_column
declare r record;
begin
  select g.id, g.entrada_pdf_path, g.imovel, g.tipo,
         coalesce((select o.owner from storage.objects o where o.bucket_id = 'rescisoes' and o.name = g.entrada_pdf_path limit 1),
                  (select u.id from auth.users u where lower(u.email) = 'tiago@renovavistoria.com.br' limit 1)) dono
    into r
    from public.portal_agenda g
    left join public.rv_entrada_leitura_tentativas t on t.agenda_id = g.id
   where g.entrada_pdf_path like 'agenda/%' and g.entrada_laudo_lido is null
     and g.entrada_pdf_selo is distinct from 'terceiros'
     and (g.tipo ilike 'sa%' or g.tipo ilike 'rev%')
     and g.dia >= ((now() at time zone 'America/Sao_Paulo')::date - 1)
     and g.id not like 'treino-%'
     and coalesce(t.n, 0) < 3 and (t.ultima is null or t.ultima < now() - interval '20 minutes')
   order by g.dia limit 1;
  if r.id is null then return; end if;
  insert into public.rv_entrada_leitura_tentativas as x (agenda_id, n, ultima) values (r.id, 1, now())
  on conflict (agenda_id) do update set n = x.n + 1, ultima = now();
  agenda_id := r.id; path := r.entrada_pdf_path; imovel := r.imovel; tipo := r.tipo; dono := r.dono;
  return next;
end $function$;
