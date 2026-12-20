// Consultas de leitura da NOVA (20/12/2026): status de vistoria (por endereço, código, nome do locatário), vistorias do dia ou
// do período, agenda com horários livres, lista de vistorias por situação e o financeiro. Sempre com o token da PRÓPRIA
// pessoa: as regras do banco decidem o que ela vê. Quando o caminho principal não acha, tenta outro antes de dizer "não achei"
// (busca sem acento, pela agenda, pelos cancelados), e uma consulta que falhou é dita como falha, nunca como "não existe".
import { chamarRpc, consultar, consultarPorIds, falhasDe, type Quem } from "./nucleo.ts";
import { codigosDoTexto, combina, horaDe, hojeSP, livresDe, mesFalado, nomesParecidos, palavrasBusca, periodoFalado, semAcento, somarDias, tipoVistoria } from "./normalizar.ts";

// deno-lint-ignore no-explicit-any
type Obj = any;
const PORTAL_L = "https://portal.renovavistoria.com.br/painel/l/";
const dataBr = (d: unknown) => String(d ?? "").slice(0, 10).split("-").reverse().join("/");
const SITUACAO_APP: Record<string, string> = { emAndamento: "em andamento no app", finalizadaAguardandoEnvio: "finalizada no app", enviada: "finalizada no app" };
const REV: Record<string, string> = { em_revisao: "em revisão pela Renova (ainda não liberada)", liberada: "LIBERADA", em_contestacao: "liberada, com contestação em andamento", encerrada: "encerrada" };
const nomesPartes = (a: Obj) => (Array.isArray(a?.partes) ? a.partes.map((p: Obj) => String(p?.nome ?? "")).join(" ") : "") + " " + String(a?.obs ?? "").replace(/Pedido pela imobiliária \([^)]*\)/g, "");

async function minhasImobs(token: string): Promise<{ id: string; nome: string }[]> {
  return (await consultar(token, `portal_imobiliarias?select=id,nome&limit=400`)) as Obj[];
}

