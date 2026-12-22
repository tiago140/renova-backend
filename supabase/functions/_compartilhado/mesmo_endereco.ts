// Entrada ↔ saída só do MESMO imóvel (Tiago, 22/12/2026, REVIST-2026-00635: a saída recebeu a
// entrada de outro prédio da mesma avenida, porque bastava o começo do endereço ser igual). Agora rua, número, complemento e
// cidade precisam ser iguais, e a entrada precisa ter pelo menos 3 meses. Na dúvida: nenhuma entrada.

/** Intervalo mínimo entre a entrada e a saída. */
export const DIAS_MINIMOS_ENTRADA_SAIDA = 90;

const PALAVRAS: Record<string, string> = {
  r: "rua", av: "avenida", aven: "avenida", al: "alameda", rod: "rodovia", est: "estrada", tv: "travessa", trav: "travessa",
  pc: "praca", pca: "praca", dr: "doutor", dra: "doutora", prof: "professor", profa: "professora", eng: "engenheiro",
  cel: "coronel", cap: "capitao", gen: "general", pres: "presidente", sto: "santo", sta: "santa",
  ap: "apartamento", apt: "apartamento", apto: "apartamento", unid: "unidade", un: "unidade",
  bl: "bloco", blc: "bloco", tr: "torre", cs: "casa", cond: "condominio", ed: "edificio", edif: "edificio", res: "residencial",
};
/** Palavras que só ligam ou rotulam: sozinhas não mudam o imóvel. */
const SOLTAS = new Set(["n", "no", "nr", "num", "numero", "e", "o"]);

const limpo = (s: string | null | undefined) =>
  (s ?? "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[ºª°]/g, " ").toLowerCase();

/** "00997 - 11111 - R. Fictícia, nº 050 - Apto 3 BL B" → "rua ficticia 50 apartamento 3 bloco b". */
export function enderecoCanonico(s: string | null | undefined): string {
  const semCodigo = limpo(s).replace(/^(\s*\d{3,}(-\d+)?(\s*-\s*|\s+))+(?=[a-z])/, "");
  return semCodigo
    .replace(/([a-z])(\d)/g, "$1 $2").replace(/(\d)([a-z])/g, "$1 $2") // "ap132" = "ap 132"
    .split(/[^a-z0-9]+/).filter((p) => p && !SOLTAS.has(p))
    .map((p) => PALAVRAS[p] ?? (/^\d+$/.test(p) ? p.replace(/^0+(?=\d)/, "") : p))
    .join(" ");
}

export interface Local {
  imovel: string | null | undefined;
  bairro?: string | null;
  cidade?: string | null;
}

/** true só quando os dois são o mesmo imóvel. [b] pode trazer "imóvel, bairro, cidade" num texto só. */
export function mesmoEndereco(a: Local, b: Local): boolean {
  const ea = enderecoCanonico(a.imovel), eb = enderecoCanonico(b.imovel);
  if (!ea || !eb || !/\d/.test(ea)) return false; // sem número não dá para garantir
  const ca = enderecoCanonico(a.cidade), cb = enderecoCanonico(b.cidade);
  if (ca && cb && ca !== cb) return false;
  if (ea === eb) return true;
  const partes = (...p: string[]) => p.filter(Boolean).join(" ");
  const ba = enderecoCanonico(a.bairro);
  return !!(ba || ca) && (eb === partes(ea, ba, ca) || eb === partes(ea, ca) || eb === partes(ea, ba));
}

/** Vistoria trazida de outro sistema: a data dela é a do dia da importação, não a da entrada. */
export const importada = (status: string | null | undefined, origemExterna: string | null | undefined) =>
  status === "importada" || !!(origemExterna ?? "").trim();

/** A entrada tem pelo menos [DIAS_MINIMOS_ENTRADA_SAIDA] dias na data da saída? Data que não dá para ler: não. */
export function entradaAntigaOBastante(dataEntrada: string | null | undefined, diaSaida: string | null | undefined): boolean {
  const e = Date.parse(dataEntrada ?? ""), s = Date.parse(diaSaida ?? "");
  if (Number.isNaN(e) || Number.isNaN(s)) return false;
  return s - e >= DIAS_MINIMOS_ENTRADA_SAIDA * 86_400_000;
}
