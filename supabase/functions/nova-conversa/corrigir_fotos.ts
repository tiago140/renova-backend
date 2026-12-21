// "Corrigir vistoria por foto" pela conversa (Tiago, 20/12/2026: "o comando corrigir vistoria por foto e colar o endereço
// ou código, você precisa ensinar a NOVA a fazer isso, exatamente igual").
// É a MESMA "Correção completa pelas fotos" da tela de Correção (painel: telas/vistorias/DescreverLote.tsx):
//   - pedir: rpc rv_completar_pedir({p_vistorias: [id], p_refazer}) com o token da pessoa (o banco confere: só ADM master,
//     só entrada e constatação, só vistoria não liberada) — p_refazer = true quando a vistoria já rodou e terminou, como o
//     botão "Refazer tudo" da tela;
//   - acompanhar: rpc rv_completar_situacao({p_vistorias: [id]}) de 4 em 4 segundos, como a tela.
// Roda inteira no servidor (fila rv_completar_fila → painel-ia, ação completar_lote): a conversa não trava. Depois do
// Confirmar, a NOVA espera até POLITICAS.corrigirFotos.esperarSegundos pelo fim; se não terminou, diz que está rodando e a
// pessoa pergunta de novo ("como está a correção da REVIST-…") para receber o resultado (situacao_correcao_fotos).
// Molde: propor (nada gravado) → Confirmar → a chamada da tela com o token da pessoa → registro em rv_nova_acoes.
import { POLITICAS } from "./politicas.ts";
import { abrirRegistro, chamarFuncao, chamarRpc, consultar, ehUuid, fecharRegistro, gravarAcao, semAcento, vistoriasPorCodigo, vistoriasPorEndereco, type Proposta, type Quem } from "./nucleo.ts";
import { enderecoDaTela } from "./telas.ts";

// deno-lint-ignore no-explicit-any
type Obj = any;
const json = (s: unknown): Obj => { try { return typeof s === "string" ? JSON.parse(s) : s; } catch { return null; } };
export const ACAO_CORRIGIR_FOTOS = "corrigir_fotos";

/** Botões depois da correção: a revisão da vistoria e a fila de correção. */
export const abrirRevisaoFotos = (id: string) => [{ rotulo: "Abrir para a revisão", caminho: `/vistorias/${id}` }, { rotulo: "Abrir a fila de correção", caminho: "/correcao" }];

export interface Situacao { total: number; fila: number; fazendo: number; ok: number; igual: number; falhou: number; sem_foto: number }
const ZERO: Situacao = { total: 0, fila: 0, fazendo: 0, ok: 0, igual: 0, falhou: 0, sem_foto: 0 };

/** Situação da fila da correção completa desta vistoria (a mesma leitura da tela). null = a leitura falhou. */
export async function situacaoFila(token: string, id: string): Promise<Situacao | null> {
  const r = await chamarRpc(token, "rv_completar_situacao", { p_vistorias: [id] }, 8000);
  if (!r.ok) return null;
  const s = (Array.isArray(r.dado) ? r.dado : []).find((x: Obj) => x?.vistoria_id === id);
  if (!s) return { ...ZERO };
  const n = (k: keyof Situacao) => Number(s[k]) || 0;
  return { total: n("total"), fila: n("fila"), fazendo: n("fazendo"), ok: n("ok"), igual: n("igual"), falhou: n("falhou"), sem_foto: n("sem_foto") };
}

/** Itens que entram na fila: os mesmos que rv_completar_pedir põe (item com foto no servidor, sem vídeo, não oculta). */
export function itensComFoto(itens: Obj[], fotos: Obj[]): { itens: number; fotos: number } {
  const valida = (f: Obj) => String(f?.storage_path ?? "") !== "" && String(f?.midia ?? "") !== "video" && !["1", "true"].includes(String(f?.oculta ?? ""));
  const porItem = new Map<string, number>();
  for (const f of fotos) if (valida(f)) porItem.set(String(f.item_id ?? ""), (porItem.get(String(f.item_id ?? "")) ?? 0) + 1);
  let n = 0, nf = 0;
  for (const i of itens) { const k = porItem.get(String(i?.id ?? "")) ?? 0; if (i?.id && k) { n++; nf += k; } }
  return { itens: n, fotos: nf };
}

/** Tempo esperado pela média das correções completas já feitas (segundos por item, em politicas.ts), no mínimo 1 minuto. */
export function tempoEsperado(itens: number): string {
  const min = Math.max(1, Math.round((itens * POLITICAS.corrigirFotos.segundosPorItem) / 60));
  return min <= 1 ? "cerca de 1 minuto" : `cerca de ${min} minutos`;
}

