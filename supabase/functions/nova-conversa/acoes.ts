// Ações da NOVA que preparam ou executam alterações (19/12/2026).
// Molde único: a IA PROPÕE (nada é gravado) -> a pessoa clica Confirmar -> executarConfirmado chama a função do banco
// com o token DELA -> o resultado é registrado em rv_nova_acoes. A NOVA nunca escreve em tabela do sistema.
import { POLITICAS } from "./politicas.ts";
import { abrirRegistro, chamarRpc, consultar, fecharRegistro, vistoriasPorEndereco, ehUuid, garantiaCodigo, gravar, gravarAcao, horarioAgendamento, horaDe, rpcSemFuncao, semAcento, semDadoPessoal, termo, vistoriasPorCodigo, consultarPorIds, completarEndereco, type Proposta, type Quem } from "./nucleo.ts";
import { chavesCodigo, codigosDoTexto, dataFalada, metragem, mobiliaCodigo, nomesParecidos, simNao, tipoImovel, tipoVistoria } from "./normalizar.ts";
import { ESPECIAIS, proporRenomearItem, proporSituacaoItem, proporTrocarFoto } from "./acoes_mais.ts";
import { ACAO_CORRIGIR_FOTOS, executarCorrigirFotos } from "./corrigir_fotos.ts";

const TIPOS = ["ENTRADA", "SAIDA", "REVISTORIA", "CONSTATACAO"];
const hojeSP = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());
const dataBr = (d: string) => d.split("-").reverse().join("/");
// deno-lint-ignore no-explicit-any
type Obj = any;
const json = (s: unknown): Obj => { try { return JSON.parse(String(s ?? "")); } catch { return null; } };
const abrirVistoria = (id: string) => [{ rotulo: "Abrir a vistoria", caminho: `/vistorias/${id}` }];

/** Acha a imobiliária que ESTA pessoa pode usar (o banco só devolve as dela). */
export async function acharImob(token: string, nome: string): Promise<{ imob?: { id: string; nome: string }; erro?: string }> {
  const ims = (await consultar(token, `portal_imobiliarias?select=id,nome&limit=400`)) as Obj[];
  if (!ims.length) return { erro: "Este login não tem imobiliária. Diga para falar com a equipe Renova." };
  if (ims.length === 1) return { imob: ims[0] };
  // nome aproximado: sem acento, parcial ("Lopes" acha "Lopes Imóveis") e com erro pequeno de digitação
  const r = nomesParecidos(String(nome ?? ""), ims, (i) => i.nome);
  if (r.unico) return { imob: r.unico };
  if (!String(nome ?? "").trim()) return { erro: "Falta o nome da imobiliária. Pergunte qual é." };
  return { erro: r.candidatos.length ? `Mais de uma imobiliária combina: ${r.candidatos.slice(0, 8).map((i) => i.nome).join("; ")}. Pergunte qual é.` : "Não achei a imobiliária com esse nome. Pergunte o nome como está no cadastro." };
}

// ---------------------------------------------------------------- agendar
export async function proporAgendamento(token: string, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || typeof d !== "object") return { texto: "Faltam os dados do agendamento (ou vieram ilegíveis): monte de novo." };
  // o que a pessoa falou vira o código do banco: "saída" = SAIDA, "amanhã" = data, "semi mobiliado" = semi, "na portaria" = portaria
  const tipo = tipoVistoria(d.tipo) ?? "";
  if (!TIPOS.includes(tipo)) return { texto: "Falta o tipo da vistoria (entrada, saída, revistoria ou constatação)." };
  const dia = dataFalada(d.dia, "futuro");
  if (!dia) return { texto: "Falta a data da vistoria. Pergunte o dia." };
  if (dia < hojeSP()) return { texto: `A data ${dataBr(dia)} já passou. Pergunte o dia certo.` };
  d.dia = dia;
  const mob = mobiliaCodigo(d.mobilia);
  if (mob === null) return { texto: "Não entendi a mobília: pergunte se o imóvel é mobiliado, semimobiliado ou sem mobília." };
  d.mobilia = mob || undefined;
  const ch = chavesCodigo(d.chaves_local);
  if (ch === null) return { texto: "Não entendi onde ficam as chaves: imobiliária, portaria, com o locatário, cofre, condomínio ou outro lugar (diga qual em observação)." };
  d.chaves_local = ch || undefined;
  if (d.planejados !== undefined && d.planejados !== null && d.planejados !== "") { const p = simNao(d.planejados); d.planejados = p === null ? undefined : p; }
  if (d.m2 !== undefined && d.m2 !== null && d.m2 !== "") { const n = metragem(d.m2); if (n === null) return { texto: "A metragem veio ilegível: pergunte quantos m² tem o imóvel." }; d.m2 = n; }
  const im = d.imovel && typeof d.imovel === "object" ? d.imovel : null;
  if (!im || !String(im.logradouro ?? "").trim() || !String(im.cidade ?? "").trim()) return { texto: "Falta o endereço completo (rua, número, bairro e cidade)." };
  const a = await acharImob(token, String(acao.texto ?? ""));
  if (!a.imob) return { texto: a.erro! };
  // cadastro do imóvel completo ANTES do Confirmar (o banco recusa agendar imóvel incompleto): acha o imóvel já cadastrado,
  // completa CEP e bairro pelo ViaCEP e pergunta, de uma vez, só o que ainda faltar
  const imovel: Record<string, unknown> = { logradouro: String(im.logradouro).trim(), numero: String(im.numero ?? "").trim(), complemento: im.complemento ?? "", bairro: String(im.bairro ?? "").trim(), cidade: String(im.cidade).trim(), uf: String(im.uf ?? "SP").trim().toUpperCase().slice(0, 2), cep: String(im.cep ?? d.cep ?? "").replace(/\D/g, "") };
  const tImovel = tipoImovel(im.tipo ?? d.tipo_imovel);
  if (tImovel) imovel.tipo = tImovel;
  if (!imovel.cep || !imovel.bairro) {
    const v = await completarEndereco(imovel as { cep?: string; logradouro?: string; bairro?: string; cidade?: string; uf?: string });
    if (!imovel.cep && v.cep) imovel.cep = v.cep;
    if (!imovel.bairro && v.bairro) imovel.bairro = v.bairro;
  }
  let imovelId = "";
  let faltasCadastro: string[] | null = null;
  const achados = await chamarRpc(token, "rv_rescisao_imoveis", { p_imob: a.imob.id, p_busca: `${imovel.logradouro} ${imovel.numero}`.trim() });
  // só usa o imóvel já cadastrado quando não há dúvida: mesmo número (com dígitos) e, havendo complemento (apto, bloco),
  // o mesmo complemento; mais de um candidato = não escolhe (o banco acha o imóvel pelo endereço completo, com complemento)
  const norm = (t: unknown) => semAcento(String(t ?? "")).replace(/\b(apartamento|apto|ap|bloco|bl|casa|sala|conjunto|cj|lote|unidade|un)\b\.?/g, (m) => m.slice(0, 2)).replace(/[^a-z0-9]/g, "");
  const numN = semAcento(String(imovel.numero ?? "")).replace(/[^a-z0-9]/g, "");
  const numDig = /\d/.test(numN) ? numN : "";
  const rua = (t: unknown) => semAcento(String(t ?? "")).replace(/^(rua|r|avenida|av|travessa|tv|alameda|al|estrada|rodovia|praca)\.?\s+/, "").replace(/[^a-z0-9]/g, "");
  const ruaN = rua(imovel.logradouro);
  const compl = norm(imovel.complemento);
  // comparação exata pelos campos do cadastro (não pelo texto): mesma rua, mesmo número e mesmo complemento (vazio = vazio)
  const candidatos = numDig ? (Array.isArray(achados.dado) ? achados.dado as Obj[] : []).filter((i) =>
    semAcento(String(i.numero ?? "")).replace(/[^a-z0-9]/g, "") === numDig && ruaN.length >= 1 &&
    (rua(i.logradouro) === ruaN || (ruaN.length >= 4 && (rua(i.logradouro).includes(ruaN) || ruaN.includes(rua(i.logradouro))))) &&
    semAcento(String(i.cidade ?? "")) === semAcento(String(imovel.cidade ?? ""))) : [];
  const porCompl = candidatos.filter((i) => norm(i.complemento) === compl);
  const mesmo = porCompl.length === 1 ? porCompl[0] : undefined;
  const faltasDoImovel = async (id: string, incompleto: unknown): Promise<string[] | null> => {
    const f = await chamarRpc(token, "rv_imovel_faltas", { p_imovel: id });
    if (f.ok && Array.isArray(f.dado)) return f.dado as string[];
    return incompleto ? null : [];
  };
  if (mesmo?.id) {
    imovelId = String(mesmo.id);
    faltasCadastro = await faltasDoImovel(imovelId, mesmo.incompleto);
  } else if (candidatos.length) {
    // E4 (21/12/2026): mais de um candidato, ou nenhum casamento certo pelo complemento. Antes a NOVA seguia como se
    // fosse imóvel novo e pedia TUDO de novo (ou o banco recusava na hora de agendar). Agora ela confere o que falta em
    // cada candidato e diz, antes do Confirmar, qual imóvel vai ser usado.
    const lista: string[] = [];
    for (const c of candidatos.slice(0, 4)) {
      const fs = await faltasDoImovel(String(c.id), c.incompleto);
      const end = [c.logradouro, c.numero].filter(Boolean).join(", ") + (c.complemento ? ` ${c.complemento}` : "") + (c.bairro ? ` - ${c.bairro}` : "");
      lista.push(`${end}${fs === null ? " (não consegui conferir o cadastro)" : fs.length ? ` — falta no cadastro: ${fs.join(", ")}` : " — cadastro completo"}`);
    }
    return { texto: `Há ${candidatos.length} imóvel(is) cadastrado(s) nesse endereço em ${a.imob.nome} e nenhum bate com certeza${compl ? ` com o complemento "${imovel.complemento}"` : " (o pedido veio sem complemento)"}:\n${lista.join("\n")}\nPergunte em uma frase só qual deles é (ou se é um endereço novo, a cadastrar). Não proponha o agendamento antes: o banco agenda pelo imóvel do cadastro, e escolher errado agenda no imóvel errado.` };
  }
  const tem = (campo: string) => ({
    "CEP": String(imovel.cep ?? "").length === 8, "rua": !!imovel.logradouro, "número": !!imovel.numero, "bairro": !!imovel.bairro, "cidade": !!imovel.cidade, "UF": String(imovel.uf ?? "").length === 2,
    "tipo do imóvel": !!imovel.tipo, "área (m²)": Number(d.m2) > 0, "mobília": !!d.mobilia, "planejados (tem ou não)": typeof d.planejados === "boolean",
  } as Record<string, boolean>)[campo] ?? false;
  const exigidos = ["CEP", "rua", "número", "bairro", "cidade", "UF", "tipo do imóvel", "área (m²)", "mobília", "planejados (tem ou não)"];
  // imóvel novo: tudo é exigido; imóvel cadastrado: só o que o cadastro dele ainda não tem
  const faltam = (faltasCadastro ?? exigidos).filter((c) => !tem(c));
  if (faltam.length) return { texto: `Para agendar, o cadastro do imóvel precisa estar completo. Falta: ${faltam.join(", ")}.${imovel.cep && !im.cep ? ` (CEP ${imovel.cep} achado pelo endereço; confirme com a pessoa.)` : ""}${imovel.bairro && !im.bairro ? ` (Bairro ${imovel.bairro} achado pelo CEP.)` : ""} Pergunte tudo isso de uma vez só, numa frase natural (tipo do imóvel: apartamento, casa, sobrado, comercial, terreno ou outro). Não proponha o agendamento antes.` };
  const dados: Record<string, unknown> = { tipo, dia: d.dia, imovel, ...(imovelId ? { imovel_id: imovelId } : {}) };
  for (const k of ["m2", "mobilia", "planejados", "inquilino", "locador", "obs", "chaves_local"]) if (d[k] !== undefined && d[k] !== null && d[k] !== "") dados[k] = d[k];
  // horário e garantia no formato que o banco aceita (não acompanhada = manhã ou tarde; saída = sempre acompanhada)
  const hr = horarioAgendamento(tipo, d.acompanhada, d.hora ?? d.periodo);
  if (hr.erro) return { texto: `${hr.erro} Pergunte à pessoa.` };
  dados.hora = hr.hora; dados.acompanhada = hr.acompanhada;
  const gar = garantiaCodigo(d.garantia);
  if (gar === null) return { texto: "Não reconheci a garantia locatícia. Pergunte qual é: fiança (seguro fiança), caução, fiador, título de capitalização, CredAluga, Loft, CredPago, garantidora ou sem garantia." };
  if (gar) dados.garantia = gar;
  if (tipo === "ENTRADA" && !gar) return { texto: "Vistoria de entrada exige a garantia locatícia (ou sem garantia). Pergunte qual é." };
  const cepAchado = imovel.cep && !String(im.cep ?? d.cep ?? "").replace(/\D/g, "") ? ` (CEP ${imovel.cep} achado pelo endereço, confira)` : "";
  // E4: a proposta diz QUAL imóvel vai ser usado (o do cadastro que já existe ou um novo), para ninguém agendar no errado
  const qualImovel = imovelId
    ? ` · imóvel já cadastrado${mesmo?.complemento ? ` (${mesmo.complemento})` : ""}`
    : " · imóvel novo, que vai ser cadastrado agora com estes dados";
  const resumo = `Agendar ${tipo}${hr.acompanhada ? " acompanhada" : ""} em ${dataBr(String(d.dia))} ${hr.rotulo} · ${imovel.logradouro}${imovel.numero ? ", " + imovel.numero : ""}${imovel.bairro ? " - " + imovel.bairro : ""}, ${imovel.cidade}${cepAchado} · ${a.imob.nome}${qualImovel}`;
  return { texto: `Proposta pronta: ${resumo}. Nada foi gravado ainda. Peça a confirmação em uma frase; o botão Confirmar aparece para a pessoa.`,
    confirmar: { acao: "agendar", args: { p_imob_id: a.imob.id, p_dados: dados }, resumo, rotulo: "Confirmar agendamento" }, abrir: [{ rotulo: "Abrir a agenda", caminho: "/agenda" }] };
}

