// CONTRATO PADRÃO RENOVA PARA PARCEIROS (docs/INTEGRACAO_PARCEIROS.md, seção 4; docs/openapi_parceiros.yaml).
// Todo parceiro (a Guess é o primeiro) entrega o laudo neste formato. Se um parceiro entregar nomes diferentes,
// cria-se um adaptador só para ele em adaptadores.ts; o resto da ponte não muda.

export type TipoExt = "ENTRADA" | "SAIDA" | "CONSTATACAO" | "REVISTORIA";
export type SituacaoExt = "PENDENTE" | "EM_CAMPO" | "CONCLUIDO" | "FINALIZADO" | "CANCELADO";

export interface ResumoExt {
  id: string;
  versao: number;
  codigo_imovel: string;
  imobiliaria: { id: string; nome: string; cnpj?: string };
  tipo: TipoExt;
  situacao: SituacaoExt;
  atualizado_em: string;
}

export interface ListaExt {
  itens: ResumoExt[];
  proximo_cursor: string | null;
}

export interface ItemExt {
  id: string;
  numero: string; // "1.2"
  nome: string;
  quantidade?: number;
  estado?: string;
  material?: string;
  pintura?: string;
  cor?: string;
  texto?: string;
  observacao?: string;
  fotos: string[]; // ids das fotos ligadas ao item
  subitens?: ItemExt[];
}

export interface AmbienteExt {
  id: string;
  numero: string; // "01"
  nome: string;
  observacao?: string;
  itens: ItemExt[];
}

export interface MedidorExt {
  tipo: "ENERGIA" | "AGUA" | "GAS";
  situacao: "LIGADO" | "DESLIGADO" | "NAO_POSSUI";
  numero?: string;
  leitura?: string;
  fotos?: string[];
}

export interface LaudoExt {
  id: string;
  versao: number;
  tipo: TipoExt;
  situacao: SituacaoExt;
  imovel: {
    codigo: string;
    endereco: string; // "Avenida Euclides Figueiredo, 139"
    complemento?: string;
    bairro?: string;
    cidade?: string;
    uf?: string;
    cep?: string;
    tipo?: string; // Casa, Apartamento…
    m2?: number;
    mobiliado?: boolean;
  };
  imobiliaria: { id: string; nome: string; cnpj?: string };
  vistoriador: { nome: string; email?: string };
  agendado_para?: string;
  inicio?: string;
  fim?: string;
  ambientes: AmbienteExt[];
  medidores?: MedidorExt[];
  chaves?: { quantidade?: number; descricao?: string; fotos?: string[] };
  consideracoes?: string;
  atualizado_em: string;
}

export interface FotoExt {
  id: string;
  ambiente_id?: string | null;
  item_id?: string | null; // null = foto sem item (vai para "Fotos gerais" do ambiente ou da vistoria)
  ordem: number;
  midia: "foto" | "video";
  legenda?: string;
  capturada_em?: string;
  gps?: { lat: number; lng: number } | null;
  largura?: number;
  altura?: number;
  bytes?: number;
  sha256?: string;
  md5?: string;
  url_original: string; // link assinado, validade >= 60 min
  url_expira_em?: string;
}

export interface FotosExt {
  itens: FotoExt[];
}

export interface EventoExt {
  evento: "vistoria.concluida" | "vistoria.alterada" | "vistoria.finalizada" | "vistoria.cancelada" | string;
  id_evento: string;
  vistoria_id: string;
  codigo_imovel?: string;
  imobiliaria_id?: string;
  versao?: number;
  ocorrido_em: string;
}

// Nomes antigos (compatibilidade com o material já enviado à Guess)
export type { LaudoExt as LaudoGuess, FotoExt as FotoGuess, EventoExt as EventoGuess, ItemExt as ItemGuess };
