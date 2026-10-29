// geocodificar — preenche as coordenadas que faltam para o mapa da Operação mostrar todas as paradas.
//   portal_agenda.geo_lat/geo_lng (de 7 dias atrás em diante, geo_tentado = false; hoje e futuros primeiro)
//   rv_imoveis.lat/lng (lat nula)
// Doc: painel/OPERACAO.md › "6. Coordenadas automáticas". SQL: backend/supabase/sql/geocodificar.sql.
//
// Publicar com verificação de JWT DESLIGADA (a autenticação é feita aqui dentro):
//   supabase functions deploy geocodificar --project-ref xzpgufkdhtsyfiljvosi --no-verify-jwt
//
// Quem pode chamar (POST, JSON):
//   - gestor logado no painel: Authorization: Bearer <JWT> (app_eh_gestor) → roda um lote curto (~50 s) e responde;
//   - pg_cron (job 'renova-geocodificar', a cada 10 min, via rv_geo_disparar): header x-geo-segredo, conferido pelo
//     SHA-256 em privado.rv_segredos_servico (nome 'geo') — mesmo padrão do laudo (painel-laudo-dados).
// Corpo: {} ou {origem:"cron"}. Resposta: {ok, ocupado?, agenda:{achados, corrigidos, do_imovel, falhas},
//   imoveis:{achados, falhas}, consultas, cache, restam:{agenda, imoveis}}.
//
// Ordem para cada agendamento: 1) correção aprovada (portal_geo_fix, mesma chave da função `campo`);
// 2) coordenada do imóvel ligado (rv_imoveis); 3) cache (rv_geo_cache); 4) Nominatim (OpenStreetMap), o mesmo
// provedor e o mesmo jeito de montar o endereço da função `campo` — 1 consulta por segundo, User-Agent próprio.
// O Nominatim responde 403 aos IPs das Edge Functions do Supabase (visto em 26/10/2026; do banco, via pg_net, responde
// 200): quando recusa, a execução segue com o Photon (photon.komoot.io, mesmos dados OpenStreetMap, sem chave), também
// a 1 consulta/s. O provedor de cada resposta fica em rv_geo_cache.provedor.
// Resultado só vale se cair na cidade da agenda (quando ela é conhecida). Achou → grava geo_lat/geo_lng e
// geo_tentado=true (e propaga para rv_imoveis ligado sem lat). Não achou → geo_tentado=true (a `campo` também para).
// Uma execução por vez (trava em rv_geo_estado), para nunca passar de 1 consulta/s.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_SB = Deno.env.get("SUPABASE_URL") ?? "";
const ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const db = createClient(URL_SB, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "", { auth: { persistSession: false, autoRefreshToken: false } });

const UA = "RenovaVistoria-Painel/1.0 (geocodificacao da agenda; financeiro@renovavistoria.com.br)";
const ESPACO_MS = 1100; // regra do Nominatim: no máximo 1 consulta por segundo
const ORCAMENTO_MS = { gestor: 50_000, cron: 120_000 };
const NEGATIVO_DIAS = 30; // "não achou" no cache vale 30 dias

const H = {
  "Content-Type": "application/json; charset=utf-8",
  "Cache-Control": "no-store",
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-geo-segredo",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const res = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: H });

// ---------------------------------------------------------------- endereço (igual à função `campo`, + limpeza leve)
const enderecoCampo = (imovel: string) => String(imovel || "").replace(/^\s*\d{3,6}\s*-\s*/, "").replace(/^(ID|KSI|COD:?|RE|AP|GA)\s*[\w\d]+\s*-?\s*/i, "").replace(/^[\d-]{5,}\s*-?\s*/, "").replace(/^\d{3,6}(\/\d)?\s*-\s*/, "").replace(/\b(APTO?|APARTAMENTO|BLOCO|BL|CASA|TORRE|KIT)\b.*$/i, "").trim();
const chaveImovel = (s: string) => String(s || "").toUpperCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^A-Z0-9]/g, "");
const norm = (s: unknown) => String(s ?? "").toUpperCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^A-Z0-9 ]/g, " ").replace(/\s+/g, " ").trim();

