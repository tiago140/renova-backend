-- Revisão da IA em lote (30/10/2026): o pg_cron chamava a painel-ia só com o header x-ia-segredo, e a função é publicada
-- com a verificação de JWT LIGADA no gateway — que recusava tudo com 401 "Missing authorization header" a cada 10 min
-- (o lote nunca rodou). Agora a chamada leva também "Authorization: Bearer <chave anon>" (chave pública do projeto, a
-- mesma do painel), lida do Vault ('rv_anon_jwt'). O gateway aceita, e a função continua conferindo o x-ia-segredo
-- (servidor) antes de qualquer coisa. Sem o segredo no Vault, segue como antes.
create or replace function public.rv_ia_lote_disparar()
returns void language plpgsql security definer set search_path = '' as $$
declare s text; a text;
begin
  if not public.rv_ia_lote_ha_trabalho() then return; end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_ia_segredo';
  if s is null then return; end if;
  select decrypted_secret into a from vault.decrypted_secrets where name = 'rv_anon_jwt';
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/painel-ia',
    body := jsonb_build_object('acao', 'lote_rodar', 'origem', 'cron'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-ia-segredo', s)
               || case when nullif(btrim(a), '') is not null
                       then jsonb_build_object('Authorization', 'Bearer ' || btrim(a), 'apikey', btrim(a))
                       else '{}'::jsonb end,
    timeout_milliseconds := 150000);
end $$;
revoke all on function public.rv_ia_lote_disparar() from public, anon, authenticated;