// ================================================================ status da vistoria
export async function buscarVistoria(token: string, q: Quem, texto: string): Promise<string> {
  const bruto = String(texto ?? "").trim().slice(0, 120);
  const cods = codigosDoTexto(bruto);
  const ps = palavrasBusca(bruto.replace(/\b[A-Z]{2,8}-\d{4}-\d{3,6}\b/gi, " "));
  if (!cods.length && !ps.length) return "Busca muito curta: peça o endereço (rua e número), o código da vistoria ou o nome do locatário.";
  const perfil = q.perfil ?? (q.equipe ? "equipe" : "outro");
  const casa = (v: Obj) => cods.length ? cods.includes(String(v.codigo_rv ?? "")) : combina(ps, `${v.endereco ?? ""} ${v.codigo_rv ?? ""} ${v.vistoriador ?? ""}`);
  // a palavra mais longa vai para o banco (busca sem acento); o resto é conferido aqui
  const chave = cods[0] ?? [...ps].sort((a, b) => b.length - a.length)[0];
  let vs: Obj[] = [];
  if (perfil === "equipe") {
    const r = await chamarRpc(token, "rv_vistorias", { busca: chave, filtro_tipo: null, filtro_situacao: null, limite: 300 });
    vs = (Array.isArray(r.dado) ? r.dado as Obj[] : []).filter(casa);
  } else if (perfil === "imobiliaria") {
    for (const im of (await minhasImobs(token)).slice(0, 5)) {
      const r = await chamarRpc(token, "rv_imob_vistorias", { p_imob_id: im.id, busca: chave, limite: 300 });
      vs.push(...(Array.isArray(r.dado) ? r.dado as Obj[] : []).filter(casa));
    }
  } else {
    // vistoriador: as próprias vistorias (as regras do banco filtram)
    const l = (await consultar(token, `app_vistorias?select=id,tipo,status,endereco,agenda_id,atualizado_em&order=atualizado_em.desc&limit=500`)) as Obj[];
    const ag = cods.length ? new Set(((await consultar(token, `portal_agenda?select=id&codigo_rv=in.(${cods.map((c) => `"${c}"`).join(",")})&limit=5`)) as Obj[]).map((a) => a.id)) : null;
    vs = l.filter((v) => ag ? ag.has(v.agenda_id) : combina(ps, String(v.endereco ?? ""))).map((v) => ({ ...v, data: v.atualizado_em }));
  }
  vs.sort((a, b) => String(b.data ?? b.atualizado_em ?? "").localeCompare(String(a.data ?? a.atualizado_em ?? "")));
  vs = vs.slice(0, 6);
  if (vs.length) return await linhasVistoria(token, q, perfil, vs);
  // nada entre as vistorias: procura na agenda (endereço, código, nome do locatário ou do locador, código do contrato)
  const ag = await agendaQueCombina(token, cods, ps);
  if (ag.length) {
    const ids = ag.map((a) => String(a.id));
    const st = perfil === "equipe" || perfil === "vistoriador" ? new Map(((await consultarPorIds(token, "app_vistorias", "id,agenda_id,status", "agenda_id", ids)).linhas as Obj[]).map((v) => [v.agenda_id, v])) : new Map<string, Obj>();
    const fr = new Set(((await consultarPorIds(token, "rv_visitas_frustradas", "agenda_id", "agenda_id", ids, "situacao=neq.anulada")).linhas as Obj[]).map((f) => f.agenda_id));
    const hoje = hojeSP();
    const comVistoria = ag.filter((a) => st.has(a.id));
    if (comVistoria.length && perfil === "equipe") {
      const r = await chamarRpc(token, "rv_vistorias", { busca: String(comVistoria[0].codigo_rv || palavrasBusca(String(comVistoria[0].imovel ?? ""))[0] || ""), filtro_tipo: null, filtro_situacao: null, limite: 50 });
      const achadas = (Array.isArray(r.dado) ? r.dado as Obj[] : []).filter((v) => comVistoria.some((a) => a.id === v.agenda_id));
      if (achadas.length) return "Achei pela agenda (nome ou dado do agendamento):\n" + await linhasVistoria(token, q, perfil, achadas.slice(0, 6));
    }
    return "Não há vistoria visível com essa busca, mas há agendamento(s):\n" + ag.slice(0, 6).map((a) => {
      const v = st.get(a.id);
      const sit = fr.has(a.id) ? "visita frustrada registrada (o vistoriador foi e não conseguiu vistoriar)"
        : v ? `vistoria ${SITUACAO_APP[v.status] ?? v.status}`
        : String(a.dia) > hoje ? "agendada, ainda não aconteceu"
        : String(a.dia) === hoje ? "agendada para hoje"
        : perfil === "imobiliaria" ? "a data já passou; a vistoria ainda não foi liberada (a imobiliária passa a ver a vistoria quando ela é liberada)"
        : "a data já passou e não há vistoria no app";
      return `- agenda_id ${a.id} | ${dataBr(a.dia)} ${horaDe(a.inicio)} | ${a.tipo} | ${a.imovel}${a.cidade ? ", " + a.cidade : ""} | ${a.empresa ?? ""} | vistoriador ${a.vist_nome ?? "a definir"}${a.codigo_rv ? " | código " + a.codigo_rv : ""} | ${sit}`;
    }).join("\n");
  }
  const falhou = falhasDe(token) > 0;
  return falhou ? "A consulta falhou em parte (o banco não respondeu a tempo). Não dá para afirmar que a vistoria não existe: tente de novo ou peça outro dado (código, endereço completo)."
    : "Nenhuma vistoria nem agendamento encontrado para este login com essa busca. Peça outro dado: o código (REVIST-...), a rua com o número ou o nome do locatário.";
}

/** Agendamentos visíveis que combinam com o código ou com as palavras (endereço, bairro, código do contrato, nomes das partes). */
async function agendaQueCombina(token: string, cods: string[], ps: string[]): Promise<Obj[]> {
  const sel = "id,dia,inicio,tipo,imovel,bairro,cidade,empresa,vist_nome,codigo_rv,codigo_cliente,obs,partes";
  if (cods.length) return (await consultar(token, `portal_agenda?select=${sel}&codigo_rv=in.(${cods.map((c) => `"${c}"`).join(",")})&limit=5`)) as Obj[];
  const de = somarDias(hojeSP(), -400);
  const l = (await consultar(token, `portal_agenda?select=${sel}&dia=gte.${de}&order=dia.desc&limit=3000`)) as Obj[];
  return l.filter((a) => combina(ps, `${a.imovel ?? ""} ${a.bairro ?? ""} ${a.cidade ?? ""} ${a.codigo_cliente ?? ""} ${a.codigo_rv ?? ""} ${nomesPartes(a)}`)).slice(0, 8);
}

