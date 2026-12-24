// Lê o PDF do laudo no layout padrão da Renova sem IA (ver leitor_padrao.ts). Nunca lança: deu erro, devolve {ok: false}
// e quem chamou decide o que fazer.
import { type LeituraPadrao, lerLaudoPadrao, linhasDaPagina, type Pedaco } from "./leitor_padrao.ts";

export async function lerPdfPadrao(bytes: Uint8Array): Promise<LeituraPadrao> {
  try {
    const { getDocumentProxy } = await import("npm:unpdf@0.12.1");
    // cópia: o pdf.js toma posse do buffer e o PDF original ainda pode ser usado por quem chamou
    const doc = await getDocumentProxy(bytes.slice());
    const paginas: string[][] = [];
    for (let i = 1; i <= doc.numPages; i++) {
      const conteudo = await (await doc.getPage(i)).getTextContent();
      const pedacos: Pedaco[] = [];
      for (const p of conteudo.items) {
        if ("str" in p) pedacos.push({ str: p.str, x: p.transform[4], y: p.transform[5], w: p.width });
      }
      paginas.push(linhasDaPagina(pedacos));
    }
    return lerLaudoPadrao(paginas);
  } catch (e) {
    console.error("leitor padrão:", e instanceof Error ? e.message : e);
    return { ok: false, reconhecido: false, motivo: "Não deu para abrir o texto do PDF." };
  }
}
