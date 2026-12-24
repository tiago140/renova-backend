// Lê o PDF do laudo no layout padrão da Renova sem IA (ver leitor_padrao.ts). Nunca lança: deu erro, devolve {ok: false}
// e quem chamou decide o que fazer. Junto vai o texto corrido do PDF (para conferir o endereço do laudo de terceiros).
import { type LeituraPadrao, lerLaudoPadrao, linhasDaPagina, type Pedaco } from "./leitor_padrao.ts";

export async function lerPdfPadrao(bytes: Uint8Array): Promise<LeituraPadrao & { texto: string }> {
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
    return { ...lerLaudoPadrao(paginas), texto: paginas.flat().join("\n") };
  } catch (e) {
    console.error("leitor padrão:", e instanceof Error ? e.message : e);
    return { ok: false, reconhecido: false, motivo: "Não deu para abrir o texto do PDF.", texto: "" };
  }
}

/** Montar PDF de terceiros com IA? Ajuste laudo_terceiros_ia (rv_ajustes), desligado por padrão e na falha. */
export async function montaTerceirosComIa(): Promise<boolean> {
  try {
    const chave = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const r = await fetch(`${Deno.env.get("SUPABASE_URL")}/rest/v1/rv_ajustes?chave=eq.laudo_terceiros_ia&select=valor`, {
      headers: { apikey: chave, Authorization: `Bearer ${chave}` }, signal: AbortSignal.timeout(4000),
    });
    return r.ok && (await r.json())?.[0]?.valor === true;
  } catch {
    return false;
  }
}