function endereco(imovel: string) {
  return enderecoCampo(imovel)
    .replace(/\bN\s*[º°]\s*/gi, " ") // "Nº 50" → "50"
    .replace(/([A-ZÀ-Ú])-(\d)/gi, "$1 $2") // "PAPOULAS-825" → "PAPOULAS 825"
    .replace(/^(.*?\d+)\s+-\s+.*$/, "$1") // "RUA X 50 - RESIDENCIAL Y" → "RUA X 50"
    .replace(/[\s,-]+$/, "")
    .replace(/\s+/g, " ")
    .trim();
}

const UFS: Record<string, string> = { SP: "SAO PAULO", MG: "MINAS GERAIS", PR: "PARANA", RJ: "RIO DE JANEIRO" };

// deno-lint-ignore no-explicit-any
type Json = any;
type Ponto = { lat: number; lng: number };
type Achado = { achou: boolean; lat: number | null; lng: number | null; cidade: string | null; uf: string | null };

// ---------------------------------------------------------------- provedor + cache
let ultimaConsulta = 0;
const stats = { consultas: 0, cache: 0, aviso: "" }; // aviso: por que parou antes da hora (para o log/estado)

let nominatimRecusou = false;
const NADA: Achado = { achou: false, lat: null, lng: null, cidade: null, uf: null };
const motivo = (e: unknown) => String((e as Error)?.message || e).slice(0, 120);

/** Nominatim (o mesmo da função `campo`). "recusou" = HTTP 403/401 (bloqueio do IP): não adianta insistir nesta execução. */
async function nominatim(q: string): Promise<Achado | "recusou" | "sem_tempo"> {
  try {
    const r = await fetch(
      "https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&addressdetails=1&countrycodes=br&q=" + encodeURIComponent(q),
      { headers: { "User-Agent": UA, "Accept-Language": "pt-BR" }, signal: AbortSignal.timeout(7000) },
    );
    if (r.status === 403 || r.status === 401) {
      stats.aviso = `nominatim HTTP ${r.status} (usando photon)`;
      return "recusou";
    }
    if (!r.ok) { // 429/5xx: provedor pediu calma — para por agora, sem marcar falha
      stats.aviso = `nominatim HTTP ${r.status}`;
      return "sem_tempo";
    }
    const x = (await r.json())?.[0];
    // só serve ponto de rua/imóvel: centro de cidade/estado/CEP no mapa (e no check-in de 300 m da `campo`) engana
    if (!x || /^(country|state|region|county|municipality|city|town|postcode)$/.test(String(x.addresstype || ""))) return NADA;
    const ad = x.address || {};
    return {
      achou: true, lat: Number(x.lat), lng: Number(x.lon),
      cidade: ad.city || ad.town || ad.municipality || ad.village || ad.city_district || null, uf: ad.state || null,
    };
  } catch (e) {
    stats.aviso = `nominatim: ${motivo(e)}`; // rede/timeout: tenta de novo na próxima execução
    return "sem_tempo";
  }
}

/** Photon (komoot, mesmos dados do OpenStreetMap, sem chave). Usado quando o Nominatim recusa o IP da função. */
async function photon(q: string): Promise<Achado | "sem_tempo"> {
  try {
    const r = await fetch("https://photon.komoot.io/api/?limit=1&q=" + encodeURIComponent(q), {
      headers: { "User-Agent": UA }, signal: AbortSignal.timeout(7000),
    });
    if (!r.ok) {
      stats.aviso = `photon HTTP ${r.status}`;
      return "sem_tempo";
    }
    const f = (await r.json())?.features?.[0];
    const pr = f?.properties || {};
    const c = f?.geometry?.coordinates;
    if (!f || !Array.isArray(c) || String(pr.countrycode || "").toUpperCase() !== "BR" || /^(country|state|county|city|postcode)$/.test(String(pr.type || ""))) return NADA;
    return { achou: true, lat: Number(c[1]), lng: Number(c[0]), cidade: pr.city || pr.county || null, uf: pr.state || null };
  } catch (e) {
    stats.aviso = `photon: ${motivo(e)}`;
    return "sem_tempo";
  }
}

