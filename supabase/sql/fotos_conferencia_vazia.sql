-- 19/12/2026: o servidor recusa foto vazia mesmo quando o app não manda o MD5 (caso do iPhone).
-- Só aditivo: troca o corpo do gatilho rv_app_fotos_conferir (sem tocar em tabela, coluna ou dado).
-- Regras novas (além das que já existiam, que continuam iguais quando há MD5):
--   1. confirmada com bytes = 0 é recusada (em linha nova, ou quando o valor de bytes muda);
--   2. confirmada com o arquivo existente no Storage e de 0 byte é recusada;
--   3. confirmada com o arquivo existente e tamanho diferente de bytes é recusada, com ou sem MD5.
-- Arquivo ausente sem MD5 continua aceito, como antes (a ordem de envio do iPhone não muda).
create or replace function public.rv_app_fotos_conferir()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_etag text;
  v_tamanho bigint;
  v_achou boolean;
begin
  if not coalesce(new.confirmada, false) or new.storage_path is null then
    return new;
  end if;

  if new.bytes = 0 and (tg_op = 'INSERT' or new.bytes is distinct from old.bytes) then
    raise exception 'foto_vazia: a foto % veio com 0 byte', new.storage_path;
  end if;

  select true, trim(both '"' from o.metadata->>'eTag'), (o.metadata->>'size')::bigint
    into v_achou, v_etag, v_tamanho
    from storage.objects o
   where o.bucket_id = 'vistorias' and o.name = new.storage_path;

  if new.md5 is not null and not coalesce(v_achou, false) then
    raise exception 'foto_ausente: o arquivo % não está no servidor', new.storage_path;
  end if;
  if coalesce(v_achou, false) and v_tamanho = 0 then
    raise exception 'foto_vazia: o arquivo % está vazio no servidor', new.storage_path;
  end if;
  if coalesce(v_achou, false) and new.bytes is not null and v_tamanho is not null and v_tamanho <> new.bytes then
    raise exception 'foto_divergente: tamanho % no servidor, % no celular', v_tamanho, new.bytes;
  end if;
  if new.md5 is not null and v_etag ~ '^[0-9a-fA-F]{32}$' and lower(v_etag) <> lower(new.md5) then
    raise exception 'foto_divergente: conteúdo diferente do celular (md5)';
  end if;
  return new;
end;
$function$;
