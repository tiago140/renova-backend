-- Correção (Tiago, 21/11/2026): "Correção concluída" vale sempre. A vistoria vai para "Aguardando liberação" mesmo com
-- apontamentos abertos (o cartão mostra "N itens a conferir"); quem libera decide. Sem a marcação, continua indo
-- sozinha quando a NOVA terminou e não sobrou nada aberto.
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.proname = 'rv_correcao_painel';
  if position('when b.correcao_ok_em is not null or (b.achados_abertos = 0 and' in d) = 0 then
    if d !~ 'when b\.achados_abertos = 0 and \(b\.correcao_ok_em is not null\s+or \(b\.ia_em is not null and b\.a_decidir = 0 and b\.sugeridas = 0 and b\.ia_rodando = 0\)\) then ''liberar''' then
      raise exception 'rv_correcao_painel: âncora não encontrada';
    end if;
    execute regexp_replace(d,
      'when b\.achados_abertos = 0 and \(b\.correcao_ok_em is not null\s+or \(b\.ia_em is not null and b\.a_decidir = 0 and b\.sugeridas = 0 and b\.ia_rodando = 0\)\) then ''liberar''',
      'when b.correcao_ok_em is not null or (b.achados_abertos = 0 and b.ia_em is not null and b.a_decidir = 0 and b.sugeridas = 0 and b.ia_rodando = 0) then ''liberar''');
  end if;
end $$;