// ---------------------------------------------------------------- busca de agendamentos e imóveis
export async function buscarAgendamento(token: string, q: Quem, texto: string): Promise<string> {
  const t = String(texto ?? "").replace(/[*%(),"\\]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80);
  if (t.length < 3) return "Busca muito curta: peça o endereço ou o código RV.";
  const lin = (a: Obj, extra = "") => `- agenda_id ${a.id} | ${dataBr(String(a.dia))} ${horaDe(a.inicio)} | ${a.tipo} | ${a.imovel}${a.cidade ? ", " + a.cidade : ""} | ${a.empresa ?? ""} | vistoriador ${a.vist_nome ?? "a definir"}${a.codigo_rv ? " | código " + a.codigo_rv : ""}${extra}`;
  const cods = codigosDoTexto(t);
  if (q.equipe) {
    const x = termo(t);
    const filtro = cods.length ? `codigo_rv=in.(${cods.map((c) => `"${c}"`).join(",")})` : `or=(imovel.ilike.${x},codigo_rv.ilike.${x},codigo_cliente.ilike.${x},bairro.ilike.${x},obs.ilike.${x})`;
    const r = (await consultar(token, `portal_agenda?select=id,dia,inicio,tipo,imovel,cidade,empresa,vist_nome,codigo_rv&${filtro}&order=dia.desc&limit=8`)) as Obj[];
    if (r.length) return r.map((a) => lin(a)).join("\n");
    return (await canceladasCom(token, null, t, cods)) || "Nenhum agendamento encontrado com esse endereço ou código (nem entre os cancelados). Peça o endereço como está no cadastro ou o código.";
  }
  const ims = (await consultar(token, `portal_imobiliarias?select=id,nome&limit=50`)) as Obj[];
  if (!ims.length) {
    // vistoriador: vê só a própria agenda (as regras do banco filtram)
    const x = termo(t);
    const r = (await consultar(token, `portal_agenda?select=id,dia,inicio,tipo,imovel,cidade,empresa,vist_nome,codigo_rv&${cods.length ? `codigo_rv=in.(${cods.map((c) => `"${c}"`).join(",")})` : `or=(imovel.ilike.${x},codigo_rv.ilike.${x},bairro.ilike.${x})`}&order=dia.desc&limit=8`)) as Obj[];
    return r.length ? r.map((a) => lin(a)).join("\n") : "Nenhum agendamento deste login com esse endereço ou código.";
  }
  const saida: string[] = [];
  for (const im of ims.slice(0, 5)) {
    for (const busca of cods.length ? cods : [t]) {
      const r = await chamarRpc(token, "rv_imob_agenda_busca", { p_imob_id: im.id, busca, limite: 6 });
      for (const a of (Array.isArray(r.dado) ? (r.dado as Obj[]) : []).slice(0, 6)) {
        const ed = (await chamarRpc(token, "rv_imob_agendamento", { p_imob_id: im.id, p_agenda: a.id })).dado as Obj;
        saida.push(lin(a, ` | ${ed?.editavel ? "pode ser alterado por esta imobiliária" : "só a Renova altera: " + String(ed?.bloqueio ?? "")}`));
      }
    }
  }
  if (saida.length) return saida.slice(0, 8).join("\n");
  for (const im of ims.slice(0, 5)) { const c = await canceladasCom(token, im.id, t, cods); if (c) return c; }
  return "Nenhum agendamento encontrado com esse endereço (nem entre os cancelados).";
}

/** Agendamentos cancelados (rv_canceladas_periodo, a mesma lista laranja da Agenda) que combinam com o endereço ou código. */
async function canceladasCom(token: string, imobId: string | null, t: string, cods: string[]): Promise<string> {
  const hoje = hojeSP();
  const de = new Date(Date.parse(hoje) - 180 * 86400000).toISOString().slice(0, 10), ate = new Date(Date.parse(hoje) + 180 * 86400000).toISOString().slice(0, 10);
  const r = await chamarRpc(token, "rv_canceladas_periodo", { p_de: de, p_ate: ate, p_imob_id: imobId });
  const l = Array.isArray(r.dado) ? (r.dado as Obj[]) : [];
  const ps = semAcento(t).split(" ").filter((p) => p.length > 1);
  const ach = l.filter((c) => cods.length ? cods.includes(String(c.codigo_rv ?? "")) : ps.every((p) => semAcento(`${c.imovel ?? ""} ${c.bairro ?? ""} ${c.codigo_cliente ?? ""} ${c.codigo_rv ?? ""}`).includes(p)));
  if (!ach.length) return "";
  return "Encontrei entre os CANCELADOS (não estão mais na agenda):\n" + ach.slice(-5).reverse().map((c) => `- ${dataBr(String(c.dia))} ${horaDe(c.inicio)} | ${c.tipo} | ${c.imovel}${c.cidade ? ", " + c.cidade : ""} | ${c.empresa ?? ""}${c.codigo_rv ? " | código " + c.codigo_rv : ""} | cancelado em ${String(c.em ?? "").slice(0, 10).split("-").reverse().join("/")} ${c.por_tipo === "imobiliaria" ? "pela imobiliária" : "pela Renova"}${c.motivo ? " | motivo: " + String(c.motivo).slice(0, 160) : ""}`).join("\n");
}

export async function buscarImoveis(token: string, texto: string, nomeImob: string): Promise<string> {
  const t = String(texto ?? "").replace(/[*%(),"\\]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80);
  if (t.length < 3) return "Busca muito curta: peça rua e número.";
  const a = await acharImob(token, nomeImob);
  if (!a.imob && !String(nomeImob ?? "").trim()) {
    // equipe sem dizer a imobiliária: procura no cadastro inteiro (as regras do banco só deixam a equipe ver tudo)
    const x = termo(t);
    const l = (await consultar(token, `rv_imoveis?select=id,logradouro,numero,complemento,bairro,cidade,tipo,m2,mobilia,imob_id,codigo_imobiliaria&or=(logradouro.ilike.${x},codigo_imobiliaria.ilike.${x},bairro.ilike.${x})&order=atualizado_em.desc.nullslast&limit=8`)) as Obj[];
    const ps = semAcento(t).split(" ").filter((p) => p.length > 1);
    const bons = l.length ? l : ((await consultar(token, `rv_imoveis?select=id,logradouro,numero,complemento,bairro,cidade,tipo,m2,mobilia,imob_id,codigo_imobiliaria&logradouro=ilike.${termo(ps.filter((p) => !/^\d+$/.test(p)).join(" ") || t)}&order=atualizado_em.desc.nullslast&limit=30`)) as Obj[]).filter((i) => ps.every((p) => semAcento(`${i.logradouro} ${i.numero} ${i.complemento} ${i.bairro} ${i.cidade}`).includes(p)));
    if (!bons.length) return a.erro ?? "Nenhum imóvel encontrado com esse endereço.";
    const nomes = new Map(((await consultar(token, `portal_imobiliarias?select=id,nome&limit=400`)) as Obj[]).map((i) => [String(i.id), String(i.nome)]));
    return bons.slice(0, 8).map((i) => `- id ${i.id} | ${[i.codigo_imobiliaria, [i.logradouro, i.numero].filter(Boolean).join(", ") + (i.complemento ? " " + i.complemento : ""), i.bairro, i.cidade].filter(Boolean).join(" - ")} | ${i.tipo ?? "tipo ?"} | ${i.m2 ?? "?"} m² | ${i.mobilia ?? "mobília ?"} | imobiliária ${nomes.get(String(i.imob_id)) ?? "sem imobiliária"}`).join("\n");
  }
  if (!a.imob) return a.erro!;
  const r = await chamarRpc(token, "rv_rescisao_imoveis", { p_imob: a.imob.id, p_busca: t });
  const l = Array.isArray(r.dado) ? (r.dado as Obj[]) : [];
  if (!l.length) return `Nenhum imóvel de ${a.imob.nome} encontrado com esse endereço.`;
  return `Imobiliária ${a.imob.nome}:\n` + l.slice(0, 8).map((i) => `- id ${i.id} | ${i.texto} | ${i.tipo ?? "tipo ?"} | ${i.m2 ?? "?"} m² | ${i.mobilia ?? "mobília ?"}${i.incompleto ? " | cadastro INCOMPLETO" : ""}`).join("\n");
}

// ---------------------------------------------------------------- reagendar
export async function proporReagendamento(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || typeof d.agenda_id !== "string" || !d.agenda_id) return { texto: "Falta o agendamento: busque pelo endereço (buscar_agendamento) e use o id que vier." };
  const diaN = dataFalada(d.dia, "futuro");
  if (!diaN) return { texto: "Falta a nova data. Pergunte o dia." };
  d.dia = diaN;
  if (String(d.dia) < hojeSP()) return { texto: "Essa data já passou." };
  const abrir = [{ rotulo: "Abrir a agenda", caminho: "/agenda" }, { rotulo: "Abrir o agendamento", caminho: `/agenda/${d.agenda_id}` }];
  if (!q.equipe) {
    if (String(d.dia) === hojeSP()) return { texto: "Mudança para o mesmo dia só a Renova faz. Oriente a falar com a equipe Renova.", abrir };
    const ims = (await consultar(token, `portal_imobiliarias?select=id,nome&limit=50`)) as Obj[];
    for (const im of ims.slice(0, 5)) {
      const e = (await chamarRpc(token, "rv_imob_agendamento", { p_imob_id: im.id, p_agenda: d.agenda_id })).dado as Obj;
      if (!e) continue;
      if (!e.editavel) return { texto: `Este agendamento não pode ser alterado por esta imobiliária: ${e.bloqueio ?? "fale com a Renova"}. Diga isso e ofereça avisar o suporte.`, abrir };
      const hr = horarioAgendamento(String(e.tipo ?? ""), d.acompanhada ?? e.acompanhada, d.hora || d.periodo || (String(e.inicio ?? "").length > 10 ? String(e.inicio).slice(11, 16) : String(e.inicio ?? "")));
      if (hr.erro) return { texto: `${hr.erro} Pergunte à pessoa.`, abrir };
      const hora = hr.hora!;
      const resumo = `Mudar o agendamento ${e.imovel}${e.cidade ? ", " + e.cidade : ""} para ${dataBr(String(d.dia))} ${hr.rotulo}`;
      return { texto: `Proposta pronta: ${resumo}. Nada foi gravado. Peça a confirmação; o botão aparece sozinho. A sugestão de vistoriador é refeita pelo sistema.`,
        confirmar: { acao: "reagendar_imob", args: { p_imob_id: im.id, p_agenda: d.agenda_id, p_dados: { dia: d.dia, hora, acompanhada: hr.acompanhada } }, resumo, rotulo: "Confirmar novo horário" }, abrir };
    }
    return { texto: "Não achei esse agendamento entre os desta imobiliária.", abrir };
  }
  // equipe Renova: regrava o agendamento com os mesmos dados, trocando só dia e hora (como a tela de agendamento faz)
  const row = (await chamarRpc(token, "rv_agendamento", { agenda_id: d.agenda_id })).dado as Obj;
  const a: Obj = Array.isArray(row) ? row[0] : row;
  if (!a || !a.id) return { texto: "Não achei esse agendamento.", abrir };
  if (!a.imovel_id && !ehUuid(d.imovel_id)) return { texto: "Este agendamento não tem imóvel vinculado: o reagendamento precisa ser feito na tela.", abrir };
  const hr = horarioAgendamento(String(a.tipo ?? ""), d.acompanhada ?? a.acompanhada, d.hora || d.periodo || (String(a.inicio ?? "").length > 10 ? String(a.inicio).slice(11, 16) : String(a.inicio ?? "")));
  if (hr.erro) return { texto: `${hr.erro} Pergunte à pessoa.`, abrir };
  const hora = hr.hora!;
  // trocar o endereço do agendamento = vincular outro imóvel já cadastrado (o mesmo que escolher o imóvel na tela)
  let novoEnd = "";
  if (ehUuid(d.imovel_id) && d.imovel_id !== a.imovel_id) {
    const im = ((await chamarRpc(token, "rv_rescisao_imoveis", { p_imob: a.imob_id ?? "", p_busca: "", p_id: d.imovel_id })).dado as Obj[] | null)?.[0];
    if (!im) return { texto: "O imóvel novo não foi encontrado entre os da imobiliária deste agendamento: cadastre antes (propor_imovel).", abrir };
    novoEnd = String(im.texto ?? "");
  }
  const dados = { id: a.id, imovel_id: novoEnd ? d.imovel_id : a.imovel_id, dia: d.dia, hora, tipo: a.tipo, acompanhada: hr.acompanhada, imob_id: a.imob_id ?? null, vist_email: a.vist_email ?? null, m2: a.m2 ?? null, mobilia: a.mobilia ?? null, planejados: a.planejados ?? null, chaves_local: a.chaves_local ?? null, chaves_contato: a.chaves_contato ?? null, locacao_id: a.locacao_id ?? null, garantia: a.garantia ?? null, obs: a.obs ?? null };
  const resumo = `Mudar ${a.tipo} de ${a.imovel}${a.cidade ? ", " + a.cidade : ""} (${a.empresa ?? "imobiliária"}) de ${dataBr(String(a.dia))} ${horaDe(a.inicio)} para ${dataBr(String(d.dia))} ${hr.rotulo}${novoEnd ? `; endereço passa a ser ${novoEnd}` : ""}${a.vist_nome ? "; vistoriador atual: " + a.vist_nome : ""}`;
  return { texto: `Proposta pronta: ${resumo}. Nada foi gravado. Se há vistoriador definido, avise que ele continua o mesmo e vale conferir a disponibilidade dele.`,
    confirmar: { acao: "reagendar_equipe", args: { dados }, resumo, rotulo: "Confirmar novo horário" }, abrir };
}

// ---------------------------------------------------------------- imóvel: cadastrar e alterar (inclui endereço do imóvel)
export async function proporImovel(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || typeof d !== "object") return { texto: "Faltam os dados do imóvel." };
  if (POLITICAS.cadastroImovel === "so_equipe" && !q.equipe) return { texto: "Cadastrar imóvel pela conversa é só da equipe Renova. Indique a tela de imóveis." };
  const a = await acharImob(token, String(acao.texto ?? ""));
  if (!a.imob) return { texto: a.erro! };
  const campos = ["cep", "logradouro", "numero", "complemento", "bairro", "cidade", "uf", "tipo", "m2", "mobilia", "planejados", "codigo_imobiliaria"];
  const novo: Record<string, unknown> = {};
  for (const k of campos) if (d[k] !== undefined && d[k] !== null && String(d[k]).trim() !== "") novo[k] = typeof d[k] === "string" ? d[k].trim() : d[k];
  if (novo.cep) novo.cep = String(novo.cep).replace(/\D/g, "");
  if (novo.uf) novo.uf = String(novo.uf).toUpperCase().slice(0, 2);
  if (novo.mobilia !== undefined) { const m = mobiliaCodigo(novo.mobilia); if (!m) return { texto: "Não entendi a mobília: pergunte se é mobiliado, semimobiliado ou sem mobília." }; novo.mobilia = m; }
  if (novo.tipo !== undefined) { const ti = tipoImovel(novo.tipo); if (!ti) return { texto: "Não entendi o tipo do imóvel: apartamento, casa, sobrado, comercial, terreno ou outro." }; novo.tipo = ti; }
  if (novo.m2 !== undefined) { const n = metragem(novo.m2); if (n === null) return { texto: "A metragem veio ilegível: pergunte quantos m²." }; novo.m2 = n; }
  if (novo.planejados !== undefined) { const p = simNao(novo.planejados); if (p === null) delete novo.planejados; else novo.planejados = p; }
  const abrir = [{ rotulo: "Abrir os imóveis", caminho: "/imoveis" }];
  const id = ehUuid(d.id) ? String(d.id) : "";
  if (!id) {
    const falta = ["cep", "logradouro", "numero", "bairro", "cidade", "uf", "tipo", "m2", "mobilia"].filter((k) => !novo[k]);
    if (novo.planejados === undefined) falta.push("planejados (tem ou não)");
    if (falta.length) return { texto: `Para cadastrar o imóvel falta: ${falta.join(", ")}. Peça tudo de uma vez. (O tipo é apartamento, casa, sobrado, comercial, terreno ou outro.)`, abrir };
    // procura antes, para não duplicar
    const ja = await buscarImoveis(token, `${novo.logradouro} ${novo.numero}`, a.imob.nome);
    if (ja.split("\n").some((l) => l.startsWith("- id") && semAcento(l).includes(semAcento(String(novo.numero))))) {
      return { texto: `Já existe imóvel parecido neste endereço: NÃO proponha cadastro novo. Mostre e pergunte se é este ou se é para alterar (use o id):\n${ja}`, abrir };
    }
  } else if (!Object.keys(novo).length) return { texto: "Diga o que mudar no imóvel." };
  const dadosImovel: Record<string, unknown> = { ...(id ? { id } : {}), ...novo };
  const quemFaz = q.equipe ? { acao: "imovel_equipe", args: { dados: { ...dadosImovel, imob_id: a.imob.id } } } : { acao: "imovel_imob", args: { p_imob: a.imob.id, p_dados: dadosImovel } };
  const end = `${novo.logradouro ?? ""}${novo.numero ? ", " + novo.numero : ""}${novo.bairro ? " - " + novo.bairro : ""}${novo.cidade ? ", " + novo.cidade : ""}`.trim();
  const resumo = id ? `Alterar o imóvel (${a.imob.nome}): ${Object.entries(novo).map(([k, v]) => `${k} = ${v}`).join("; ")}` : `Cadastrar imóvel em ${end} (${a.imob.nome})`;
  return { texto: `Proposta pronta: ${resumo}. Nada foi gravado. Peça a confirmação em uma frase.`, confirmar: { ...quemFaz, resumo, rotulo: id ? "Confirmar alteração" : "Confirmar cadastro" }, abrir };
}

// ---------------------------------------------------------------- endereço de uma vistoria que já existe
export async function proporEnderecoVistoria(token: string, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id) || typeof d.agenda_id !== "string" || !d.agenda_id) return { texto: "Faltam a vistoria (busque pelo endereço) e o agendamento do endereço correto (buscar_agendamento)." };
  const v = ((await consultar(token, `app_vistorias?select=id,endereco,tipo&id=eq.${d.vistoria_id}&limit=1`)) as Obj[])[0];
  const ag = ((await consultar(token, `portal_agenda?select=id,imovel,bairro,cidade&id=eq.${encodeURIComponent(d.agenda_id)}&limit=1`)) as Obj[])[0];
  if (!v) return { texto: "Não achei essa vistoria para este login." };
  if (!ag) return { texto: "O endereço correto precisa ser um agendamento já cadastrado: cadastre o imóvel e o agendamento antes." };
  const rv = ((await consultar(token, `rv_revisoes?select=situacao&vistoria_id=eq.${d.vistoria_id}&limit=1`)) as Obj[])[0];
  const liberada = !!rv && rv.situacao !== "em_revisao";
  if (liberada && POLITICAS.enderecoVistoriaLiberada !== "permitir") return { texto: "Esta vistoria já foi liberada e a regra atual não permite trocar o endereço pela conversa. Indique a tela da vistoria.", abrir: abrirVistoria(d.vistoria_id) };
  const novo = [ag.imovel, ag.bairro, ag.cidade].filter(Boolean).join(", ");
  const aviso = liberada ? " Atenção: a vistoria já foi liberada, então o documento e o link que já foram entregues passam a mostrar o endereço novo." : "";
  const resumo = `Trocar o endereço da vistoria de "${v.endereco}" para "${novo}". O documento é regerado e a troca fica no histórico da vistoria.${aviso}`;
  return { texto: `Proposta pronta: ${resumo} Nada foi gravado.${liberada ? " Avise a pessoa, com clareza, de que a vistoria já está liberada." : ""}`,
    confirmar: { acao: "endereco_vistoria", args: { p_vistoria: d.vistoria_id, p_agenda: d.agenda_id, p_motivo: String(d.motivo ?? "Correção pedida pela conversa com a NOVA").slice(0, 200) }, resumo, aviso: liberada ? aviso.trim() : undefined, rotulo: "Confirmar troca de endereço" }, abrir: abrirVistoria(d.vistoria_id) };
}