/** Texto do andamento ou do resultado (o mesmo resumo da tela). */
export function textoSituacao(codigo: string, s: Situacao): string {
  const andando = s.fila + s.fazendo;
  const prontos = s.ok + s.igual + s.falhou + s.sem_foto;
  if (!s.total) return `A correção pelas fotos ainda não foi pedida para ${codigo}.`;
  if (andando) return `A correção pelas fotos de ${codigo} está rodando no servidor: ${prontos} de ${s.total} itens prontos (${s.fazendo} em andamento, ${s.fila} na fila).`;
  const partes = [`${s.ok} ${s.ok === 1 ? "item reescrito" : "itens reescritos"}`, `${s.igual} sem mudança`];
  if (s.falhou) partes.push(`${s.falhou} com falha`);
  if (s.sem_foto) partes.push(`${s.sem_foto} sem foto no servidor`);
  return `A correção pelas fotos de ${codigo} terminou: ${partes.join(", ")}. Cada texto reescrito entrou como "a conferir": o revisor aceita ou desfaz item por item na revisão.` +
    (s.falhou ? " Os itens com falha podem ser pedidos de novo (a fila tenta de novo só os que falharam)." : "");
}

interface Alvo { id: string; codigo: string; endereco: string; tipo: string; situacao: string; itens: Obj[]; fotos: Obj[] }

