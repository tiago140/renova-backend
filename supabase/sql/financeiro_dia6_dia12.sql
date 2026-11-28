-- Financeiro (Tiago, 28/11/2026): vencimento no dia 12 (aprovado no dia 12 ou depois: 5 dias após aprovar — função
-- asaas, vencimentoFechamento) e, sem aprovação da imobiliária até o dia 6, SÓ avisa a equipe (não aprova sozinho).
do $mig$
declare d text;
begin
-- dia fixo de vencimento configurável (padrão 12)
alter table public.portal_cobranca_cfg add column if not exists dia_vencimento int not null default 12;

d := pg_get_functiondef('public.portal_rotina_diaria'::regproc);
if position('dia6|' in d) = 0 then
  d := replace(d, $x$  -- 2a) boleto vence hoje$x$, $x$  -- 1b) dia 6 em diante sem aprovação da imobiliária: avisa a EQUIPE uma vez (não aprova sozinho)
  if extract(day from hoje) >= 6 then
    for r in select l.*, i.nome from portal_lotes l join portal_imobiliarias i on i.id = l.imob_id
             where l.liberado and not coalesce(l.aprovado,false) and not coalesce(l.recebido,false) and coalesce(l.conf_status,'') <> 'devolvido'
               and l.mes = to_char(hoje, 'YYYY-MM') loop
      if portal_lembrar('dia6|'||r.mes||'|'||r.imob_id, 'aprovar_equipe', 'equipe',
           r.nome||': fechamento de '||portal_mes_nome(r.mes)||' sem aprovação',
           'A imobiliária não aprovou até o dia 6. Fale com ela ou use "Aprovar e cobrar" pela imobiliária. O vencimento é o dia 12 (depois do dia 12, 5 dias após aprovar).',
           'financeiro', r.mes) then n_aprov := n_aprov + 1; end if;
    end loop;
  end if;
  -- 2a) boleto vence hoje$x$);
  d := replace(d, $x$'Confira as vistorias e aprove (ou devolva para análise) no portal. Assim que aprovar, o boleto sai na hora.'$x$,
                  $x$'Confira as vistorias e aprove (ou devolva para análise) no portal até o dia 6. Assim que aprovar, o boleto sai na hora, com vencimento no dia 12.'$x$);
  if position('dia6|' in d) = 0 then raise exception 'trecho da rotina nao encontrado'; end if;
  execute d;
end if;
end $mig$;