// ---------------------------------------------------------------- corrigir texto de itens (só texto, com Confirmar)
const DEFEITO = /(dano|danific|quebrad|trinc|rachad|mancha|manchad|furo|furad|risc|amassad|queimad|faltand|ausen|oxid|ferrugem|infiltra|mofo|descascad|solt[ao]|vazamento|desgast|sujeir)/gi;

async function itensDaVistoria(token: string, id: string): Promise<{ itens: Obj[]; ambientes: Obj[]; vigente: Map<string, string> } | null> {
  const s = ((await consultar(token, `app_vistorias?select=itens:snapshot->itens,ambientes:snapshot->ambientes&id=eq.${id}&limit=1`)) as Obj[])[0];
  if (!s) return null;
  const cs = (await consultar(token, `rv_correcoes?select=item_id,texto_corrigido,em&vistoria_id=eq.${id}&situacao=in.(aplicada,aceita)&order=em.desc&limit=2000`)) as Obj[];
  const vigente = new Map<string, string>();
  for (const c of cs) if (!vigente.has(c.item_id)) vigente.set(c.item_id, c.texto_corrigido);
  return { itens: Array.isArray(s.itens) ? s.itens : [], ambientes: Array.isArray(s.ambientes) ? s.ambientes : [], vigente };
}

