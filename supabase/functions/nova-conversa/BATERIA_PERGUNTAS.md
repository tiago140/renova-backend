# Bateria de perguntas da NOVA (20/12/2026)

Pedido do Tiago (19/12/2026, 22:25): varredura de possíveis perguntas, para a NOVA responder de forma clara e objetiva. Perguntas escritas como as pessoas falam, por perfil, sem dado de cliente (endereços e nomes fictícios).

Colunas: a consulta ou ação que a NOVA usa; "Antes" = versão no ar (v6, main b081db9); "Agora" = branch `nova-fluida`. S = a resposta sai certa; P = sai em parte (diz o que falta); N = não sai ou sai errada.

Como foi conferido: cada consulta foi lida no código e conferida no banco (tabelas, colunas, valores aceitos, nomes dos parâmetros das funções, regras de acesso por perfil e tempo). A função não pôde ser chamada daqui: a conferência final é no uso, depois do "pode publicar".

## Resultado: 139 perguntas

| | Antes (v6) | Agora |
|---|---|---|
| Sai certa | 41 | 132 |
| Em parte | 43 | 5 |
| Não sai | 55 | 2 |

## Equipe (93 perguntas)

| # | Pergunta | Consulta ou ação | Antes | Agora | Observação |
|---|---|---|---|---|---|
| 1 | Qual o status da vistoria da Rua das Flores, 120? | buscar_vistoria | P | S | Antes: ilike com acento e na ordem exata; agora busca sem acento (rv_vistorias) e confere cada palavra. |
| 2 | E a da Rua Sao Joao 45? (sem acento) | buscar_vistoria | N | S | ilike não ignorava acento. |
| 3 | Status da REVIST-2026-00489 | buscar_vistoria (código) | N | S | Falha real de hoje; corrigida na branch nova-periodo-garantia e mantida. |
| 4 | Como está a revist 489? | buscar_vistoria (código parcial) | N | S | Número vira REVIST-AAAA-00489 do ano atual e do anterior. |
| 5 | Status da vistoria do locatário Fulano de Tal | buscar_vistoria (nome) | N | S | Procura nos nomes das partes e na observação do agendamento. |
| 6 | E a do Fulano? | buscar_vistoria + memória | N | S | Pega o nome do contexto. |
| 7 | Ela já foi liberada? | memória (vistoria_id) | P | S | Antes dependia do texto da resposta anterior. |
| 8 | Por que a vistoria da Rua X ainda não foi liberada? | buscar_vistoria (pendências) | S | S | Pendências: vistoriador, revisão, contestação. |
| 9 | Qual a probabilidade de liberar hoje? | buscar_vistoria | S | S | Sem percentual: status e pendências (decisão L6). |
| 10 | Me passa o link das fotos da vistoria da Rua X | documentos_vistoria | S | S |  |
| 11 | Gera o PDF dessa vistoria | documentos_vistoria + memória | P | S | PDF só se já gerado na revisão; diz isso. |
| 12 | Quem fez a vistoria da Rua X? | buscar_vistoria | P | S | Antes mostrava o e-mail; agora o nome do vistoriador. |
| 13 | A vistoria da Rua X foi cancelada? | buscar_agendamento (cancelados) | N | S | rv_canceladas_periodo: quando, por quem e motivo. |
| 14 | Cadê a vistoria da Rua X? não acho na agenda | buscar_vistoria -> agenda -> cancelados | N | S |  |
| 15 | Tem contestação aberta na vistoria da Rua X? | contestacoes_vistoria | P | S | Endereço sem acento agora acha. |
| 16 | O que tem na agenda amanhã? | agenda_do_dia ('amanhã') | P | S | Antes: só AAAA-MM-DD e manhã/tarde saía 'sem hora'. |
| 17 | Agenda de segunda que vem | agenda_do_dia | P | S | Data falada convertida no servidor. |
| 18 | Agenda da semana | agenda_do_dia (período até 14 dias) | N | S | Antes só um dia por consulta. |
| 19 | Agenda do Márcio amanhã | agenda_do_dia (filtro vistoriador) | P | S | Filtro por nome aproximado. |
| 20 | Agenda da região de Sorocaba hoje | agenda_do_dia (filtro região) | N | S |  |
| 21 | Quais horários livres amanhã? | agenda_do_dia (livres) | P | S | Faixas livres por vistoriador e ocupação de manhã/tarde por região. |
| 22 | O João tem horário livre às 10h na terça? | agenda_do_dia (livres, filtro) | P | S | Lotação final conferida pelo sistema ao confirmar. |
| 23 | Tem vaga amanhã às 10h na região de Piracicaba? | agenda_do_dia | P | P | Capacidade da região (janela de 1h30) só é conferida ao Confirmar; a NOVA diz isso. |
| 24 | Quantas vistorias sem vistoriador amanhã? | agenda_do_dia | N | S | Linha 'Sem vistoriador definido'. |
| 25 | Quais vistorias do dia 22? | agenda_do_dia ('dia 22') | P | S |  |
| 26 | Qual o primeiro horário do Márcio amanhã? | agenda_do_dia | P | S | Ordenado por hora; manhã/tarde no lugar certo. |
| 27 | Quantas vistorias foram feitas hoje? | vistorias_do_dia | N | S | Falha real de hoje; resposta direta com o número. |
| 28 | E ontem? | vistorias_do_dia + contexto | N | S |  |
| 29 | Quantas foram feitas na semana passada? | vistorias_do_dia (período) | N | S |  |
| 30 | Quantas vistorias em novembro? | vistorias_do_dia ('novembro') | N | S | Até 31 dias por consulta. |
| 31 | Quantas entradas e quantas saídas hoje? | vistorias_do_dia (por tipo) | N | S |  |
| 32 | Quantas o Márcio fez hoje? | vistorias_do_dia (filtro vistoriador) | N | S |  |
| 33 | Quantas vistorias por região hoje? | vistorias_do_dia (por região) | N | S |  |
| 34 | Quantas vistorias da imobiliária Exemplo este mês? | vistorias_do_dia (filtro imobiliária) | N | S |  |
| 35 | Quantas visitas frustradas esta semana? | vistorias_do_dia | N | S |  |
| 36 | Quantas foram canceladas hoje? | vistorias_do_dia (canceladas) | N | S |  |
| 37 | Quantas saídas de 1 a 15 de dezembro? | vistorias_do_dia (período + tipo) | N | S |  |
| 38 | Como foi o dia? | vistorias_do_dia + operacao | N | S |  |
| 39 | Quantas vistorias liberamos ontem? | listar_vistorias (liberadas, período) | N | S |  |
| 40 | Como está a operação? | operacao | N | S | Falhava por consulta longa (513 ids); agora em lotes. |
| 41 | Quem não subiu vistoria? | operacao | N | S |  |
| 42 | Quem demora mais para subir? | operacao | N | S | Média por vistoriador, referência o mais rápido. |
| 43 | Quantas revisões estão paradas? | operacao / listar_vistorias (em revisão) | P | S | Antes a contagem parava em 10. |
| 44 | Quais vistorias estão em revisão há mais tempo? | listar_vistorias (em revisão, mais antigas primeiro) | N | S |  |
| 45 | Quais vistorias ainda não foram liberadas da imobiliária Exemplo? | listar_vistorias (não liberadas + imobiliária) | N | S |  |
| 46 | Quantas contestações abertas? alguma vencida? | operacao / listar_vistorias (contestação) | P | S |  |
| 47 | Lista as vistorias com contestação | listar_vistorias (contestação) | N | S |  |
| 48 | Quanto tempo médio da agenda até a liberação por imobiliária? | operacao | N | P | Só por vistoriador; por imobiliária não existe consulta (registrada como pendência). |
| 49 | Quanto falta receber? | financeiro | S | S |  |
| 50 | Quem não pagou? | financeiro | S | S | Agora indica os vencidos. |
| 51 | Financeiro do mês passado | financeiro ('mês passado') | P | S |  |
| 52 | Quanto a imobiliária Exemplo deve? | financeiro (dados = imobiliária) | P | S |  |
| 53 | A Imobiliária Exemplo já pagou novembro? | financeiro (mês + imobiliária) | P | S | Mostra a data do recebimento. |
| 54 | Quais fechamentos estão aguardando aprovação da imobiliária? | financeiro | P | S | Agora lista os nomes. |
| 55 | Quanto faturamos com a Imobiliária Exemplo no ano? | financeiro | N | P | Só mês a mês; soma anual não existe (registrada). |
| 56 | Em que etapa está a rescisão da Rua X? | buscar_rescisao | S | S |  |
| 57 | Rescisão do proprietário Fulano | buscar_rescisao (locador) | N | S |  |
| 58 | Quais rescisões estão atrasadas? | listar_rescisoes ('atrasadas') | N | S |  |
| 59 | Quais rescisões vencem esta semana? | listar_rescisoes ('vencendo') | N | S |  |
| 60 | Quais rescisões estão na entrega das chaves? | listar_rescisoes (etapa) | N | S |  |
| 61 | Quais rescisões ainda sem saída agendada? | listar_rescisoes | N | S |  |
| 62 | Rescisão número 12 | buscar_rescisao (número) | S | S | Aceita também 'nº 12'. |
| 63 | Tem imóvel cadastrado na Rua X, 10? | buscar_imoveis (sem imobiliária) | N | S | Equipe procura em todas as imobiliárias. |
| 64 | O imóvel da Rua X está com cadastro completo? | buscar_imoveis | S | S |  |
| 65 | Compara a entrada e a saída da Rua X | comparar_vistorias | P | S | Endereço sem acento agora acha. |
| 66 | Compara a revist 489 | comparar_vistorias (código) | N | S |  |
| 67 | Agenda uma entrada amanhã de manhã na Rua X, 10, Centro, Piracicaba, para a Imobiliária Exemplo, semi mobiliado, 60 m², chaves na portaria, seguro fiança | propor_agendamento | N | S | Mobília 'semi mobiliado' era recusada pelo banco; 'amanhã' e 'de manhã' agora convertidos. |
| 68 | Agenda uma saída dia 22 às nove e meia ... | propor_agendamento | P | S |  |
| 69 | Agenda uma entrada acompanhada às 9h20 | propor_agendamento | N | S | Explica que é de 15 em 15 minutos antes de chegar ao banco. |
| 70 | Reagenda a da Rua X para sexta à tarde | buscar_agendamento + propor_reagendamento | P | S |  |
| 71 | Reagenda essa para segunda que vem às 10h | memória + propor_reagendamento | P | S |  |
| 72 | Cancela a vistoria da Rua X, o locatário desistiu | propor_cancelamento | S | S |  |
| 73 | Passa a da Rua X para o Marcio Sousa (com erro de digitação) | propor_atribuicao | N | S | Nome aproximado. |
| 74 | Distribui a agenda de amanhã: as de Sorocaba para o João | agenda_do_dia + propor_atribuicao | P | S |  |
| 75 | Libera a vistoria da Rua X | propor_liberacao | S | S |  |
| 76 | Libera essa | memória + propor_liberacao | P | S |  |
| 77 | Corrige o texto da pia da cozinha dessa vistoria | itens_vistoria + propor_correcao | P | S |  |
| 78 | Renomeia o item 'Armário' para 'Gabinete' na cozinha | itens_vistoria + propor_renomear_item | S | S |  |
| 79 | Troca a foto 2 do box pelo anexo | fotos_vistoria + propor_trocar_foto | S | S |  |
| 80 | Tira a foto borrada da sala | fotos_vistoria + propor_remover_foto | S | S |  |
| 81 | Importa a entrada anexada na saída da Rua X | buscar_agendamento + propor_entrada | S | S |  |
| 82 | Manda para a imobiliária | memória + propor_envio_vistoria | P | S | Usa a vistoria já encontrada. |
| 83 | Avisa os vistoriadores que amanhã não tem expediente à tarde | propor_mensagem | S | S |  |
| 84 | Manda mensagem para a Imobiliária Exemplo sobre o fechamento | propor_mensagem | S | S |  |
| 85 | Pede orçamento à FixIn dessa vistoria | propor_fixin | S | S |  |
| 86 | Responde a contestação: procede no item 1, não procede no 2 | contestacoes_vistoria + propor_resposta_contestacao | S | S |  |
| 87 | Abre rescisão do imóvel da Rua X, locatário Fulano, aviso ontem | buscar_imoveis + propor_rescisao | P | S | 'ontem' convertido. |
| 88 | Agenda a saída da rescisão 12 na terça às 9h | propor_agendar_rescisao | N | S | Antes exigia HH:MM exato. |
| 89 | Marca a etapa das chaves como feita na rescisão da Rua X | propor_etapa_rescisao | S | S |  |
| 90 | Coloca o nome do locador como Fulano no agendamento da Rua X | propor_nomes | S | S |  |
| 91 | Muda o endereço dessa vistoria para o do agendamento certo | propor_endereco_vistoria | S | S |  |
| 92 | Cadastra o imóvel: apto de 60 m², mobiliado, tem planejados ... | propor_imovel | P | S | 'apto', 'tem' convertidos. |
| 139 | Quais vistorias o mesmo locatário contestou mais de uma vez? | — | N | N | Sem consulta; registrada como pendência. |

