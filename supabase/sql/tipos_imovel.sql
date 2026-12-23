-- Mais tipos de imóvel no cadastro (Tiago, 23/12/2026): galpão, barracão, salão comercial, loja e outros.
-- Só amplia: os seis tipos antigos continuam valendo e nenhum imóvel cadastrado muda. O tipo é gravado como a pessoa lê,
-- porque vai como texto para a agenda, os apps e a vistoria. A troca das duas travas é feita na mesma transação.
create or replace function public.rv_tipo_imovel_valido(t text) returns boolean
language sql immutable set search_path to '' as $$
  select t in ('apartamento', 'kitnet', 'cobertura', 'casa', 'casa em condomínio', 'sobrado', 'chácara',
               'sala comercial', 'salão comercial', 'loja', 'galpão', 'barracão', 'prédio comercial', 'comercial',
               'terreno', 'outro')
$$;
grant execute on function public.rv_tipo_imovel_valido(text) to authenticated, service_role;

alter table public.rv_imoveis drop constraint rv_imoveis_tipo_check,
  add constraint rv_imoveis_tipo_check check (tipo is null or tipo in ('apartamento', 'kitnet', 'cobertura', 'casa', 'casa em condomínio', 'sobrado', 'chácara',
    'sala comercial', 'salão comercial', 'loja', 'galpão', 'barracão', 'prédio comercial', 'comercial', 'terreno', 'outro'));
alter table public.rv_pedidos_externos drop constraint rv_pedidos_externos_tipo_imovel_check,
  add constraint rv_pedidos_externos_tipo_imovel_check check (tipo_imovel in ('apartamento', 'kitnet', 'cobertura', 'casa', 'casa em condomínio', 'sobrado', 'chácara',
    'sala comercial', 'salão comercial', 'loja', 'galpão', 'barracão', 'prédio comercial', 'comercial', 'terreno', 'outro'));

-- As duas funções mudam só na linha do tipo; se a linha não for a esperada, nada é aplicado.
do $do$
declare d text; n text;
begin
  d := pg_get_functiondef('public.rv_upsert_imovel_interno(jsonb,text)'::regprocedure);
  n := replace(d, $x$and p ->> 'tipo' not in ('casa', 'apartamento', 'sobrado', 'comercial', 'terreno', 'outro') then$x$,
                  $x$and not public.rv_tipo_imovel_valido(p ->> 'tipo') then$x$);
  if n = d then raise exception 'rv_upsert_imovel_interno: linha do tipo não encontrada'; end if;
  execute n;

  -- endereço digitado na agenda: "Galpão 2", "Loja 5"… já sugere o tipo certo
  d := pg_get_functiondef('public.rv_endereco_da_agenda(text)'::regprocedure);
  n := replace(d, $x$tipo := case when upper(comp) ~ '\m(SALA|LOJA|GALP[AÃ]O|BARRAC[AÃ]O|COMERCIAL)\M' then 'comercial'$x$,
                  $x$tipo := case when upper(comp) ~ '\mGALP[AÃ]O\M' then 'galpão'
               when upper(comp) ~ '\mBARRAC[AÃ]O\M' then 'barracão'
               when upper(comp) ~ '\mSAL[AÃ]O COMERCIAL\M' then 'salão comercial'
               when upper(comp) ~ '\mLOJA\M' then 'loja'
               when upper(comp) ~ '\mSALA\M' then 'sala comercial'
               when upper(comp) ~ '\mCOMERCIAL\M' then 'comercial'$x$);
  if n = d then raise exception 'rv_endereco_da_agenda: linha do tipo não encontrada'; end if;
  execute n;
end $do$;
