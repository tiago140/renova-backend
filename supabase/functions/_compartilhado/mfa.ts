// Código no celular (MFA): quem marcou "exigir o código" (tabela rv_mfa_obrigatorio) só tem poderes de equipe
// quando a sessão foi confirmada com o código (aal2). Mesma regra do banco (rv_mfa_ok), aplicada nas funções que
// conferem a tabela gestores direto com a chave de serviço.

function aalDoToken(token: string): string {
  try {
    const parte = token.split(".")[1] || "";
    const b64 = parte.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((parte.length + 3) % 4);
    return String(JSON.parse(atob(b64))?.aal || "aal1");
  } catch {
    return "aal1";
  }
}

export function tokenDe(req: Request): string {
  return (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
}

// deno-lint-ignore no-explicit-any
export async function mfaOk(admin: any, token: string, email: string): Promise<boolean> {
  if (aalDoToken(token) === "aal2") return true;
  const e = (email || "").toLowerCase();
  if (!e) return true;
  const { data, error } = await admin.from("rv_mfa_obrigatorio").select("email").eq("email", e).maybeSingle();
  if (error) return true; // tabela indisponível: não derruba a equipe (o banco continua barrando via rv_mfa_ok)
  return !data;
}

export const MSG_MFA = "Confirme o código do celular (Ajustes → Segurança) para usar esta função.";