/** Acha a vistoria pelo id, pelo código (REVIST-2026-00489, "revist 489") ou pelo endereço, com o login da pessoa. */
async function acharVistoria(token: string, d: Obj, texto: string): Promise<{ alvo?: Alvo; texto?: string }> {
  let ids: string[] = [];
  if (ehUuid(d?.vistoria_id)) ids = [d.vistoria_id];
  else {
    const busca = String(d?.codigo ?? d?.endereco ?? texto ?? "").replace(/[*%(),"\\]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80);
    if (busca.length < 3) return { texto: "Falta a vistoria: peça o código (ex.: REVIST-2026-00489) ou o endereço (rua e número)." };
    const porCodigo = await vistoriasPorCodigo(token, busca);
    ids = porCodigo?.length ? porCodigo : (await vistoriasPorEndereco(token, busca, "id,tipo,endereco,status")).map((v) => String(v.id));
  }
  if (!ids.length) return { texto: "Não achei vistoria com esse código ou endereço. Peça o código como está no sistema (REVIST-AAAA-NNNNN) ou a rua e o número." };
  const vs = (await consultar(token, `app_vistorias?select=id,tipo,endereco,status,itens:snapshot->itens,fotos:snapshot->fotos&id=in.(${ids.slice(0, 8).join(",")})&limit=8`)) as Obj[];
  if (!vs.length) return { texto: "A vistoria não está visível para este login." };
  const rvs = (await consultar(token, `rv_revisoes?select=vistoria_id,situacao,codigo_rv&vistoria_id=in.(${vs.map((v) => v.id).join(",")})`)) as Obj[];
  const com: Alvo[] = vs.map((v) => { const r = rvs.find((x) => x.vistoria_id === v.id); return { id: String(v.id), codigo: String(r?.codigo_rv ?? String(v.id).slice(0, 8)), endereco: String(v.endereco ?? ""), tipo: String(v.tipo ?? ""), situacao: String(r?.situacao ?? ""), itens: Array.isArray(v.itens) ? v.itens : [], fotos: Array.isArray(v.fotos) ? v.fotos : [] }; });
  // pelo endereço podem vir várias (entrada e saída do mesmo imóvel): fica a única que a correção aceita; mais de uma, pergunta
  const aceitas = com.filter((v) => !/^(saida|revist)/.test(semAcento(v.tipo)) && !["liberada", "encerrada", "em_contestacao"].includes(v.situacao));
  const candidatas = com.length === 1 ? com : aceitas;
  if (candidatas.length === 1) return { alvo: candidatas[0] };
  if (!candidatas.length) return { alvo: com[0] };
  return { texto: `Mais de uma vistoria combina: ${candidatas.map((v) => `${v.codigo} (${v.tipo}, ${v.endereco})`).join("; ")}. Pergunte qual é (o código resolve).` };
}

/** propor_corrigir_fotos: mostra qual vistoria, quantos itens e fotos e o tempo esperado; nada é gravado. */
export async function proporCorrigirFotos(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "A correção da vistoria pelas fotos é da equipe Renova. Diga isso com gentileza; a imobiliária pode abrir a contestação ou falar com a Renova." };
  const d = json(acao.dados) ?? {};
  const a = await acharVistoria(token, d, String(acao.texto ?? ""));
  if (!a.alvo) return { texto: a.texto! };
  const v = a.alvo;
  const abrir = abrirRevisaoFotos(v.id);
  // as mesmas recusas do banco (rv_completar_pedir), ditas antes do Confirmar
  const master = await chamarRpc(token, "rv_eh_master", {}, 5000);
  if (master.ok && master.dado !== true) return { texto: "A correção completa pelas fotos é só para o ADM master (a mesma regra da tela de Correção, com a verificação em duas etapas em dia). Diga isso e ofereça abrir a revisão para corrigir item por item.", abrir };
  if (/^(saida|revist)/.test(semAcento(v.tipo))) return { texto: `${v.codigo} é ${v.tipo}: a correção completa pelas fotos vale para entrada e constatação (na saída o texto é o que mudou em relação à entrada). Ofereça abrir a revisão.`, abrir };
  if (["liberada", "encerrada", "em_contestacao"].includes(v.situacao)) return { texto: `${v.codigo} já foi liberada: a correção completa pelas fotos vale só para vistoria ainda em revisão (como na tela). Ofereça abrir a vistoria.`, abrir };
  const s = await situacaoFila(token, v.id);
  if (s && s.fila + s.fazendo > 0) return { texto: `${textoSituacao(v.codigo, s)} Não proponha de novo: diga o andamento e que a pessoa pode perguntar de novo daqui a pouco ou abrir a revisão.`, abrir };
  const c = itensComFoto(v.itens, v.fotos);
  if (!c.itens) return { texto: `${v.codigo} não tem item com foto no servidor: não há o que a correção pelas fotos fazer. Confira se as fotos terminaram de subir.`, abrir };
  const refazer = !!s && s.total > 0; // já rodou e terminou: "Refazer tudo", como a tela
  const resumo = `${refazer ? "Refazer a correção" : "Corrigir"} pelas fotos a vistoria ${v.codigo} (${v.tipo}, ${v.endereco}): ${c.itens} ${c.itens === 1 ? "item" : "itens"} com foto, ${c.fotos} fotos; ${tempoEsperado(c.itens)}.`;
  const linhas = [
    `Vistoria: ${v.codigo} · ${v.tipo} · ${v.endereco}`,
    `Itens que a NOVA vai reescrever: ${c.itens} (todos os itens com foto), olhando ${c.fotos} fotos`,
    `Tempo esperado: ${tempoEsperado(c.itens)}; roda no servidor`,
    "Cada texto entra como \"a conferir\": o revisor aceita ou desfaz item por item. Nada é liberado.",
    ...(refazer ? [`Já foi corrigida antes (${s!.ok} reescritos, ${s!.igual} sem mudança): refaz todos os itens, como o botão Refazer tudo da tela.`] : []),
  ];
  return {
    texto: `Proposta pronta: ${resumo} A NOVA olha as fotos de cada item, continua o que o vistoriador escreveu e escreve do zero o que ficou em branco; cada texto entra como "a conferir". Nada foi gravado. Peça a confirmação em uma frase; o botão aparece para a pessoa.`,
    confirmar: { acao: ACAO_CORRIGIR_FOTOS, args: { p_vistorias: [v.id], p_refazer: refazer }, vistoria_id: v.id, codigo: v.codigo, itens: c.itens, resumo, linhas, rotulo: refazer ? "Refazer a correção pelas fotos" : "Corrigir pelas fotos" },
    abrir,
  };
}

/** situacao_correcao_fotos: andamento ou resultado da correção pelas fotos de uma vistoria. */
export async function consultarCorrecaoFotos(token: string, q: Quem, acao: Obj): Promise<{ texto: string; abrir: { rotulo: string; caminho: string }[] }> {
  if (!q.equipe) return { texto: "O andamento da correção pelas fotos é da equipe Renova.", abrir: [] };
  const a = await acharVistoria(token, json(acao.dados) ?? {}, String(acao.texto ?? ""));
  if (!a.alvo) return { texto: a.texto!, abrir: [] };
  const s = await situacaoFila(token, a.alvo.id);
  if (!s) return { texto: "A consulta do andamento falhou agora (erro do sistema). Repita uma vez.", abrir: abrirRevisaoFotos(a.alvo.id) };
  return { texto: textoSituacao(a.alvo.codigo, s), abrir: abrirRevisaoFotos(a.alvo.id) };
}

const dormir = (ms: number) => new Promise((r) => setTimeout(r, ms));

/** Depois do Confirmar: a mesma chamada da tela (rv_completar_pedir) com o token da pessoa; acompanha como a tela. */
export async function executarCorrigirFotos(token: string, q: Quem, c: Obj): Promise<{ status: number; corpo: Record<string, unknown> }> {
  const a = c?.args ?? {};
  const id = Array.isArray(a.p_vistorias) && a.p_vistorias.length === 1 && ehUuid(a.p_vistorias[0]) ? String(a.p_vistorias[0]) : "";
  if (!id) return { status: 400, corpo: { erro: "Não consegui confirmar: dados incompletos." } };
  if (!q.equipe) return { status: 403, corpo: { erro: "Esta ação é só da equipe Renova." } };
  const codigo = String(c.codigo ?? id.slice(0, 8)).slice(0, 40);
  const botoes = abrirRevisaoFotos(id).map((o) => ({ rotulo: o.rotulo, url: enderecoDaTela(o.caminho, true) })).filter((o) => !!o.url);
  // E7: o registro nasce ANTES da chamada ("iniciada") e é fechado depois, para nenhuma correção ficar sem registro
  const base = { email: q.email, acao: ACAO_CORRIGIR_FOTOS, alvo: id, modo: c?.modo === "direto" ? "direto" : "confirmado" };
  const reg = await abrirRegistro(base);
  const r = await chamarRpc(token, "rv_completar_pedir", { p_vistorias: [id], p_refazer: a.p_refazer === true }, 20000);
  const fora = Array.isArray((r.dado as Obj)?.fora) ? (r.dado as Obj).fora as Obj[] : [];
  const naFila = Number((r.dado as Obj)?.na_fila) || 0;
  const registrar = async (resultado: string, extra: Record<string, unknown> = {}) => {
    const campos = { detalhe: { rpc: "rv_completar_pedir", refazer: a.p_refazer === true, na_fila: naFila, ...extra }, resultado: resultado.slice(0, 300) };
    if (reg && await fecharRegistro(reg, campos)) return;
    await gravarAcao({ ...base, ...campos });
  };
  if (!r.ok) { await registrar(r.msg); return { status: 200, corpo: { resposta: `Não consegui pedir a correção: ${r.msg}`, feito: false } }; }
  if (fora.length) {
    const m = fora.map((f) => `${f.codigo ?? codigo} (${f.motivo ?? "fora"})`).join("; ");
    await registrar(`fora: ${m}`);
    return { status: 200, corpo: { resposta: `A correção não foi pedida: ${m}.`, feito: false, abrir: botoes } };
  }
  // acompanha como a tela (de 4 em 4 segundos) até o limite; o trabalho continua no servidor de qualquer jeito.
  // Quando a correção é pedida DENTRO da conversa (ação direta), quem chama diz quanto tempo ainda há na mensagem.
  const teto = Math.max(0, POLITICAS.corrigirFotos.esperarSegundos) * 1000;
  const cabe = Number(c?.max_espera_ms);
  const ate = Date.now() + (Number.isFinite(cabe) && cabe >= 0 ? Math.min(teto, cabe) : teto);
  let s = await situacaoFila(token, id);
  while (s && s.fila + s.fazendo > 0 && Date.now() + 4000 < ate) { await dormir(4000); s = (await situacaoFila(token, id)) ?? s; }
  const terminou = !!s && s.total > 0 && s.fila + s.fazendo === 0;
  let geral = "";
  if (terminou && POLITICAS.corrigirFotos.refazerRevisaoGeral === "ao_terminar") {
    // parâmetro do Tiago (ainda sem decisão: null = como a tela, que não refaz a revisão geral)
    const g = await chamarFuncao(token, "painel-ia", { acao: "revisar_geral", vistoria_id: id }, 140000);
    geral = g.ok ? " A revisão geral foi refeita com os textos novos." : " Não consegui refazer a revisão geral agora; refaça pela tela.";
  }
  await registrar("ok", s ? { ok: s.ok, igual: s.igual, falhou: s.falhou, sem_foto: s.sem_foto, terminou } : { terminou: false });
  const resposta = terminou
    ? `${textoSituacao(codigo, s!)}${geral}`
    : `Pedido feito: ${naFila} ${naFila === 1 ? "item entrou" : "itens entraram"} na fila da NOVA para ${codigo}.${s ? ` ${textoSituacao(codigo, s)}` : ""} Continua no servidor mesmo se fechar a conversa; me pergunte "como está a correção da ${codigo}" para eu trazer o resultado, ou abra a revisão.`;
  return { status: 200, corpo: { resposta, feito: true, abrir: botoes } };
}
