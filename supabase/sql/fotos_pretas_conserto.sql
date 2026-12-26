-- Conserto da medição de fotos escuras, parada desde 15/12/2026.
-- Causa: a função fotos-brilho passou a exigir credencial e rv_fotos_pretas_ciclo continuou chamando sem ela (401).
-- ADITIVO: troca o corpo de 2 funções que já existem. Nada de DROP/DELETE/TRUNCATE.
-- Ordem: 1º este script; 2º publicar a fotos-brilho. Entre um e outro continua como hoje (recusada).
--
-- 1) O ciclo manda o x-ia-segredo do cofre, como as outras rotinas da IA.
create or replace function public.rv_fotos_pretas_ciclo()
returns jsonb language plpgsql security definer set search_path to '' as $function$
declare res jsonb; novas int; s text;
begin
  res := public.rv_fotos_pretas_ocultar();           -- o que já foi medido no ciclo anterior
  insert into public.rv_fotos_brilho (foto_id, vistoria_id, caminho_mini, mini_bytes)
  select f.id, f.vistoria_id, o.name, (o.metadata->>'size')::int
    from public.app_fotos f join storage.objects o on o.bucket_id = 'vistorias' and o.name = regexp_replace(f.storage_path, '\.jpg$', '.mini.jpg')
   where f.midia = 'foto' and f.confirmada and f.criado_em > now() - interval '3 days' and (o.metadata->>'size')::int < 4000
  on conflict (foto_id) do nothing;
  get diagnostics novas = row_count;
  if exists (select 1 from public.rv_fotos_brilho where medido_em is null) then
    select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_ia_segredo';
    if s is not null then
      perform net.http_post(url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/fotos-brilho', body := '{}'::jsonb,
                            headers := jsonb_build_object('Content-Type', 'application/json', 'x-ia-segredo', s),
                            timeout_milliseconds := 120000);
    end if;
  end if;
  return res || jsonb_build_object('novas_suspeitas', novas);
end $function$;

-- 2) Foto preta só é ocultada sozinha enquanto a vistoria NÃO foi entregue. Liberada, em contestação ou encerrada: a foto é
--    medida, mas a vistoria não muda (a maior parte da fila acumulada é de vistorias já liberadas).
create or replace function public.rv_fotos_pretas_ocultar()
returns jsonb language plpgsql security definer set search_path to '' as $function$
declare r record; n int := 0; vs uuid[] := '{}'; v uuid;
begin
  for r in
    select b.foto_id, b.vistoria_id, f.item_id
      from public.rv_fotos_brilho b join public.app_fotos f on f.id = b.foto_id
     where b.media < 12 and b.p95 < 30 and f.confirmada and coalesce(f.origem, '') <> 'painel'
       and not exists (select 1 from public.rv_midias_ajustes a where a.foto_id = b.foto_id and a.acao = 'ocultar')
       and not exists (select 1 from public.rv_revisoes x where x.vistoria_id = b.vistoria_id and x.situacao <> 'em_revisao')
  loop
    insert into public.rv_midias_ajustes (vistoria_id, foto_id, acao, item_id, motivo, por)
    values (r.vistoria_id, r.foto_id, 'ocultar', r.item_id, 'Foto preta (câmera tapada): tirada do laudo automaticamente', 'sistema');
    n := n + 1;
    if not r.vistoria_id = any (vs) then vs := vs || r.vistoria_id; end if;
  end loop;
  foreach v in array vs loop
    update public.app_vistorias x set snapshot = public.rv_midias_aplicar(v, x.snapshot), atualizado_em = now()
     where x.id = v and x.snapshot is not null;
  end loop;
  return jsonb_build_object('ocultadas', n, 'vistorias', coalesce(array_length(vs, 1), 0));
end $function$;