async function linhasVistoria(token: string, q: Quem, perfil: string, vs: Obj[]): Promise<string> {
  const ids = vs.map((v) => String(v.id));
  // contestações abertas com prazo (a equipe e a imobiliária veem; o vistoriador não)
  const ct = perfil === "vistoriador" ? [] : (await consultarPorIds(token, "rv_contestacoes", "vistoria_id,responder_ate", "vistoria_id", ids, "situacao=eq.aberta", false)).linhas as Obj[];
  const links = new Map<string, { doc?: string; fotos?: string }>();
  for (const v of vs) {
    if (perfil === "vistoriador") break;
    if (!(v.situacao && v.situacao !== "em_revisao")) continue;
    const um = async (tipo: string) => { const r = await chamarRpc(token, "rv_link_da_vistoria", { p_vistoria: v.id, p_tipo: tipo }, 6000); const l = r.dado as Obj; return l?.token && (!l.expira_em || Date.parse(l.expira_em) > Date.now()) ? PORTAL_L + l.token : undefined; };
    const [doc, fotos] = await Promise.all([um("contestacao"), um("fotos")]);
    links.set(v.id, { doc, fotos });
  }
  return vs.map((v) => {
    const pend: string[] = [];
    const sit = v.situacao as string | null | undefined;
    if (v.status === "emAndamento") pend.push("o vistoriador ainda não finalizou no app");
    else if (perfil !== "vistoriador" && !sit) pend.push("finalizada no app, aguardando entrar na revisão");
    else if (sit === "em_revisao") pend.push("revisão da Renova não concluída");
    const abertas = ct.filter((c) => c.vistoria_id === v.id);
    if (abertas.length || Number(v.contestacoes_abertas) > 0) pend.push(`${Math.max(abertas.length, Number(v.contestacoes_abertas) || 0)} contestação(ões) aberta(s) aguardando resposta${abertas[0]?.responder_ate ? " até " + dataBr(abertas[0].responder_ate) : ""}`);
    const rev = perfil === "vistoriador" ? "revisão: não aparece para o vistoriador" : sit ? `revisão: ${REV[sit] ?? sit}${v.liberada_em ? " em " + dataBr(v.liberada_em) : ""}${v.liberada_pela_ia ? " (liberada pela revisão automática)" : ""}` : "revisão: ainda não começou";
    const l = links.get(v.id);
    return `- vistoria_id ${v.id} | ${v.endereco} | ${v.tipo} | ${SITUACAO_APP[v.status] ?? v.status} | data ${dataBr(v.data ?? v.atualizado_em)}` +
      (v.vistoriador ? ` | vistoriador ${v.vistoriador}` : "") + (v.imobiliaria && perfil === "equipe" ? ` | ${v.imobiliaria}` : "") + (v.codigo_rv ? ` | código ${v.codigo_rv}` : "") +
      ` | ${rev} | pendências: ${perfil === "vistoriador" && v.status !== "emAndamento" ? "do lado do vistoriador, nenhuma (finalizada)" : pend.length ? pend.join("; ") : "nenhuma"}` +
      (l?.doc ? ` | documento: ${l.doc}` : "") + (l?.fotos ? ` | fotos: ${l.fotos}` : "") +
      (perfil !== "vistoriador" && !l?.doc && sit && sit !== "em_revisao" ? " | sem link ativo (pode ter vencido: a equipe reabre)" : "") +
      (q.equipe ? ` | revisão: https://portal.renovavistoria.com.br/#painelv=${encodeURIComponent("/vistorias/" + v.id)}` : "");
  }).join("\n");
}

// ================================================================ vistorias do dia ou do período
function periodoDe(acao: { dia?: unknown; dados?: unknown; texto?: unknown }, padraoHoje = true): { de: string; ate: string } | null {
  const hoje = hojeSP();
  const d = String(acao.dia ?? "").trim(), f = String(acao.dados ?? "").trim();
  if (/^\d{4}-\d{2}-\d{2}$/.test(d)) return { de: d, ate: /^\d{4}-\d{2}-\d{2}$/.test(f) && f > d ? f : d };
  const p = periodoFalado(d) ?? (f && !f.startsWith("{") ? periodoFalado(f) : null);
  if (p) { const ate = /^\d{4}-\d{2}-\d{2}$/.test(f) && f > p.de ? f : p.ate; return { de: p.de, ate }; }
  return padraoHoje ? { de: hoje, ate: hoje } : null;
}

