// Trava da ENTRADA (Tiago, 14/12/2026): a vistoria de entrada registra o estado do imóvel e NUNCA leva reparo.
// Porte de app/lib/dominio/sem_reparo_entrada.dart (as duas precisam dar o mesmo resultado).
const ORDEM_DE_REPARO = new RegExp(
  "^(?:é\\s+necess[áa]rio\\s+|necess[áa]rio\\s+|precisa\\s+|deve\\s+|favor\\s+)?" +
  "(?:refazer|refaça|fazer|fazê-lo|trocar|substituir|reparar|consertar|repor|retocar|reinstalar|" +
  "desentupir|lixar|ajustar|providenciar|efetuar|executar)(?![\\p{L}\\p{N}_])",
  "iu",
);

export interface SemReparo { texto: string; removidos: string[] }

function fecha(s: string): string {
  return s.trim().replace(/\s+/g, " ").replace(/\s+([,;.])/g, "$1").replace(/[,\s]+$/, "");
}

export function tirarReparoDaEntrada(texto: string): SemReparo {
  if (!texto.trim()) return { texto, removidos: [] };
  const removidos: string[] = [];
  const saida: string[] = [];
  const partes = texto.match(/(?:[^;.]|\.(?=\d))+[;.]?/g) ?? [];
  for (const parte of partes) {
    const sep = /[;.]$/.test(parte) ? parte.slice(-1) : "";
    const corpo = sep ? parte.slice(0, -1) : parte;
    const fica: string[] = [];
    for (const p of corpo.split(",")) {
      const limpo = p.trim();
      if (limpo && ORDEM_DE_REPARO.test(limpo)) removidos.push(limpo);
      else fica.push(p);
    }
    const novo = fecha(fica.join(","));
    if (novo) saida.push(novo + sep);
  }
  if (!removidos.length) return { texto, removidos: [] };
  let t = saida.join(" ").trim();
  if (t && !/[.;]$/.test(t)) t += ".";
  return { texto: t, removidos };
}

export const tipoSemReparoNoTexto = (tipo: string): boolean => /^(entrada|constatacao)$/i.test(tipo);