## Imobiliária (26 perguntas)

| # | Pergunta | Consulta ou ação | Antes | Agora | Observação |
|---|---|---|---|---|---|
| 93 | Qual o status da vistoria da Rua X? | buscar_vistoria | N | S | Antes: 'não encontrada' quando ainda não liberada (a imobiliária só vê liberadas). Agora diz em que pé está pelo agendamento. |
| 94 | Já tem o link da vistoria da Rua X? | buscar_vistoria / documentos_vistoria | N | S | Antes sempre 'sem link' (a imobiliária não lê rv_links); agora pela função da tela. |
| 95 | Status da REVIST-2026-00489 | buscar_vistoria (código) | N | S |  |
| 96 | A vistoria do locatário Fulano já saiu? | buscar_vistoria (nome) | N | S |  |
| 97 | E ela tem contestação? | memória | P | S |  |
| 98 | Quais vistorias minhas foram liberadas esta semana? | listar_vistorias | N | S |  |
| 99 | Quantas vistorias eu tive em novembro? | vistorias_do_dia | N | S | Para a imobiliária: liberadas x ainda não liberadas. |
| 100 | O que tenho agendado amanhã? | agenda_do_dia | P | S |  |
| 101 | Agenda da semana que vem | agenda_do_dia (período) | N | S |  |
| 102 | Quem é o vistoriador da vistoria de amanhã na Rua X? | buscar_agendamento | S | S |  |
| 103 | Quero agendar uma entrada sexta de manhã na Rua X, 10, mobiliado, chaves com o locatário, fiador | propor_agendamento | P | S | 'chaves com o locatário' e 'sexta' convertidos. |
| 104 | Agenda para hoje à tarde | propor_agendamento | S | S | O banco recusa o mesmo dia para imobiliária; a NOVA explica. |
| 105 | Remarca a da Rua X para terça | propor_reagendamento | P | S |  |
| 106 | Cancela essa | memória + propor_cancelamento | P | S |  |
| 107 | A vistoria da Rua X foi cancelada? | buscar_agendamento (cancelados) | N | S |  |
| 108 | Quanto eu devo à Renova? | financeiro | S | S | Só com acesso ao financeiro. |
| 109 | O boleto de novembro já venceu? | financeiro | P | S |  |
| 110 | Compara a entrada e a saída da Rua X | comparar_vistorias | P | S | Quando a saída ainda não foi liberada, explica em vez de 'não encontrada'. |
| 111 | Minhas rescisões atrasadas | listar_rescisoes | N | S |  |
| 112 | Em que etapa está a rescisão do Fulano? | buscar_rescisao | S | S |  |
| 113 | Abre uma rescisão do imóvel da Rua X | buscar_imoveis + propor_rescisao | S | S |  |
| 114 | Manda mensagem para o locatário da rescisão 12 | propor_mensagem (partes) | S | S | Vai às três partes (único canal). |
| 115 | Me manda o PDF por WhatsApp | — | S | S | Não há canal: a NOVA diz e oferece o link/PDF. |
| 116 | Cadastra o imóvel da Rua X, 10 | propor_imovel | P | S |  |
| 117 | Por que a vistoria ainda não foi liberada? | buscar_vistoria | N | S |  |
| 118 | Posso contestar a vistoria? | conhecimento | S | S |  |

