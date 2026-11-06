// Assinatura dos avisos (webhooks), igual nos dois sentidos:
//   cabeçalho X-<Quem>-Data        = data/hora ISO-8601 do envio (ex.: 2026-11-06T11:20:00Z)
//   cabeçalho X-<Quem>-Assinatura  = "sha256=" + HMAC-SHA256(segredo, "<data>.<corpo exato>") em hexadecimal
// Quem recebe confere a assinatura e recusa se a data estiver a mais de 5 minutos do relógio (evita reenvio
// malicioso de um aviso antigo).

const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");

/** Compara em tempo constante (não vaza o segredo pelo tempo de resposta). */
export function iguais(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let r = 0;
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
}

export async function assinar(segredo: string, data: string, corpo: string): Promise<string> {
  const chave = await crypto.subtle.importKey("raw", new TextEncoder().encode(segredo), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return "sha256=" + hex(await crypto.subtle.sign("HMAC", chave, new TextEncoder().encode(`${data}.${corpo}`)));
}

export async function assinaturaValida(corpo: string, data: string, recebida: string, segredo: string, agora = Date.now()): Promise<boolean> {
  const quando = Date.parse(data);
  if (!segredo || !recebida || !Number.isFinite(quando) || Math.abs(agora - quando) > 5 * 60_000) return false;
  const esperado = await assinar(segredo, data, corpo);
  const r = recebida.trim().toLowerCase();
  return iguais(esperado, r.startsWith("sha256=") ? r : "sha256=" + r);
}
