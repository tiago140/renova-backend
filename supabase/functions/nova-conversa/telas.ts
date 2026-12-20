// Mapa das telas do portal para a NOVA indicar o caminho e oferecer o botão Abrir (19/12/2026).
// Só caminhos desta lista viram botão: a NOVA não inventa endereço de tela.
// O endereço de abertura é o mesmo já usado no link de revisão: https://portal.renovavistoria.com.br/#painelv=<caminho>.

export const PORTAL_BASE = "https://portal.renovavistoria.com.br/";
export const abrirPainel = (caminho: string) => `${PORTAL_BASE}#painelv=${encodeURIComponent(caminho)}`;

interface Tela { caminho: RegExp; equipe: boolean; externo?: boolean }
const TELAS: Tela[] = [
  { caminho: /^\/agenda$/, equipe: false },
  { caminho: /^\/agenda\/novo$/, equipe: false },
  { caminho: /^\/agenda\/[\w-]+$/, equipe: false },
  { caminho: /^\/imoveis$/, equipe: false },
  { caminho: /^\/imoveis\/[0-9a-f-]{36}$/, equipe: false },
  { caminho: /^\/vistorias$/, equipe: false },
  { caminho: /^\/vistorias\/[0-9a-f-]{36}$/, equipe: false },
  { caminho: /^\/vistorias\/importar-guess$/, equipe: true },
  { caminho: /^\/rescisoes$/, equipe: false },
  { caminho: /^\/rescisoes\/nova$/, equipe: false },
  { caminho: /^\/rescisoes\/[0-9a-f-]{36}$/, equipe: false },
  { caminho: /^\/rescisoes\/[0-9a-f-]{36}\/agendar$/, equipe: false },
  { caminho: /^\/contestacoes\/[0-9a-f-]{36}$/, equipe: true },
  { caminho: /^\/ajustes$/, equipe: true },
  { caminho: /^\/contestacoes$/, equipe: false },
  { caminho: /^\/orcamentos$/, equipe: false },
  { caminho: /^\/busca$/, equipe: false },
  { caminho: /^\/operacao$/, equipe: true },
  { caminho: /^\/operacao\/relatorio$/, equipe: true },
  { caminho: /^\/correcao$/, equipe: true },
  { caminho: /^\/imobiliarias$/, equipe: true },
  { caminho: /^\/imobiliarias\/[\w-]+$/, equipe: true },
  { caminho: /^\/indicadores$/, equipe: true },
  { caminho: /^\/avulsas$/, equipe: true },
  { caminho: /^\/comparativo\/\?vistoria=[0-9a-f-]{36}$/, equipe: true, externo: true },
];

/** Devolve o endereço de abertura se o caminho existe e o perfil pode abri-lo; senão null. */
export function enderecoDaTela(caminho: string, equipe: boolean): string | null {
  const c = String(caminho ?? "").trim();
  const t = TELAS.find((x) => x.caminho.test(c));
  if (!t || (t.equipe && !equipe)) return null;
  return t.externo ? `${PORTAL_BASE.replace(/\/$/, "")}${c}` : abrirPainel(c);
}

export const MAPA_TELAS = `# Telas do portal (use em "abrir.caminho"; só estes caminhos existem)
/agenda: calendário de agendamentos do dia e da semana; é onde se vê horários e vistoriadores livres.
/agenda/novo: novo agendamento (imobiliária pede; a Renova define o vistoriador).
/agenda/<id>: abre um agendamento para ver ou mudar data e horário (a imobiliária só muda enquanto não há vistoriador e nunca no mesmo dia).
/imoveis: cadastro de imóveis; busca por endereço e botão para novo imóvel. /imoveis/<id>: ficha do imóvel (endereço, metragem, mobília).
/vistorias: lista de vistorias com situação, link do documento e das fotos. /vistorias/<id>: revisão da vistoria (texto, fotos, Versões e histórico, liberar).
/vistorias/importar-guess (equipe): importar vistorias de entrada antigas. A entrada de um agendamento (PDF, JSON, zip de fotos) é anexada pelo menu da linha na lista de vistorias, em Importar entrada (equipe).
/rescisoes: rescisões com etapa, responsável e prazo. /rescisoes/nova: abrir rescisão. /rescisoes/<id>: ficha da rescisão (etapas, mensagens, documentos). /rescisoes/<id>/agendar: agendar a vistoria de saída.
/contestacoes: contestações abertas e prazos. /contestacoes/<id> (equipe): responder a contestação. /orcamentos: orçamentos de reparo.
/operacao (equipe): vistorias em campo. /operacao/relatorio (equipe): relatório da operação. /correcao (equipe): vistorias aguardando correção.
/imobiliarias e /imobiliarias/<id> (equipe): cadastro, contatos e tabela de preços. /indicadores (equipe): números da operação. /ajustes (equipe): ajustes, aprovação das lições e sugestões da NOVA. /avulsas (equipe): pedidos avulsos.
/comparativo/?vistoria=<id> (equipe): comparativo entre entrada e saída. O fechamento do mês fica no menu do portal (Fechamento do mês), fora do painel.
Ao explicar um caminho na tela, diga o nome do menu e do botão, e ofereça o Abrir.`;