export async function itensVistoria(token: string, q: Quem, vistoriaId: string, busca: string): Promise<string> {
  if (!q.equipe) return "Só a equipe Renova corrige texto de itens.";
  if (!ehUuid(vistoriaId)) return "Informe a vistoria (id) em 'dados'. Busque pelo endereço primeiro.";
  const r = await itensDaVistoria(token, vistoriaId);
  if (!r) return "Vistoria não encontrada para este login.";
  const amb = new Map(r.ambientes.map((a) => [String(a.id), String(a.nome ?? "")]));
  const t = semAcento(busca ?? "");
  const l = r.itens.filter((i) => !t || semAcento(`${amb.get(String(i.ambiente_id)) ?? ""} ${i.nome ?? ""} ${r.vigente.get(i.id) ?? i.descricao ?? ""}`).includes(t)).slice(0, 12);
  if (!l.length) return "Nenhum item combina com essa busca.";
  return l.map((i) => `- item_id ${i.id} | ${amb.get(String(i.ambiente_id)) ?? "ambiente"} › ${i.nome ?? "item"} | texto atual: ${String(r.vigente.get(i.id) ?? i.descricao ?? "").slice(0, 400)}`).join("\n");
}

/** Item 7 (Tiago): "corrigir ou direcionar para a correção": toda resposta de correção leva o botão para a revisão. */
export const abrirRevisao = (id: unknown) => [...(ehUuid(id) ? [{ rotulo: "Abrir para a revisão", caminho: `/vistorias/${id}` }] : []), { rotulo: "Abrir a fila de correção", caminho: "/correcao" }];

export async function proporCorrecao(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  const abrir = abrirRevisao(d?.vistoria_id);
  if (!q.equipe) return { texto: "Corrigir a vistoria só a equipe Renova faz. Oriente a abrir a contestação ou falar com a Renova.", abrir: ehUuid(d?.vistoria_id) ? abrirVistoria(d.vistoria_id) : undefined };
  if (!d || !ehUuid(d.vistoria_id) || !Array.isArray(d.trocas) || !d.trocas.length) return { texto: "Faltam a vistoria e as trocas [{item_id, texto_novo}]. Busque os itens (itens_vistoria) antes. Ofereça também abrir a revisão.", abrir };
  if (d.trocas.length > POLITICAS.corrigirMaxItens) return { texto: `No máximo ${POLITICAS.corrigirMaxItens} itens por proposta.`, abrir };
  const r = await itensDaVistoria(token, d.vistoria_id);
  if (!r) return { texto: "Vistoria não encontrada para este login.", abrir };
  const amb = new Map(r.ambientes.map((a) => [String(a.id), String(a.nome ?? "")]));
  const trocas: Obj[] = [], linhas: string[] = [], retiradas: string[] = [];
  for (const t of d.trocas) {
    const it = r.itens.find((i) => i.id === t?.item_id);
    if (!it) return { texto: `O item ${String(t?.item_id).slice(0, 40)} não existe nesta vistoria.`, abrir };
    const antes = String(r.vigente.get(it.id) ?? it.descricao ?? "").trim(), novo = String(t.texto_novo ?? "").trim();
    if (!novo) return { texto: "O texto novo não pode ficar vazio.", abrir };
    if (novo === antes) continue;
    // A2 (Tiago, 21/12/2026): quando a PESSOA manda tirar um texto de defeito ou de reparo, a NOVA obedece e guarda o
    // estado anterior (em rv_nova_acoes.antes e no histórico da vistoria). A regra de "nunca melhorar o estado" continua
    // valendo quando a IA age sozinha (correção pelas fotos e revisão automática), não quando a equipe manda.
    const perdeu = (antes.match(DEFEITO) ?? []).filter((w) => !new RegExp(w.slice(0, 5), "i").test(novo));
    const nums = (antes.match(/\d+/g) ?? []).filter((n) => !new RegExp(`(^|\\D)${n}(\\D|$)`).test(novo));
    const tirou = [...new Set([...perdeu, ...nums])].slice(0, 5);
    if (tirou.length && POLITICAS.corrigirTiraDefeito === "recusa") return { texto: `A troca em "${it.nome}" retira informação que o vistoriador escreveu (${tirou.join(", ")}). A correção só ajusta o texto, nunca melhora o estado nem tira defeito, dano, reparo ou quantidade: refaça mantendo isso, ou direcione ao revisor (botão Abrir para a revisão).`, abrir };
    const nome = amb.get(String(it.ambiente_id)) ?? "";
    trocas.push({ item_id: it.id, ambiente: nome, item: it.nome ?? "", texto_antes: antes, texto_novo: novo });
    linhas.push(`${nome} › ${it.nome}: de "${antes.slice(0, 160)}" para "${novo.slice(0, 160)}"` + (tirou.length ? ` (sai do texto: ${tirou.join(", ")})` : ""));
    if (tirou.length) retiradas.push(`${nome} › ${it.nome} (${tirou.join(", ")})`);
  }
  if (!trocas.length) return { texto: "Nada muda: o texto novo é igual ao atual.", abrir };
  const resumo = `Corrigir o texto de ${trocas.length} item(ns). Fotos e itens não são tocados; a versão anterior fica no histórico (Versões e histórico).`;
  const aviso = retiradas.length ? `Atenção: esta correção TIRA do texto informação que o vistoriador tinha escrito em ${retiradas.join("; ")}. Faço porque você mandou; o texto anterior fica guardado e dá para voltar.` : undefined;
  return { texto: `Proposta pronta: ${resumo}\n${linhas.join("\n")}\n${aviso ? aviso + "\n" : ""}Diga em uma frase o que muda; a pessoa pediu, então não peça permissão de novo nem repita o aviso mais de uma vez.`,
    confirmar: { acao: "corrigir_texto", args: { p_vistoria: d.vistoria_id, p_trocas: trocas }, resumo, linhas, aviso, antes: { itens: trocas.map((t: Obj) => ({ item_id: t.item_id, texto: String(t.texto_antes).slice(0, 2000) })) }, rotulo: "Confirmar correção" }, abrir };
}

