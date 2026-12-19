// Decisões do Tiago que governam o que a NOVA faz (19/12/2026). Cada decisão é um parâmetro: valor null = ainda sem
// resposta dele; nesse caso a NOVA NÃO escolhe por conta própria: faz só a parte que não depende da decisão e avisa.
// Para decidir, basta trocar o valor aqui (ou ligar a uma tabela depois); nenhuma outra linha de código muda.

export const POLITICAS = {
  // L5 (respondida): só a equipe pede. Com pendência ou contestação aberta, a NOVA mostra o que falta e só libera
  // depois de uma segunda confirmação explícita.
  liberar: { quemPede: "equipe" as "equipe", comPendencia: "mostrar_e_pedir_segunda_confirmacao" as "mostrar_e_pedir_segunda_confirmacao" },
  // L4 (respondida): só texto, aplicado depois do Confirmar. Nunca troca ou remove foto ou item.
  corrigir: { escopo: "so_texto" as "so_texto", aplicacao: "confirmar" as "confirmar" },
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
};