## Vistoriador (10 perguntas)

| # | Pergunta | Consulta ou ação | Antes | Agora | Observação |
|---|---|---|---|---|---|
| 119 | Minha agenda de amanhã | agenda_do_dia | P | S |  |
| 120 | Qual é a próxima vistoria hoje? | agenda_do_dia | P | S |  |
| 121 | Quantas vistorias eu fiz esta semana? | vistorias_do_dia | N | S |  |
| 122 | A vistoria da Rua X que eu fiz já foi liberada? | buscar_vistoria | P | P | O vistoriador não lê a revisão (regras do banco): a NOVA diz que, do lado dele, está finalizada. |
| 123 | Tenho alguma vistoria em andamento no app? | listar_vistorias (em andamento) | P | S |  |
| 124 | Qual o endereço da vistoria das 14h? | agenda_do_dia | P | S |  |
| 125 | Esqueci de subir a vistoria da Rua X, o que faço? | conhecimento (boas práticas) | S | S |  |
| 126 | Quanto vou receber este mês? | — | N | N | Não há consulta de pagamento do vistoriador pela NOVA (registrada como pendência). |
| 127 | Como registro visita frustrada? | conhecimento | S | S |  |
| 128 | A vistoria de segunda foi cancelada? | agenda_do_dia | P | P | O vistoriador não lê os cancelados; vê que saiu da agenda dele. |