// ------------------------------------------------- "troque tal coisa por tal coisa": nome + texto + fotos numa só vez
// E1 (21/12/2026): antes, cada parte virava uma proposta e a última APAGAVA as anteriores — a pessoa confirmava uma coisa
// e achava que tinha feito três. Agora as partes vêm em LISTA e rodam em sequência, numa só confirmação (ou direto,
// quando todas as partes são reversíveis).
export async function proporTrocarItem(token: string, q: Quem, acao: Obj, temFotoAnexa: boolean): Promise<Proposta> {
  if (!q.equipe) return { texto: "Trocar item é da equipe Renova." };
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id) || typeof d.item_id !== "string" || !d.item_id) return { texto: "Faltam a vistoria e o item (item_id). Use itens_vistoria antes." };
  const nome = String(d.nome_novo ?? "").trim(), texto = String(d.texto_novo ?? "").trim();
  const trocaFoto = ehUuid(d.foto_id) ? String(d.foto_id) : "";
  const situacao = d.situacao === null || typeof d.situacao === "string" ? d.situacao : undefined;
  if (!nome && !texto && !trocaFoto && situacao === undefined) return { texto: "Diga o que muda no item: o nome, o texto, as fotos ou a situação (igual ou alterado). Pergunte à pessoa em uma frase só." };
  const passos: Obj[] = [], linhas: string[] = [], partes: string[] = [], abrir = abrirRevisao(d.vistoria_id);
  const juntar = (p: Proposta, oque: string): string | null => {
    if (!p.confirmar) return p.texto; // a parte não deu: a mensagem dela vale para a pessoa
    passos.push(p.confirmar);
    partes.push(oque);
    const ls = (p.confirmar.linhas as string[] | undefined) ?? [];
    linhas.push(`${oque}: ${ls.length ? ls.join(" → ") : String(p.confirmar.resumo ?? "").slice(0, 160)}`);
    return null;
  };
  if (nome) { const e = juntar(await proporRenomearItem(token, q, { dados: { vistoria_id: d.vistoria_id, item_id: d.item_id, nome_novo: nome } }), "nome"); if (e) return { texto: e, abrir }; }
  if (texto) { const e = juntar(await proporCorrecao(token, q, { dados: { vistoria_id: d.vistoria_id, trocas: [{ item_id: d.item_id, texto_novo: texto }] } }), "texto"); if (e) return { texto: e, abrir }; }
  if (situacao !== undefined) { const e = juntar(await proporSituacaoItem(token, q, { dados: { vistoria_id: d.vistoria_id, item_id: d.item_id, situacao } }), "situação"); if (e) return { texto: e, abrir }; }
  if (trocaFoto) { const e = juntar(await proporTrocarFoto(token, q, { dados: { vistoria_id: d.vistoria_id, foto_id: trocaFoto, motivo: d.motivo } }, temFotoAnexa), "fotos"); if (e) return { texto: e, abrir }; }
  if (!passos.length) return { texto: "Nada muda neste item: nome, texto, situação e fotos já estão assim.", abrir };
  if (passos.length === 1) return { texto: `Proposta pronta: ${String(passos[0].resumo ?? "")}`, confirmar: passos[0], abrir };
  const resumo = `Trocar o item em ${passos.length} partes de uma vez (${partes.join(", ")}). Tudo numa confirmação só, na ordem em que está listado.`;
  return { texto: `Proposta pronta: ${resumo}\n${linhas.join("\n")}\nAs ${passos.length} partes vão juntas: diga isso em uma frase, sem repetir a lista.`,
    confirmar: { acao: "varias", passos, resumo, linhas, rotulo: `Trocar o item (${passos.length} partes)` }, abrir };
}

// ---------------------------------------------------------------- liberar (só equipe; com pendência, segunda confirmação)
export async function proporLiberacao(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Liberar vistoria só a equipe Renova faz. Diga isso com gentileza e ofereça mostrar o status." };
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id)) return { texto: "Falta a vistoria (id). Busque pelo endereço antes." };
  const v = ((await consultar(token, `app_vistorias?select=id,endereco,tipo,status&id=eq.${d.vistoria_id}&limit=1`)) as Obj[])[0];
  if (!v) return { texto: "Vistoria não encontrada." };
  const abrir = abrirVistoria(d.vistoria_id);
  if (v.status === "emAndamento") return { texto: `A vistoria de ${v.endereco} ainda não foi finalizada pelo vistoriador no app: só vistoria concluída é liberada. Nada a propor.`, abrir };
  const rv = ((await consultar(token, `rv_revisoes?select=situacao,liberada_em&vistoria_id=eq.${d.vistoria_id}&limit=1`)) as Obj[])[0];
  if (rv && rv.situacao !== "em_revisao") return { texto: `A vistoria de ${v.endereco} já está liberada${rv.liberada_em ? " desde " + String(rv.liberada_em).slice(0, 10) : ""}. Nada a propor.`, abrir };
  const ct = (await consultar(token, `rv_contestacoes?select=situacao&situacao=eq.aberta&vistoria_id=eq.${d.vistoria_id}`)) as Obj[];
  const b = (await chamarRpc(token, "rv_bloqueios_liberacao", { vistoria_id: d.vistoria_id })).dado as Obj;
  const pend: string[] = Array.isArray(b?.bloqueios) ? b.bloqueios.map((x: Obj) => String(x?.mensagem ?? "")).filter(Boolean) : [];
  if (ct.length) pend.push(`${ct.length} contestação(ões) aberta(s) aguardando resposta`);
  const resumo = `Liberar a vistoria de ${v.endereco} (${v.tipo}).` + (pend.length ? ` Há pendências: ${pend.join("; ")}.` : "");
  return { texto: pend.length
      ? `Há pendências antes de liberar: ${pend.join("; ")}. Mostre-as à pessoa e avise que, se ela quiser liberar mesmo assim, o botão pede uma segunda confirmação (o sistema ainda pode recusar). Nada foi gravado.`
      : `Proposta pronta: ${resumo} Sem pendências. Nada foi gravado. Peça a confirmação.`,
    confirmar: { acao: "liberar", args: { vistoria_id: d.vistoria_id }, resumo, pendencias: pend, segunda_confirmacao: pend.length > 0, rotulo: pend.length ? "Liberar mesmo com pendência" : "Confirmar liberação" }, abrir };
}

// ---------------------------------------------------------------- entrada por conversa (JSON + PDF + zip): proposta; a importação roda no navegador, depois do Confirmar
export async function proporEntrada(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Importar a vistoria de entrada só a equipe Renova faz. Peça à imobiliária os três arquivos e diga que a Renova importa.", abrir: [{ rotulo: "Abrir as vistorias", caminho: "/vistorias" }] };
  if (POLITICAS.entradaPelaConversa !== "importar") return { texto: "A importação pela conversa está desligada: indique a tela de vistorias (menu da linha, Importar entrada).", abrir: [{ rotulo: "Abrir as vistorias", caminho: "/vistorias" }] };
  const d = json(acao.dados);
  if (!d || typeof d.agenda_id !== "string" || !d.agenda_id) return { texto: "Falta a saída à qual a entrada pertence: busque pelo endereço (buscar_agendamento) e use o id do agendamento de SAÍDA ou REVISTORIA." };
  const a = ((await consultar(token, `portal_agenda?select=id,dia,tipo,imovel,bairro,cidade,empresa,codigo_rv&id=eq.${encodeURIComponent(d.agenda_id)}&limit=1`)) as Obj[])[0];
  if (!a) return { texto: "Não achei esse agendamento." };
  if (!/SAIDA|SA[IÍ]DA|REVIST/i.test(String(a.tipo))) return { texto: `Esse agendamento é ${a.tipo}: a entrada se junta a uma SAÍDA ou REVISTORIA. Procure o agendamento certo.` };
  const resumo = `Importar a entrada (PDF, JSON e fotos) na saída ${a.codigo_rv ?? ""} de ${a.imovel}${a.cidade ? ", " + a.cidade : ""} (${a.empresa ?? "imobiliária"}), de ${dataBr(String(a.dia))}.`;
  return { texto: `Proposta pronta: ${resumo} Antes de gravar, o sistema confere o endereço do PDF e o das fotos com o agendamento e mostra o resultado para a pessoa confirmar de novo. Nada foi gravado. Avise que os três arquivos precisam estar anexados à mensagem (PDF, ZIP e JSON).`,
    confirmar: { acao: "importar_entrada", local: true, agenda_id: a.id, codigo: a.codigo_rv ?? null, endereco: [a.imovel, a.bairro, a.cidade].filter(Boolean).join(", "), imobiliaria: a.empresa ?? null, resumo, rotulo: "Conferir e importar a entrada" },
    abrir: [{ rotulo: "Abrir as vistorias", caminho: "/vistorias" }] };
}

