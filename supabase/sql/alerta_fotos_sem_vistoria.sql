-- Alerta: fotos no servidor sem linha em app_vistorias há mais de 2 horas.
-- Aditivo. Só avisa a equipe (portal_notificacoes); não altera nem apaga nada.
create or replace function public.rv_alerta_fotos_sem_vistoria()
returns integer language plpgsql security definer set search_path = '' as $f$
declare x record; n integer := 0;
begin
  for x in
    select f.vistoria_id, max(f.vistoriador_email) as email, count(*) as fotos, min(f.criado_em) as primeira
      from public.app_fotos f
     where not exists (select 1 from public.app_vistorias v where v.id = f.vistoria_id)
     group by f.vistoria_id
    having min(f.criado_em) < now() - interval '2 hours'
  loop
    if not exists (select 1 from public.portal_notificacoes p
                    where p.para = 'equipe' and p.ref = x.vistoria_id::text
                      and p.titulo like 'FOTOS SEM VISTORIA%' and p.criado_em > now() - interval '24 hours') then
      insert into public.portal_notificacoes (para, titulo, texto, tab, ref)
      values ('equipe', 'FOTOS SEM VISTORIA',
              x.fotos || ' foto(s) de ' || coalesce(x.email,'vistoriador desconhecido') ||
              ' chegaram há mais de 2 h, mas os dados da vistoria não. Peça ao vistoriador para tocar em "Enviar agora" ou use o reenvio forçado.',
              'vistorias', x.vistoria_id::text);
      n := n + 1;
    end if;
  end loop;
  return n;
end $f$;
revoke all on function public.rv_alerta_fotos_sem_vistoria() from public, anon, authenticated;

select cron.schedule('renova-alerta-fotos-sem-vistoria', '*/30 * * * *', $$select public.rv_alerta_fotos_sem_vistoria()$$)
 where not exists (select 1 from cron.job where jobname = 'renova-alerta-fotos-sem-vistoria');
