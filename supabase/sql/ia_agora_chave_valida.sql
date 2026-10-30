-- Só dispara com a chave anon de verdade no Vault (um JWT: "eyJ…" em 3 partes). Com outro valor o gateway recusa
-- (401 "Invalid JWT") a cada minuto; melhor nem chamar até a chave estar certa. (Aplicado em 30/10/2026.)
create or replace function public.rv_ia_agora_disparar()
returns void language plpgsql security definer set search_path = '' as $$
declare s text; a text;
begin
  if not public.rv_ia_agora_ha_trabalho() then return; end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'rv_ia_segredo';
  select btrim(decrypted_secret) into a from vault.decrypted_secrets where name = 'rv_anon_jwt';
  if s is null or a is null or a not like 'eyJ%' or coalesce(array_length(string_to_array(a, '.'), 1), 0) <> 3 then
    return;
  end if;
  perform net.http_post(
    url := 'https://xzpgufkdhtsyfiljvosi.supabase.co/functions/v1/painel-ia',
    body := jsonb_build_object('acao', 'agora_rodar', 'origem', 'cron'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-ia-segredo', s,
                                  'Authorization', 'Bearer ' || a, 'apikey', a),
    timeout_milliseconds := 150000);
end $$;
revoke all on function public.rv_ia_agora_disparar() from public, anon, authenticated;