// ---------------------------------------------------------------- comparativo entrada x saída
export async function compararVistorias(token: string, q: Quem, texto: string): Promise<{ texto: string; abrir: { rotulo: string; caminho: string }[] }> {
  const t = String(texto ?? "").replace(/[*%(),"\\]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80);
  if (t.length < 3) return { texto: "Faltam informações: peça o endereço (rua e número) do imóvel a comparar.", abrir: [] };
  const porCodigo = await vistoriasPorCodigo(token, t);
  let vs = porCodigo?.length ? (await consultar(token, `app_vistorias?select=id,tipo,endereco,status,entrada_id,atualizado_em&id=in.(${porCodigo.join(",")})&limit=8`)) as Obj[] : [];
  // pelo código acha uma vistoria; as outras do mesmo imóvel vêm pelo endereço dela
  if (vs.length) vs = (await consultar(token, `app_vistorias?select=id,tipo,endereco,status,entrada_id,atualizado_em&endereco=ilike.${termo(String(vs[0].endereco ?? "").slice(0, 60))}&order=atualizado_em.desc&limit=8`)) as Obj[];
  else vs = (await vistoriasPorEndereco(token, t, "id,tipo,endereco,status,entrada_id,atualizado_em")) as Obj[];
  if (!vs.length) return { texto: q.equipe ? "Nenhuma vistoria encontrada com esse endereço ou código. Tente buscar_vistoria com o nome do locatário ou peça o número da casa." : "Nenhuma vistoria liberada com esse endereço para esta imobiliária. A imobiliária vê a vistoria (e o comparativo) depois que ela é liberada: se a saída ainda está em revisão, o comparativo aparece em seguida. Confira o status com buscar_vistoria.", abrir: [] };
  const saida = vs.find((v) => /sa[ií]da|revistoria/i.test(String(v.tipo)));
  const entrada = vs.find((v) => /entrada/i.test(String(v.tipo)));
  if (!saida && !entrada) return { texto: `Vistorias achadas: ${vs.map((v) => `${v.tipo} (${v.status})`).join("; ")}. Não há entrada nem saída para comparar.`, abrir: [] };
  if (!saida) return { texto: "Existe a vistoria de entrada, mas ainda não há vistoria de saída para comparar. Diga isso e indique a Agenda para marcar a saída.", abrir: [{ rotulo: "Abrir a agenda", caminho: "/agenda/novo" }] };
  if (!entrada && !saida.entrada_id) return { texto: "Existe a saída, mas não há vistoria de entrada vinculada: sem ela não há comparação. Peça à imobiliária a vistoria de entrada (PDF, JSON e zip de fotos); com os arquivos anexados aqui na conversa, a Renova importa e vincula.", abrir: [{ rotulo: "Abrir as vistorias", caminho: "/vistorias" }] };
  const s = ((await consultar(token, `app_vistorias?select=itens:snapshot->itens,ambientes:snapshot->ambientes&id=eq.${saida.id}&limit=1`)) as Obj[])[0];
  const itens: Obj[] = Array.isArray(s?.itens) ? s.itens : [];
  const amb = new Map((Array.isArray(s?.ambientes) ? s.ambientes : []).map((a: Obj) => [String(a.id), String(a.nome ?? "")]));
  const dif = itens.filter((i) => i.entrada_texto && String(i.entrada_texto).trim() !== String(i.descricao ?? "").trim());
  const linhas = dif.slice(0, 20).map((i) => `- ${amb.get(String(i.ambiente_id)) ?? ""} › ${i.nome}: entrada "${String(i.entrada_texto).slice(0, 140)}" | saída "${String(i.descricao ?? "").slice(0, 140)}"`);
  const abrir = q.equipe ? [{ rotulo: "Abrir o comparativo", caminho: `/comparativo/?vistoria=${saida.id}` }, ...abrirVistoria(saida.id)] : [{ rotulo: "Abrir a vistoria de saída", caminho: `/vistorias/${saida.id}` }];
  return { texto: `Comparação de ${saida.endereco}: saída ${saida.status}, com entrada vinculada. ${dif.length} item(ns) com texto diferente entre entrada e saída` + (dif.length > 20 ? " (mostrando 20)" : "") + (linhas.length ? ":\n" + linhas.join("\n") : ". Nenhuma diferença de texto nos itens ligados à entrada.") + "\nLembre: a vistoria descreve a diferença; desgaste natural e dano são classificados pela imobiliária, e ninguém é culpado por aqui.", abrir };
}

// ---------------------------------------------------------------- olhar a operação de cima (só equipe; só leitura)
export async function operacao(token: string, q: Quem, financeiro: () => Promise<string>): Promise<string> {
  if (!q.equipe) return "A visão da operação é da equipe Renova. Para esta pessoa, use resumo_vistorias.";
  const P = POLITICAS.operacao, agora = Date.now(), hoje = hojeSP();
  const de = new Date(agora - P.janelaDias * 86400000).toISOString().slice(0, 10);
  const ag = (await consultar(token, `portal_agenda?select=id,dia,inicio,tipo,empresa,vist_nome,imovel&dia=gte.${de}&dia=lte.${hoje}&order=dia.desc&limit=1000`)) as Obj[];
  const idsAg = ag.map((a) => String(a.id));
  const rVs = await consultarPorIds(token, "app_vistorias", "agenda_id,status", "agenda_id", idsAg);
  const rFr = await consultarPorIds(token, "rv_visitas_frustradas", "agenda_id", "agenda_id", idsAg, "situacao=neq.anulada");
  const vs = rVs.linhas as Obj[];
  const fr = new Set((rFr.linhas as Obj[]).map((f) => f.agenda_id));
  const incompleto = rVs.falhou || rFr.falhou;
  const porAg = new Map(vs.map((v) => [v.agenda_id, v.status]));
  const venceu = (a: Obj) => { const i = String(a.inicio ?? ""); const t = Date.parse(i.length > 10 ? `${i.slice(0, 16)}:00-03:00` : `${a.dia}T23:59:00-03:00`); return Number.isFinite(t) && agora - t >= P.naoSubiuAposHoras * 3600000; };
  const sem = ag.filter((a) => !fr.has(a.id) && venceu(a) && (!porAg.has(a.id) || porAg.get(a.id) === "emAndamento"));
  const nunca = sem.filter((a) => !porAg.has(a.id)), andamento = sem.filter((a) => porAg.get(a.id) === "emAndamento");
  const por = (l: Obj[], k: string) => { const m: Record<string, number> = {}; for (const a of l) m[a[k] ?? "sem nome"] = (m[a[k] ?? "sem nome"] ?? 0) + 1; return Object.entries(m).sort((x, y) => y[1] - x[1]).slice(0, 8).map(([n, c]) => `${n} ${c}`).join("; "); };
  let s = `Janela: últimos ${P.janelaDias} dias. "Não subiu" = agendada, vencida há ${P.naoSubiuAposHoras} horas ou mais, sem a vistoria finalizada no app e sem visita frustrada registrada.\n`;
  s += `Não subiram: ${sem.length} (${nunca.length} sem nada no app; ${andamento.length} iniciadas e não finalizadas).`;
  if (sem.length) s += `\nPor vistoriador: ${por(sem, "vist_nome")}.\nPor imobiliária: ${por(sem, "empresa")}.\nMais antigas:\n` + sem.slice(-8).reverse().map((a) => `- ${dataBr(String(a.dia))} ${horaDe(a.inicio)} | ${a.tipo} | ${a.imovel} | ${a.empresa ?? ""} | ${a.vist_nome ?? "sem vistoriador"}`).join("\n");
  if (incompleto) s += "\n(Atenção: parte da consulta demorou e não voltou; os números de não subidas podem estar incompletos.)";
  const rev = (await consultar(token, `rv_revisoes?select=vistoria_id,atualizado_em&situacao=eq.em_revisao&order=atualizado_em.asc&limit=1000`)) as Obj[];
  const ct = (await consultar(token, `rv_contestacoes?select=vistoria_id,responder_ate&situacao=eq.aberta&limit=200`)) as Obj[];
  const venc = ct.filter((c) => c.responder_ate && String(c.responder_ate).slice(0, 10) < hoje).length;
  s += `\nEm revisão pela Renova: ${rev.length}${rev.length ? ` (a mais antiga parada desde ${String(rev[0].atualizado_em).slice(0, 10)})` : ""}. Contestações abertas: ${ct.length}, com prazo vencido: ${venc}.`;
  // quem demora mais: por vistoriador, com o mais rápido da base como referência
  const lib = (await consultar(token, `rv_revisoes?select=vistoria_id,liberada_em&liberada_em=gte.${de}&limit=500`)) as Obj[];
  const av = (await consultarPorIds(token, "app_vistorias", "id,agenda_id", "id", lib.map((l) => String(l.vistoria_id)), "", false)).linhas as Obj[];
  const dd = (await consultarPorIds(token, "portal_agenda", "id,dia,vist_nome", "id", av.map((x) => String(x.agenda_id)))).linhas as Obj[];
  const soma: Record<string, { n: number; d: number }> = {};
  for (const l of lib) { const v = av.find((x) => x.id === l.vistoria_id), a = dd.find((x) => x.id === v?.agenda_id); if (!a) continue; const dias = Math.max(0, (Date.parse(l.liberada_em) - Date.parse(`${a.dia}T12:00:00-03:00`)) / 86400000); const k = a.vist_nome ?? "sem nome"; soma[k] = soma[k] ?? { n: 0, d: 0 }; soma[k].n++; soma[k].d += dias; }
  const med = Object.entries(soma).filter(([, x]) => x.n >= 2).map(([n, x]) => ({ n, m: x.d / x.n, c: x.n })).sort((a, b) => a.m - b.m);
  if (med.length >= 2) s += `\nQuem demora mais (da data agendada até a liberação, média por vistoriador; referência = o mais rápido, ${med[0].n}, com ${med[0].m.toFixed(1)} dia(s)): ` + med.slice().reverse().slice(0, 6).map((x) => `${x.n} ${x.m.toFixed(1)} dia(s) (+${(x.m - med[0].m).toFixed(1)}; ${x.c} vistorias)`).join("; ") + ". Só entram vistoriadores com 2 ou mais vistorias liberadas na janela.";
  else s += `\nQuem demora mais: ainda não há vistorias liberadas suficientes na janela para comparar vistoriadores.`;
  s += `\n\nFinanceiro:\n` + (await financeiro());
  return s;
}

// ---------------------------------------------------------------- sugestão de melhoria e pedido ao suporte
export async function registrarSugestao(q: Quem, texto: string): Promise<string> {
  const t = semDadoPessoal(String(texto ?? "")).slice(0, 600);
  if (t.length < 8) return "Sugestão vazia: nada registrado.";
  const ok = await gravar("rv_nova_sugestoes", { tipo: "sugestao", texto: t, email: q.email, perfil: q.equipe ? "equipe" : "imobiliaria_ou_vistoriador", tela: q.tela || null });
  return ok ? "Sugestão registrada para a direção avaliar. Diga isso à pessoa; nada muda no sistema sem aprovação." : "Não consegui registrar agora.";
}

export function proporSuporte(q: Quem, acao: Obj): Proposta {
  const t = semDadoPessoal(String(acao.texto ?? "")).slice(0, 600);
  if (t.length < 8) return { texto: "Descreva o pedido em uma frase para enviar ao suporte." };
  return { texto: `O sistema ainda não tem como fazer isto pela conversa. Proponha encaminhar ao suporte da Renova: "${t}". Nada é enviado antes do Confirmar da pessoa. Explique em uma frase.`,
    confirmar: { acao: "suporte", local_servidor: true, pedido: t, resumo: `Encaminhar ao suporte da Renova: ${t}`, rotulo: "Encaminhar ao suporte" } };
}

// ---------------------------------------------------------------- executar o que a pessoa confirmou (ou o que vai direto)
//
// A1 (Tiago, 21/12/2026): ação listada em POLITICAS.direto acontece NA HORA, sem o botão Confirmar, porque dá para voltar
// atrás. O estado anterior vai para rv_nova_acoes.antes e, onde existe caminho de volta no banco, a resposta leva
// `desfazer` (a bolha mostra "Desfazer" por POLITICAS.desfazerSegundos). Quem não está em `direto` continua com um toque.
interface Exec { rpc: string; equipe: boolean; valida: (a: Obj) => string | null; alvo: (r: unknown, a: Obj) => string; rotulo: string; desfazer?: (r: unknown, a: Obj, c: Obj) => Obj | null }
const EXEC: Record<string, Exec> = {
  renomear_ambiente: { rpc: "rv_renomear_ambiente", equipe: true, valida: (a) => ehUuid(a.p_vistoria) && typeof a.p_ambiente === "string" && String(a.p_nome ?? "").trim().length > 1 ? null : "dados incompletos", alvo: (_r, a) => a.p_vistoria, rotulo: "Ambiente renomeado",
    desfazer: (_r, a, c) => c?.antes?.nome ? { acao: "renomear_ambiente", args: { p_vistoria: a.p_vistoria, p_ambiente: a.p_ambiente, p_nome: c.antes.nome }, rotulo: "Desfazer" } : null },
  definir_situacao_item: { rpc: "rv_definir_situacao_item", equipe: true, valida: (a) => ehUuid(a.p_vistoria) && typeof a.p_item === "string" && (a.p_situacao === null || a.p_situacao === "igual" || a.p_situacao === "alterado") ? null : "dados incompletos", alvo: (_r, a) => a.p_vistoria, rotulo: "Situação do item definida",
    desfazer: (_r, a, c) => ({ acao: "definir_situacao_item", args: { p_vistoria: a.p_vistoria, p_item: a.p_item, p_situacao: c?.antes?.situacao ?? null }, rotulo: "Desfazer" }) },
  agendar: { rpc: "rv_imob_agendar", equipe: false, valida: (a) => typeof a.p_imob_id === "string" && a.p_dados && typeof a.p_dados === "object" ? null : "dados incompletos", alvo: (r) => typeof r === "string" ? r : "", rotulo: "Agendado" },
  reagendar_imob: { rpc: "rv_imob_editar_agendamento", equipe: false, valida: (a) => typeof a.p_imob_id === "string" && typeof a.p_agenda === "string" && a.p_dados ? null : "dados incompletos", alvo: (_r, a) => a.p_agenda, rotulo: "Reagendado" },
  reagendar_equipe: { rpc: "rv_salvar_agendamento", equipe: true, valida: (a) => a.dados && typeof a.dados.id === "string" && a.dados.imovel_id ? null : "dados incompletos", alvo: (_r, a) => a.dados.id, rotulo: "Reagendado" },
  imovel_imob: { rpc: "rv_imob_imovel_editar", equipe: false, valida: (a) => typeof a.p_imob === "string" && a.p_dados ? null : "dados incompletos", alvo: (r) => typeof r === "string" ? r : "", rotulo: "Imóvel salvo" },
  imovel_equipe: { rpc: "rv_upsert_imovel", equipe: true, valida: (a) => a.dados && typeof a.dados === "object" ? null : "dados incompletos", alvo: (r) => typeof r === "string" ? r : "", rotulo: "Imóvel salvo" },
  endereco_vistoria: { rpc: "rv_painel_vistoria_endereco", equipe: false, valida: (a) => ehUuid(a.p_vistoria) && typeof a.p_agenda === "string" ? null : "dados incompletos", alvo: (_r, a) => a.p_vistoria, rotulo: "Endereço da vistoria trocado" },
  corrigir_texto: { rpc: "rv_substituir_textos", equipe: true, valida: (a) => ehUuid(a.p_vistoria) && Array.isArray(a.p_trocas) && a.p_trocas.length > 0 && a.p_trocas.length <= POLITICAS.corrigirMaxItens ? null : "dados incompletos", alvo: (_r, a) => a.p_vistoria, rotulo: "Texto corrigido",
    // o banco devolve os ids da troca: o caminho de volta é o mesmo "Desfazer" da tela (rv_desfazer_substituicao)
    desfazer: (r, a) => { const d = r as Obj; return Array.isArray(d?.ids) && d.ids.length ? { acao: "desfazer_texto", args: { p_vistoria: a.p_vistoria, p_ids: d.ids, p_restaurar: Array.isArray(d.substituidas) ? d.substituidas : [] }, rotulo: "Desfazer" } : null; } },
  desfazer_texto: { rpc: "rv_desfazer_substituicao", equipe: true, valida: (a) => ehUuid(a.p_vistoria) && Array.isArray(a.p_ids) && a.p_ids.length > 0 ? null : "dados incompletos", alvo: (_r, a) => a.p_vistoria, rotulo: "Correção desfeita" },
  liberar: { rpc: "rv_liberar", equipe: true, valida: (a) => ehUuid(a.vistoria_id) ? null : "dados incompletos", alvo: (_r, a) => a.vistoria_id, rotulo: "Vistoria liberada" },
};

/** Roda no painel, não no servidor (o navegador é quem faz): importar a entrada e trocar foto. */
export const ehLocal = (c: Obj) => c?.local === true || c?.acao === "importar_entrada" || c?.acao === "trocar_foto";

/** Esta ação acontece NA HORA, sem o botão Confirmar? Só o que POLITICAS.direto liberou, o que roda no servidor e o que
 *  não precisa de campo digitado (CPF, contatos) nem de aprovação de outra pessoa. */
export function ehDireto(c: Obj): boolean {
  if (!c || typeof c !== "object") return false;
  // pedido composto: só vai direto se TODAS as etapas forem diretas (uma etapa que roda no painel já pede o toque)
  if (c.acao === "varias") return Array.isArray(c.passos) && c.passos.length > 0 && c.passos.every((p: Obj) => ehDireto(p));
  if (POLITICAS.direto[String(c.acao)] !== true) return false;
  if (ehLocal(c)) return false;
  if (Array.isArray(c.campos) && c.campos.length) return false;
  // ação direta nunca faz segunda pergunta: se a proposta pede segunda confirmação, ela vai pelo caminho do toque
  if (c.segunda_confirmacao === true) return false;
  return true;
}

/** Nome da ação em português, para a frase de pronto e para a lista do cartão. */
export const rotuloDaAcao = (acao: string): string => EXEC[acao]?.rotulo ?? ROTULO_ESPECIAL[acao] ?? acao.replace(/_/g, " ");
const ROTULO_ESPECIAL: Record<string, string> = {
  abrir_rescisao: "Rescisão aberta", agendar_rescisao: "Saída agendada", etapa_rescisao: "Etapa da rescisão", atribuir: "Vistoriador definido",
  cancelar: "Vistoria cancelada", nomes_partes: "Nomes das partes", msg_imobiliaria: "Mensagem à imobiliária", msg_vistoriadores: "Aviso aos vistoriadores",
  msg_partes: "Mensagem às partes", remover_foto: "Fotos fora da vistoria", remover_item: "Item fora da vistoria", renomear_item: "Item renomeado",
  responder_contestacao: "Respostas da contestação", fixin_vistoria: "Pedido à FixIn", fixin_pedido: "Pedido à FixIn", suporte: "Pedido ao suporte",
  [ACAO_CORRIGIR_FOTOS]: "Correção pelas fotos",
};

/** O cartão de confirmação de uma mensagem (E1, 21/12/2026). Uma proposta só vai como está; VÁRIAS viram uma ação
 *  composta com uma linha por parte, que roda em sequência depois de um clique. Pura: não toca o banco. */
export function cartaoUnico(confirmas: Obj[]): Obj | null {
  const lista = (Array.isArray(confirmas) ? confirmas : []).filter((c) => c && typeof c === "object");
  if (!lista.length) return null;
  if (lista.length === 1) return lista[0];
  const linhas: string[] = [], campos: Obj[] = [];
  let segunda = false;
  for (const c of lista) {
    linhas.push(`${rotuloDaAcao(String(c.acao))}: ${String(c.resumo ?? "").slice(0, 180)}`);
    for (const l of (Array.isArray(c.linhas) ? c.linhas : []) as string[]) linhas.push(`— ${String(l).slice(0, 180)}`);
    for (const k of (Array.isArray(c.campos) ? c.campos : []) as Obj[]) if (!campos.some((x) => x.chave === k.chave)) campos.push(k);
    if (c.segunda_confirmacao === true) segunda = true;
  }
  const avisos = lista.map((c) => String(c.aviso ?? "")).filter(Boolean);
  return { acao: "varias", passos: lista, resumo: `${lista.length} coisas de uma vez, na ordem abaixo. Um clique só faz todas.`,
    linhas: linhas.slice(0, 20), ...(avisos.length ? { aviso: avisos.join(" ") } : {}), ...(campos.length ? { campos } : {}),
    ...(segunda ? { segunda_confirmacao: true } : {}), rotulo: `Confirmar as ${lista.length} coisas` };
}

/** Registro da ação: nasce ANTES da gravação, como "iniciada", e é fechado depois com o resultado (E7). */
async function registro(q: Quem, c: Obj, modo: string, antes: Obj): Promise<{ id: string; fechar: (resultado: string, alvo: string | null, detalhe: Obj) => Promise<void> }> {
  const base = { email: q.email, acao: String(c?.acao ?? "?"), modo, antes: antes ?? null };
  const id = await abrirRegistro(base);
  const fechar = async (resultado: string, alvo: string | null, detalhe: Obj) => {
    const campos = { alvo: alvo ? String(alvo).slice(0, 200) : null, detalhe: detalhe ?? {}, resultado: resultado.slice(0, 300) };
    if (id) { if (await fecharRegistro(id, campos)) return; }
    await gravarAcao({ ...base, ...campos });
  };
  return { id, fechar };
}

/** Marca no registro da ação original que ela foi desfeita (a coluna desfeito_em nasce com o SQL de auditoria). */
async function marcarDesfeito(id: unknown): Promise<void> {
  if (ehUuid(id)) await fecharRegistro(String(id), { desfeito_em: new Date().toISOString() });
}

export async function executarConfirmado(token: string, q: Quem, c: Obj): Promise<{ status: number; corpo: Record<string, unknown> }> {
  if (c?.acao === "varias") return await executarVarias(token, q, c);
  return await executarUm(token, q, c);
}

/** Pedido composto ("troque tal coisa por tal coisa" = renomear + texto + fotos): E1 (21/12/2026). Antes, cada proposta
 *  nova APAGAVA a anterior e só a última chegava à pessoa; agora as etapas vêm em lista e rodam EM SEQUÊNCIA numa só
 *  confirmação. Se uma falhar, as seguintes NÃO rodam e a resposta diz o que entrou e o que ficou de fora. */
async function executarVarias(token: string, q: Quem, c: Obj): Promise<{ status: number; corpo: Record<string, unknown> }> {
  const passos: Obj[] = (Array.isArray(c?.passos) ? c.passos : []).filter((p: Obj) => p && typeof p === "object").slice(0, 8);
  if (!passos.length) return { status: 400, corpo: { erro: "Não entendi o que confirmar." } };
  const feitos: string[] = [], falhas: string[] = [], locais: Obj[] = [], desfazeres: Obj[] = [];
  let parou = "";
  for (const p of passos) {
    if (ehLocal(p)) { locais.push(p); continue; } // o navegador roda estes depois (trocar foto, importar entrada)
    if (parou) { falhas.push(`${rotuloDaAcao(String(p.acao))}: não cheguei a fazer`); continue; }
    const r = await executarUm(token, q, { ...p, segunda_confirmacao_feita: c.segunda_confirmacao_feita, valores: p.valores ?? c.valores, modo: c.modo });
    const txt = String(r.corpo.resposta ?? r.corpo.erro ?? "");
    if (r.corpo.feito === true) { feitos.push(txt.replace(/^Pronto[:,]?\s*/i, "").trim()); if (r.corpo.desfazer) desfazeres.push(r.corpo.desfazer); }
    else { falhas.push(`${rotuloDaAcao(String(p.acao))}: ${txt.replace(/^Não consegui concluir:\s*/i, "")}`); parou = String(p.acao); }
  }
  const resposta = [
    feitos.length ? `Pronto: ${feitos.join(" ")}` : "",
    falhas.length ? `Não entrou: ${falhas.join("; ")}.` : "",
    locais.length && !parou ? "Falta a parte das fotos, que roda aqui na tela." : "",
  ].filter(Boolean).join(" ").trim();
  return { status: 200, corpo: { resposta: resposta || "Nada a fazer.", feito: feitos.length > 0 && !falhas.length, passos_feitos: feitos.length, passos_falhos: falhas.length,
    ...(locais.length && !parou ? { locais } : {}), ...(desfazeres.length ? { desfazer: desfazeres.length === 1 ? desfazeres[0] : { acao: "varias", passos: desfazeres, rotulo: "Desfazer" } } : {}) } };
}

async function executarUm(token: string, q: Quem, c: Obj): Promise<{ status: number; corpo: Record<string, unknown> }> {
  const modo: string = c?.desfazendo === true ? "desfazer" : c?.modo === "direto" ? "direto" : "confirmado";
  if (c?.acao === "suporte") {
    const t = semDadoPessoal(String(c.pedido ?? "")).slice(0, 600);
    if (t.length < 8) return { status: 400, corpo: { erro: "Pedido vazio." } };
    const { fechar } = await registro(q, c, modo, null);
    const ok = await gravar("rv_nova_sugestoes", { tipo: "suporte", texto: t, email: q.email, perfil: q.equipe ? "equipe" : "imobiliaria_ou_vistoriador", tela: q.tela || null });
    await fechar(ok ? "ok" : "falhou", null, {});
    return { status: 200, corpo: { resposta: ok ? `Pronto, encaminhei o pedido ao suporte da Renova.${POLITICAS.respostaSuporte === "na_proxima_conversa" ? " Quando responderem, eu conto aqui na próxima conversa." : " A equipe Renova avalia o pedido."}` : "Não consegui encaminhar agora. Tente de novo em instantes.", feito: ok } };
  }
  // corrigir vistoria por foto: a chamada da tela de Correção, acompanhada como a tela (corrigir_fotos.ts)
  if (c?.acao === ACAO_CORRIGIR_FOTOS) return await executarCorrigirFotos(token, q, c);
  const es = ESPECIAIS[String(c?.acao)];
  if (es) {
    if (!c.args || typeof c.args !== "object") return { status: 400, corpo: { erro: "Não entendi o que confirmar." } };
    if (es.equipe && !q.equipe) return { status: 403, corpo: { erro: "Esta ação é só da equipe Renova." } };
    if (modo !== "direto" && c.segunda_confirmacao === true && c.segunda_confirmacao_feita !== true) return { status: 400, corpo: { erro: "Esta ação exige a segunda confirmação." } };
    // registro sem dado pessoal: nem o texto das mensagens nem os campos digitados (CPF, contatos) vão para o registro
    const { id: reg, fechar } = await registro(q, c, modo, c.antes ?? null);
    const f = await es.fazer(token, q, c);
    await fechar(f.ok ? "ok" : f.msg, f.alvo ?? null, f.detalhe ?? {});
    if (modo === "desfazer" && f.ok) await marcarDesfeito(c.registro);
    if (!f.ok) return { status: 200, corpo: { resposta: `Não consegui concluir: ${f.msg}`, feito: false } };
    const volta = c.desfazer && typeof c.desfazer === "object" ? { ...c.desfazer, registro: reg } : null;
    return { status: 200, corpo: { resposta: f.resposta ?? "Pronto.", feito: true, registro_id: reg || undefined, ...(volta ? { desfazer: volta } : {}) } };
  }
  const ex = EXEC[String(c?.acao)];
  if (!ex || !c.args || typeof c.args !== "object") return { status: 400, corpo: { erro: "Não entendi o que confirmar." } };
  if (ex.equipe && !q.equipe) return { status: 403, corpo: { erro: "Esta ação é só da equipe Renova." } };
  const inv = ex.valida(c.args);
  if (inv) return { status: 400, corpo: { erro: `Não consegui confirmar: ${inv}.` } };
  if (c.acao === "liberar" && (c.pendencias?.length ?? 0) > 0 && c.segunda_confirmacao_feita !== true) return { status: 400, corpo: { erro: "Liberar com pendência exige a segunda confirmação." } };
  const { id: reg, fechar } = await registro(q, c, modo, c.antes ?? null);
  const r = await chamarRpc(token, ex.rpc, c.args);
  await fechar(r.ok ? "ok" : r.msg, r.ok ? ex.alvo(r.dado, c.args) || null : null, { rpc: ex.rpc, itens: Array.isArray(c.args.p_trocas) ? c.args.p_trocas.length : undefined, pendencias: Array.isArray(c.pendencias) ? c.pendencias.length : undefined });
  if (!r.ok) {
    // função que ainda não foi aplicada no banco: diz isso em uma frase, em vez de falhar em silêncio
    if (rpcSemFuncao(r)) return { status: 200, corpo: { resposta: `Esta parte ainda não existe no banco (a função ${ex.rpc} não foi aplicada). Avise a Renova para aplicar; o resto do que você pediu eu já fiz.`, feito: false, sem_funcao: ex.rpc } };
    return { status: 200, corpo: { resposta: `Não consegui concluir: ${r.msg}`, feito: false } };
  }
  if (modo === "desfazer") await marcarDesfeito(c.registro);
  const extra = /agendar|reagendar/.test(String(c.acao)) ? " Já aparece na Agenda." : "";
  const v = ex.desfazer ? ex.desfazer(r.dado, c.args, c) : null;
  const volta = v ? { ...v, registro: reg } : null;
  return { status: 200, corpo: { resposta: `Pronto: ${ex.rotulo.toLowerCase()}. ${String(c.resumo ?? "").slice(0, 300)}${extra}`.trim(), feito: true, registro_id: reg || undefined, ...(volta ? { desfazer: volta } : {}) } };
}

/** Registro (feito pelo navegador, que roda a ação no painel) do resultado: importar a entrada e trocar foto. */
export async function registrarLocal(q: Quem, acao: "importar_entrada" | "trocar_foto", alvo: string, resultado: string): Promise<void> {
  await gravarAcao({ email: q.email, acao, alvo, modo: "confirmado", detalhe: { local: true }, resultado: resultado.slice(0, 300) });
}