/** Filtro em texto livre: vistoriador, imobiliária, região/cidade ou tipo, conferido contra o que veio na lista. */
function filtrar(ag: Obj[], filtro: string): { lista: Obj[]; rotulo: string } {
  const f = String(filtro ?? "").trim();
  if (!f || /^(todos|todas|geral|tudo)$/i.test(f)) return { lista: ag, rotulo: "" };
  const tipo = tipoVistoria(f);
  if (tipo && semAcento(f).split(" ").length <= 2) return { lista: ag.filter((a) => a.tipo === tipo), rotulo: `tipo ${tipo}` };
  const grupos = [...new Set(ag.map((a) => String(a.grupo ?? "")).filter(Boolean))];
  const g = nomesParecidos(f, grupos, (x) => x);
  if (g.unico) return { lista: ag.filter((a) => a.grupo === g.unico), rotulo: `região ${g.unico}` };
  const cidades = [...new Set(ag.map((a) => String(a.cidade ?? "")).filter(Boolean))];
  const c = nomesParecidos(f, cidades, (x) => x);
  if (c.unico) return { lista: ag.filter((a) => a.cidade === c.unico), rotulo: `cidade ${c.unico}` };
  const vist = [...new Set(ag.map((a) => String(a.vist_nome ?? "")).filter(Boolean))];
  const v = nomesParecidos(f, vist, (x) => x);
  if (v.unico) return { lista: ag.filter((a) => a.vist_nome === v.unico), rotulo: `vistoriador ${v.unico}` };
  const ims = [...new Set(ag.map((a) => String(a.empresa ?? "")).filter(Boolean))];
  const i = nomesParecidos(f, ims, (x) => x);
  if (i.unico) return { lista: ag.filter((a) => a.empresa === i.unico), rotulo: `imobiliária ${i.unico}` };
  const amb = [...v.candidatos, ...i.candidatos, ...g.candidatos].slice(0, 6);
  return { lista: [], rotulo: amb.length ? `"${f}" combina com mais de um: ${amb.join("; ")}. Pergunte qual.` : `"${f}" não combina com nenhum vistoriador, imobiliária, região ou tipo desse período.` };
}

