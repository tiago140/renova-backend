-- Laudo pronto antes do clique: esperar a edição terminar (24/12/2026, egress do Supabase).
-- Antes: 10 s sem mudança já geravam o PDF. Uma vistoria corrigida aos poucos gerou 38 PDFs em 56 min e baixou 7 GB de fotos.
-- Agora: 5 min sem mudança. De 18 a 24/12, 150 dos 400 PDFs foram refeitos em menos de 5 min.
-- Não muda: na liberação o PDF sai na hora, e o clique em "baixar" gera na hora se o pronto estiver desatualizado.
-- Só troca o corpo da função (aditivo, sem mexer em dados). A definição de produção foi conferida em 24/12/2026.
-- Para desfazer: rodar de novo com interval '10 seconds'.

create or replace function public.rv_laudo_processar()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  f record;
  n integer := 0;
begin
  for f in select q.vistoria_id from public.rv_laudo_fila q
            where q.pedido_em < now() - interval '5 minutes'
              and (q.enviado_em is null or q.enviado_em < q.pedido_em)
            order by q.pedido_em limit 20 loop
    perform public.rv_laudo_enviar(f.vistoria_id);
    n := n + 1;
  end loop;
  delete from public.rv_laudo_fila q where q.enviado_em is not null and q.enviado_em >= q.pedido_em
     and q.enviado_em < now() - interval '1 day';
  return n;
end $$;
revoke all on function public.rv_laudo_processar() from public, anon, authenticated;
