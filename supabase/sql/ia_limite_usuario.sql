-- Limite de IA por pessoa (descrever-item). Antes qualquer conta logada podia
-- gastar o orçamento inteiro. Agora cada e-mail tem um teto de chamadas por dia
-- (padrão 1500, folgado para 3–4 vistorias grandes; muda em rv_ajustes.ia_limite_dia_usuario).
-- Passou do teto: a função responde 429 com uma mensagem clara. Só a função
-- (chave de serviço) conta; ninguém do app grava aqui direto. Aditivo.

create table if not exists public.rv_ia_uso_usuario (
  email text not null,
  dia date not null,
  chamadas integer not null default 0,
  atualizado_em timestamptz not null default now(),
  primary key (email, dia)
);
alter table public.rv_ia_uso_usuario enable row level security;

create or replace function public.rv_ia_contar_uso(p_email text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_dia date := (now() at time zone 'America/Sao_Paulo')::date;
  v_limite integer := 1500;
  v_n integer;
begin
  if v_email = '' then
    return jsonb_build_object('ok', true, 'chamadas', 0, 'limite', v_limite);
  end if;
  begin
    select coalesce(nullif(a.valor #>> '{}', '')::integer, 1500) into v_limite
      from public.rv_ajustes a where a.chave = 'ia_limite_dia_usuario';
  exception when others then v_limite := 1500;
  end;
  v_limite := coalesce(v_limite, 1500);
  insert into public.rv_ia_uso_usuario as u (email, dia, chamadas)
  values (v_email, v_dia, 1)
  on conflict (email, dia) do update set chamadas = u.chamadas + 1, atualizado_em = now()
  returning chamadas into v_n;
  return jsonb_build_object('ok', v_n <= v_limite, 'chamadas', v_n, 'limite', v_limite);
end $$;

revoke execute on function public.rv_ia_contar_uso(text) from public, anon, authenticated;
grant execute on function public.rv_ia_contar_uso(text) to service_role;