## Todos (10 perguntas)

| # | Pergunta | Consulta ou ação | Antes | Agora | Observação |
|---|---|---|---|---|---|
| 129 | O locatário precisa pintar o imóvel na saída? | conhecimento (lei) | S | S | Com aviso de orientação (L9). |
| 130 | O locador pode recusar as chaves por causa da vistoria? | conhecimento (STJ) | S | S |  |
| 131 | Desgaste natural ou dano: como diferenciar? | conhecimento | S | S |  |
| 132 | Qual o prazo para contestar? | conhecimento | S | S |  |
| 133 | Como faço para importar a entrada? | conhecimento da tela | S | S |  |
| 134 | Onde aprovo o que a NOVA aprendeu? | conhecimento da tela | S | S |  |
| 135 | Como corrijo um item depois de liberada? | conhecimento | S | S |  |
| 136 | Quais garantias a lei permite? | conhecimento (lei) | S | S |  |
| 137 | Lembre que a Imobiliária Exemplo sempre deixa as chaves na portaria | guardar_licao | S | S |  |
| 138 | O sistema poderia avisar o locatário por WhatsApp | sugerir_melhoria | S | S |  |
| 140 | Corrigir vistoria por foto REVIST-2026-00489 | propor_corrigir_fotos (cartão: vistoria, itens, fotos, tempo) → Confirmar → rv_completar_pedir | S | não testado no ar |  |
| 141 | Corrige pelas fotos a da Rua Exemplo, 100 | propor_corrigir_fotos pelo endereço | S | não testado no ar |  |
| 142 | Como está a correção da REVIST-2026-00489? | situacao_correcao_fotos | S | não testado no ar |  |

## O que ainda não sai inteiro (para decidir)

- #23 (Equipe) Tem vaga amanhã às 10h na região de Piracicaba? — Capacidade da região (janela de 1h30) só é conferida ao Confirmar; a NOVA diz isso.
- #48 (Equipe) Quanto tempo médio da agenda até a liberação por imobiliária? — Só por vistoriador; por imobiliária não existe consulta (registrada como pendência).
- #55 (Equipe) Quanto faturamos com a Imobiliária Exemplo no ano? — Só mês a mês; soma anual não existe (registrada).
- #122 (Vistoriador) A vistoria da Rua X que eu fiz já foi liberada? — O vistoriador não lê a revisão (regras do banco): a NOVA diz que, do lado dele, está finalizada.
- #126 (Vistoriador) Quanto vou receber este mês? — Não há consulta de pagamento do vistoriador pela NOVA (registrada como pendência).
- #128 (Vistoriador) A vistoria de segunda foi cancelada? — O vistoriador não lê os cancelados; vê que saiu da agenda dele.
- #139 (Equipe) Quais vistorias o mesmo locatário contestou mais de uma vez? — Sem consulta; registrada como pendência.
