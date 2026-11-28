-- Prazo da Renova para responder a contestação (Tiago, 28/11/2026): 2 dias úteis (seg a sex) a partir do envio.
-- Alerta "responder até" a partir de 1 dia útil; depois de 2 dias úteis, "prazo vencido" (gravidade alta).
do $mig$
declare d text;
begin
execute $f$
create or replace function public.rv_somar_dias_uteis(p_de timestamptz, p_dias int)
 returns timestamptz language plpgsql immutable set search_path to ''
as $b$
declare t timestamptz := p_de; n int := 0;
begin
  if p_de is null then return null; end if;
  while n < p_dias loop
    t := t + interval '1 day';
    if extract(isodow from (t at time zone 'America/Sao_Paulo')) < 6 then n := n + 1; end if;
  end loop;
  return t;
end $b$
$f$;
alter table public.rv_contestacoes add column if not exists responder_ate timestamptz;
execute $f$
create or replace function public.rv_contestacao_responder_ate_tg() returns trigger language plpgsql set search_path to ''
as $b$
begin
  new.responder_ate := public.rv_somar_dias_uteis(new.enviada_em,
    coalesce(public.rv_num(public.rv_ajuste_json('contestacao_resposta', '{}'::jsonb) ->> 'dias_uteis'), 2)::int);
  return new;
end $b$
$f$;
drop trigger if exists rv_contestacao_responder_ate on public.rv_contestacoes;
create trigger rv_contestacao_responder_ate before insert or update of enviada_em on public.rv_contestacoes
  for each row execute function public.rv_contestacao_responder_ate_tg();
update public.rv_contestacoes set responder_ate = public.rv_somar_dias_uteis(enviada_em, 2) where enviada_em is not null;

d := pg_get_functiondef('public.rv_alertas_calc'::regproc);
if position('responder_ate' in d) = 0 then
  d := replace(d, $x$  select 'contestacao:' || c.id, 'contestacao', 'alta',
         'Contestação aberta há ' || floor(extract(epoch from (now() - c.enviada_em)) / 86400) || ' dias',
         coalesce(c.nome, '') || ' · ' || coalesce(r.codigo_rv, ''), '/contestacoes/' || c.id, c.enviada_em
    from public.rv_contestacoes c left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
   where c.situacao = 'aberta' and c.enviada_em is not null and c.enviada_em < now() - make_interval(days => v_cont::integer)$x$,
  $x$  select 'contestacao:' || c.id || case when now() > c.responder_ate then ':atrasada' else ':vence' end, 'contestacao',
         case when now() > c.responder_ate then 'alta' else 'media' end,
         case when now() > c.responder_ate then 'Contestação sem resposta · prazo vencido'
              else 'Contestação: responder até ' || to_char(c.responder_ate at time zone 'America/Sao_Paulo', 'DD/MM HH24:MI') end,
         coalesce(c.nome, '') || ' · ' || coalesce(r.codigo_rv, '') || ' · prazo de 2 dias úteis', '/contestacoes/' || c.id, c.enviada_em
    from public.rv_contestacoes c left join public.rv_revisoes r on r.vistoria_id = c.vistoria_id
   where c.situacao = 'aberta' and c.responder_ate is not null
     and now() > public.rv_somar_dias_uteis(c.enviada_em, 1)$x$);
  if position('responder_ate' in d) = 0 then raise exception 'trecho do alerta nao encontrado'; end if;
  execute d;
end if;
end $mig$;