export async function vistoriasDoDia(token: string, q: Quem, acao: { dia?: unknown; dados?: unknown; texto?: unknown }): Promise<string> {
  const hoje = hojeSP();
  const p = periodoDe(acao)!;
  let { de, ate } = p;
  if ((Date.parse(ate) - Date.parse(de)) / 86400000 > 31) ate = somarDias(de, 31);
  const perfil = q.perfil ?? (q.equipe ? "equipe" : "outro");
  const todos = (await consultar(token, `portal_agenda?select=id,dia,inicio,tipo,vist_nome,empresa,grupo,cidade&dia=gte.${de}&dia=lte.${ate}&order=dia.asc&limit=3000`)) as Obj[];
  const filtro = filtrar(todos, String(acao.texto ?? ""));
  const ag = filtro.lista;
  const quando = de === ate ? `${de}${de === hoje ? " (hoje)" : ""}` : `De ${de} a ${ate}`;
  if (!todos.length) return falhasDe(token) ? `A consulta da agenda de ${quando} falhou (o banco não respondeu). Tente de novo.` : `Nenhum agendamento visível para este login em ${quando}.`;
  if (!ag.length) return `${quando}: ${filtro.rotulo}`;
  const ids = ag.map((x) => String(x.id));
  const rFr = await consultarPorIds(token, "rv_visitas_frustradas", "agenda_id", "agenda_id", ids, "situacao=neq.anulada");
  let st = new Map<string, string>(), falhou = rFr.falhou;
  if (perfil === "imobiliaria") {
    // a imobiliária só vê a vistoria depois de liberada: o que ela sabe é "liberada" ou "ainda não liberada"
    for (const im of (await minhasImobs(token)).slice(0, 5)) {
      const r = await chamarRpc(token, "rv_imob_vistorias", { p_imob_id: im.id, busca: null, limite: 2000 });
      for (const v of Array.isArray(r.dado) ? r.dado as Obj[] : []) if (v.agenda_id) st.set(String(v.agenda_id), "liberada");
    }
  } else {
    const rVs = await consultarPorIds(token, "app_vistorias", "agenda_id,status", "agenda_id", ids);
    st = new Map((rVs.linhas as Obj[]).map((v) => [String(v.agenda_id), String(v.status)]));
    falhou ||= rVs.falhou;
  }
  const fr = new Set((rFr.linhas as Obj[]).map((f) => f.agenda_id));
  const sit = (x: Obj) => fr.has(x.id) ? "frustrada" : !st.has(x.id) ? "nao_iniciada" : st.get(x.id) === "emAndamento" ? "andamento" : "feita";
  const n = (l: Obj[], s: string) => l.filter((x) => sit(x) === s).length;
  const cont = (l: Obj[]) => perfil === "imobiliaria"
    ? `${l.length} agendadas; já liberadas ${n(l, "feita")}; visitas frustradas ${n(l, "frustrada")}; ainda não liberadas ${n(l, "nao_iniciada")}`
    : `${l.length} agendadas; feitas ${n(l, "feita")}; em andamento ${n(l, "andamento")}; não começaram ${n(l, "nao_iniciada")}; frustradas ${n(l, "frustrada")}`;
  const por = (campo: string) => { const m: Record<string, { t: number; f: number }> = {}; for (const x of ag) { const k = x[campo] || "sem informação"; m[k] = m[k] ?? { t: 0, f: 0 }; m[k].t++; if (sit(x) === "feita") m[k].f++; } return Object.entries(m).sort((a, b) => b[1].f - a[1].f || b[1].t - a[1].t).slice(0, 20).map(([k, x]) => `${k} ${x.f} ${perfil === "imobiliaria" ? "liberadas" : "feitas"} de ${x.t}`).join("; "); };
  let txt = `${quando}${filtro.rotulo ? " | Filtro: " + filtro.rotulo : ""}: ${cont(ag)}.` + (perfil === "imobiliaria" ? ' "Liberada" = vistoria pronta e entregue.' : ' "Feita" = finalizada pelo vistoriador no app.');
  if (de !== ate) txt += "\nPor dia: " + [...new Set(ag.map((x) => x.dia))].map((d) => { const l = ag.filter((x) => x.dia === d); return `${d}: ${n(l, "feita")} de ${l.length}`; }).join("; ") + ".";
  txt += `\nPor tipo: ${por("tipo")}.`;
  if (perfil !== "vistoriador") txt += `\nPor vistoriador: ${por("vist_nome")}.\nPor região: ${por("grupo")}.\nPor cidade: ${por("cidade")}.`;
  if (perfil === "equipe" && !filtro.rotulo) txt += `\nPor imobiliária: ${por("empresa")}.`;
  if (perfil === "equipe" || perfil === "imobiliaria") {
    const ims = perfil === "equipe" ? [null] : (await minhasImobs(token)).slice(0, 5).map((i) => i.id);
    let canc = 0;
    for (const im of ims) { const r = await chamarRpc(token, "rv_canceladas_periodo", { p_de: de, p_ate: ate, p_imob_id: im }, 8000); canc += Array.isArray(r.dado) ? (r.dado as Obj[]).length : 0; }
    if (canc) txt += `\nCanceladas no período (fora da conta acima): ${canc}.`;
  }
  if (falhou) txt += "\n(Atenção: parte da consulta não voltou a tempo; os números podem estar incompletos.)";
  return txt;
}

