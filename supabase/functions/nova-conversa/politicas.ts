// Decisões do Tiago que governam o que a NOVA faz (19/12/2026). Cada decisão é um parâmetro: valor null = ainda sem
// resposta dele; nesse caso a NOVA NÃO escolhe por conta própria: faz só a parte que não depende da decisão e avisa.
// Para decidir, basta trocar o valor aqui (ou ligar a uma tabela depois); nenhuma outra linha de código muda.

export const POLITICAS = {
  // L5 (respondida): só a equipe pede. Com pendência ou contestação aberta, a NOVA mostra o que falta e só libera
  // depois de uma segunda confirmação explícita.
  liberar: { quemPede: "equipe" as "equipe", comPendencia: "mostrar_e_pedir_segunda_confirmacao" as "mostrar_e_pedir_segunda_confirmacao" },
  // L4 (respondida): texto aplicado depois do Confirmar, sem retirar defeito, dano, reparo ou quantidade.
  // Em 19/12/2026, 20:56, o Tiago mudou a decisão: trocar ou remover foto e item também entram (ver N5).
  corrigir: { escopo: "so_texto" as "so_texto", aplicacao: "confirmar" as "confirmar" },
  // Limite de itens por proposta de correção (decisão ainda aguardando o Tiago; valor atual mantido).
  corrigirMaxItens: 20,
  // L9 (respondida): lei para todos os perfis, sempre com o aviso de orientação.
  lei: { perfis: "todos" as "todos" },
  // L11 (respondida): "não subiu" = agendada e vencida sem envio há 12 horas ou mais.
  // "Quem demora mais": por vistoriador, tendo o mais rápido da base como referência (Tiago). A conta usa a data agendada até a liberação
  // (única data de ponta a ponta que o sistema guarda); se o Tiago preferir outra, é só trocar aqui.
  operacao: { naoSubiuAposHoras: 12, janelaDias: 30, demoraMedida: "agenda_ate_liberacao" as "agenda_ate_liberacao" | "finalizacao_ate_liberacao", referencia: "vistoriador_mais_rapido" as const },
  // Demais decisões (todas respondidas em 19/12/2026):
  // L3 (respondida: "Todos"): trocar o endereço de vistoria já liberada vale para quem o banco permitir, com Confirmar e aviso.
  enderecoVistoriaLiberada: "permitir" as "permitir" | "bloquear",
  // L7 (respondida): a NOVA importa a entrada (JSON, PDF, zip) dentro da conversa, bate o endereço e mostra tudo para Confirmar.
  entradaPelaConversa: "importar" as "so_encaminhar" | "importar",
  // L8 (respondida): anexos ZIP de fotos, JSON e PDF, guardados por 30 dias.
  anexosGuardados: { tipos: ["zip", "json", "pdf"], diasDeGuarda: 30 },
  // L2 (respondida: "Todos"): equipe e imobiliária cadastram imóvel, cada uma dentro da permissão do banco.
  cadastroImovel: "equipe_e_imobiliaria" as "so_equipe" | "equipe_e_imobiliaria",
  // L6 (respondida): status = o que o vistoriador fez no app: com pendência, não liberada; sem pendência, liberada. Sem percentual.
  probabilidade: "status_pelas_pendencias" as "status_pelas_pendencias",
  // L1 (respondida): pedido sem função no sistema vai ao suporte, só depois do Confirmar da pessoa (registro em rv_nova_sugestoes, tipo suporte).
  semFuncao: "encaminhar_ao_suporte_com_confirmar" as "encaminhar_ao_suporte_com_confirmar",
  // L10 (respondida): retorno em gráfico, texto e lista, visível só a Tiago Luiz e Junno (tabela rv_nova_feedback_leitores).
  feedback: { formato: ["grafico", "texto", "lista"], quemVe: ["Tiago Luiz", "Junno"] },

  // ---------------------------------------------------------------------------------------------------------------
  // Itens novos (pedidos de 19/12/2026, 20:54 e 20:56). O que o pedido NÃO decidiu está aqui como parâmetro, com o valor
  // que segue o que a tela já faz; tudo listado para o Tiago confirmar ou trocar. Valor null = a NOVA não faz essa parte.
  // N1. Abrir rescisão: CPF, WhatsApp e e-mail das partes são digitados no próprio cartão de confirmação (não passam pela
  //     IA nem ficam no registro). "na_conversa" faria a IA pedir esses dados no texto.
  rescisao: { dadosPessoais: "campos_no_confirmar" as "campos_no_confirmar" | "na_conversa", prazoAvisoPadraoDias: 30 },
  // N2. Distribuir vistoriadores: quantos agendamentos no máximo em uma proposta.
  distribuirMax: 20,
  // N3. Mensagens: canais que já existem no sistema. Equipe Renova interna NÃO tem canal pela API (portal_notificacoes não
  //     aceita gravação do usuário): a NOVA diz isso e oferece o suporte. Locatário só pela mensagem da rescisão (vai para
  //     locatário, proprietário e fiador juntos; não há envio para uma parte só). Aviso no app vale por avisoAppHoras.
  mensagens: { imobiliaria: "email_todos_da_imobiliaria" as const, vistoriadores: "aviso_no_app" as const, partes: "mensagem_da_rescisao" as const, avisoAppHoras: 24 },
  // N4. Enviar vistoria: links que entram na mensagem. O PDF vai como link temporário só na conversa; na mensagem enviada,
  //     só se pdfNaMensagem = true (o link do PDF vence em pdfLinkMinutos).
  envioVistoria: { linkDocumento: "contestacao" as "contestacao" | "nenhum", linkFotos: true, pdfNaMensagem: false, pdfLinkMinutos: 60 },
  // N5. Fotos: remover = tirar da vistoria (o arquivo fica guardado e pode ser restaurado); trocar = tirar a antiga e
  //     incluir a nova pelo mesmo caminho da tela (feito no painel). Item: remover = Excluir do laudo (restaurável).
  //     "Trocar item" (respondida pelo Tiago em 19/12/2026, 21:43): renomear o item (propor_renomear_item, rv_renomear_item)
  //     + mudar o texto (propor_correcao) + trocar as fotos (propor_trocar_foto). Toda a equipe Renova faz.
  fotosItens: { removerFoto: "tirar_da_vistoria" as const, trocarFoto: "tirar_antiga_e_incluir_nova" as const, removerItem: "excluir_do_laudo" as const, trocarItem: "renomear_mudar_texto_trocar_fotos" as null | string },
  // N6. Contestação: respostas iguais às da tela (Procede, Não procede, Manutenção). Respondidos todos os apontamentos, o
  //     banco devolve a vistoria para liberada. O laudo de contestação (PDF) continua na tela.
  contestacao: { situacoes: { procede: "corrigido", nao_procede: "mantido", manutencao: "manutencao" } as Record<string, string> },
  // N7. FixIn: consultar e pedir (inclusive pedir um novo) pelo mesmo caminho da tela. Aprovar não foi pedido (null).
  fixin: { pedir: true, aprovar: null as null | boolean },
  // N8. Lições por imobiliária: quem recebe na conversa. "equipe" = como hoje; "equipe_e_propria_imobiliaria" = também os
  //     usuários daquela imobiliária.
  licaoImobiliaria: "equipe" as "equipe" | "equipe_e_propria_imobiliaria",
  // N9. Resposta da direção a um pedido ao suporte: null = fica só registrada na tela de aprovação; "na_proxima_conversa" =
  //     a NOVA conta a resposta à pessoa quando ela voltar a conversar.
  respostaSuporte: null as null | "na_proxima_conversa",
  // N10. "Corrigir vistoria por foto" pela conversa (Tiago, 20/12/2026): a mesma Correção completa pelas fotos da tela.
  //     esperarSegundos: quanto a NOVA espera o fim depois do Confirmar antes de dizer "está rodando" (a tela acompanha
  //     de 4 em 4 s; o trabalho continua no servidor de qualquer jeito). segundosPorItem: média medida nas correções já
  //     feitas (16 pedidos até 19/12/2026: ~3 s por item), usada só no tempo esperado do cartão.
  //     refazerRevisaoGeral (decisão ainda aguardando o Tiago): null = como a tela, que NÃO refaz a revisão geral depois;
  //     "ao_terminar" = quando a correção termina dentro da espera, a NOVA pede a revisão geral (painel-ia, revisar_geral)
  //     com o login da pessoa, para os apontamentos "sem descrição" e o inventário compararem com os textos novos.
  corrigirFotos: { esperarSegundos: 90, segundosPorItem: 3.1, refazerRevisaoGeral: null as null | "ao_terminar" },

  // ---------------------------------------------------------------------------------------------------------------
  // A1 (Tiago, 21/12/2026): "ela precisa ser autônoma, ela precisa ser eu dentro do sistema, ela pode TUDO, menos
  // alterar a programação dentro do sistema". Quem manda continua sendo a pessoa: a NOVA age com o token DELA e só faz
  // o que as regras do banco permitem para aquele login. Nada aqui muda código, chave, variável, política do banco (RLS),
  // a versão mínima do app, nem apaga dado (DROP/DELETE/TRUNCATE).
  //
  // `direto`: ação que acontece NA HORA, sem o botão Confirmar, porque dá para voltar atrás (o estado anterior fica
  // guardado em rv_nova_acoes.antes e, onde há caminho de volta, a bolha mostra "Desfazer" por desfazerSegundos).
  // `false` em qualquer linha devolve aquela ação ao Confirmar, sem mexer em mais nada.
  direto: {
    corrigir_texto: true, definir_situacao_item: true, renomear_item: true, renomear_ambiente: true, nomes_partes: true,
    imovel_imob: true, imovel_equipe: true, atribuir: true, reagendar_imob: true, reagendar_equipe: true,
    endereco_vistoria: true, remover_foto: true, etapa_rescisao: true, corrigir_fotos: true,
    agendar: true, cancelar: true, suporte: true, fixin_vistoria: true, fixin_pedido: true,
    // guardar_licao, registrar_duvida e sugerir_melhoria já eram diretas (anotações da própria NOVA, sem Confirmar).
  } as Record<string, boolean>,
  // Ações que CONTINUAM pedindo um toque (botão com o verbo), por serem irreversíveis ou por sairem da Renova:
  // liberar, msg_imobiliaria, msg_vistoriadores, msg_partes, envio da vistoria, abrir rescisão, escrita financeira,
  // troca de imobiliária/contrato/acesso e apagar de verdade. Basta NÃO estar em `direto`.
  // remover_item saiu de `direto` (Tiago, 21/12/2026): o item fica em "Excluídos do laudo", mas quem restaura é
  // rv_restaurar_exclusao, que só aceita o Tiago e a contato@ — para o revisor não há caminho de volta, então é um toque.
  // Liberar com pendência mantém a segunda confirmação da L5 (decisão de 19/12/2026).
  desfazerSegundos: 10,
  // A2: quando a equipe MANDA tirar um texto de defeito ou de reparo, a NOVA obedece e guarda o estado anterior.
  // A regra de "nunca melhorar o estado" continua valendo quando a IA age sozinha (correção pelas fotos, revisão).
  corrigirTiraDefeito: "obedece_e_registra" as "obedece_e_registra" | "recusa",
};