async function buscar(q: string, prazo: number): Promise<Achado | "sem_tempo"> {
  const consulta = "q=" + q.toLowerCase();
  const { data: c } = await db.from("rv_geo_cache").select("achou,lat,lng,cidade,uf,em").eq("consulta", consulta).maybeSingle();
  if (c && (c.achou || Date.now() - new Date(c.em).getTime() < NEGATIVO_DIAS * 864e5)) {
    stats.cache++;
    return c as Achado;
  }
  const espera = ultimaConsulta + ESPACO_MS - Date.now();
  if (Date.now() + Math.max(espera, 0) + 8000 > prazo) return "sem_tempo";
  if (espera > 0) await new Promise((ok) => setTimeout(ok, espera));
  ultimaConsulta = Date.now();
  stats.consultas++;
  let a: Achado | null = null, provedor = "nominatim";
  if (!nominatimRecusou) {
    const n = await nominatim(q);
    if (n === "recusou") nominatimRecusou = true; // ex.: 403 para os IPs das Edge Functions; vai de Photon
    else if (n === "sem_tempo") return n;
    else a = n;
  }
  if (!a) {
    if (nominatimRecusou) {
      const espera2 = ultimaConsulta + ESPACO_MS - Date.now();
      if (espera2 > 0) await new Promise((ok) => setTimeout(ok, espera2));
      ultimaConsulta = Date.now();
    }
    const f = await photon(q);
    if (f === "sem_tempo") return f;
    a = f;
    provedor = "photon";
  }
  await db.from("rv_geo_cache").upsert({ consulta, ...a, provedor, em: new Date().toISOString() }, { onConflict: "consulta" });
  return a;
}

/** Tenta as formas do endereço em ordem; o resultado precisa cair na cidade esperada (quando conhecida). */
async function localizar(tentativas: string[], cidade: string, uf: string, prazo: number): Promise<Ponto | null | "sem_tempo"> {
  const nc = norm(cidade), nuf = UFS[norm(uf) || "SP"] ?? norm(uf);
  for (const q of [...new Set(tentativas.filter(Boolean))]) {
    const a = await buscar(q, prazo);
    if (a === "sem_tempo") return a;
    if (!a.achou || a.lat == null || a.lng == null) continue;
    if (nc && a.cidade && !norm(a.cidade).includes(nc) && !nc.includes(norm(a.cidade))) continue;
    if (nuf && a.uf && norm(a.uf) !== nuf) continue;
    return { lat: a.lat, lng: a.lng };
  }
  return null;
}

const juntar = (...p: unknown[]) => p.map((x) => String(x ?? "").trim()).filter(Boolean).join(", ");

// ---------------------------------------------------------------- lote
async function processar(origem: "gestor" | "cron") {
  const prazo = Date.now() + ORCAMENTO_MS[origem];
  const out = { agenda: { achados: 0, corrigidos: 0, do_imovel: 0, falhas: 0 }, imoveis: { achados: 0, falhas: 0 }, parou_por_tempo: false };

  const [{ data: fila, error }, { data: fixes }] = await Promise.all([
    db.rpc("rv_geo_fila", { p_limite: origem === "cron" ? 120 : 60 }),
    db.from("portal_geo_fix").select("chave,lat,lng"),
  ]);
  if (error) throw error;
  const fix = new Map<string, Ponto>((fixes ?? []).map((f: Json) => [f.chave, { lat: f.lat, lng: f.lng }]));
  const imovelFeito = new Map<string, Ponto>();

  const gravarAgenda = (id: string, p: Ponto | null) =>
    db.from("portal_agenda").update(p ? { geo_lat: p.lat, geo_lng: p.lng, geo_tentado: true } : { geo_tentado: true }).eq("id", id).is("geo_lat", null);
  const gravarImovel = (id: string, p: Ponto) => db.from("rv_imoveis").update({ lat: p.lat, lng: p.lng }).eq("id", id).is("lat", null);

  for (const a of (fila?.agenda ?? []) as Json[]) {
    // 1) correção aprovada (check-in "endereço errado" aprovado pela equipe)
    const f = fix.get(chaveImovel(a.imovel));
    if (f) {
      await gravarAgenda(a.id, f);
      out.agenda.corrigidos++;
      continue;
    }
    // 2) imóvel ligado já tem coordenada
    const doImovel = a.im_lat != null ? { lat: a.im_lat, lng: a.im_lng } : a.imovel_id ? imovelFeito.get(a.imovel_id) : undefined;
    if (doImovel) {
      await gravarAgenda(a.id, doImovel);
      out.agenda.do_imovel++;
      continue;
    }
    // 3/4) cache ou provedor
    const cidade = a.im_cidade || a.cidade || (a.grupo && !/ E /.test(a.grupo) ? a.grupo : "");
    const uf = a.im_uf || "SP";
    const end = endereco(a.imovel);
    const tentativas: string[] = [];
    if (a.im_logradouro) tentativas.push(juntar(`${a.im_logradouro} ${a.im_numero ?? ""}`, a.im_bairro || a.bairro, cidade, uf, "Brasil"));
    if (end) {
      // mesmas 3 formas da função `campo`
      tentativas.push(juntar(end, a.bairro, cidade) + ", SP, Brasil", juntar(end, cidade) + ", SP, Brasil", juntar(end, a.bairro) + ", SP, Brasil");
    }
    const p = tentativas.length ? await localizar(tentativas, cidade, uf, prazo) : null;
    if (p === "sem_tempo") {
      out.parou_por_tempo = true;
      break;
    }
    await gravarAgenda(a.id, p);
    if (p) {
      out.agenda.achados++;
      if (a.imovel_id && a.im_lat == null) {
        await gravarImovel(a.imovel_id, p);
        imovelFeito.set(a.imovel_id, p);
      }
    } else out.agenda.falhas++;
  }

  if (!out.parou_por_tempo) {
    for (const i of (fila?.imoveis ?? []) as Json[]) {
      if (imovelFeito.has(i.id)) continue;
      const rua = `${i.logradouro} ${i.numero ?? ""}`.trim();
      const p = await localizar([juntar(rua, i.bairro, i.cidade, i.uf, "Brasil"), juntar(rua, i.cidade, i.uf, "Brasil")], i.cidade, i.uf, prazo);
      if (p === "sem_tempo") {
        out.parou_por_tempo = true;
        break;
      }
      if (p) {
        await gravarImovel(i.id, p);
        out.imoveis.achados++;
        // agendamentos ligados a este imóvel que ainda estão sem coordenada (inclusive os já tentados)
        await db.from("portal_agenda").update({ geo_lat: p.lat, geo_lng: p.lng, geo_tentado: true }).eq("imovel_id", i.id).is("geo_lat", null);
      } else out.imoveis.falhas++; // sem coluna de "tentado": o cache negativo evita perguntar de novo por 30 dias
    }
  }
  return out;
}

