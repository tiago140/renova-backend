-- IA mais inteligente, mais invasiva e na hora (pedido do Tiago, 30/10/2026: "a AI precisa ser mais inteligente e mais
-- invasiva na correção, fazendo a maioria do trabalho de forma mais rápida").
-- 1) Qualidade sem pagar o completo inteiro ("tem como melhorar o custo e manter a qualidade?"): o modo segue o
--    econômico, mas a correção do texto (agora com as fotos do item junto) e a revisão geral passam para o Sonnet; fotos
--    soltas (nível 2) seguem no Haiku e não repetem a foto que o texto já viu; críticos no Sonnet; o app não muda.
-- 2) Correção da IA só espera o Aceitar (código 'correcoes_ia', tipo 'fato') quando traz DEFEITO VISTO SÓ NA FOTO
--    (alteração com motivo "defeito na foto"). Voz mal reconhecida, termo oficial, o que veio da ficha e o que a foto
--    mostra (cor, material, peças: motivo "foto") entram direto como 'escrita' — o revisor só desfaz se quiser.
--    As correções de fato ainda pendentes nas revisões abertas passam a 'escrita' (nenhuma tinha defeito da foto).
-- 3) Revisão NA HORA: pg_cron a cada minuto chama a painel-ia {acao:"agora_rodar"} enquanto houver vistoria que chegou
--    com item sem revisão; o lote (Message Batches, até ~1 h) fica desligado. A chamada leva o x-ia-segredo e a chave
--    anon do Vault ('rv_anon_jwt'; ver ia_lote_jwt.sql) — sem a chave, não dispara (o gateway recusaria com 401).

update public.rv_ajustes set valor = '"economico"'::jsonb where chave = 'ia_modo';
update public.rv_ajustes
   set valor = jsonb_set(jsonb_set(valor, '{economico,painel_texto}', '"claude-sonnet-5-5"'::jsonb),
                         '{economico,painel_geral}', '"claude-sonnet-5-5"'::jsonb)
 where chave = 'ia_modelos';

do $$
declare d text := pg_get_functiondef('public.rv_ia_gravar(uuid, jsonb)'::regprocedure);
  cond text := $c$coalesce(p_resultado -> 'alteracoes', '[]'::jsonb) @> '[{"motivo": "defeito na foto"}]'::jsonb$c$;
begin
  if d like '%defeito na foto%' then return; end if;
  d := replace(d, $x$case when v_fato then 'fato' else 'escrita' end$x$, 'case when ' || cond || $x$ then 'fato' else 'escrita' end$x$);
  d := replace(d, $x$v_sug := case when v_fato then 1 else 0 end;$x$, 'v_sug := case when ' || cond || ' then 1 else 0 end;');
  if (length(d) - length(replace(d, 'defeito na foto', ''))) / length('defeito na foto') <> 2 then
    raise exception 'rv_ia_gravar: trechos não encontrados';
  end if;
  execute d;
end $$;

update public.rv_correcoes c set tipo = 'escrita'
  from public.rv_revisoes r
 where r.vistoria_id = c.vistoria_id and r.situacao = 'em_revisao'
   and c.origem = 'ia' and c.tipo = 'fato' and c.situacao = 'aplicada'
   and not coalesce(c.alteracoes, '[]'::jsonb) @> '[{"motivo": "defeito na foto"}]'::jsonb;

insert into public.rv_ajustes (chave, valor) values ('ia_agora', '{"ativo": true}'::jsonb)
on conflict (chave) do update set valor = excluded.valor;
update public.rv_ajustes set valor = jsonb_set(valor, '{ativo}', 'false'::jsonb) where chave = 'ia_lote';

create or replace function public.rv_ia_agora_ha_trabalho()
returns boolean language plpgsql stable security definer set search_path = '' as $$
declare v uuid; s jsonb;
begin
  if not coalesce((select (a.valor ->> 'ativo')::boolean from public.rv_ajustes a where a.chave = 'ia_agora'), false) then
    return false;
  end if;
  for v in select * from public.rv_ia_lote_candidatas() loop
    s := public.rv_ia_situacao(v);
    if jsonb_array_length(coalesce(s -> 'itens_pendentes', '[]'::jsonb)) > 0
       or not coalesce((s ->> 'geral_concluida')::boolean, false) then
      return true;
    end if;
  end loop;
  return false;
end $$;

create or replace function public.rv_ia_agora_disparar()
returns void language plpgsql security definer set search_path = '' as $$
declare s text; a text;
begin
  if not public.rv_ia_agora_ha_trabalho() then return; end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_ia_segredo';
  select decrypted_secret into a from vault.decrypted_secrets where name = 'rv_anon_jwt';
  if s is null or nullif(btrim(a), '') is null then return; end if;
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/painel-ia',
    body := jsonb_build_object('acao', 'agora_rodar', 'origem', 'cron'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-ia-segredo', s,
                                  'Authorization', 'Bearer ' || btrim(a), 'apikey', btrim(a)),
    timeout_milliseconds := 150000);
end $$;

revoke all on function public.rv_ia_agora_ha_trabalho() from public, anon, authenticated;
revoke all on function public.rv_ia_agora_disparar() from public, anon, authenticated;

select cron.schedule('renova-ia-agora', '* * * * *', $$select public.rv_ia_agora_disparar()$$);