// ================================================================ agenda e horários livres
export async function agendaDoDia(token: string, q: Quem, acao: { dia?: unknown; dados?: unknown; texto?: unknown }): Promise<string> {
  const p = periodoDe(acao)!;
  let { de, ate } = p;
  if ((Date.parse(ate) - Date.parse(de)) / 86400000 > 13) ate = somarDias(de, 13);
  const todos = (await consultar(token, `portal_agenda?select=id,dia,inicio,tipo,imovel,bairro,cidade,empresa,vist_nome,grupo,acompanhada,codigo_rv&dia=gte.${de}&dia=lte.${ate}&order=dia.asc,inicio.asc&limit=1500`)) as Obj[];
  const quando = de === ate ? `${de}${de === hojeSP() ? " (hoje)" : ""}` : `De ${de} a ${ate}`;
  if (!todos.length) return falhasDe(token) ? `A consulta da agenda de ${quando} falhou. Tente de novo.` : `Nenhum agendamento visível para este login em ${quando}.`;
  const f = filtrar(todos, String(acao.texto ?? ""));
  if (!f.lista.length) return `${quando}: ${f.rotulo}`;
  const ag = f.lista;
  const ordem = (a: Obj) => `${a.dia} ${/T\d/.test(String(a.inicio)) ? String(a.inicio).slice(11, 16) : semAcento(String(a.inicio)) === "manha" ? "08:59" : semAcento(String(a.inicio)) === "tarde" ? "12:59" : "23:59"}`;
  ag.sort((a, b) => ordem(a).localeCompare(ordem(b)));
  let txt = `${quando}${f.rotulo ? " | Filtro: " + f.rotulo : ""}: ${ag.length} agendamento(s).`;
  const lin = (a: Obj) => `- ${de === ate ? "" : dataBr(a.dia) + " "}${horaDe(a.inicio)} | ${a.tipo} | ${a.imovel}${a.cidade ? ", " + a.cidade : ""} | ${a.empresa ?? ""} | vistoriador ${a.vist_nome ?? "a definir"}${a.codigo_rv ? " | " + a.codigo_rv : ""} | agenda_id ${a.id}`;
  txt += "\n" + ag.slice(0, 60).map(lin).join("\n") + (ag.length > 60 ? `\n(mais ${ag.length - 60} não listados: peça por vistoriador, região ou dia)` : "");
  const semVist = ag.filter((a) => !a.vist_nome).length;
  if (semVist && (q.perfil ?? (q.equipe ? "equipe" : "")) === "equipe") txt += `\nSem vistoriador definido: ${semVist}.`;
  if (de === ate && q.equipe) {
    // horários livres por vistoriador (vistoria acompanhada ocupa uma janela de 1h30 em volta); a lotação final é conferida pelo sistema ao confirmar
    const porV: Record<string, string[]> = {};
    for (const a of todos) if (a.vist_nome && /T\d{2}:\d{2}/.test(String(a.inicio))) (porV[a.vist_nome] = porV[a.vist_nome] ?? []).push(String(a.inicio).slice(11, 16));
    const per: Record<string, { m: number; t: number }> = {};
    for (const a of todos) { const k = a.grupo ?? "sem região"; per[k] = per[k] ?? { m: 0, t: 0 }; if (semAcento(String(a.inicio)) === "manha") per[k].m++; if (semAcento(String(a.inicio)) === "tarde") per[k].t++; }
    const nomes = Object.keys(porV).filter((n) => !f.rotulo.startsWith("vistoriador") || f.rotulo === `vistoriador ${n}`);
    if (nomes.length) txt += "\nHorários livres para vistoria acompanhada (por vistoriador que já tem agenda no dia; quem não aparece está com o dia livre): " + nomes.map((n) => `${n}: ${livresDe(porV[n])}`).join(" | ") + ".";
    txt += "\nNão acompanhadas por período, por região: " + Object.entries(per).map(([g, x]) => `${g} manhã ${x.m}, tarde ${x.t}`).join("; ") + ". O sistema confere a lotação da região ao confirmar.";
  }
  return txt;
}

