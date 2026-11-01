// "Lens" do app: identifica um item pela foto (nome, ficha, marca, modelo). Pedido: { fotos: [base64 JPEG], ambiente?, itemPai? }.
// Resposta: { nome, familia, marca, modelo, onde, confianca, observacao, marcaNoDicionario }. Só para quem entrou no app.
// Função própria (não mexe na descrever-item). Publicar junto com a pasta _compartilhado (verificação de JWT LIGADA):
//   supabase functions deploy identificar-item --project-ref xzpgufkdhtsyfiljvosi

import { chaveIa, ehFalha } from "../_compartilhado/anthropic.ts";
import { executarIdentificar, validarIdentificar } from "../_compartilhado/identificar.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function responder(status: number, corpo: unknown): Response {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" } });
}
const erro = (status: number, mensagem: string) => responder(status, { erro: mensagem });

// deno-lint-ignore no-explicit-any
function dadosDoToken(req: Request): any {
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  const partes = token.split(".");
  if (partes.length !== 3) return null;
  try {
    const b64 = partes[1].replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4)));
  } catch {
    return null;
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return erro(405, "Use POST.");
  if (dadosDoToken(req)?.role !== "authenticated") return erro(401, "Entre com seu usuário no app para usar a Nova (Perfil → Entrar).");

  const chave = await chaveIa();
  if (!chave) return erro(500, "Servidor sem a chave da IA.");

  let corpo: unknown;
  try {
    corpo = await req.json();
  } catch {
    return erro(400, "Corpo da requisição não é um JSON válido.");
  }
  const pedido = validarIdentificar(corpo);
  if (typeof pedido === "string") return erro(400, pedido);
  const r = await executarIdentificar(chave, pedido);
  return ehFalha(r) ? erro(r.status, r.mensagem) : responder(200, r.corpo);
});
