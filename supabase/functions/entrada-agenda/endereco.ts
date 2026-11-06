// O endereço lido no PDF da entrada bate com o do agendamento? (puro, testado em endereco_test.ts)
const chave = (s: string | null | undefined) =>
  (s ?? "").normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/^(\s*\d{3,7}\s*-\s*)+/, "").replace(/[^a-z0-9]/g, "");

/** O endereço lido no PDF bate com o do agendamento? (rua + número, sem códigos e sem acento) */
export function enderecoConfere(doPdf: string, doAgendamento: string): boolean {
  const a = chave(doPdf), b = chave(doAgendamento);
  if (a.length < 6 || b.length < 6) return true; // sem dado suficiente: não acusa
  // rua: o maior trecho só de letras de cada um; número: algum número em comum (códigos como CA2692 não atrapalham)
  const rua = (s: string) => (s.match(/[a-z]{5,}/g) ?? []).sort((x, y) => y.length - x.length)[0]?.slice(0, 12) ?? "";
  const nums = (s: string) => new Set((s.match(/\d+/g) ?? []).map((x) => x.replace(/^0+/, "")));
  const ruaA = rua(a), ruaB = rua(b), na = nums(a), nb = nums(b);
  const ruaOk = !!ruaA && !!ruaB && (a.includes(ruaB) || b.includes(ruaA));
  return ruaOk && (!na.size || !nb.size || [...na].some((x) => nb.has(x)));
}

