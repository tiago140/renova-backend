// Normalizadores da NOVA (20/12/2026): transformam o que a pessoa fala ("amanhã", "nove e meia", "semi mobiliado",
// "as chaves estão na portaria", "a do Fulano") no código que o banco aceita. Funções puras, sem acesso ao banco nem ao
// Deno: os testes rodam em node (testes/normalizar.test.ts). Toda data é contada a partir de hoje em São Paulo.

export const semAcento = (t: string) => String(t ?? "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().trim();

/** Data de hoje (AAAA-MM-DD) em São Paulo. `agora` só para teste. */
export function hojeSP(agora: Date = new Date()): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(agora);
}

const iso = (a: number, m: number, d: number) => `${a}-${String(m).padStart(2, "0")}-${String(d).padStart(2, "0")}`;
const valida = (a: number, m: number, d: number) => { const t = new Date(Date.UTC(a, m - 1, d)); return t.getUTCFullYear() === a && t.getUTCMonth() === m - 1 && t.getUTCDate() === d; };
/** Soma dias a uma data AAAA-MM-DD. */
export function somarDias(dia: string, n: number): string {
  const t = new Date(`${dia}T12:00:00Z`); t.setUTCDate(t.getUTCDate() + n); return t.toISOString().slice(0, 10);
}
/** Dia da semana (0 = domingo) de uma data AAAA-MM-DD. */
export const diaSemana = (dia: string) => new Date(`${dia}T12:00:00Z`).getUTCDay();

