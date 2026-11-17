-- Correção com IA quase autônoma (Tiago, 17/11/2026).
-- 1) Correção de ESCRITA da IA já nasce 'aceita': não pede conferência item a item. Só a que muda informação
--    (tipo 'fato') continua 'aplicada', esperando o aceite antes de liberar.
-- 2) Um texto final por item: ao entrar uma correção nova da IA, as anteriores da IA no mesmo item saem de cena
--    ('substituida'). Acaba a correção sobre correção que gerava empate (correcoes_empate.sql).
-- 3) Padrão da Miguel Imóveis: pintura é "usada"; "nova" só quando o vistoriador escreveu que é nova, e a IA não
--    acrescenta pintura a item descrito sem pintura. (O servidor da IA tem a mesma trava: painel-ia/index.ts.)

create or replace function public.rv_correcoes_antes()
returns trigger
language plpgsql
set search_path to ''
as $$
begin
  if not public.rv_eh_servico() and coalesce(current_setting('rv.correcoes_sistema', true), '') <> 'on'
     and public.rv_laudo_assinado_fechado(new.vistoria_id)
     and (tg_op = 'INSERT' and new.situacao in ('aplicada', 'aceita')
          or tg_op = 'UPDATE' and new.situacao is distinct from old.situacao
             and (new.situacao in ('aplicada', 'aceita') or old.situacao in ('aplicada', 'aceita'))) then
    if coalesce(public.rv_eh_master(), false) then
      perform public.rv_master_registrar('corrigir_laudo_assinado', new.vistoria_id,
        jsonb_build_object('operacao', tg_op, 'item_id', new.item_id, 'situacao', new.situacao,
                           'situacao_anterior', to_jsonb(old) ->> 'situacao'));
    else
      raise exception 'Este laudo já foi assinado. Para corrigir o texto, reabra a revisão da vistoria (situação "Em revisão") e corrija de novo; as assinaturas continuam registradas com o texto que foi assinado.'
        using errcode = 'P0001';
    end if;
  end if;
  if tg_op = 'INSERT' then
    if new.por is null or new.por = '' then new.por := coalesce(nullif(public.app_meu_email(), ''), 'IA'); end if;
    if new.origem = 'ia' and new.situacao in ('aplicada', 'aceita') then
      -- um texto final por item: as correções anteriores da IA neste item saem de cena
      update public.rv_correcoes c set situacao = 'substituida'
       where c.vistoria_id = new.vistoria_id and c.item_id = new.item_id and c.origem = 'ia'
         and c.situacao in ('aplicada', 'aceita');
      -- escrita entra direto; só mudança de informação espera o aceite
      if new.situacao = 'aplicada' and coalesce(new.tipo, 'escrita') <> 'fato' then new.situacao := 'aceita'; end if;
    end if;
    return new;
  end if;
  if new.situacao is distinct from old.situacao then
    new.decidido_por := coalesce(nullif(public.app_meu_email(), ''), 'IA');
    new.decidido_em := now();
    if new.situacao = 'aceita' then
      if old.situacao = 'aplicada' and exists (select 1 from public.rv_correcoes c
                  where c.vistoria_id = new.vistoria_id and c.item_id = new.item_id and c.id <> new.id
                    and c.situacao in ('aplicada', 'aceita') and c.em > old.em) then
        new.situacao := 'substituida';
      else
        new.em := now();
      end if;
    end if;
  end if;
  return new;
end $$;

update public.rv_padrao_escrita
   set texto = replace(replace(replace(
         regexp_replace(texto, '- Pintura sempre qualificada:[^\n]*',
           '- Pintura: quando o item tem pintura, escreva "pintura usada", seguida de "na cor" e o nome da cor. Só escreva "pintura nova" se o vistoriador escreveu que a pintura é nova. Pintura velha, antiga, gasta, em bom estado ou sem estado informado é "pintura usada". NÃO use "pintura em bom estado". NÃO acrescente pintura a item que o vistoriador descreveu sem pintura (vidro, alumínio, metal, cerâmica, madeira sem pintura).'),
         'com pintura nova/usada na cor', 'com pintura usada na cor'),
         'com pintura nova na cor cinza urbano', 'com pintura usada na cor cinza urbano'),
         'pilares com pintura nova na cor', 'pilares com pintura usada na cor')
 where imob_id = 'miguel-imoveis';
