// Checklist de devolução: a partir da vistoria de entrada (leitura da Nova), os pontos que mais geram cobrança na
// saída, cada um com "como estava" e o que fazer se mudou. Função pura (testada em checklist_test.ts).

export interface ItemLido { nome: string; texto?: string; subitem?: boolean }
export interface AmbienteLido { nome: string; itens: ItemLido[] }
export interface LaudoEntrada { ambientes?: AmbienteLido[]; chaves?: { quantidade?: number; descricao?: string } }
export interface ItemChecklist { id: string; ambiente: string; item: string; como_estava: string; dica: string }

const norm = (s: string) => s.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();

/** Grupo de risco → palavras do nome do item e a dica para o inquilino. A ordem decide o grupo. */
const GRUPOS: { chave: string; palavras: string[]; dica: string }[] = [
  { chave: "parede", palavras: ["parede", "teto", "pintura", "forro"], dica: "Se pendurou quadros ou houve marcas, feche os furos e retoque a pintura na mesma cor." },
  { chave: "piso", palavras: ["piso", "rodape", "carpete", "assoalho", "porcelanato", "laminado"], dica: "Limpe bem. Peças trincadas ou soltas que estavam inteiras na entrada são cobradas." },
  { chave: "vidro", palavras: ["vidro", "janela", "box", "espelho", "vitro"], dica: "Confira trincas, borrachas e trilhos. O box deve ter a vedação inteira." },
  { chave: "metais", palavras: ["torneira", "registro", "chuveiro", "ducha", "valvula", "sifao", "metais", "misturador"], dica: "Sem vazamentos e funcionando. Troque a vedação se estiver pingando." },
  { chave: "porta", palavras: ["porta", "macaneta", "fechadura", "batente", "dobradica"], dica: "Maçaneta firme, fechadura funcionando e chave entregue para cada porta." },
  { chave: "planejado", palavras: ["armario", "planejado", "gabinete", "bancada", "marcenaria", "guarda-roupa", "painel"], dica: "Portas alinhadas, puxadores firmes, sem riscos ou inchaço por umidade." },
  { chave: "eletrica", palavras: ["tomada", "interruptor", "lampada", "luminaria", "spot", "ventilador"], dica: "Todas as lâmpadas acendendo e espelhos de tomada inteiros." },
  { chave: "loucas", palavras: ["vaso", "pia", "cuba", "tanque", "lavatorio"], dica: "Sem trincas, entupimento ou vazamento." },
];

function grupoDe(nome: string) {
  const n = norm(nome);
  return GRUPOS.find((g) => g.palavras.some((p) => n.includes(p)));
}

export function montarChecklist(l: LaudoEntrada, limite = 60): { itens: ItemChecklist[]; chaves: string | null } {
  const itens: ItemChecklist[] = [];
  for (const a of l.ambientes ?? []) {
    for (const it of a.itens ?? []) {
      const g = grupoDe(it.nome ?? "");
      if (!g) continue;
      const texto = (it.texto ?? "").trim();
      itens.push({
        id: `${norm(a.nome)}|${norm(it.nome)}|${itens.length}`.replace(/[^a-z0-9|]+/g, "-"),
        ambiente: a.nome, item: it.nome,
        como_estava: texto ? texto.slice(0, 280) : "Sem descrição na entrada.",
        dica: g.dica,
      });
      if (itens.length >= limite) break;
    }
    if (itens.length >= limite) break;
  }
  const q = l.chaves?.quantidade;
  const chaves = (typeof q === "number" && q > 0) || l.chaves?.descricao
    ? [typeof q === "number" && q > 0 ? `${q} chave${q > 1 ? "s" : ""}` : null, l.chaves?.descricao || null].filter(Boolean).join(": ")
    : null;
  return { itens, chaves };
}
