// Edge Function "nova-anexos-limpeza": apaga os anexos da NOVA com mais de 30 dias (Tiago, 19/12/2026).
// Chamada só pela rotina agendada, com a chave de serviço. Apaga o arquivo no Storage e depois a linha em rv_nova_anexos.
// Escrita e NÃO publicada: aguarda "pode publicar" do Tiago.
const URL_BANCO = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICO = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const cab = { apikey: SERVICO, Authorization: `Bearer ${SERVICO}`, "Content-Type": "application/json" };

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Use POST.", { status: 405 });
  if (!SERVICO || (req.headers.get("Authorization") ?? "") !== `Bearer ${SERVICO}`) return new Response("Não autorizado.", { status: 401 });
  const r = await fetch(`${URL_BANCO}/rest/v1/rv_nova_anexos_vencidos?select=id,caminho&limit=500`, { headers: cab });
  if (!r.ok) return new Response(JSON.stringify({ erro: "Não consegui listar os vencidos." }), { status: 502 });
  const lista = (await r.json()) as { id: string; caminho: string }[];
  if (!lista.length) return new Response(JSON.stringify({ apagados: 0 }), { headers: { "Content-Type": "application/json" } });
  // apaga os arquivos (a API devolve os que realmente saíram) e só então as linhas
  const d = await fetch(`${URL_BANCO}/storage/v1/object/nova-anexos`, { method: "DELETE", headers: cab, body: JSON.stringify({ prefixes: lista.map((x) => x.caminho) }) });
  if (!d.ok) return new Response(JSON.stringify({ erro: "Não consegui apagar os arquivos." }), { status: 502 });
  const l = await fetch(`${URL_BANCO}/rest/v1/rpc/rv_nova_anexos_limpar`, { method: "POST", headers: cab, body: JSON.stringify({ p_ids: lista.map((x) => x.id) }) });
  return new Response(JSON.stringify({ apagados: l.ok ? await l.json() : 0 }), { headers: { "Content-Type": "application/json" } });
});
