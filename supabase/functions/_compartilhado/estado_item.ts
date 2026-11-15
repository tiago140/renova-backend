// Validação do texto do item (pedido do Tiago, 30/10/2026): TUDO o que o texto cita precisa ter estado, e tudo o que
// se testa (lâmpada, tomada, interruptor, fechadura, chave, portão, torneira, descarga, chuveiro…) precisa dizer se
// funciona. Roda no texto FINAL do item (já com a correção da IA) e vira achado de regra — a IA não inventa estado nem
// funcionamento: o que não veio do vistoriador (texto, campos, ficha) fica para o revisor/vistoriador completar.
//
// Como lê: o texto é dividido em blocos por ";" (padrão Renova: um bloco por componente ou parede). Um bloco passa no
// estado se tem algum termo de estado (oficial, defeito descrito, "no mesmo padrão" ou "funcionando"); passa no
// funcionamento se tem algum termo de funcionamento/teste. Componentes ligados por "e"/"," dentro do mesmo bloco
// dividem o estado (ex.: "um interruptor e três tomadas em bom estado, funcionando"). Prefere deixar passar a apontar à
// toa (a lista do revisor tem de ser curta).

const sem = (t: string) => t.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();

/** Termos que dão o estado (conservação, pintura, defeito descrito ou funcionamento). Texto sem acento, minúsculo. */
const ESTADO = new RegExp(
  "\\b(" + [
    "novos?", "novas?", "em bom estado", "bom estado", "em otimo estado", "em perfeito estado", "seminov[oa]s?",
    "com desgastes?", "desgastad[oa]s?", "danificad[oa]s?", "velh[oa]s?", "com marcas de uso", "marcas de uso",
    "manchad[oa]s?", "com manchas?", "riscad[oa]s?", "com riscos?", "trincad[oa]s?", "com trincas?", "rachad[oa]s?",
    "com rachaduras?", "quebrad[oa]s?", "lascad[oa]s?", "com lascas?", "amassad[oa]s?", "enferrujad[oa]s?",
    "com ferrugem", "oxidad[oa]s?", "descascand[oa]", "encardid[oa]s?", "solt[oa]s?", "soltando", "faltando",
    "sem (avarias|danos|defeitos)", "conservad[oa]s?", "com defeitos?", "com furos?", "furad[oa]s?", "empenad[oa]s?",
    "estufad[oa]s?", "suj[oa]s?", "com sujeira", "ressecad[oa]s?", "mofad[oa]s?", "com mofo", "com infiltracao",
    "com umidade", "com falhas?", "desbotad[oa]s?", "fissurad[oa]s?", "com fissuras?", "com vazamento", "vazando",
    "no mesmo padrao", "do mesmo padrao", "mesmo estado", "funcionando", "nao funciona", "nao funcionam", "nao acende",
    "nao acendem", "inoperante", "sem condicoes de uso", "com avarias?", "avariad[oa]s?", "deteriorad[oa]s?",
    "com pintura (nova|velha|usada|em bom estado)", "pintura (nova|velha|usada)", "espanad[oa]s?", "com cupim", "cupim",
    "correndo sem dificuldade", "sem dificuldade", "abrindo e fechando", "abre e fecha", "emperrad[oa]s?", "travad[oa]s?",
  ].join("|") + ")\\b",
);

/** Termos que dizem se funciona (ou por que não foi testado). */
const FUNCIONA = new RegExp(
  "\\b(" + [
    "funcionando", "funciona", "funcionam", "nao funciona", "nao funcionam", "em funcionamento", "acendendo", "acende",
    "acendem", "nao acende", "nao acendem", "sem teste", "nao testad[oa]s?", "aquecendo", "gelando", "com vazamento",
    "sem vazamento", "vazando", "abrindo e fechando", "abre e fecha", "trancando", "nao tranca", "inoperante",
    "desligad[oa]s?", "sem energia", "sem agua", "sem gas", "em \\d{3} ?v", "\\d{3} ?v\\b", "correndo",
    "sem dificuldade", "espanad[oa]s?", "emperrad[oa]s?", "travad[oa]s?",
    // Ponto de luz sem lâmpada não tem como testar (Tiago, 02/11/2026).
    "sem lampadas?",
  ].join("|") + ")\\b",
);