// ================================================================ lista de vistorias por situação, período, imobiliária, vistoriador
const SIT: Record<string, string> = { em_revisao: "em_revisao", revisao: "em_revisao", liberada: "liberada", liberadas: "liberada", contestacao: "em_contestacao", em_contestacao: "em_contestacao", encerrada: "encerrada", em_andamento: "em_andamento", andamento: "em_andamento" };
export async function listarVistorias(token: string, q: Quem, acao: { texto?: unknown; dados?: unknown; dia?: unknown }): Promise<string> {
  let d: Obj = {};
  try { d = typeof acao.dados === "string" && acao.dados.trim().startsWith("{") ? JSON.parse(acao.dados) : {}; } catch { d = {}; }
  const sitTxt = semAcento(String(d.situacao ?? acao.texto ?? ""));
  const sitK = Object.keys(SIT).find((k) => sitTxt.includes(k.replace("_", " ")) || sitTxt.includes(k));
  const situacao = /nao liberad|pendente|parad/.test(sitTxt) ? "nao_liberada" : sitK ? SIT[sitK] : "";
  const per = d.de || d.periodo || acao.dia ? periodoDe({ dia: d.periodo ?? d.de ?? acao.dia, dados: d.ate }, false) : null;
  const tipo = d.tipo ? tipoVistoria(d.tipo) : null;
  const perfil = q.perfil ?? (q.equipe ? "equipe" : "outro");
  let vs: Obj[] = [];
  if (perfil === "equipe") {
    const r = await chamarRpc(token, "rv_vistorias", { busca: null, filtro_tipo: tipo ? tipo.toLowerCase() : null, filtro_situacao: ["em_revisao", "liberada", "em_contestacao", "encerrada", "em_andamento"].includes(situacao) ? situacao : null, limite: 2000 });
    if (!r.ok) return `A lista de vistorias não veio: ${r.msg}`;
    vs = Array.isArray(r.dado) ? r.dado as Obj[] : [];
  } else if (perfil === "imobiliaria") {
    for (const im of (await minhasImobs(token)).slice(0, 5)) { const r = await chamarRpc(token, "rv_imob_vistorias", { p_imob_id: im.id, busca: null, limite: 2000 }); vs.push(...(Array.isArray(r.dado) ? r.dado as Obj[] : [])); }
  } else {
    vs = ((await consultar(token, `app_vistorias?select=id,tipo,status,endereco,atualizado_em&order=atualizado_em.desc&limit=500`)) as Obj[]).map((v) => ({ ...v, data: v.atualizado_em }));
  }
  if (situacao === "nao_liberada") vs = vs.filter((v) => !v.situacao || v.situacao === "em_revisao");
  else if (perfil !== "equipe" && situacao === "em_andamento") vs = vs.filter((v) => v.status === "emAndamento" || (perfil === "imobiliaria" && !v.situacao));
  else if (perfil === "imobiliaria" && situacao) vs = vs.filter((v) => v.situacao === situacao);
  if (tipo && perfil !== "equipe") vs = vs.filter((v) => String(v.tipo).toUpperCase() === tipo);
  if (per) vs = vs.filter((v) => { const x = String((situacao === "liberada" ? v.liberada_em : null) ?? v.data ?? "").slice(0, 10); return x >= per.de && x <= per.ate; });
  const rot: string[] = [];
  if (d.imobiliaria && perfil === "equipe") { const r = nomesParecidos(String(d.imobiliaria), [...new Set(vs.map((v) => String(v.imobiliaria ?? "")).filter(Boolean))], (x) => x); if (!r.unico) return r.candidatos.length ? `Mais de uma imobiliária combina: ${r.candidatos.slice(0, 6).join("; ")}. Pergunte qual.` : "Nenhuma vistoria dessa imobiliária nessa lista."; vs = vs.filter((v) => v.imobiliaria === r.unico); rot.push(`imobiliária ${r.unico}`); }
  if (d.vistoriador && perfil !== "vistoriador") { const r = nomesParecidos(String(d.vistoriador), [...new Set(vs.map((v) => String(v.vistoriador ?? "")).filter(Boolean))], (x) => x); if (!r.unico) return r.candidatos.length ? `Mais de um vistoriador combina: ${r.candidatos.slice(0, 6).join("; ")}. Pergunte qual.` : "Nenhuma vistoria desse vistoriador nessa lista."; vs = vs.filter((v) => v.vistoriador === r.unico); rot.push(`vistoriador ${r.unico}`); if (r.unico) rot.push(`Filtro: vistoriador ${r.unico}`); }
  const ROT: Record<string, string> = { em_revisao: "em revisão (não liberadas)", liberada: "liberadas", em_contestacao: "com contestação em andamento", encerrada: "encerradas", em_andamento: "ainda sem revisão (no app ou aguardando entrar na revisão)", nao_liberada: "ainda não liberadas" };
  const cab = `${vs.length} vistoria(s)${situacao ? " " + ROT[situacao] : ""}${tipo ? " do tipo " + tipo : ""}${per ? ` de ${dataBr(per.de)} a ${dataBr(per.ate)}` : ""}${rot.length ? " (" + rot.filter((x) => !x.startsWith("Filtro")).join(", ") + ")" : ""}.` + (perfil === "imobiliaria" ? " A imobiliária vê as vistorias depois de liberadas." : "");
  if (!vs.length) return cab;
  const conta = (k: string) => { const m: Record<string, number> = {}; for (const v of vs) m[v[k] ?? "sem informação"] = (m[v[k] ?? "sem informação"] ?? 0) + 1; return Object.entries(m).sort((a, b) => b[1] - a[1]).slice(0, 10).map(([x, n]) => `${x} ${n}`).join("; "); };
  const velhas = situacao === "em_revisao" || situacao === "nao_liberada" ? [...vs].sort((a, b) => String(a.data).localeCompare(String(b.data))) : vs;
  return cab + (perfil === "equipe" ? `\nPor imobiliária: ${conta("imobiliaria")}.\nPor vistoriador: ${conta("vistoriador")}.` : "") + `\nPor tipo: ${conta("tipo")}.` +
    `\n${velhas === vs ? "Mais recentes" : "Mais antigas primeiro"}:\n` + velhas.slice(0, 15).map((v) => `- vistoria_id ${v.id} | ${v.endereco} | ${v.tipo} | data ${dataBr(v.data)} | ${v.situacao ? REV[v.situacao] ?? v.situacao : SITUACAO_APP[v.status] ?? v.status}${v.vistoriador ? " | " + v.vistoriador : ""}${perfil === "equipe" && v.imobiliaria ? " | " + v.imobiliaria : ""}${v.codigo_rv ? " | " + v.codigo_rv : ""}${Number(v.contestacoes_abertas) > 0 ? " | contestação aberta" : ""}`).join("\n") + (rot.find((x) => x.startsWith("Filtro")) ? `\n${rot.find((x) => x.startsWith("Filtro"))}` : "");
}

