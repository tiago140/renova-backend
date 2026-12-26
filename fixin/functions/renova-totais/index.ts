// App Fixin · função "renova-totais": devolve só quantidades das obras para a tela "Renova ao vivo" do portal Renova.
// Autenticação: a mesma da renova-garantia (cabeçalho x-renova-token igual ao token de renova_integracao). Só leitura.
import { createClient } from "npm:@supabase/supabase-js@2";

const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: false, motivo: "use POST" }, 405);
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: integ } = await db.from("renova_integracao").select("token").eq("id", 1).maybeSingle();
  if (!integ?.token || req.headers.get("x-renova-token") !== integ.token) return json({ ok: false, motivo: "não autorizado" }, 401);
  const { data, error } = await db.rpc("renova_totais_ao_vivo");
  if (error) { console.error("renova-totais", error.message); return json({ ok: false, motivo: "não foi possível ler os totais" }, 500); }
  return json({ ok: true, totais: data });
});