/** O que se testa → nome para a mensagem. Luminárias só precisam de funcionamento se têm lâmpada. */
const TESTAVEIS: [RegExp, string, boolean?][] = [
  [/\blampadas?\b/, "lâmpada"],
  [/\b(plafon|plafons|plafonier|plafoniers)\b/, "plafon", true],
  [/\bluminarias?\b/, "luminária", true],
  [/\barandelas?\b/, "arandela", true],
  [/\bspots?\b/, "spot", true],
  [/\blustres?\b/, "lustre", true],
  [/\brefletor(es)?\b/, "refletor", true],
  [/\bpendentes?\b/, "pendente", true],
  [/\btomadas?\b/, "tomada"],
  [/\binterruptor(es)?\b/, "interruptor"],
  [/\bfechaduras?\b/, "fechadura"],
  [/\bchaves?\b(?! (de fenda|geral|disjuntora))/, "chave"],
  [/\bcadeados?\b/, "cadeado"],
  [/\bportao\b|\bportoes\b/, "portão"],
  [/\bmotor(es)?\b/, "motor"],
  [/\bcontroles?\b/, "controle"],
  [/\btorneiras?\b/, "torneira"],
  [/\bregistros?\b/, "registro"],
  [/\bdescargas?\b|\bcaixa acoplada\b|\bvalvula de descarga\b/, "descarga"],
  [/\bchuveiros?\b/, "chuveiro"],
  [/\bduchas?\b/, "ducha"],
  [/\baquecedor(es)?\b/, "aquecedor"],
  [/\bar[- ]?condicionados?\b/, "ar-condicionado"],
  [/\bcampainhas?\b/, "campainha"],
  [/\binterfones?\b|\bporteiro eletronico\b/, "interfone"],
  [/\bventiladores?\b/, "ventilador"],
  [/\bexaustor(es)?\b|\bcoifas?\b|\bdepurador(es)?\b/, "exaustor"],
  [/\bfogao\b|\bfogoes\b|\bcooktops?\b|\bfornos?\b/, "fogão"],
  [/\bgeladeiras?\b|\brefrigerador(es)?\b|\bfreezers?\b/, "geladeira"],
  [/\bmaquinas? de lavar\b|\blava[- ]?loucas\b|\bmicro[- ]?ondas\b/, "eletrodoméstico"],
  [/\bbombas?\b/, "bomba"],
  [/\bsensor(es)?\b/, "sensor"],
];

// Sifão e encanamento (pedido do Tiago, 30/10/2026): o texto precisa dizer se vaza ("sem vazamento", "com vazamento
// em…", ou "sem teste" + motivo). Vale para o item inteiro (o vistoriador costuma escrever "sem vazamentos" no fim).
const HIDRAULICA: [RegExp, string][] = [
  [/\bsifao\b|\bsifoes\b/, "sifão"],
  [/\bflexive(l|is)\b/, "flexível"],
  [/\bengates?\b/, "engate"],
  [/\bcanos?\b|\bencanamentos?\b|\btubulac(ao|oes)\b|\btubos? de (pvc|cobre|agua|esgoto)\b/, "encanamento"],
];
const VAZA = new RegExp(
  "\\b(" + [
    "sem vazamentos?", "com vazamentos?", "vazamentos?", "vazando", "vaza", "vazam", "gotejando", "goteja", "gotejamento",
    "pingando", "sem teste", "nao testad[oa]s?",
  ].join("|") + ")\\b",
);

const SEM_LAMPADA = /\bsem (a |as )?lampadas?\b/;
/** Bloco que não descreve componente (nota, medida, observação geral): não cobra estado. */
const NAO_COMPONENTE = /^(obs|observacao|nota|conforme|ver |vide |sem |nao possui|nao ha|nao tem|ambiente|area de \d|medindo|medida)/;

export type Pendencias = { semEstado: string[]; semFuncionamento: string[]; semVazamento: string[] };

/** Nome curto do que o bloco descreve (para a mensagem): tira número/artigo do começo e corta no primeiro qualificador. */
function nomeDoBloco(bloco: string): string {
  let t = bloco.trim().replace(/^[,.\s]+|[,.\s]+$/g, "");
  t = t.replace(/^(um|uma|uns|umas|o|a|os|as|dois|duas|tr[eê]s|quatro|cinco|seis|sete|oito|nove|dez|\d+)\s+/i, "");
  const s = sem(t);
  const cortes = [" na cor", " com ", " em ", " sem ", ",", " complet", " posicionad", " no mesmo"];
  let fim = t.length;
  for (const c of cortes) {
    const i = s.indexOf(c);
    if (i > 2 && i < fim) fim = i;
  }
  return t.slice(0, fim).trim().slice(0, 48) || t.slice(0, 48);
}

/** Pendências de estado e de funcionamento do texto de um item (vazio = tudo certo). `contexto` = nome do ambiente e
 *  do item (ex.: "Chaves › Quantidade"): no item de chaves, o texto ("duas tetras e sete simples") precisa dizer se
 *  as chaves funcionam. */
