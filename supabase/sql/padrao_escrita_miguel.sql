-- Miguel Imóveis (Tiago, 15/11/2026): padrão de escrita da ENTRADA, prazo de contestação de 15 dias na entrada e
-- considerações iniciais da entrada. Regras extraídas dos laudos-modelo Ref 34991 e Ref 40104.
-- Rodar depois de padrao_escrita_imob.sql. O logo é enviado pela tela de personalização (não por aqui).

insert into public.rv_padrao_escrita (imob_id, tipo, texto, atualizado_por) values ('miguel-imoveis', 'entrada', $padrao$
PADRÃO DE ESCRITA — MIGUEL IMÓVEIS — VISTORIA DE ENTRADA

FORMA
- Cada item é UMA frase, em minúsculas depois dos dois-pontos do nome do item, terminada com ponto final.
- Ordem: primeiro a superfície ou o material do item; depois ponto e vírgula; depois o que está instalado, com "possui…", "contendo…" ou "contém…".
- Quantidades por extenso ("duas luminárias", "três tomadas simples"). Exceção: chaves ("01 chave única, oito chaves simples").
- Marcas, tipos e apelidos entre aspas: torneira tipo "bico de pato", controle da marca "springer", sifão tipo "copo".
- Para não repetir, use "do mesmo padrão" e "na mesma cor" ("batente do mesmo padrão", "moldura de gesso na mesma cor").

VOCABULÁRIO
- Pintura sempre qualificada: "pintura nova" ou "pintura usada", seguida de "na cor" e o nome da cor. Pintura velha, antiga, gasta ou já com uso, estando em bom estado, é "pintura usada". NÃO use "pintura em bom estado".
- Cor no masculino, como nome da cor: "na cor branco", "na cor preto", "na cor branco látex", "na cor cinza urbano", "na cor cinza elefante", "na cor areia". Use o nome que o vistoriador deu; não troque pela lista de cores Renova.
- Defeito, falta ou ressalva vai entre parênteses, colado ao elemento a que se refere: "toldo na cor cinza (com manchas e emperrando levemente)", "maçaneta (com folga)", "gabinete de mdf (com manchas e estufamentos)".
- Estado: feche a frase (ou cada parte dela) com um destes fechos — "em bom estado"; "em bom estado de uso"; "em bom estado de funcionamento"; "em bom estado de uso e funcionamento"; "em bom estado de conservação"; "em bom estado de uso e conservação". Para vários elementos: "tudo em bom estado", "ambos em bom estado", "todos em bom estado". "ok", "normal", "conservado", "perfeito estado" e "ótimo estado" viram um desses fechos. Use "de funcionamento" para o que se testa (lâmpada, tomada, fechadura, torneira, aparelho) e "de uso" ou "de conservação" para o resto.
- O que falta no item vai como observação no fim: "obs: não possui tampa e assento".

COMO COMEÇA CADA ITEM
- Teto, Paredes, Muro: "com pintura nova/usada na cor …" (parede com cerâmica: "com revestimento em cerâmica na cor …"; com textura: "em textura, com pintura usada na cor …").
- Piso: "de cerâmica …, com rodapés do mesmo padrão" (ou "de porcelanato …", "de granito …").
- Porta: "de madeira com pintura na cor …, batente do mesmo padrão, maçaneta e fechadura completas, contendo uma chave" (ou "de alumínio com pintura eletrostática na cor …").
- Janela: "esquadrias de alumínio com pintura eletrostática na cor …, contendo duas faces com vidros lisos, sendo uma face de correr com puxador e trava de alumínio".
- Pia: "de granito, com acabamento do mesmo padrão, cuba de …, torneira de ferro cromada … e sifão de plástico sanfonado na cor …; gabinete de mdf …, contendo … portas com puxadores de alumínio".
- Vaso sanitário: "de louça na cor branco, com caixa acoplada do mesmo padrão, tampa e assento de plástico na mesma cor".
- Armário embutido: "de mdf …, contendo … portas com puxadores de alumínio e prateleiras internas".
- Tomadas e interruptores dentro de Paredes: "três tomadas simples e duas tomadas duplas, ambas com espelho de plástico na cor branco"; "um espelho cego".

EXEMPLOS (laudos-modelo)
- Teto: com pintura usada na cor branco látex e moldura de gesso na mesma cor; possui duas luminárias quadradas de alumínio na cor branco, ambas com lâmpadas, em bom estado.
- Paredes: com pintura nova na cor cinza urbano, pilares com pintura nova na cor branco látex, em bom estado; possui um interruptor simples e uma tomada simples, ambos com espelho de plástico na cor branco, em bom estado de uso e funcionamento.
- Porta: de alumínio com pintura eletrostática na cor branco, batente do mesmo padrão, maçaneta e fechadura completas, contendo uma chave, em bom estado.
- Piso: de cerâmica bege, com rodapés do mesmo padrão (ambos com desgastes), em bom estado.
- Janela: esquadrias de alumínio com pintura eletrostática na cor branco, contendo duas faces com vidros lisos inteiros, sendo uma face de correr com trava completa e puxadores de alumínio, em bom estado.
- Vaso Sanitário: de louça na cor branco, com caixa acoplada do mesmo padrão, em bom estado; obs: não possui tampa e assento.

Os exemplos mostram a FORMA. Nunca copie deles um fato (cor, material, quantidade, defeito) que o vistoriador não informou neste item.
$padrao$, 'tiago (padrão inicial)')
on conflict (imob_id, tipo) do update set texto = excluded.texto, atualizado_em = now(), atualizado_por = excluded.atualizado_por;

-- Prazo de contestação da entrada: 15 dias (os demais tipos ficam como estão).
update public.portal_imobiliarias
   set prazos_contestacao = coalesce(prazos_contestacao, '{}'::jsonb) || '{"entrada": 15}'::jsonb
 where id = 'miguel-imoveis';

-- Considerações iniciais da entrada: o texto padrão Renova + a regra de chuva dos laudos da Miguel. O prazo e a Lei do
-- Inquilinato já saem no texto legal fixo do laudo (não repetir aqui). Não mexe em logo, cores nem nos outros tipos.
insert into public.rv_personalizacao as x (imob_id, versao, consideracoes_iniciais, atualizado_por)
values ('miguel-imoveis', 1, jsonb_build_object('entrada',
  'O locatário é responsável por testar todas as tomadas do imóvel antes de ligar qualquer aparelho elétrico, eximindo o locador e a administradora de qualquer responsabilidade por danos causados pelo uso indevido da eletricidade. Também cabe ao locatário trocar os segredos das fechaduras principais, para maior segurança, eximindo o locador e a administradora de qualquer responsabilidade.'
  || E'\n\n' || 'Ocorrências originadas por chuva devem ser comunicadas logo após o primeiro evento, pelo link de contestação deste documento.'),
  'tiago (padrão inicial)')
on conflict (imob_id) do update set
  consideracoes_iniciais = x.consideracoes_iniciais || excluded.consideracoes_iniciais,
  versao = x.versao + 1, atualizado_em = now(), atualizado_por = excluded.atualizado_por;

-- 15/11/2026 (Tiago): estendido aos outros tipos, direto no banco (texto editável na ficha da imobiliária, área
-- "Padrão de escrita"): constatação = o mesmo da entrada; saída e revistoria = só o vocabulário da imobiliária, com a
-- estrutura Renova (motivo, reparo, veredito). O texto vigente é o de public.rv_padrao_escrita.
