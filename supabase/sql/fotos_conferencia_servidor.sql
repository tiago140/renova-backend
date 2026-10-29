-- Conferência das fotos NO SERVIDOR (antes só o celular conferia o hash).
-- O app manda o MD5 do arquivo junto com a linha de app_fotos. Ao gravar a
-- linha como confirmada, o banco compara esse MD5 com o eTag que o Storage
-- calculou do arquivo recebido (upload simples: eTag = MD5 do conteúdo) e o
-- tamanho com o do arquivo guardado. Se não bater, recusa: o app reenvia.
-- Uploads em partes (TUS, arquivos grandes) têm eTag "md5-N": aí só o tamanho é conferido.
-- Aditivo: coluna nova e trigger; versões antigas do app (sem md5) seguem iguais.

alter table public.app_fotos add column if not exists md5 text;

create or replace function public.rv_app_fotos_conferir()
returns trigger
language plpgsql
security definer
set search_path = public, storage
as $$
declare
  v_etag text;
  v_tamanho bigint;
  v_achou boolean;
begin
  if not coalesce(new.confirmada, false) or new.md5 is null or new.storage_path is null then
    return new;
  end if;
  select true, trim(both '"' from o.metadata->>'eTag'), (o.metadata->>'size')::bigint
    into v_achou, v_etag, v_tamanho
    from storage.objects o
   where o.bucket_id = 'vistorias' and o.name = new.storage_path;
  if not coalesce(v_achou, false) then
    raise exception 'foto_ausente: o arquivo % não está no servidor', new.storage_path;
  end if;
  if new.bytes is not null and v_tamanho is not null and v_tamanho <> new.bytes then
    raise exception 'foto_divergente: tamanho % no servidor, % no celular', v_tamanho, new.bytes;
  end if;
  if v_etag ~ '^[0-9a-fA-F]{32}$' and lower(v_etag) <> lower(new.md5) then
    raise exception 'foto_divergente: conteúdo diferente do celular (md5)';
  end if;
  return new;
end;
$$;

create or replace trigger app_fotos_conferir
  before insert or update on public.app_fotos
  for each row execute function public.rv_app_fotos_conferir();