// ================================================================ financeiro (fechamentos)
export async function financeiroTexto(token: string, pedidoTxt: string, imobTxt = ""): Promise<string> {
  const hoje = hojeSP(), hojeM = hoje.slice(0, 7);
  const pedido = mesFalado(pedidoTxt) ?? "";
  const ant = (() => { const [a, m] = hojeM.split("-").map(Number); return m === 1 ? `${a - 1}-12` : `${a}-${String(m - 1).padStart(2, "0")}`; })();
  const meses = pedido ? [pedido] : [hojeM, ant];
  const ls = (await consultar(token, `portal_lotes?select=mes,imob_id,total,aprovado,recebido,recebido_em,liberado,vencimento&mes=in.(${meses.join(",")})&limit=500`)) as Obj[];
  if (!ls.length) return falhasDe(token) ? "A consulta do financeiro falhou agora. Tente de novo." : `Nenhum fechamento visível para este login em ${meses.join(" e ")} (ou o login não tem acesso ao financeiro).`;
  const ims = await minhasImobs(token);
  const nome = (id: string) => ims.find((i) => i.id === id)?.nome ?? id;
  let filtro: string | null = null;
  if (String(imobTxt ?? "").trim()) {
    const r = nomesParecidos(imobTxt, ims, (i) => i.nome);
    if (!r.unico) return r.candidatos.length ? `Mais de uma imobiliária combina: ${r.candidatos.slice(0, 6).map((i) => i.nome).join("; ")}. Pergunte qual.` : `Não achei a imobiliária "${String(imobTxt).slice(0, 40)}" entre as que este login vê.`;
    filtro = r.unico.id;
  }
  const brl = (n: number) => n.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
  return meses.map((m) => {
    const l = ls.filter((x) => x.mes === m && (!filtro || x.imob_id === filtro));
    if (!l.length) return `${m}: sem fechamento${filtro ? " desta imobiliária" : ""}.`;
    const rec = l.filter((x) => x.recebido), falta = l.filter((x) => x.aprovado && !x.recebido), aguard = l.filter((x) => x.liberado && !x.aprovado && !x.recebido), conf = l.filter((x) => !x.liberado && !x.aprovado && !x.recebido);
    const soma = (a: Obj[]) => a.reduce((t, x) => t + (Number(x.total) || 0), 0);
    const vencidos = falta.filter((x) => x.vencimento && String(x.vencimento) < hoje);
    return `${m}${filtro ? " (" + nome(filtro) + ")" : ""}: ${l.length} fechamento(s), total ${brl(soma(l))}. Recebidos: ${rec.length} (${brl(soma(rec))})` + (filtro && rec.length ? ` em ${rec.map((x) => dataBr(x.recebido_em)).join(", ")}` : "") +
      `. Aprovados e ainda não pagos: ${falta.length} (${brl(soma(falta))})` + (vencidos.length ? `, dos quais ${vencidos.length} com vencimento passado (${brl(soma(vencidos))})` : "") +
      (falta.length ? ` — ${falta.map((x) => `${nome(x.imob_id)} ${brl(Number(x.total) || 0)}${x.vencimento ? " venc. " + dataBr(x.vencimento) : ""}`).slice(0, 25).join("; ")}` : "") +
      `. Com a imobiliária, aguardando aprovação: ${aguard.length}${aguard.length ? " (" + aguard.slice(0, 15).map((x) => nome(x.imob_id)).join("; ") + ")" : ""}. Ainda a conferir pela Renova: ${conf.length}.`;
  }).join("\n");
}