export function pendenciasEstado(texto: string, contexto = ""): Pendencias {
  const r: Pendencias = { semEstado: [], semFuncionamento: [], semVazamento: [] };
  const limpo = (texto ?? "").replace(/\s+/g, " ").trim();
  if (!limpo) return r;
  if (/\bchaves?\b/.test(sem(contexto))) {
    const s = sem(limpo);
    if (!ESTADO.test(s)) r.semEstado.push("chaves");
    if (!FUNCIONA.test(s)) r.semFuncionamento.push("chaves");
    return r;
  }
  const blocos = limpo.split(/;|\.\s+(?=[A-ZÁÉÍÓÚÂÊÔÃÕÇ])/).map((b) => b.trim()).filter((b) => b.length > 1);
  for (const b of blocos) {
    const s = sem(b);
    if (NAO_COMPONENTE.test(s)) continue;
    if (!ESTADO.test(s)) r.semEstado.push(nomeDoBloco(b));
    if (!FUNCIONA.test(s)) {
      const semLamp = SEM_LAMPADA.test(s);
      const s2 = s.replace(/\bsem (a |as )?lampadas?\b/g, " "); // "sem lâmpada" não é uma lâmpada a testar
      const nomes: string[] = [];
      for (const [re, nome, luminaria] of TESTAVEIS) {
        if (!re.test(s2)) continue;
        if (luminaria && semLamp) continue; // luminária sem lâmpada: não dá para testar (o estado ainda é cobrado)
        if (!nomes.includes(nome)) nomes.push(nome);
      }
      r.semFuncionamento.push(...nomes.filter((n) => !r.semFuncionamento.includes(n)));
    }
  }
  r.semEstado = [...new Set(r.semEstado)];
  const todo = sem(limpo);
  if (!VAZA.test(todo)) r.semVazamento = HIDRAULICA.filter(([re]) => re.test(todo)).map(([, nome]) => nome);
  return r;
}

const lista = (xs: string[]) => (xs.length <= 1 ? xs.join("") : `${xs.slice(0, -1).join(", ")} e ${xs[xs.length - 1]}`);

/** Frases dos achados (estado, funcionamento e vazamento). */
export function mensagensPendencias(p: Pendencias): { estado: string | null; funcionamento: string | null; vazamento: string | null } {
  return {
    estado: p.semEstado.length
      ? `Falta o estado de: ${lista(p.semEstado.map((x) => `"${x}"`))} (em bom estado, novo, com desgastes, danificado…).`
      : null,
    funcionamento: p.semFuncionamento.length
      ? `Falta dizer se funciona: ${lista(p.semFuncionamento)} (funcionando, não funciona ou sem teste, com o motivo).`
      : null,
    vazamento: p.semVazamento?.length
      ? `Falta dizer se vaza: ${lista(p.semVazamento)} (sem vazamento, com vazamento ou sem teste, com o motivo).`
      : null,
  };
}

// ---------------------------------------------------------------------------
// "no mesmo padrão" (pedido do Tiago, 30/10/2026): o vistoriador escreve "batente no mesmo padrão" = igual à porta;
// "rodapé no mesmo padrão" = igual ao piso. A frase está certa e NÃO sai na correção: no máximo ganha o item principal
// ("batente no mesmo padrão da porta"). A IA às vezes tirava ("batente.") ou trocava por detalhe que ninguém disse
// ("rodapé de porcelanato em bom estado"); esta função devolve a frase.

const PRINCIPAL: [RegExp, string][] = [
  [/^port/, "da porta"], [/^piso/, "do piso"], [/^janel/, "da janela"], [/^parede/, "da parede"], [/^teto|^forro/, "do teto"],
  [/^armari/, "do armário"], [/^bancad/, "da bancada"], [/^box/, "do box"], [/^escad/, "da escada"], [/^portao/, "do portão"],
];

function complemento(nomeItem: string): string {
  const n = sem(nomeItem).trim();
  return PRINCIPAL.find(([re]) => re.test(n))?.[1] ?? "";
}

const MESMO = /(?<![a-zà-ú])([a-zà-ú]+)\s+(?:no|do)\s+mesmo\s+padr[aã]o(\s+d[oa]s?\s+[a-zà-ú]+)?/gi;

/** Devolve o "X no mesmo padrão" do texto original que a correção tirou ou trocou, com o item principal. */
export function manterMesmoPadrao(original: string, corrigido: string, nomeItem: string): string {
  if (!original || !corrigido || !/mesmo padr[aã]o/i.test(original)) return corrigido;
  const compl = complemento(nomeItem);
  // pontuação que sobrou de um trecho apagado ("com chave, ." / "chave, ;")
  let t = corrigido.replace(/\s*[,;]\s*\.\s*$/, ".").replace(/[,;]\s*(?=[,;])/g, "");
  for (const m of original.matchAll(MESMO)) {
    const sujeito = m[1];
    const frase = `${sujeito} no mesmo padrão${m[2] ? m[2] : compl ? ` ${compl}` : ""}`;
    const jaTem = new RegExp(`(?<![a-zà-ú])${sujeito}\\s+(?:no|do)\\s+mesmo\\s+padr[aã]o(\\s+d[oa]s?\\s+[a-zà-ú]+)?`, "i");
    const achou = t.match(jaTem);
    if (achou) {
      // ficou: só acrescenta o item principal se faltar
      if (!achou[1] && compl) t = t.replace(jaTem, `${achou[0]} ${compl}`);
      continue;
    }
    // saiu ou foi trocado: substitui o trecho do sujeito ("batente", "com rodapé de porcelanato…") pela frase
    const trecho = new RegExp(`(^|[;,]\\s*)(?:com\\s+)?${sujeito}(?![a-zà-ú])[^;]*?(?=\\s*[;.]?\\s*$|\\s*;)`, "i");
    if (trecho.test(t)) t = t.replace(trecho, (_x, sep: string) => `${sep}${frase}`);
    else t = t.replace(/\s*\.?\s*$/, `; ${frase}.`);
  }
  return t;
}