// ---------------------------------------------------------------- acesso
async function sha256hex(t: string) {
  const b = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t)));
  return Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
}

async function quemChamou(req: Request): Promise<"gestor" | "cron" | null> {
  const segredo = req.headers.get("x-geo-segredo");
  if (segredo) {
    const { data } = await db.rpc("rv_segredo_servico_confere", { p_nome: "geo", p_hash_sha256: await sha256hex(segredo) });
    return data === true ? "cron" : null;
  }
  const auth = req.headers.get("Authorization") || "";
  if (!auth.startsWith("Bearer ")) return null;
  const user = createClient(URL_SB, ANON, { global: { headers: { Authorization: auth } }, auth: { persistSession: false, autoRefreshToken: false } });
  const { data: u } = await user.auth.getUser(auth.slice(7));
  if (!u?.user) return null;
  const { data: g } = await user.rpc("app_eh_gestor");
  return g === true ? "gestor" : null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: H });
  if (req.method !== "POST") return res({ ok: false, erro: "Use POST." }, 405);
  const origem = await quemChamou(req);
  if (!origem) return res({ ok: false, erro: "Sem acesso." }, 403);

  const { data: livre, error: et } = await db.rpc("rv_geo_travar", { p_segundos: ORCAMENTO_MS[origem] / 1000 + 30 });
  if (et) return res({ ok: false, erro: "Não foi possível começar: " + et.message }, 500);
  if (!livre) {
    const { data: c } = await db.rpc("rv_geo_contar");
    return res({ ok: true, ocupado: true, restam: { agenda: c?.agenda ?? null, imoveis: c?.imoveis ?? null } });
  }
  let resultado: Json = null;
  try {
    const out = await processar(origem);
    const { data: c } = await db.rpc("rv_geo_contar");
    resultado = { ok: true, origem, ...out, consultas: stats.consultas, cache: stats.cache, aviso: stats.aviso || undefined, restam: { agenda: c?.agenda ?? 0, imoveis: c?.imoveis ?? 0 } };
    return res(resultado);
  } catch (e) {
    resultado = { ok: false, origem, erro: String((e as Error)?.message || e).slice(0, 300) };
    console.error("geocodificar", resultado.erro);
    return res(resultado, 500);
  } finally {
    stats.consultas = 0;
    stats.cache = 0;
    stats.aviso = "";
    await db.rpc("rv_geo_soltar", { p_resultado: resultado });
  }
});