const MESES = ["janeiro", "fevereiro", "marco", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro"];
const SEMANA: [RegExp, number][] = [[/\bdomingo\b/, 0], [/\bsegunda\b/, 1], [/\bterca\b/, 2], [/\bquarta\b/, 3], [/\bquinta\b/, 4], [/\bsexta\b/, 5], [/\bsabado\b/, 6]];
function mesDe(t: string): number {
  for (let i = 0; i < 12; i++) if (new RegExp(`\\b${MESES[i].slice(0, 3)}`).test(t)) return i + 1;
  return 0;
}
const NUM: Record<string, number> = { zero: 0, um: 1, uma: 1, dois: 2, duas: 2, tres: 3, quatro: 4, cinco: 5, seis: 6, sete: 7, oito: 8, nove: 9, dez: 10, onze: 11, doze: 12, treze: 13, quatorze: 14, catorze: 14, quinze: 15, dezesseis: 16, dezessete: 17, dezoito: 18, dezenove: 19, vinte: 20, trinta: 30, quarenta: 40, cinquenta: 50 };

/** Data falada -> AAAA-MM-DD (ou null). `sentido`: "futuro" para agendar (dia 3 já passou = mês que vem; "segunda" = a
 *  próxima), "passado" para consultar o que foi feito ("dia 25" depois de hoje = mês passado; "segunda" = a última),
 *  "perto" = o mês atual. */
export function dataFalada(texto: unknown, sentido: "futuro" | "passado" | "perto" = "perto", hoje: string = hojeSP()): string | null {
  const t = semAcento(String(texto ?? "")).replace(/[,.]/g, " ").replace(/\s+/g, " ").trim();
  if (!t) return null;
  const [ha, hm, hd] = hoje.split("-").map(Number);
  let m = t.match(/\b(\d{4})-(\d{2})-(\d{2})\b/);
  if (m) return valida(+m[1], +m[2], +m[3]) ? iso(+m[1], +m[2], +m[3]) : null;
  m = t.match(/\b(\d{1,2})\/(\d{1,2})(?:\/(\d{2,4}))?\b/);
  if (m) {
    const d = +m[1], mes = +m[2];
    let a = m[3] ? (+m[3] < 100 ? 2000 + +m[3] : +m[3]) : ha;
    if (!m[3]) { const cand = iso(a, mes, d); if (sentido === "futuro" && cand < hoje) a++; if (sentido === "passado" && cand > hoje) a--; }
    return valida(a, mes, d) ? iso(a, mes, d) : null;
  }
  if (/\bdepois de amanha\b/.test(t)) return somarDias(hoje, 2);
  if (/\bamanha\b/.test(t)) return somarDias(hoje, 1);
  if (/\banteontem\b/.test(t)) return somarDias(hoje, -2);
  if (/\bontem\b/.test(t)) return somarDias(hoje, -1);
  if (/\bhoje\b|\bagora\b/.test(t)) return hoje;
  m = t.match(/\b(?:daqui a|em|daqui)\s+(\d{1,2}|\w+)\s+dias?\b/);
  if (m) { const n = /^\d+$/.test(m[1]) ? +m[1] : NUM[m[1]]; if (n !== undefined) return somarDias(hoje, n); }
  m = t.match(/\bha\s+(\d{1,2}|\w+)\s+dias?\b/);
  if (m) { const n = /^\d+$/.test(m[1]) ? +m[1] : NUM[m[1]]; if (n !== undefined) return somarDias(hoje, -n); }
  // "22 de dezembro", "dia 22 de dez", "22 dez"
  m = t.match(/\b(\d{1,2})\s*(?:de\s+)?(jan\w*|fev\w*|mar\w*|abr\w*|mai\w*|jun\w*|jul\w*|ago\w*|set\w*|out\w*|nov\w*|dez\w*)(?:\s+(?:de\s+)?(\d{4}))?\b/);
  if (m) {
    const d = +m[1], mes = mesDe(m[2]);
    let a = m[3] ? +m[3] : ha;
    if (!m[3]) { const cand = iso(a, mes, d); if (sentido === "futuro" && cand < hoje) a++; if (sentido === "passado" && cand > hoje) a--; }
    return mes && valida(a, mes, d) ? iso(a, mes, d) : null;
  }
  // dia da semana: "segunda", "segunda que vem", "próxima segunda", "segunda passada"
  for (const [re, ds] of SEMANA) {
    if (!re.test(t)) continue;
    const hj = diaSemana(hoje);
    const passada = /passad|ultim/.test(t);
    const proxima = /que vem|proxim|seguinte/.test(t);
    if (passada || (sentido === "passado" && !proxima)) { let n = (hj - ds + 7) % 7; if (n === 0) n = 7; return somarDias(hoje, -n); }
    let n = (ds - hj + 7) % 7;
    if (n === 0) n = 7; // "segunda" dita numa segunda = a da semana que vem
    return somarDias(hoje, n);
  }
  // "dia 22", "no dia 5"
  m = t.match(/\bdia\s+(\d{1,2})\b/) ?? t.match(/^(\d{1,2})$/);
  if (m) {
    const d = +m[1];
    let a = ha, mes = hm;
    if (sentido === "futuro" && d < hd) { mes++; if (mes > 12) { mes = 1; a++; } }
    if (sentido === "passado" && d > hd) { mes--; if (mes < 1) { mes = 12; a--; } }
    return valida(a, mes, d) ? iso(a, mes, d) : null;
  }
  return null;
}

/** Período falado -> {de, ate} (AAAA-MM-DD). Entende "hoje", "ontem", "esta semana", "semana passada", "semana que vem",
 *  "este mês", "mês passado", "novembro", "últimos 7 dias", "de 1 a 15", "de 01/12 a 15/12", e qualquer data única. */
export function periodoFalado(texto: unknown, hoje: string = hojeSP()): { de: string; ate: string } | null {
  const t = semAcento(String(texto ?? "")).replace(/\s+/g, " ").trim();
  if (!t) return null;
  const [ha, hm] = hoje.split("-").map(Number);
  const fimMes = (a: number, m: number) => iso(a, m, new Date(Date.UTC(a, m, 0)).getUTCDate());
  const seg = somarDias(hoje, -((diaSemana(hoje) + 6) % 7));
  if (/\b(esta|essa|nesta|nessa|desta|dessa) semana\b|\bsemana atual\b/.test(t)) return { de: seg, ate: somarDias(seg, 6) };
  if (/\bsemana passada\b|\bultima semana\b/.test(t)) return { de: somarDias(seg, -7), ate: somarDias(seg, -1) };
  if (/\bsemana que vem\b|\bproxima semana\b/.test(t)) return { de: somarDias(seg, 7), ate: somarDias(seg, 13) };
  let m = t.match(/\bultim[oa]s\s+(\d{1,3}|\w+)\s+dias\b/);
  if (m) { const n = /^\d+$/.test(m[1]) ? +m[1] : NUM[m[1]] ?? 7; return { de: somarDias(hoje, -(n - 1)), ate: hoje }; }
  if (/\b(este|esse|neste|nesse|deste|desse) mes\b|\bmes atual\b/.test(t)) return { de: iso(ha, hm, 1), ate: fimMes(ha, hm) };
  if (/\bmes passado\b|\bultimo mes\b/.test(t)) { const a = hm === 1 ? ha - 1 : ha, mm = hm === 1 ? 12 : hm - 1; return { de: iso(a, mm, 1), ate: fimMes(a, mm) }; }
  if (/\bmes que vem\b|\bproximo mes\b/.test(t)) { const a = hm === 12 ? ha + 1 : ha, mm = hm === 12 ? 1 : hm + 1; return { de: iso(a, mm, 1), ate: fimMes(a, mm) }; }
  // "de 01/12 a 15/12", "de 1 a 15", "entre 3 e 10 de dezembro"
  m = t.match(/\b(?:de|entre)\s+(.+?)\s+(?:a|ate|e)\s+(.+)$/);
  if (m) {
    const fimTxt = m[2];
    const mesNoFim = fimTxt.match(/(\/\d{1,2}|\bde\s+\w+|\b(jan|fev|mar|abr|mai|jun|jul|ago|set|out|nov|dez)\w*)/);
    const iniTxt = /^\d{1,2}$/.test(m[1].trim()) && mesNoFim ? `${m[1].trim()}${mesNoFim[1].startsWith("/") ? mesNoFim[1] : " " + mesNoFim[1]}` : m[1];
    const de = dataFalada(/^\d{1,2}$/.test(iniTxt.trim()) ? `dia ${iniTxt}` : iniTxt, "passado", hoje);
    const ate = dataFalada(/^\d{1,2}$/.test(fimTxt.trim()) ? `dia ${fimTxt}` : fimTxt, "passado", hoje);
    if (de && ate) return de <= ate ? { de, ate } : { de: ate, ate: de };
  }
  // mês por nome ou número: "novembro", "11/2026", "2026-11"
  m = t.match(/\b(\d{4})-(\d{2})\b(?!-)/) ?? null;
  if (m) return { de: iso(+m[1], +m[2], 1), ate: fimMes(+m[1], +m[2]) };
  m = t.match(/\b(\d{1,2})\/(\d{4})\b/);
  if (m) return { de: iso(+m[2], +m[1], 1), ate: fimMes(+m[2], +m[1]) };
  if (/^(em |de |no mes de )?(jan|fev|mar|abr|mai|jun|jul|ago|set|out|nov|dez)\w*( de \d{4}| \d{4})?$/.test(t)) {
    const mm = mesDe(t), a0 = Number(t.match(/\d{4}/)?.[0] ?? 0);
    const a = a0 || (mm > hm ? ha - 1 : ha);
    return { de: iso(a, mm, 1), ate: fimMes(a, mm) };
  }
  const d = dataFalada(t, "passado", hoje);
  return d ? { de: d, ate: d } : null;
}

/** Mês falado -> AAAA-MM (fechamentos). Vazio = null (o chamador decide o padrão). */
export function mesFalado(texto: unknown, hoje: string = hojeSP()): string | null {
  const t = semAcento(String(texto ?? ""));
  if (!t) return null;
  if (/^\d{4}-\d{2}$/.test(t)) return t;
  const p = periodoFalado(t, hoje);
  return p ? p.de.slice(0, 7) : null;
}

/** Horário falado -> "HH:MM", "manha", "tarde" ou null. Entende "9h", "9:30", "9h30", "nove e meia", "duas da tarde",
 *  "meio-dia", "14hrs", "de manhã", "à tarde", "cedo". */
export function horaFalada(texto: unknown): string | null {
  let t = semAcento(String(texto ?? "")).replace(/\s+/g, " ").trim();
  if (!t) return null;
  t = t.replace(/\bmeio[- ]dia( e meia)?\b/, (_x, meia) => (meia ? "12:30" : "12:00"));
  const tarde = /\bda tarde\b|\bda noite\b|\bpm\b/.test(t);
  let m = t.match(/\b(\d{1,2})\s*(?::|h|hs|hrs|horas?)\s*(\d{2})?\b/) ?? t.match(/\b(\d{1,2}):(\d{2})\b/);
  let h = -1, min = 0;
  const em = t.match(/\b(\d{1,2})\s+e\s+(meia|quinze|\d{1,2})\b/);
  const daTarde = t.match(/\b(\d{1,2})\s+(?:da|de)\s+(?:tarde|manha|noite)\b/);
  if (m) { h = +m[1]; min = m[2] ? +m[2] : 0; }
  else if (em) { h = +em[1]; min = em[2] === "meia" ? 30 : em[2] === "quinze" ? 15 : +em[2]; }
  else if (daTarde) { h = +daTarde[1]; }
  else if ((m = t.match(/\b(?:as|a)\s+(\d{1,2})\b/)) || (m = t.match(/^(\d{1,2})$/))) { h = +m[1]; }
  else {
    // por extenso: "nove e meia", "dez e quinze", "nove horas", "duas da tarde", "onze e quarenta e cinco"
    const pal = t.match(/\b(uma|um|duas|dois|tres|quatro|cinco|seis|sete|oito|nove|dez|onze|doze|treze|quatorze|catorze|quinze|dezesseis)\b(?:\s+horas?)?(?:\s+e\s+(meia|quinze|trinta|quarenta e cinco|quarenta|quarto|vinte|dez|cinco))?/);
    if (pal && (/\bhoras?\b|\be (meia|quinze|trinta|quarenta|quarto|vinte|dez|cinco)\b|\bda (manha|tarde|noite)\b|\bas\b/.test(t))) {
      h = NUM[pal[1]] ?? -1;
      const mm: Record<string, number> = { meia: 30, trinta: 30, quinze: 15, quarto: 15, "quarenta e cinco": 45, quarenta: 40, vinte: 20, dez: 10, cinco: 5 };
      min = pal[2] ? mm[pal[2]] ?? 0 : 0;
    }
  }
  if (h >= 0) {
    if (m && /\be meia\b/.test(t) && !m[2]) min = 30;
    if (tarde && h < 12) h += 12;
    if (h > 23 || min > 59) return null;
    return `${String(h).padStart(2, "0")}:${String(min).padStart(2, "0")}`;
  }
  if (/manh|cedo|\bam\b/.test(t)) return "manha";
  if (/tard/.test(t)) return "tarde";
  return null;
}

/** Horário no formato que o banco aceita (rv_inicio_agendamento): acompanhada (e toda SAÍDA) = HH:MM; não acompanhada =
 *  período "manha" ou "tarde" (antes do meio-dia = manhã). */
export function horarioAgendamento(tipo: string, acompanhadaPedida: unknown, horaPedida: unknown): { hora?: string; acompanhada: boolean; rotulo?: string; erro?: string } {
  const acompanhada = String(tipo).toUpperCase() === "SAIDA" || acompanhadaPedida === true || /^(sim|true|acompanhada)$/i.test(String(acompanhadaPedida ?? ""));
  const h = horaFalada(horaPedida);
  const hhmm = h && /^\d{2}:\d{2}$/.test(h) ? h : "";
  if (acompanhada) {
    if (!hhmm) return { acompanhada, erro: `${String(tipo).toUpperCase() === "SAIDA" ? "Vistoria de saída é sempre acompanhada" : "Vistoria acompanhada"}: falta o horário exato (HH:MM, de 15 em 15 minutos, das 08:00 às 16:00).` };
    if (Number(hhmm.slice(3)) % 15 !== 0) return { acompanhada, erro: `O horário ${hhmm} não existe na agenda: é de 15 em 15 minutos (por exemplo ${hhmm.slice(0, 3)}00 ou ${hhmm.slice(0, 3)}15).` };
    return { acompanhada, hora: hhmm, rotulo: `às ${hhmm}` };
  }
  if (h === "manha") return { acompanhada, hora: "manha", rotulo: "no período da manhã" };
  if (h === "tarde") return { acompanhada, hora: "tarde", rotulo: "no período da tarde" };
  if (hhmm) return Number(hhmm.slice(0, 2)) < 12 ? { acompanhada, hora: "manha", rotulo: "no período da manhã" } : { acompanhada, hora: "tarde", rotulo: "no período da tarde" };
  return { acompanhada, erro: "Vistoria não acompanhada é por período: falta dizer se é de manhã (9:00 às 11:30) ou à tarde (13:00 às 16:00)." };
}

/** Garantia locatícia no código que o banco aceita (rv_garantia_codigo). "" = não informada; null = não reconhecida. */
export function garantiaCodigo(t: unknown): string | null {
  const v = semAcento(String(t ?? ""));
  if (!v) return "";
  const CODIGOS = ["fianca", "caucao", "fiador", "titulo", "credaluga", "loft", "credpago", "garantidora", "sem"];
  if (CODIGOS.includes(v)) return v;
  if (/^sem\b|nenhuma|sem garantia|nao tem/.test(v)) return "sem";
  if (/cred ?aluga/.test(v)) return "credaluga";
  if (/cred ?pago/.test(v)) return "credpago";
  if (/\bloft\b/.test(v)) return "loft";
  if (/fiador/.test(v)) return "fiador";
  if (/titulo|capitaliza/.test(v)) return "titulo";
  if (/caucao|deposito/.test(v)) return "caucao";
  if (/fianca|seguro/.test(v)) return "fianca";
  if (/garantidora/.test(v)) return "garantidora";
  return null;
}

/** Mobília no código do banco (sem, semi, mobiliado). "" = não informada; null = não reconhecida. */
export function mobiliaCodigo(t: unknown): string | null {
  const v = semAcento(String(t ?? "")).replace(/[-_]/g, " ").replace(/\s+/g, " ");
  if (!v) return "";
  if (["sem", "semi", "mobiliado"].includes(v)) return v;
  if (/semi|parcial|meio mobil|alguns moveis|so planejad|so armario/.test(v)) return "semi";
  if (/nao mobil|sem mob|sem move|vazio|desocupad|nenhum movel|^nao$/.test(v)) return "sem";
  if (/mobil|com move|todo mobil|^sim$/.test(v)) return "mobiliado";
  return null;
}

/** Local das chaves no código do banco. "" = não informado; null = não reconhecido. */
export function chavesCodigo(t: unknown): string | null {
  const v = semAcento(String(t ?? ""));
  if (!v) return "";
  if (["imobiliaria", "portaria", "inquilino", "cofre", "condominio", "outro"].includes(v)) return v;
  if (/inquilin|locatari|morador/.test(v)) return "inquilino";
  if (/porteir|portaria|recepcao|guarita/.test(v)) return "portaria";
  if (/cofre|caixa de chave|lockbox|segredo/.test(v)) return "cofre";
  if (/zelador|sindic|condominio|administracao do predio/.test(v)) return "condominio";
  if (/imobiliaria|escritorio|\bloja\b|agencia/.test(v)) return "imobiliaria";
  if (/proprietari|locador|vizinh|corretor|parente|outr/.test(v)) return "outro";
  return null;
}

/** Tipo de vistoria no código do banco. null = não reconhecido. */
export function tipoVistoria(t: unknown): string | null {
  const v = semAcento(String(t ?? "")).replace(/[-_]/g, " ");
  if (!v) return null;
  if (/re ?vistoria|revisit|conferencia de reparo|retorno/.test(v)) return "REVISTORIA";
  if (/constat|cautelar/.test(v)) return "CONSTATACAO";
  if (/saida|desocupa|devolucao|rescisao|final/.test(v)) return "SAIDA";
  if (/entrada|ingresso|inicial|inicio de contrato/.test(v)) return "ENTRADA";
  return null;
}

/** Tipo de imóvel no código do banco (rv_imoveis). "" = não informado; null = não reconhecido. */
export function tipoImovel(t: unknown): string | null {
  const v = semAcento(String(t ?? ""));
  if (!v) return "";
  if (/sobrado/.test(v)) return "sobrado";
  if (/\bap\b|\bapto\b|\bape\b|apartament|kitnet|kitinete|flat|cobertura|studio|estudio/.test(v)) return "apartamento";
  if (/terreno|\blote\b/.test(v)) return "terreno";
  if (/comercial|\bsala\b|\bloja\b|galpao|barracao|ponto|escritorio|predio/.test(v)) return "comercial";
  if (/casa|edicula|chacara|residencia/.test(v)) return "casa";
  if (/outro/.test(v)) return "outro";
  return null;
}

/** Sim ou não falado -> boolean (null = não reconhecido). */
export function simNao(t: unknown): boolean | null {
  if (typeof t === "boolean") return t;
  const v = semAcento(String(t ?? ""));
  if (/^(sim|s|tem|com|true|possui|ha|yes)\b/.test(v)) return true;
  if (/^(nao|n|sem|false|nenhum|no)\b|nao tem/.test(v)) return false;
  return null;
}

/** Metragem falada ("75 m²", "75,5", "75 metros") -> número (null = não reconhecida). */
export function metragem(t: unknown): number | null {
  if (typeof t === "number" && t > 0) return t;
  const m = String(t ?? "").replace(/\./g, "").match(/(\d+(?:,\d+)?)/);
  const n = m ? Number(m[1].replace(",", ".")) : NaN;
  return Number.isFinite(n) && n > 0 && n < 100000 ? n : null;
}

/** Códigos de vistoria que o texto pode querer dizer. "REVIST-2026-00489" (inteiro) vale só ele; "revist 489",
 *  "código 489", "nº 00489" viram o número nos dois últimos anos (o sistema numera por ano). */
export function codigosDoTexto(texto: unknown, hoje: string = hojeSP()): string[] {
  const t = String(texto ?? "").toUpperCase();
  const cheio = t.match(/\b[A-Z]{2,8}-\d{4}-\d{3,6}\b/);
  if (cheio) return [cheio[0]];
  const m = semAcento(t).match(/\b(?:revist\w*|codigo|cod|n[oº°]|numero|rv)\s*[-:.]?\s*(?:(\d{4})\s*[-/ ]\s*)?(\d{1,5})\b/);
  if (!m) return [];
  const n = m[2].padStart(5, "0");
  const ano = Number(hoje.slice(0, 4));
  return m[1] ? [`REVIST-${m[1]}-${n}`] : [`REVIST-${ano}-${n}`, `REVIST-${ano - 1}-${n}`];
}

/** Hora de um agendamento para mostrar: "09:30", "manhã", "tarde", "agora" ou "sem hora". */
export function horaDe(inicio: unknown): string {
  const i = String(inicio ?? "");
  const m = i.match(/T(\d{2}:\d{2})/);
  if (m) return m[1];
  const s = semAcento(i);
  if (s === "manha") return "manhã";
  if (s === "tarde") return "tarde";
  if (s === "agora") return "agora";
  return "sem hora";
}

function distancia(a: string, b: string): number {
  if (Math.abs(a.length - b.length) > 2) return 9;
  const d = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (let i = 1; i <= a.length; i++) {
    let ant = d[0]; d[0] = i;
    for (let j = 1; j <= b.length; j++) { const tmp = d[j]; d[j] = Math.min(d[j] + 1, d[j - 1] + 1, ant + (a[i - 1] === b[j - 1] ? 0 : 1)); ant = tmp; }
  }
  return d[b.length];
}
const palavras = (t: string) => semAcento(t).replace(/[^a-z0-9 ]/g, " ").split(/\s+/).filter((p) => p.length > 1 && !["de", "da", "do", "das", "dos", "e"].includes(p));

/** Acha nomes parecidos (vistoriador, imobiliária, locatário): sem acento, parcial e com erro de digitação pequeno.
 *  Devolve os candidatos do melhor para o pior; `unico` quando só um combina de verdade. */
export function nomesParecidos<T>(busca: string, lista: T[], nomeDe: (x: T) => string): { unico?: T; candidatos: T[] } {
  const q = semAcento(busca).replace(/[^a-z0-9 ]/g, " ").replace(/\s+/g, " ").trim();
  if (!q) return { candidatos: [] };
  const qp = palavras(q);
  const nota = (x: T): number => {
    const n = semAcento(nomeDe(x)).replace(/[^a-z0-9 ]/g, " ").replace(/\s+/g, " ").trim();
    if (!n) return 0;
    if (n === q) return 100;
    const np = palavras(n);
    if (n.startsWith(q + " ") || np[0] === q) return 90;
    if (qp.length && qp.every((p) => np.some((w) => w.startsWith(p)))) return 80;
    if (n.includes(q)) return 70;
    if (qp.length && qp.every((p) => np.some((w) => (p.length >= 4 && distancia(p, w) <= (p.length >= 7 ? 2 : 1)) || (w.length >= 4 && w.startsWith(p.slice(0, Math.max(4, p.length - 1))))))) return 60;
    return 0;
  };
  const avaliados = lista.map((x) => ({ x, n: nota(x) })).filter((a) => a.n > 0).sort((a, b) => b.n - a.n);
  if (!avaliados.length) return { candidatos: [] };
  const topo = avaliados.filter((a) => a.n === avaliados[0].n);
  return { unico: topo.length === 1 ? topo[0].x : undefined, candidatos: avaliados.map((a) => a.x) };
}

/** Texto para usar dentro de filtro do PostgREST (tira o que quebraria o filtro). */
export const termo = (t: string) => encodeURIComponent("*" + String(t).replace(/[*%(),"\\:]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80).split(" ").join("*") + "*");

/** Monta os caminhos de uma consulta por lista de ids em lotes (lista longa estoura o endereço). */
export function caminhosPorIds(tabela: string, select: string, campo: string, ids: string[], extra = "", aspas = true, tamanho = 100): string[] {
  const unicos = [...new Set(ids.filter(Boolean).map(String))];
  const out: string[] = [];
  for (let i = 0; i < unicos.length; i += tamanho) {
    const lista = unicos.slice(i, i + tamanho).map((x) => aspas ? `"${encodeURIComponent(x.replace(/"/g, ""))}"` : encodeURIComponent(x)).join(",");
    out.push(`${tabela}?select=${select}&${campo}=in.(${lista})${extra ? "&" + extra : ""}&limit=1000`);
  }
  return out;
}

// Busca por palavras (endereço, código, nomes), sem acento e sem as palavras que não ajudam.
const PARADAS = new Set(["rua", "r", "av", "avenida", "alameda", "al", "travessa", "tv", "estrada", "rodovia", "praca", "de", "da", "do", "das", "dos", "n", "no", "numero", "a", "o", "e", "vistoria", "status", "imovel", "endereco", "fulano", "sr", "sra", "dona", "seu"]);

/** Palavras da busca, sem acento e sem as palavras que não ajudam ("rua", "avenida", "da"). */
export function palavrasBusca(t: string): string[] {
  return semAcento(t).replace(/[^a-z0-9 ]/g, " ").split(/\s+/).filter((p) => p && !PARADAS.has(p) && (p.length > 1 || /\d/.test(p)));
}
export const combina = (ps: string[], alvo: string) => { const a = " " + semAcento(alvo).replace(/[^a-z0-9 ]/g, " ").replace(/\s+/g, " ") + " "; return ps.every((p) => /^\d+$/.test(p) ? new RegExp(`\\D${p}\\D`).test(a) : a.includes(p)); };

// Horários livres na agenda.
const SLOTS = (() => { const l: string[] = []; for (let m = 8 * 60; m <= 16 * 60; m += 15) l.push(`${String(Math.floor(m / 60)).padStart(2, "0")}:${String(m % 60).padStart(2, "0")}`); return l; })();
const min = (h: string) => Number(h.slice(0, 2)) * 60 + Number(h.slice(3, 5));
/** Faixas livres de um vistoriador no dia: horários de 15 em 15 min sem vistoria acompanhada dele a menos de 1h30. */
export function livresDe(ocupados: string[]): string {
  const livres = SLOTS.filter((s) => ocupados.every((o) => Math.abs(min(o) - min(s)) >= 90));
  if (!livres.length) return "nenhum";
  const faixas: string[] = [];
  let ini = livres[0], ant = livres[0];
  for (const s of livres.slice(1).concat(["99:99"])) { if (min(s) - min(ant) !== 15) { faixas.push(ini === ant ? ini : `${ini} às ${ant}`); ini = s; } ant = s; }
  return faixas.join(", ");
}

