// Ações da NOVA, parte 2 (pedidos de 19/12/2026, 20:54 e 20:56): rescisão, vistoriador, cancelamento, nomes das partes,
// mensagens, documentos e envio da vistoria, fotos e itens, contestação e orçamento FixIn.
// Mesmo molde de acoes.ts: a IA PROPÕE (nada é gravado) -> a pessoa clica Confirmar -> ESPECIAIS[acao] chama as MESMAS
// funções e gravações que a tela usa, com o token DELA -> o resultado vai para rv_nova_acoes.
import { POLITICAS } from "./politicas.ts";
import { chamarFuncao, chamarRpc, consultar, vistoriasPorEndereco, cpfValido, ehUuid, garantiaCodigo, horaDe, inserir, semAcento, termo, urlAssinada, vistoriasPorCodigo, type Proposta, type Quem } from "./nucleo.ts";
import { dataFalada, horaFalada, nomesParecidos, somarDias } from "./normalizar.ts";

// deno-lint-ignore no-explicit-any
type Obj = any;
const json = (s: unknown): Obj => { try { return typeof s === "object" && s ? s : JSON.parse(String(s ?? "")); } catch { return null; } };
const hojeSP = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());
const amanhaSP = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date(Date.now() + 86400000));
const dataBr = (d: string) => String(d ?? "").slice(0, 10).split("-").reverse().join("/");
const PORTAL_L = "https://portal.renovavistoria.com.br/painel/l/";
const revisao = (id: string) => [{ rotulo: "Abrir para a revisão", caminho: `/vistorias/${id}` }];
const limpo = (t: unknown, n: number) => String(t ?? "").replace(/\s+/g, " ").trim().slice(0, n);

async function imobs(token: string): Promise<{ id: string; nome: string }[]> {
  return (await consultar(token, `portal_imobiliarias?select=id,nome&limit=400`)) as Obj[];
}
async function acharImobPorNome(token: string, nome: string): Promise<{ imob?: { id: string; nome: string }; erro?: string }> {
  const ims = await imobs(token);
  if (!ims.length) return { erro: "Este login não tem imobiliária." };
  if (ims.length === 1) return { imob: ims[0] };
  const r = nomesParecidos(String(nome ?? ""), ims, (i) => i.nome);
  if (r.unico) return { imob: r.unico };
  if (!String(nome ?? "").trim()) return { erro: "Falta o nome da imobiliária. Pergunte qual é." };
  return { erro: r.candidatos.length ? `Mais de uma imobiliária combina: ${r.candidatos.slice(0, 8).map((i) => i.nome).join("; ")}. Pergunte qual é.` : "Não achei a imobiliária com esse nome. Pergunte o nome como está no cadastro." };
}
/** Imobiliária (deste login) dona do agendamento: o que as funções de imobiliária pedem em p_imob_id. */
async function imobDoAgendamento(token: string, agendaId: string): Promise<{ imobId: string; ag: Obj } | null> {
  for (const im of (await imobs(token)).slice(0, 5)) {
    const e = (await chamarRpc(token, "rv_imob_agendamento", { p_imob_id: im.id, p_agenda: agendaId })).dado as Obj;
    if (e && (e.id || e.imovel)) return { imobId: im.id, ag: e };
  }
  return null;
}
async function agendamento(token: string, agendaId: string): Promise<Obj | null> {
  return ((await consultar(token, `portal_agenda?select=id,dia,inicio,tipo,imovel,bairro,cidade,empresa,imob_id,vist_email,vist_nome,codigo_rv,partes&id=eq.${encodeURIComponent(agendaId)}&limit=1`)) as Obj[])[0] ?? null;
}
const descAg = (a: Obj) => `${a.codigo_rv ? a.codigo_rv + " · " : ""}${a.tipo ?? ""} ${dataBr(a.dia)} ${horaDe(a.inicio)} · ${a.imovel ?? ""}${a.cidade ? ", " + a.cidade : ""}`;

// ================================================================ 1. RESCISÃO
export async function buscarRescisao(token: string, texto: string): Promise<string> {
  const t = limpo(texto, 80);
  if (t.length < 2) return "Busca muito curta: peça o endereço, o nome do locatário ou o número da rescisão.";
  const num = t.match(/^(?:n[ºo°]?\s*|numero\s*|rescisao\s*)?(\d{1,9})$/i)?.[1];
  const f = num ? `numero=eq.${num}` : `or=(imovel.ilike.${termo(t)},inq_nome.ilike.${termo(t)},loc_nome.ilike.${termo(t)},contrato.ilike.${termo(t)})`;
  const r = (await consultar(token, `portal_rescisoes?select=id,numero,imovel,inq_nome,etapa,status,data_limite,agenda_id&${f}&order=criado_em.desc&limit=8`)) as Obj[];
  if (!r.length) return "Nenhuma rescisão encontrada para este login com essa busca.";
  const hoje = hojeSP();
  return r.map((x) => `- rescisao_id ${x.id} | nº ${x.numero} | ${x.imovel} | locatário ${x.inq_nome ?? "?"} | etapa ${ETAPAS[x.etapa] ?? x.etapa} | ${x.status} | data limite ${dataBr(x.data_limite)}${x.status === "ativa" && x.data_limite && String(x.data_limite) < hoje ? " (VENCIDA)" : ""}${x.agenda_id ? " | saída já agendada" : " | saída ainda não agendada"}`).join("\n");
}

/** Rescisões em andamento com prazo: atrasadas (data limite vencida), vencendo nos próximos dias, por etapa ou imobiliária.
 *  "filtro" em texto livre: "atrasadas", "vencendo", "semana", nome de etapa ("chaves", "cálculo") ou da imobiliária. */
export async function listarRescisoes(token: string, q: Quem, filtro: string): Promise<string> {
  const r = (await consultar(token, `portal_rescisoes?select=id,numero,imovel,inq_nome,etapa,etapas,status,data_limite,agenda_id,imob_id&status=eq.ativa&order=data_limite.asc.nullslast&limit=300`)) as Obj[];
  if (!r.length) return "Nenhuma rescisão em andamento visível para este login.";
  const hoje = hojeSP(), f = semAcento(filtro ?? "");
  const nomes = q.equipe ? new Map((await imobs(token)).map((i) => [String(i.id), i.nome])) : new Map<string, string>();
  let l = r;
  const etapa = Object.keys(ETAPAS).find((k) => f.includes(k) || f.includes(semAcento(ETAPAS[k]).split(" ")[0]));
  if (/atras|vencid|passou/.test(f)) l = l.filter((x) => x.data_limite && String(x.data_limite) < hoje);
  else if (/venc|prazo|semana|proxim/.test(f)) l = l.filter((x) => x.data_limite && String(x.data_limite) >= hoje && String(x.data_limite) <= somarDias(hoje, 7));
  if (etapa) l = l.filter((x) => x.etapa === etapa);
  if (q.equipe && f && !etapa && !/atras|vencid|venc|prazo|semana|proxim|todas|andamento/.test(f)) {
    const im = nomesParecidos(f, [...nomes.entries()], (e) => e[1]);
    if (im.unico) l = l.filter((x) => String(x.imob_id) === im.unico![0]);
  }
  const atrasadas = r.filter((x) => x.data_limite && String(x.data_limite) < hoje).length;
  const semSaida = r.filter((x) => !x.agenda_id).length;
  const porEtapa: Record<string, number> = {};
  for (const x of r) porEtapa[ETAPAS[x.etapa] ?? x.etapa] = (porEtapa[ETAPAS[x.etapa] ?? x.etapa] ?? 0) + 1;
  return `Rescisões em andamento: ${r.length}. Com a data limite vencida: ${atrasadas}. Sem a vistoria de saída agendada: ${semSaida}. Por etapa atual: ${Object.entries(porEtapa).map(([k, n]) => `${k} ${n}`).join("; ")}.` +
    (l.length ? `\n${l === r ? "Lista" : "As que combinam com o pedido"} (${l.length}):\n` + l.slice(0, 15).map((x) => `- rescisao_id ${x.id} | nº ${x.numero} | ${x.imovel} | locatário ${x.inq_nome ?? "?"} | etapa ${ETAPAS[x.etapa] ?? x.etapa} | data limite ${dataBr(x.data_limite)}${x.data_limite && String(x.data_limite) < hoje ? " (VENCIDA há " + Math.round((Date.parse(hoje) - Date.parse(String(x.data_limite))) / 86400000) + " dia(s))" : ""}${q.equipe ? " | " + (nomes.get(String(x.imob_id)) ?? "") : ""}${x.agenda_id ? "" : " | saída não agendada"}`).join("\n") : "\nNenhuma combina com o filtro pedido.");
}

export async function proporRescisao(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  const abrir = [{ rotulo: "Abrir nova rescisão na tela", caminho: "/rescisoes/nova" }];
  if (!d) return { texto: "Faltam os dados: imobiliária, imóvel (busque com buscar_imoveis e use o id), nome do locatário e data do aviso.", abrir };
  const a = await acharImobPorNome(token, String(acao.texto ?? d.imobiliaria ?? ""));
  if (!a.imob) return { texto: a.erro!, abrir };
  if (!ehUuid(d.imovel_id)) return { texto: "Falta o imóvel do cadastro: use buscar_imoveis e passe o id em imovel_id. Sem imóvel cadastrado não há rescisão.", abrir };
  const im = ((await chamarRpc(token, "rv_rescisao_imoveis", { p_imob: a.imob.id, p_busca: "", p_id: d.imovel_id })).dado as Obj[] | null)?.[0];
  if (!im) return { texto: "Esse imóvel não é desta imobiliária (ou não existe).", abrir };
  if (im.incompleto) return { texto: `O cadastro do imóvel ${im.texto} está incompleto. Complete antes (propor_imovel ou a ficha do imóvel).`, abrir: [{ rotulo: "Abrir o imóvel", caminho: `/imoveis/${d.imovel_id}` }] };
  const inq = limpo(d.locatario_nome, 120);
  if (!inq) return { texto: "Falta o nome do locatário.", abrir };
  const aviso = d.data_aviso ? dataFalada(d.data_aviso, "passado") : hojeSP();
  if (!aviso) return { texto: "Não entendi a data do aviso prévio. Pergunte o dia.", abrir };
  const prazo = Number(d.prazo_dias) > 0 ? Math.min(365, Math.round(Number(d.prazo_dias))) : POLITICAS.rescisao.prazoAvisoPadraoDias;
  const fiador = d.tem_fiador ? limpo(d.fiador_nome, 120) : "";
  if (d.tem_fiador && !fiador) return { texto: "Falta o nome do fiador (ou diga que não tem fiador).", abrir };
  const limite = new Date(`${aviso}T12:00:00Z`); limite.setUTCDate(limite.getUTCDate() + prazo);
  const args = { imob_id: a.imob.id, imovel_id: d.imovel_id, locatario_nome: inq, proprietario_nome: limpo(d.proprietario_nome, 120) || null, fiador_nome: fiador || null, data_aviso: aviso, prazo_dias: prazo, contrato: limpo(d.contrato, 60) || null };
  const linhas = [`Imobiliária: ${a.imob.nome}`, `Imóvel: ${im.texto}`, `Locatário: ${inq}`, ...(args.proprietario_nome ? [`Proprietário: ${args.proprietario_nome}`] : []), ...(fiador ? [`Fiador: ${fiador}`] : []), `Aviso em ${dataBr(aviso)}, prazo de ${prazo} dias: data limite ${dataBr(limite.toISOString())}`];
  const campos = POLITICAS.rescisao.dadosPessoais === "campos_no_confirmar"
    ? [{ chave: "inq_cpf", rotulo: "CPF do locatário (ele entra no link com o CPF)", obrig: true }, { chave: "inq_whats", rotulo: "WhatsApp do locatário" }, { chave: "inq_email", rotulo: "E-mail do locatário" },
       { chave: "loc_cpf", rotulo: "CPF do proprietário" }, { chave: "loc_whats", rotulo: "WhatsApp do proprietário" }, { chave: "loc_email", rotulo: "E-mail do proprietário" },
       ...(fiador ? [{ chave: "fia_cpf", rotulo: "CPF do fiador" }, { chave: "fia_whats", rotulo: "WhatsApp do fiador" }, { chave: "fia_email", rotulo: "E-mail do fiador" }] : [])]
    : [];
  const resumo = `Abrir a rescisão do imóvel ${im.texto} (${a.imob.nome}), locatário ${inq}.`;
  return { texto: `Proposta pronta: ${resumo} Nada foi gravado. O CPF do locatário (obrigatório), WhatsApp e e-mail das partes a pessoa digita no próprio cartão de confirmação; não peça esses dados na conversa. Depois de criada, o próximo passo é agendar a vistoria de saída (propor_agendar_rescisao).`,
    confirmar: { acao: "abrir_rescisao", args, campos, resumo, linhas, rotulo: "Confirmar e abrir a rescisão" }, abrir };
}

export async function proporAgendarRescisao(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || !ehUuid(d.rescisao_id)) return { texto: "Falta a rescisão: use buscar_rescisao e passe rescisao_id." };
  const abrir = [{ rotulo: "Abrir o agendamento da rescisão", caminho: `/rescisoes/${d.rescisao_id}/agendar` }];
  const r = ((await consultar(token, `portal_rescisoes?select=id,numero,imovel,status,agenda_id,garantia&id=eq.${d.rescisao_id}&limit=1`)) as Obj[])[0];
  if (!r) return { texto: "Não achei essa rescisão para este login.", abrir };
  if (r.status !== "ativa") return { texto: "Esta rescisão está encerrada.", abrir };
  if (r.agenda_id) return { texto: "A vistoria de saída desta rescisão já está agendada. Para mudar, use propor_reagendamento com o agendamento.", abrir };
  const diaN = dataFalada(d.dia, "futuro");
  if (!diaN) return { texto: "Falta a data da vistoria de saída. Pergunte o dia.", abrir };
  d.dia = diaN;
  const horaN = horaFalada(d.hora);
  if (!horaN || !/^\d{2}:\d{2}$/.test(horaN)) return { texto: "Vistoria de saída é sempre acompanhada: falta o horário exato (de 15 em 15 minutos, das 08:00 às 16:00). Pergunte o horário.", abrir };
  if (Number(horaN.slice(3)) % 15) return { texto: `O horário ${horaN} não existe na agenda (é de 15 em 15 minutos). Pergunte se pode ser ${horaN.slice(0, 3)}00 ou ${horaN.slice(0, 3)}15.`, abrir };
  d.hora = horaN;
  const minimo = q.equipe ? hojeSP() : amanhaSP();
  if (String(d.dia) < minimo) return { texto: q.equipe ? "Essa data já passou." : "A imobiliária agenda a partir de amanhã; para hoje, só com a Renova.", abrir };
  let vist: string | null = null, vistNome = "";
  if (d.vistoriador && q.equipe) {
    const v = await acharVistoriador(token, String(d.vistoriador));
    if (!v.v) return { texto: v.erro!, abrir };
    vist = v.v.email; vistNome = v.v.nome;
  }
  const gCod = garantiaCodigo(d.garantia);
  if (gCod === null) return { texto: "Não reconheci a garantia locatícia. Pergunte qual é: fiança, caução, fiador, título de capitalização, CredAluga, Loft, CredPago, garantidora ou sem garantia.", abrir };
  const garantia = gCod || r.garantia || null;
  const resumo = `Agendar a vistoria de saída da rescisão nº ${r.numero} (${r.imovel}) em ${dataBr(d.dia)} às ${d.hora}${vistNome ? " com " + vistNome : ""}.`;
  return { texto: `Proposta pronta: ${resumo} Nada foi gravado.`, confirmar: { acao: "agendar_rescisao", args: { p_rescisao_id: d.rescisao_id, p_dia: d.dia, p_inicio: d.hora, p_vistoriador_email: vist, p_obs: limpo(d.obs, 500) || null, p_garantia: garantia }, resumo, rotulo: "Confirmar agendamento da saída" }, abrir };
}

const ETAPAS: Record<string, string> = { agendamento: "Vistoria de saída agendada", vistoria: "Vistoria de saída", reparos: "Desocupação, ajustes e reparos", contestacao: "Contestações e revistoria", contas: "Contas e titularidade", calculo: "Cálculo da rescisão", acerto: "Acerto final", chaves: "Entrega das chaves", orcamento: "Orçamento final dos danos", sinistro: "Garantia (sinistro)" };
export async function proporEtapaRescisao(token: string, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || !ehUuid(d.rescisao_id) || !ETAPAS[String(d.etapa)]) return { texto: `Faltam rescisao_id e a etapa (uma de: ${Object.keys(ETAPAS).join(", ")}).` };
  const r = ((await consultar(token, `portal_rescisoes?select=id,numero,imovel,status,etapa&id=eq.${d.rescisao_id}&limit=1`)) as Obj[])[0];
  const abrir = [{ rotulo: "Abrir a rescisão", caminho: `/rescisoes/${d.rescisao_id}` }];
  if (!r) return { texto: "Não achei essa rescisão para este login.", abrir };
  if (r.status !== "ativa") return { texto: "Esta rescisão está encerrada.", abrir };
  const desf = d.desfazer === true;
  const resumo = `${desf ? "Reabrir" : "Marcar como concluída"} a etapa "${ETAPAS[d.etapa]}" da rescisão nº ${r.numero} (${r.imovel}). Fica registrado na linha do tempo da rescisão.`;
  return { texto: `Proposta pronta: ${resumo} Nada foi gravado.`, confirmar: { acao: "etapa_rescisao", args: { p_rid: d.rescisao_id, p_k: d.etapa, p_desfazer: desf }, resumo, antes: { etapa: r.etapa ?? null, desfeita: desf }, desfazer: { acao: "etapa_rescisao", args: { p_rid: d.rescisao_id, p_k: d.etapa, p_desfazer: !desf }, rotulo: "Desfazer" }, rotulo: desf ? "Confirmar reabertura" : "Confirmar etapa concluída" }, abrir };
}

// ================================================================ 2. VISTORIADOR (distribuir ou trocar)
export async function acharVistoriador(token: string, nome: string): Promise<{ v?: { email: string; nome: string }; erro?: string }> {
  const l = (((await chamarRpc(token, "rv_vistoriadores", {})).dado as Obj[] | null) ?? []).filter((m) => m && m.email);
  const porEmail = l.find((m) => String(m.email).toLowerCase() === String(nome ?? "").trim().toLowerCase());
  // nome aproximado: sem acento, só o primeiro nome ou com erro pequeno de digitação
  const r = porEmail ? { unico: porEmail, candidatos: [porEmail] } : nomesParecidos(String(nome ?? ""), l, (m) => String(m.nome ?? ""));
  if (!r.unico) return { erro: r.candidatos.length ? `Mais de um vistoriador combina: ${r.candidatos.slice(0, 8).map((m) => m.nome).join("; ")}. Pergunte qual.` : `Não achei vistoriador ativo com o nome "${limpo(nome, 40)}" no cadastro.` };
  return { v: { email: String(r.unico.email).toLowerCase(), nome: String(r.unico.nome ?? r.unico.email) } };
}

export async function sugerirVistoriadores(token: string, q: Quem, agendaId: string): Promise<string> {
  if (!q.equipe) return "Sugerir vistoriador é da equipe Renova.";
  const r = await chamarRpc(token, "rv_sugerir_vistoriador", { agenda_id: agendaId });
  const l = Array.isArray(r.dado) ? (r.dado as Obj[]) : [];
  if (!r.ok) return `O sistema não sugeriu: ${r.msg}`;
  return l.length ? "Sugestões do sistema (mesma lista da Agenda):\n" + l.slice(0, 6).map((c) => `- ${c.posicao ?? ""} ${c.nome ?? c.email}${c.disponivel === false ? " (indisponível)" : ""}${c.motivo ? " | " + c.motivo : ""}`).join("\n") : "Nenhum vistoriador ativo para esta região.";
}

export async function proporAtribuicao(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Distribuir e trocar vistoriador é só da equipe Renova. A imobiliária vê o vistoriador na agenda." };
  const d = json(acao.dados);
  const lista: Obj[] = Array.isArray(d?.atribuicoes) ? d.atribuicoes : d?.agenda_id ? [d] : [];
  if (!lista.length) return { texto: "Faltam os agendamentos e os vistoriadores: \"dados\" = {atribuicoes:[{agenda_id, vistoriador}]} (vistoriador vazio = tirar o vistoriador). Use buscar_agendamento ou agenda_do_dia antes." };
  if (lista.length > POLITICAS.distribuirMax) return { texto: `No máximo ${POLITICAS.distribuirMax} agendamentos por proposta.` };
  const itens: Obj[] = [], linhas: string[] = [];
  for (const x of lista) {
    const a = await agendamento(token, String(x?.agenda_id ?? ""));
    if (!a) return { texto: `Não achei o agendamento ${limpo(x?.agenda_id, 40)}.` };
    let email: string | null = null, nome = "sem vistoriador";
    if (String(x.vistoriador ?? "").trim()) { const v = await acharVistoriador(token, String(x.vistoriador)); if (!v.v) return { texto: v.erro! }; email = v.v.email; nome = v.v.nome; }
    if ((a.vist_email ?? "").toLowerCase() === (email ?? "")) continue;
    itens.push({ agenda_id: a.id, email });
    linhas.push(`${descAg(a)}: de ${a.vist_nome ?? "sem vistoriador"} para ${nome}`);
  }
  if (!itens.length) return { texto: "Nada muda: os vistoriadores já são esses." };
  const resumo = `${itens.length === 1 ? "Trocar o vistoriador de 1 agendamento" : `Distribuir ${itens.length} agendamentos`}. O vistoriador passa a ver a vistoria no app (o mesmo que arrastar na Agenda).`;
  return { texto: `Proposta pronta: ${resumo}\n${linhas.join("\n")}\nNada foi gravado.`, confirmar: { acao: "atribuir", args: { itens }, resumo, linhas, rotulo: "Confirmar vistoriadores" }, abrir: [{ rotulo: "Abrir a agenda", caminho: "/agenda" }] };
}

// ================================================================ 4. CANCELAR AGENDAMENTO
export async function proporCancelamento(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || typeof d.agenda_id !== "string" || !d.agenda_id) return { texto: "Falta o agendamento: busque pelo endereço (buscar_agendamento) e use o id." };
  const abrir = [{ rotulo: "Abrir o agendamento", caminho: `/agenda/${d.agenda_id}` }];
  let imobId: string | null = null, a: Obj | null = null;
  if (q.equipe) a = await agendamento(token, d.agenda_id);
  else { const x = await imobDoAgendamento(token, d.agenda_id); if (x) { imobId = x.imobId; a = x.ag; } }
  if (!a) return { texto: "Não achei esse agendamento para este login.", abrir };
  const b = await chamarRpc(token, "rv_cancelar_bloqueio", { p_agenda: d.agenda_id });
  if (b.ok && typeof b.dado === "string" && b.dado) return { texto: `O sistema não deixa cancelar: ${b.dado}`, abrir };
  const motivo = limpo(d.motivo, 500);
  const resumo = `Cancelar ${descAg(a)}${a.vist_nome ? " (vistoriador " + a.vist_nome + ")" : ""}.${motivo ? " Motivo: " + motivo + "." : ""}`;
  return { texto: `Proposta pronta: ${resumo} A vistoria sai da agenda e do app do vistoriador, o horário fica livre e ela continua aparecendo em laranja, com o motivo. O motivo é opcional. Nada foi gravado.`,
    confirmar: { acao: "cancelar", args: { p_agenda: d.agenda_id, p_motivo: motivo || null, p_imob_id: imobId }, resumo, aviso: "A vistoria sai da agenda e do app do vistoriador.", rotulo: "Confirmar cancelamento" }, abrir };
}

// ================================================================ 6. NOMES DAS PARTES NO AGENDAMENTO
const PAPEIS = ["locador", "locatario", "fiador", "caucionante", "procurador", "testemunha", "administradora", "outro"];
export async function proporNomes(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || typeof d.agenda_id !== "string" || !Array.isArray(d.partes) || !d.partes.length) return { texto: "Faltam o agendamento (agenda_id) e as partes [{papel, nome}] (papel: locatario, locador, fiador, procurador, testemunha, administradora ou outro)." };
  const abrir = [{ rotulo: "Abrir o agendamento", caminho: `/agenda/${d.agenda_id}` }];
  let a: Obj | null = await agendamento(token, d.agenda_id);
  if (!a && !q.equipe) a = (await imobDoAgendamento(token, d.agenda_id))?.ag ?? null;
  if (!a) return { texto: "Não achei esse agendamento para este login.", abrir };
  // a função grava a lista inteira: sem ler as partes atuais, não propõe (senão documento, e-mail e WhatsApp se perderiam)
  if (!("partes" in a)) return { texto: "Não consegui ler as partes atuais deste agendamento: a troca de nomes precisa ser feita na tela.", abrir };
  const atuais: Obj[] = Array.isArray(a.partes) ? a.partes.map((p: Obj) => ({ ...p })) : [];
  const novas = atuais.map((p) => ({ ...p })), linhas: string[] = [];
  for (const p of d.partes) {
    const papel = semAcento(String(p?.papel ?? "")).replace("inquilino", "locatario").replace("proprietario", "locador");
    const nome = limpo(p?.nome, 200);
    if (!PAPEIS.includes(papel) || !nome) return { texto: `Parte inválida: diga o papel (${PAPEIS.join(", ")}) e o nome completo.` };
    const iguais = novas.filter((x) => x.papel === papel);
    const alvo = Number.isInteger(p.ordem) ? iguais[p.ordem] : iguais.length === 1 ? iguais[0] : null;
    if (iguais.length > 1 && !alvo) return { texto: `Há ${iguais.length} partes com o papel ${papel} (${iguais.map((x) => x.nome).join("; ")}). Pergunte qual delas trocar e passe "ordem" (0 = a primeira).` };
    if (alvo) { if (alvo.nome !== nome) { linhas.push(`${papel}: de "${alvo.nome}" para "${nome}"`); alvo.nome = nome; } }
    else { novas.push({ papel, tipo: p.tipo === "pj" ? "pj" : "pf", nome }); linhas.push(`${papel}: incluir "${nome}"`); }
  }
  if (!linhas.length) return { texto: "Nada muda: os nomes já são esses.", abrir };
  const resumo = `Colocar os nomes das partes em ${descAg(a)}. Documento, e-mail e WhatsApp já cadastrados ficam como estão.`;
  return { texto: `Proposta pronta: ${resumo}\n${linhas.join("\n")}\nNada foi gravado.`, confirmar: { acao: "nomes_partes", args: { p_agenda_id: d.agenda_id, p_partes: novas }, resumo, linhas, antes: { partes: atuais.map((x: Obj) => ({ papel: x.papel, nome: x.nome })) }, desfazer: { acao: "nomes_partes", args: { p_agenda_id: d.agenda_id, p_partes: atuais }, rotulo: "Desfazer" }, rotulo: "Confirmar nomes" }, abrir };
}

// ================================================================ 3 e 5. MENSAGENS E ENVIO DA VISTORIA
async function linksDaVistoria(token: string, q: Quem, vid: string): Promise<{ documento?: string; fotos?: string; pdf?: string; pdfVersao?: number }> {
  const ler = async (tipo: string): Promise<string | undefined> => {
    if (!q.equipe) { const r = await chamarRpc(token, "rv_link_da_vistoria", { p_vistoria: vid, p_tipo: tipo }); const l = r.dado as Obj; return l?.token && (!l.expira_em || Date.parse(l.expira_em) > Date.now()) ? PORTAL_L + l.token : undefined; }
    const l = ((await consultar(token, `rv_links?select=token,expira_em&vistoria_id=eq.${vid}&tipo=eq.${tipo}&cancelado_em=is.null&link_mae=is.null&order=criado_em.desc&limit=1`)) as Obj[])[0];
    return l?.token && (!l.expira_em || Date.parse(l.expira_em) > Date.now()) ? PORTAL_L + l.token : undefined;
  };
  const [documento, fotos] = await Promise.all([ler("contestacao"), ler("fotos")]);
  const p = ((await consultar(token, `rv_laudos_pdf?select=caminho,versao&vistoria_id=eq.${vid}&order=versao.desc&limit=1`)) as Obj[])[0];
  const pdf = p?.caminho ? await urlAssinada(token, "laudos", p.caminho, POLITICAS.envioVistoria.pdfLinkMinutos * 60) ?? undefined : undefined;
  return { documento, fotos, pdf, pdfVersao: p?.versao };
}

export async function documentosVistoria(token: string, q: Quem, acao: Obj): Promise<{ texto: string; arquivos: { rotulo: string; url: string }[]; abrir: { rotulo: string; caminho: string }[] }> {
  const vid = String(json(acao.dados)?.vistoria_id ?? acao.dados ?? "");
  if (!ehUuid(vid)) return { texto: "Falta a vistoria (id): busque pelo endereço com buscar_vistoria.", arquivos: [], abrir: [] };
  const v = ((await consultar(token, `app_vistorias?select=id,endereco,tipo&id=eq.${vid}&limit=1`)) as Obj[])[0];
  if (!v) return { texto: "Vistoria não encontrada para este login.", arquivos: [], abrir: [] };
  const l = await linksDaVistoria(token, q, vid);
  const arquivos = l.pdf ? [{ rotulo: `Baixar o PDF${l.pdfVersao ? " (versão " + l.pdfVersao + ")" : ""}`, url: l.pdf }] : [];
  const t = `Vistoria ${v.tipo} de ${v.endereco}.` +
    (l.documento ? `\nDocumento (link do locatário, com o prazo de contestação):\n${l.documento}` : "\nAinda sem link do documento (nasce quando a vistoria é liberada).") +
    (l.fotos ? `\nFotos:\n${l.fotos}` : "") +
    (l.pdf ? `\nPDF para imprimir: botão "Baixar o PDF" abaixo (o link vale ${POLITICAS.envioVistoria.pdfLinkMinutos} minutos).` : "\nAinda não há PDF gerado desta vistoria: ele é gerado na revisão (botão do PDF).") +
    "\nSe a pessoa quiser mandar para alguém, ofereça propor_envio_vistoria (imobiliária, vistoriadores ou partes da rescisão).";
  return { texto: t, arquivos, abrir: revisao(vid) };
}

/** Monta a proposta de mensagem pelo canal que o sistema já usa. Não existe canal novo: sem canal, diz isso. */
async function montarMensagem(token: string, q: Quem, d: Obj, textoBase: string, resumoBase: string): Promise<Proposta> {
  const para = semAcento(String(d.para ?? ""));
  const assunto = limpo(d.assunto, 150) || "Mensagem da Renova Vistorias";
  const texto = String(textoBase ?? "").trim();
  if (texto.length < 3) return { texto: "Falta o texto da mensagem." };
  if (/equipe renova|equipe interna|renova/.test(para) && !/vistoriador/.test(para)) {
    return { texto: "Não existe canal no sistema para a NOVA mandar mensagem à equipe interna da Renova. Diga isso com clareza e ofereça registrar como pedido ao suporte (propor_suporte)." };
  }
  if (/imobiliaria/.test(para)) {
    if (!q.equipe) return { texto: "Mandar aviso por e-mail para imobiliária é só da equipe Renova." };
    const a = await acharImobPorNome(token, String(d.imobiliaria ?? ""));
    if (!a.imob) return { texto: a.erro! };
    if (texto.length > 4000) return { texto: "Texto longo demais (máximo 4000 caracteres)." };
    const resumo = `${resumoBase || "Enviar mensagem"} por e-mail para ${a.imob.nome} (todos os e-mails cadastrados da imobiliária, pela caixa do suporte).`;
    return { texto: `Proposta pronta: ${resumo} Assunto: "${assunto}". Nada foi enviado. Mostre o texto à pessoa.`, confirmar: { acao: "msg_imobiliaria", args: { p_assunto: assunto, p_texto: texto, p_imobs: [a.imob.id] }, resumo, linhas: [`Para: ${a.imob.nome} (e-mails cadastrados)`, `Assunto: ${assunto}`, `Texto: ${texto}`], rotulo: "Enviar a mensagem" } };
  }
  if (/vistoriador/.test(para)) {
    if (!q.equipe) return { texto: "Aviso para vistoriadores é só da equipe Renova." };
    if (texto.length > 600) return { texto: "Aviso no app tem no máximo 600 caracteres: encurte." };
    const nomes: string[] = Array.isArray(d.vistoriadores) ? d.vistoriadores : [];
    const emails: string[] = [], quem: string[] = [];
    for (const n of nomes) { const v = await acharVistoriador(token, String(n)); if (!v.v) return { texto: v.erro! }; emails.push(v.v.email); quem.push(v.v.nome); }
    const destino = quem.length ? quem.join(", ") : "TODOS os vistoriadores";
    const resumo = `${resumoBase || "Enviar aviso"} no app para ${destino} (vale ${POLITICAS.mensagens.avisoAppHoras} horas).`;
    return { texto: `Proposta pronta: ${resumo} Nada foi enviado. ${quem.length ? "" : "Atenção: sem nome, vai para todos; confirme com a pessoa."}`, confirmar: { acao: "msg_vistoriadores", args: { p_titulo: assunto.slice(0, 80), p_texto: texto, p_para: emails, p_horas: POLITICAS.mensagens.avisoAppHoras }, resumo, linhas: [`Para: ${destino}`, `Título: ${assunto.slice(0, 80)}`, `Texto: ${texto}`], aviso: quem.length ? undefined : "Sem nome escolhido, o aviso vai para todos os vistoriadores.", rotulo: "Enviar o aviso" } };
  }
  if (/locatari|inquilin|proprietari|locador|fiador|parte|rescis/.test(para)) {
    let rid = ehUuid(d.rescisao_id) ? String(d.rescisao_id) : "";
    if (!rid && ehUuid(d.vistoria_id)) {
      const v = ((await consultar(token, `app_vistorias?select=agenda_id&id=eq.${d.vistoria_id}&limit=1`)) as Obj[])[0];
      if (v?.agenda_id) rid = (((await consultar(token, `portal_rescisoes?select=id&agenda_id=eq.${encodeURIComponent(v.agenda_id)}&limit=1`)) as Obj[])[0]?.id) ?? "";
    }
    if (!rid) return { texto: "O único canal do sistema para falar com locatário, proprietário ou fiador é a mensagem da rescisão (aparece no link de cada parte). Esta vistoria/pedido não tem rescisão: diga isso com clareza; não existe outro canal. Se houver rescisão, use buscar_rescisao e passe rescisao_id." };
    const r = ((await consultar(token, `portal_rescisoes?select=id,numero,imovel,status&id=eq.${rid}&limit=1`)) as Obj[])[0];
    if (!r) return { texto: "Não achei essa rescisão para este login." };
    if (r.status !== "ativa") return { texto: "A rescisão está encerrada: a mensagem não é enviada." };
    const resumo = `${resumoBase || "Enviar mensagem"} às partes da rescisão nº ${r.numero} (${r.imovel}): aparece no link do locatário, do proprietário e do fiador, e o sistema avisa as partes para abrir o link.`;
    return { texto: `Proposta pronta: ${resumo} Não há envio para uma parte só: a mensagem vai para todas. Nada foi enviado.`, confirmar: { acao: "msg_partes", args: { rescisao_id: rid, texto: texto.slice(0, 4000) }, resumo, linhas: [`Para: locatário, proprietário e fiador da rescisão nº ${r.numero}`, `Texto: ${texto}`], rotulo: "Enviar às partes" }, abrir: [{ rotulo: "Abrir a rescisão", caminho: `/rescisoes/${rid}` }] };
  }
  return { texto: "Diga para quem vai: imobiliária, vistoriadores ou partes da rescisão (locatário, proprietário e fiador). Para a equipe interna da Renova não há canal no sistema." };
}

export async function proporMensagem(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d) return { texto: "Faltam: para quem (imobiliária, vistoriadores ou partes da rescisão), o texto e, se for imobiliária, o nome dela." };
  return await montarMensagem(token, q, d, String(d.texto ?? acao.texto ?? ""), "");
}

export async function proporEnvioVistoria(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id)) return { texto: "Faltam a vistoria (id) e para quem enviar." };
  const v = ((await consultar(token, `app_vistorias?select=id,endereco,tipo&id=eq.${d.vistoria_id}&limit=1`)) as Obj[])[0];
  if (!v) return { texto: "Vistoria não encontrada para este login." };
  const l = await linksDaVistoria(token, q, d.vistoria_id);
  const P = POLITICAS.envioVistoria;
  const partes = [`Vistoria ${v.tipo} de ${v.endereco}.`];
  if (P.linkDocumento === "contestacao" && l.documento) partes.push(`Documento: ${l.documento}`);
  if (P.linkFotos && l.fotos) partes.push(`Fotos: ${l.fotos}`);
  if (P.pdfNaMensagem && l.pdf) partes.push(`PDF (link válido por ${P.pdfLinkMinutos} minutos): ${l.pdf}`);
  if (partes.length === 1) return { texto: "Esta vistoria ainda não tem link de documento nem de fotos (os links nascem quando ela é liberada). Nada a enviar ainda.", abrir: revisao(d.vistoria_id) };
  const extra = limpo(d.texto, 1500);
  const p = await montarMensagem(token, q, d, [extra, ...partes].filter(Boolean).join("\n"), `Enviar a vistoria de ${v.endereco}`);
  return { ...p, abrir: [...(p.abrir ?? []), ...revisao(d.vistoria_id)] };
}

// ================================================================ 13. FOTOS E ITENS DA VISTORIA (equipe)
async function snapshot(token: string, vid: string): Promise<{ itens: Obj[]; ambientes: Obj[]; fotos: Obj[] } | null> {
  const s = ((await consultar(token, `app_vistorias?select=itens:snapshot->itens,ambientes:snapshot->ambientes,fotos:snapshot->fotos&id=eq.${vid}&limit=1`)) as Obj[])[0];
  if (!s) return null;
  return { itens: Array.isArray(s.itens) ? s.itens : [], ambientes: Array.isArray(s.ambientes) ? s.ambientes : [], fotos: Array.isArray(s.fotos) ? s.fotos : [] };
}

export async function fotosVistoria(token: string, q: Quem, vid: string, busca: string): Promise<string> {
  if (!q.equipe) return "Trocar ou remover foto e item é da equipe Renova.";
  if (!ehUuid(vid)) return "Informe a vistoria (id) em \"dados\".";
  const s = await snapshot(token, vid);
  if (!s) return "Vistoria não encontrada para este login.";
  const amb = new Map(s.ambientes.map((a) => [String(a.id), String(a.nome ?? "")]));
  const t = semAcento(busca ?? "");
  const l = s.itens.filter((i) => !t || semAcento(`${amb.get(String(i.ambiente_id)) ?? ""} ${i.nome ?? ""}`).includes(t)).slice(0, 10);
  if (!l.length) return "Nenhum item combina com essa busca.";
  return l.map((i) => {
    const fs = s.fotos.filter((f) => f.item_id === i.id);
    return `- item_id ${i.id} | ${amb.get(String(i.ambiente_id)) ?? "ambiente"} › ${i.nome ?? "item"} | ${fs.length} foto(s)` + (fs.length ? ":\n" + fs.slice(0, 15).map((f, k) => `    foto ${k + 1}: foto_id ${f.id}${f.midia === "video" ? " (vídeo)" : ""}${f.origem === "painel" ? " (incluída pelo painel)" : ""}${f.oculta === 1 || f.oculta === true || f.oculta === "1" ? " (já fora da vistoria)" : ""}`).join("\n") : "");
  }).join("\n");
}

export async function proporRemoverFoto(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Remover foto é da equipe Renova." };
  const d = json(acao.dados);
  const ids: string[] = Array.isArray(d?.foto_ids) ? d.foto_ids : d?.foto_id ? [d.foto_id] : [];
  if (!d || !ehUuid(d.vistoria_id) || !ids.length || !ids.every(ehUuid)) return { texto: "Faltam a vistoria e as fotos (foto_ids). Use fotos_vistoria antes.", abrir: ehUuid(d?.vistoria_id) ? revisao(d.vistoria_id) : undefined };
  const s = await snapshot(token, d.vistoria_id);
  if (!s) return { texto: "Vistoria não encontrada para este login." };
  const amb = new Map(s.ambientes.map((a) => [String(a.id), String(a.nome ?? "")]));
  const fotos: Obj[] = [], linhas: string[] = [];
  for (const id of ids.slice(0, 20)) {
    const f = s.fotos.find((x) => x.id === id);
    if (!f) return { texto: `A foto ${id} não está nesta vistoria.`, abrir: revisao(d.vistoria_id) };
    if (f.oculta === 1 || f.oculta === true || f.oculta === "1") return { texto: "Uma das fotos já está fora da vistoria.", abrir: revisao(d.vistoria_id) };
    const i = s.itens.find((x) => x.id === f.item_id);
    fotos.push({ foto: id, acao: f.origem === "painel" ? "excluir" : "ocultar" });
    linhas.push(`${amb.get(String(i?.ambiente_id)) ?? ""} › ${i?.nome ?? "item"}: tirar a foto ${s.fotos.filter((x) => x.item_id === f.item_id).indexOf(f) + 1}${f.midia === "video" ? " (vídeo)" : ""}`);
  }
  const motivo = limpo(d.motivo, 500);
  const resumo = `Tirar ${fotos.length} foto(s) da vistoria. O arquivo original continua guardado e a foto pode ser restaurada na revisão.`;
  return { texto: `Proposta pronta: ${resumo}\n${linhas.join("\n")}\nNada foi gravado.`, confirmar: { acao: "remover_foto", args: { p_vistoria: d.vistoria_id, fotos, p_motivo: motivo || null }, resumo, linhas, antes: { fotos: fotos.map((f: Obj) => f.foto) },
      desfazer: fotos.every((f: Obj) => f.acao === "ocultar") ? { acao: "remover_foto", args: { p_vistoria: d.vistoria_id, fotos: fotos.map((f: Obj) => ({ foto: f.foto, acao: "restaurar" })), p_motivo: "Desfazer pedido na conversa com a NOVA" }, rotulo: "Desfazer" } : undefined,
      rotulo: "Confirmar: tirar as fotos" }, abrir: revisao(d.vistoria_id) };
}

export async function proporTrocarFoto(token: string, q: Quem, acao: Obj, temFotoAnexa: boolean): Promise<Proposta> {
  if (!q.equipe) return { texto: "Trocar foto é da equipe Renova." };
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id) || !ehUuid(d.foto_id)) return { texto: "Faltam a vistoria e a foto a trocar (foto_id). Use fotos_vistoria antes.", abrir: ehUuid(d?.vistoria_id) ? revisao(d.vistoria_id) : undefined };
  if (!temFotoAnexa) return { texto: "Para trocar, a foto nova precisa vir anexada a esta mensagem. Peça para anexar a foto e pedir de novo.", abrir: revisao(d.vistoria_id) };
  const s = await snapshot(token, d.vistoria_id);
  const f = s?.fotos.find((x) => x.id === d.foto_id);
  if (!s || !f) return { texto: "Essa foto não está nesta vistoria.", abrir: revisao(d.vistoria_id) };
  const i = s.itens.find((x) => x.id === f.item_id);
  const amb = s.ambientes.find((a) => String(a.id) === String(i?.ambiente_id));
  const resumo = `Trocar a foto ${s.fotos.filter((x) => x.item_id === f.item_id).indexOf(f) + 1} de ${amb?.nome ?? ""} › ${i?.nome ?? "item"} pela foto anexada. A antiga sai da vistoria e fica guardada (pode ser restaurada).`;
  return { texto: `Proposta pronta: ${resumo} Nada foi gravado. A troca roda no painel, pelo mesmo caminho da revisão; incluir foto em item que veio do app é só de quem o sistema permite.`,
    confirmar: { acao: "trocar_foto", local: true, vistoria_id: d.vistoria_id, item_id: f.item_id, foto_antiga: d.foto_id, motivo: limpo(d.motivo, 500) || "Troca pedida na conversa com a NOVA", resumo, linhas: [`Antes: foto ${s.fotos.filter((x) => x.item_id === f.item_id).indexOf(f) + 1} atual do item`, "Depois: a foto anexada a esta mensagem"], rotulo: "Confirmar troca da foto" }, abrir: revisao(d.vistoria_id) };
}

export async function proporRemoverItem(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Remover item é da equipe Renova." };
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id) || typeof d.item_id !== "string") return { texto: "Faltam a vistoria e o item (item_id). Use itens_vistoria antes.", abrir: ehUuid(d?.vistoria_id) ? revisao(d.vistoria_id) : undefined };
  const s = await snapshot(token, d.vistoria_id);
  const i = s?.itens.find((x) => x.id === d.item_id);
  if (!s || !i) return { texto: "Esse item não está nesta vistoria.", abrir: revisao(d.vistoria_id) };
  const filhos = s.itens.filter((x) => x.pai_id === i.id).length;
  const nf = s.fotos.filter((f) => f.item_id === i.id || s.itens.some((x) => x.pai_id === i.id && x.id === f.item_id)).length;
  const amb = s.ambientes.find((a) => String(a.id) === String(i.ambiente_id));
  const aviso = `ATENÇÃO: o item "${amb?.nome ?? ""} › ${i.nome}" sai da vistoria, do PDF e dos links${nf ? `, com ${nf} foto(s)` : ""}${filhos ? ` e ${filhos} subitem(ns)` : ""}. Nada é apagado: fica em "Excluídos do laudo" e pode ser restaurado.`;
  const resumo = `Remover o item ${amb?.nome ?? ""} › ${i.nome} da vistoria.`;
  return { texto: `Proposta pronta: ${resumo} ${aviso} Mostre o aviso com destaque. Nada foi gravado.`, confirmar: { acao: "remover_item", args: { p_vistoria: d.vistoria_id, p_alvo: "item", p_id: i.id, p_motivo: limpo(d.motivo, 500) || null }, resumo, aviso, antes: { item_id: i.id, nome: i.nome ?? null, fotos: nf, subitens: filhos }, segunda_confirmacao: true, rotulo: "Remover o item" }, abrir: revisao(d.vistoria_id) };
}

// "Trocar item" (Tiago, 19/12/2026) = renomear o item + mudar o texto (propor_correcao) + trocar as fotos (propor_trocar_foto).
// Aqui só o nome: rv_renomear_item, a mesma regra de rv_renomear_ambiente (o banco confere de novo).
export async function proporRenomearItem(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Renomear item é da equipe Renova." };
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id) || typeof d.item_id !== "string" || !d.item_id) return { texto: "Faltam a vistoria e o item (item_id). Use itens_vistoria antes.", abrir: ehUuid(d?.vistoria_id) ? revisao(d.vistoria_id) : undefined };
  const novo = limpo(d.nome_novo, 80);
  if (novo.length < 2) return { texto: "Falta o nome novo do item (pelo menos 2 letras).", abrir: revisao(d.vistoria_id) };
  const s = await snapshot(token, d.vistoria_id);
  const i = s?.itens.find((x) => x.id === d.item_id);
  if (!s || !i) return { texto: "Esse item não está nesta vistoria.", abrir: revisao(d.vistoria_id) };
  if (i.origem === "painel") return { texto: "Este item foi incluído pelo painel: o nome dele se muda em Editar, no ambiente, na revisão.", abrir: revisao(d.vistoria_id) };
  const antes = String(i.nome ?? "");
  if (antes === novo) return { texto: `O item já se chama "${novo}". Nada a mudar.`, abrir: revisao(d.vistoria_id) };
  const amb = s.ambientes.find((a) => String(a.id) === String(i.ambiente_id));
  const resumo = `Renomear o item de "${amb?.nome ? amb.nome + " › " : ""}${antes}" para "${amb?.nome ? amb.nome + " › " : ""}${novo}". O nome novo vale para o laudo, o PDF, a versão web, os links e as fotos do item; o texto e as fotos continuam como estão.`;
  return { texto: `Proposta pronta: ${resumo} Nada foi gravado. Para trocar também o texto, use propor_correcao; para trocar fotos, propor_trocar_foto.`,
    confirmar: { acao: "renomear_item", args: { p_vistoria: d.vistoria_id, p_item: i.id, p_nome: novo }, resumo, linhas: [`De: ${antes}`, `Para: ${novo}`], antes: { nome: antes },
      desfazer: { acao: "renomear_item", args: { p_vistoria: d.vistoria_id, p_item: i.id, p_nome: antes }, rotulo: "Desfazer" }, rotulo: "Confirmar novo nome do item" }, abrir: revisao(d.vistoria_id) };
}

// ================================================================ 13b. SITUAÇÃO DO ITEM E NOME DO AMBIENTE (21/12/2026)
// Pedido do Tiago: poder mandar pela conversa o que hoje só a tela faz. A situação do item na saída ("igual" = conforme a
// entrada, "alterado" = mudou) é a mesma marcação do revisor na revisão (rv_definir_situacao_item). A função pode ainda
// não existir no banco: nesse caso a NOVA avisa em UMA frase, em vez de falhar calada (ver executarUm em acoes.ts).
const SITUACAO_ITEM: Record<string, string> = { igual: "igual à entrada", alterado: "alterado em relação à entrada" };
export async function proporSituacaoItem(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Marcar a situação do item é da equipe Renova." };
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id) || typeof d.item_id !== "string" || !d.item_id) return { texto: "Faltam a vistoria e o item (item_id). Use itens_vistoria antes.", abrir: ehUuid(d?.vistoria_id) ? revisao(d.vistoria_id) : undefined };
  const sit = semAcento(String(d.situacao ?? "")).replace(/^conforme.*/, "igual").replace(/^mudou$|^mudado$|^diferente$/, "alterado");
  const alvo = sit === "igual" || sit === "alterado" ? sit : d.situacao === null || sit === "" || sit === "nenhuma" ? null : "";
  if (alvo === "") return { texto: 'Diga a situação: "igual" (conforme a entrada) ou "alterado". Para voltar ao que o app mandou, diga "sem marcação".', abrir: revisao(d.vistoria_id) };
  const s = await snapshot(token, d.vistoria_id);
  const i = s?.itens.find((x) => x.id === d.item_id);
  if (!s || !i) return { texto: "Esse item não está nesta vistoria.", abrir: revisao(d.vistoria_id) };
  const amb = s.ambientes.find((a) => String(a.id) === String(i.ambiente_id));
  const atual = i.situacao === "igual" || i.situacao === "alterado" ? String(i.situacao) : null;
  if (atual === alvo) return { texto: `O item já está marcado como ${alvo ? SITUACAO_ITEM[alvo] : "sem marcação"}. Nada a mudar.`, abrir: revisao(d.vistoria_id) };
  const onde = `${amb?.nome ? amb.nome + " › " : ""}${i.nome ?? "item"}`;
  const resumo = `Marcar ${onde} como ${alvo ? SITUACAO_ITEM[alvo] : "sem marcação (volta ao que o app mandou)"}.`;
  return { texto: `Proposta pronta: ${resumo} O texto e as fotos continuam como estão.`,
    confirmar: { acao: "definir_situacao_item", args: { p_vistoria: d.vistoria_id, p_item: i.id, p_situacao: alvo }, resumo, linhas: [`De: ${atual ? SITUACAO_ITEM[atual] : "sem marcação"}`, `Para: ${alvo ? SITUACAO_ITEM[alvo] : "sem marcação"}`], antes: { situacao: atual }, rotulo: "Confirmar a situação do item" }, abrir: revisao(d.vistoria_id) };
}

export async function proporRenomearAmbiente(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Renomear ambiente é da equipe Renova." };
  const d = json(acao.dados);
  if (!d || !ehUuid(d.vistoria_id) || typeof d.ambiente_id !== "string" || !d.ambiente_id) return { texto: "Faltam a vistoria e o ambiente (ambiente_id). Use itens_vistoria antes.", abrir: ehUuid(d?.vistoria_id) ? revisao(d.vistoria_id) : undefined };
  const novo = limpo(d.nome_novo, 80);
  if (novo.length < 2) return { texto: "Falta o nome novo do ambiente (pelo menos 2 letras).", abrir: revisao(d.vistoria_id) };
  const s = await snapshot(token, d.vistoria_id);
  const a = s?.ambientes.find((x) => String(x.id) === String(d.ambiente_id));
  if (!s || !a) return { texto: "Esse ambiente não está nesta vistoria.", abrir: revisao(d.vistoria_id) };
  const antes = String(a.nome ?? "");
  if (antes === novo) return { texto: `O ambiente já se chama "${novo}". Nada a mudar.`, abrir: revisao(d.vistoria_id) };
  const resumo = `Renomear o ambiente de "${antes}" para "${novo}". Vale para o laudo, o PDF, os links e as fotos; os itens continuam como estão.`;
  return { texto: `Proposta pronta: ${resumo}`,
    confirmar: { acao: "renomear_ambiente", args: { p_vistoria: d.vistoria_id, p_ambiente: String(a.id), p_nome: novo }, resumo, linhas: [`De: ${antes}`, `Para: ${novo}`], antes: { nome: antes }, rotulo: "Confirmar novo nome do ambiente" }, abrir: revisao(d.vistoria_id) };
}

// ================================================================ 14. CONTESTAÇÕES (responder = liberar)
export async function contestacoesVistoria(token: string, q: Quem, texto: string): Promise<string> {
  if (!q.equipe) return "Responder contestação é da equipe Renova. A imobiliária acompanha no quadro de contestações.";
  const t = limpo(texto, 80);
  const porCodigo = ehUuid(t) ? null : await vistoriasPorCodigo(token, t);
  const vs = ehUuid(t) ? [{ id: t, endereco: "" }] : porCodigo ? porCodigo.map((id) => ({ id, endereco: "" })) : (await vistoriasPorEndereco(token, t, "id,endereco", 5)) as Obj[];
  if (!vs.length) return "Nenhuma vistoria com esse endereço.";
  const cs = (await consultar(token, `rv_contestacoes?select=id,vistoria_id,papel,situacao,responder_ate&situacao=eq.aberta&vistoria_id=in.(${vs.map((v) => v.id).join(",")})`)) as Obj[];
  if (!cs.length) return "Nenhuma contestação aberta nessas vistorias.";
  const aps = (await consultar(token, `rv_apontamentos?select=id,contestacao_id,ambiente,item,texto,resposta_situacao&substituido_em=is.null&contestacao_id=in.(${cs.map((c) => c.id).join(",")})&order=criado_em`)) as Obj[];
  return cs.map((c) => `Contestação ${c.id} (${c.papel ?? "parte"}) da vistoria ${c.vistoria_id}${c.responder_ate ? ", responder até " + dataBr(c.responder_ate) : ""}:\n` +
    aps.filter((a) => a.contestacao_id === c.id).map((a) => `  - apontamento_id ${a.id} | ${a.ambiente ?? ""} › ${a.item ?? ""} | "${String(a.texto ?? "").slice(0, 300)}" | ${a.resposta_situacao ? "respondido (" + a.resposta_situacao + ")" : "SEM RESPOSTA"}`).join("\n")).join("\n");
}

export async function proporRespostaContestacao(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Responder contestação é da equipe Renova." };
  const d = json(acao.dados);
  const rs: Obj[] = Array.isArray(d?.respostas) ? d.respostas : [];
  if (!rs.length) return { texto: "Faltam as respostas: {respostas:[{apontamento_id, situacao: procede | nao_procede | manutencao, resposta}]}. Use contestacoes_vistoria antes." };
  const M = POLITICAS.contestacao.situacoes;
  const ids = rs.map((r) => String(r?.apontamento_id ?? "")).filter(ehUuid);
  if (ids.length !== rs.length) return { texto: "Algum apontamento_id veio inválido." };
  const aps = (await consultar(token, `rv_apontamentos?select=id,contestacao_id,ambiente,item,texto&substituido_em=is.null&id=in.(${ids.join(",")})`)) as Obj[];
  const itens: Obj[] = [], linhas: string[] = [];
  const ROT: Record<string, string> = { procede: "Procede", nao_procede: "Não procede", manutencao: "Manutenção" };
  for (const r of rs) {
    const a = aps.find((x) => x.id === r.apontamento_id);
    const sit = semAcento(String(r.situacao ?? "")).replace(/\s+/g, "_").replace("nao_procede", "nao_procede");
    if (!a) return { texto: `O apontamento ${r.apontamento_id} não existe (ou foi substituído).` };
    if (!M[sit]) return { texto: "A situação de cada resposta precisa ser procede, nao_procede ou manutencao." };
    itens.push({ apontamento_id: a.id, resposta_situacao: M[sit], resposta: limpo(r.resposta, 2000) || null });
    linhas.push(`${a.ambiente ?? ""} › ${a.item ?? ""}: ${ROT[sit]}${r.resposta ? ' — "' + limpo(r.resposta, 160) + '"' : ""}`);
  }
  const vid = (((await consultar(token, `rv_contestacoes?select=vistoria_id&id=eq.${aps[0].contestacao_id}&limit=1`)) as Obj[])[0]?.vistoria_id) ?? "";
  const resumo = `Responder ${itens.length} apontamento(s) da contestação. Respondidos todos, a contestação fica respondida e a vistoria volta a liberada. "Procede" grava a resposta; corrigir o texto do item é separado (propor_correcao). O laudo de contestação (PDF) é gerado na tela.`;
  return { texto: `Proposta pronta: ${resumo}\n${linhas.join("\n")}\nNada foi gravado.`, confirmar: { acao: "responder_contestacao", args: { itens }, resumo, linhas, rotulo: "Confirmar respostas" }, abrir: [{ rotulo: "Abrir a contestação", caminho: `/contestacoes/${aps[0].contestacao_id}` }, ...(vid ? revisao(vid) : [])] };
}

// ================================================================ 15. ORÇAMENTO FIXIN (mesmo caminho da tela: função devolucao)
export async function orcamentoFixin(token: string, q: Quem, vid: string): Promise<string> {
  if (!q.equipe) return "Orçamento da FixIn pela conversa é da equipe Renova.";
  if (!ehUuid(vid)) return "Informe a vistoria (id) em \"dados\".";
  const r = await chamarFuncao(token, "devolucao", { acao: "fixin_vistoria", vistoria_id: vid });
  if (!r.ok) return `O sistema não respondeu: ${r.msg}`;
  const f = (r.dado?.fixin ?? null) as Obj;
  const n = Number(r.dado?.reparos ?? 0);
  if (!f) return `Esta vistoria ainda não tem orçamento pedido à FixIn. Itens com reparo: ${n}. ${n ? "Dá para pedir (propor_fixin)." : "Sem reparo, não há o que orçar."}`;
  return `Orçamento FixIn nº ${f.numero ?? "?"}: ${f.status_txt ?? f.status ?? ""}${f.total != null ? ", total R$ " + Number(f.total).toLocaleString("pt-BR", { minimumFractionDigits: 2 }) : ""}${f.erro ? ". Erro da FixIn: " + f.erro : ""}${f.expirado ? ". Vencido (15 dias): dá para pedir outro." : ""}. Itens com reparo: ${n}.`;
}

export async function proporFixin(token: string, q: Quem, acao: Obj): Promise<Proposta> {
  if (!q.equipe) return { texto: "Pedir orçamento à FixIn é da equipe Renova." };
  if (!POLITICAS.fixin.pedir) return { texto: "O pedido à FixIn pela conversa está desligado." };
  const d = json(acao.dados);
  if (ehUuid(d?.pedido_id)) {
    const p = ((await consultar(token, `rv_orcamento_pedidos?select=id,rescisao_id,situacao,fixin&id=eq.${d.pedido_id}&limit=1`)) as Obj[])[0];
    if (!p) return { texto: "Não achei esse pedido de orçamento." };
    const resumo = `Enviar à FixIn o pedido de orçamento ${d.pedido_id.slice(0, 8)} (rescisão) para orçar.`;
    return { texto: `Proposta pronta: ${resumo} Nada foi enviado.`, confirmar: { acao: "fixin_pedido", args: { pedido_id: d.pedido_id }, resumo, rotulo: "Pedir à FixIn" }, abrir: [{ rotulo: "Abrir os orçamentos", caminho: "/orcamentos" }] };
  }
  if (!d || !ehUuid(d.vistoria_id)) return { texto: "Falta a vistoria (id) ou o pedido de orçamento da rescisão (pedido_id)." };
  const atual = await chamarFuncao(token, "devolucao", { acao: "fixin_vistoria", vistoria_id: d.vistoria_id });
  const f = (atual.dado?.fixin ?? null) as Obj, n = Number(atual.dado?.reparos ?? 0);
  if (!n) return { texto: "Esta vistoria não tem item com reparo: não há o que orçar.", abrir: revisao(d.vistoria_id) };
  const novo = !!f && (d.novo === true || f.expirado);
  if (f && !novo) return { texto: `Já existe orçamento nº ${f.numero ?? "?"} (${f.status_txt ?? f.status ?? ""}). Se a pessoa quiser outro, proponha de novo com "novo": true (a FixIn só aceita outro perto do vencimento de 15 dias; o sistema avisa se recusar).`, abrir: revisao(d.vistoria_id) };
  const resumo = `${novo ? "Pedir um NOVO orçamento" : "Pedir orçamento"} à FixIn para os ${n} item(ns) com reparo desta vistoria.`;
  return { texto: `Proposta pronta: ${resumo} Nada foi enviado.`, confirmar: { acao: "fixin_vistoria", args: { vistoria_id: d.vistoria_id, novo }, resumo, rotulo: novo ? "Pedir novo orçamento" : "Pedir orçamento à FixIn" }, abrir: revisao(d.vistoria_id) };
}

// ================================================================ execução depois do Confirmar
interface Feito { ok: boolean; msg: string; alvo?: string; detalhe?: Record<string, unknown>; resposta?: string }
type Especial = { equipe: boolean; fazer: (token: string, q: Quem, c: Obj) => Promise<Feito> };
const umRpc = (rpc: string, alvo: (a: Obj) => string, pronto: (d: unknown, a: Obj) => string, equipe = false): Especial => ({
  equipe,
  fazer: async (token, _q, c) => { const r = await chamarRpc(token, rpc, c.args); return { ok: r.ok, msg: r.msg, alvo: alvo(c.args), detalhe: { rpc }, resposta: r.ok ? pronto(r.dado, c.args) : undefined }; },
});

export const ESPECIAIS: Record<string, Especial> = {
  abrir_rescisao: {
    equipe: false,
    fazer: async (token, q, c) => {
      const a = c.args ?? {}, v = (c.valores ?? {}) as Record<string, string>;
      const dig = (s: unknown) => String(s ?? "").replace(/\D/g, "");
      const em = (s: unknown) => String(s ?? "").trim();
      if (!ehUuid(a.imovel_id) || !a.imob_id || !a.locatario_nome) return { ok: false, msg: "dados incompletos" };
      if (POLITICAS.rescisao.dadosPessoais === "campos_no_confirmar" && !cpfValido(v.inq_cpf)) return { ok: false, msg: "CPF do locatário inválido ou vazio (ele entra no link com o próprio CPF)" };
      for (const k of ["loc_cpf", "fia_cpf"]) if (v[k] && !cpfValido(v[k])) return { ok: false, msg: `${k === "loc_cpf" ? "CPF do proprietário" : "CPF do fiador"} inválido` };
      for (const k of ["inq_email", "loc_email", "fia_email"]) if (v[k] && !/^\S+@\S+\.\S+$/.test(em(v[k]))) return { ok: false, msg: "e-mail inválido" };
      const im = ((await chamarRpc(token, "rv_rescisao_imoveis", { p_imob: a.imob_id, p_busca: "", p_id: a.imovel_id })).dado as Obj[] | null)?.[0];
      if (!im) return { ok: false, msg: "imóvel não encontrado para este login" };
      if (im.incompleto) return { ok: false, msg: "o cadastro do imóvel está incompleto" };
      const cad = im; // rv_rescisao_imoveis com p_id devolve a linha do cadastro (rv_imoveis), a mesma que a tela usa
      const end = cad ? [cad.codigo_imobiliaria, [cad.logradouro, cad.numero].filter(Boolean).join(", ") + (cad.complemento ? " " + cad.complemento : ""), cad.bairro, cad.cidade].filter(Boolean).join(" - ") : String(im.texto ?? "");
      const agora = new Date().toISOString();
      const contas = [["agua", "Água"], ["energia", "Energia elétrica"], ["gas", "Gás"], ["condominio", "Condomínio"], ["iptu", "IPTU"], ["internet", "Internet / TV"]].map(([id, nome]) => ({ id, nome, status: "pendente" }));
      const ins = await inserir(token, "portal_rescisoes", {
        imob_id: a.imob_id, imovel: end, cidade: cad?.cidade ?? null, imovel_id: a.imovel_id, m2: cad?.m2 ?? im.m2 ?? null, mobilia: cad?.mobilia ?? im.mobilia ?? null, planejados: cad?.planejados ?? null,
        inq_nome: a.locatario_nome, loc_nome: a.proprietario_nome ?? null, contrato: a.contrato ?? null, data_aviso: a.data_aviso, prazo_dias: a.prazo_dias,
        etapa: "agendamento", etapas: { aviso: { feito_em: agora, por: q.email } }, contas, criado_por: q.email, garantia_dados: {},
      }, "id,numero");
      if (!ins.ok) return { ok: false, msg: ins.msg };
      const r = ins.dado as Obj;
      const pii: Record<string, string> = {};
      for (const k of ["inq", "loc"]) { if (v[`${k}_cpf`]) pii[`${k}_cpf`] = dig(v[`${k}_cpf`]); if (v[`${k}_whats`]) pii[`${k}_whats`] = dig(v[`${k}_whats`]); if (v[`${k}_email`]) pii[`${k}_email`] = em(v[`${k}_email`]); }
      const avisos: string[] = [];
      if (Object.keys(pii).length) { const x = await chamarRpc(token, "portal_pii_salvar", { p_rid: r.id, p_dados: pii }); if (!x.ok) avisos.push("os dados de contato não foram gravados (" + x.msg + "): complete na ficha"); }
      if (a.fiador_nome) { const x = await chamarRpc(token, "rv_resc_fiador_salvar", { p_rid: r.id, p_nome: a.fiador_nome, p_cpf: dig(v.fia_cpf) || null, p_whats: dig(v.fia_whats) || null, p_email: em(v.fia_email) || null }); if (!x.ok) avisos.push("o fiador não foi gravado (" + x.msg + ")"); }
      const lim = new Date(`${a.data_aviso}T12:00:00Z`); lim.setUTCDate(lim.getUTCDate() + Number(a.prazo_dias));
      await inserir(token, "portal_rescisao_eventos", { rescisao_id: r.id, tipo: "aviso", autor_tipo: q.equipe ? "renova" : "imobiliaria", autor_nome: q.email, texto: `Aviso prévio registrado em ${dataBr(a.data_aviso)}. Data final para entregar tudo sem prejuízo: ${dataBr(lim.toISOString())}.`, interno: false });
      return { ok: true, msg: "", alvo: r.id, detalhe: { numero: r.numero, avisos: avisos.length }, resposta: `Pronto: rescisão nº ${r.numero} aberta.${avisos.length ? " Atenção: " + avisos.join("; ") + "." : ""} Próximo passo: agendar a vistoria de saída. Os links das partes ficam na ficha da rescisão.` };
    },
  },
  agendar_rescisao: umRpc("rv_agendar_da_rescisao", (a) => a.p_rescisao_id, (d) => `Pronto: vistoria de saída agendada${(d as Obj)?.codigo_rv ? " (" + (d as Obj).codigo_rv + ")" : ""}. Já aparece na Agenda.`),
  etapa_rescisao: umRpc("rv_resc_etapa_marcar", (a) => a.p_rid, (d, a) => a.p_desfazer ? "Pronto: etapa reaberta." : `Pronto: etapa concluída.${d ? " Próxima: " + (ETAPAS[String(d)] ?? d) + "." : ""}`),
  atribuir: {
    equipe: true,
    fazer: async (token, _q, c) => {
      const itens: Obj[] = Array.isArray(c.args?.itens) ? c.args.itens.slice(0, POLITICAS.distribuirMax) : [];
      if (!itens.length) return { ok: false, msg: "dados incompletos" };
      let n = 0; const erros: string[] = [];
      for (const x of itens) { const r = await chamarRpc(token, "rv_atribuir_vistoriador", { agenda_id: String(x.agenda_id), email: x.email ?? null }); if (r.ok) n++; else erros.push(r.msg); }
      return { ok: n > 0, msg: erros[0] ?? "", alvo: itens.length === 1 ? String(itens[0].agenda_id) : `${itens.length} agendamentos`, detalhe: { rpc: "rv_atribuir_vistoriador", feitos: n, falhas: erros.length },
        resposta: `Pronto: ${n} de ${itens.length} agendamento(s) com o vistoriador definido. Já aparece no app.${erros.length ? " Não entraram " + erros.length + ": " + erros.slice(0, 2).join("; ") : ""}` };
    },
  },
  cancelar: umRpc("rv_cancelar_agendamento", (a) => a.p_agenda, () => "Pronto: vistoria cancelada. O horário foi liberado e ela continua na agenda, em laranja, para consulta."),
  nomes_partes: umRpc("rv_agenda_partes_salvar", (a) => a.p_agenda_id, () => "Pronto: nomes das partes gravados no agendamento."),
  msg_imobiliaria: umRpc("rv_aviso_imobs_enviar", (a) => (a.p_imobs ?? []).join(","), (d) => Number(d) > 0 ? `Pronto: mensagem enviada para ${d} e-mail(s) da imobiliária. Chega em até alguns minutos.` : "A imobiliária não tem e-mail cadastrado para avisos (ou o envio está bloqueado para ela): nada foi enviado.", true),
  msg_vistoriadores: umRpc("rv_aviso_app_enviar", () => "aviso_app", (_d, a) => `Pronto: aviso publicado no app para ${(a.p_para ?? []).length || "todos os"} vistoriador(es).`, true),
  msg_partes: {
    equipe: false,
    fazer: async (token, q, c) => {
      const a = c.args ?? {};
      if (!ehUuid(a.rescisao_id) || String(a.texto ?? "").trim().length < 3) return { ok: false, msg: "dados incompletos" };
      const r = await inserir(token, "portal_rescisao_eventos", { rescisao_id: a.rescisao_id, tipo: "mensagem", autor_tipo: q.equipe ? "renova" : "imobiliaria", autor_nome: q.email, texto: String(a.texto).trim().slice(0, 4000), interno: false });
      return { ok: r.ok, msg: r.msg, alvo: a.rescisao_id, detalhe: { canal: "mensagem_da_rescisao" }, resposta: r.ok ? "Pronto: mensagem enviada. As partes recebem o aviso para abrir o link." : undefined };
    },
  },
  remover_foto: {
    equipe: true,
    fazer: async (token, _q, c) => {
      const a = c.args ?? {}; const fotos: Obj[] = Array.isArray(a.fotos) ? a.fotos.slice(0, 20) : [];
      if (!ehUuid(a.p_vistoria) || !fotos.length) return { ok: false, msg: "dados incompletos" };
      let n = 0; const erros: string[] = [];
      const volta = fotos.every((f: Obj) => f.acao === "restaurar");
      for (const f of fotos) { const r = await chamarRpc(token, "rv_midia_painel", { p_vistoria: a.p_vistoria, p_acao: f.acao === "excluir" ? "excluir" : f.acao === "restaurar" ? "restaurar" : "ocultar", p_foto: f.foto, p_motivo: a.p_motivo ?? null }); if (r.ok) n++; else erros.push(r.msg); }
      return { ok: n > 0, msg: erros[0] ?? "", alvo: a.p_vistoria, detalhe: { rpc: "rv_midia_painel", feitos: n, falhas: erros.length, volta },
        resposta: volta ? `Pronto: ${n} foto(s) de volta à vistoria.${erros.length ? " Não voltaram " + erros.length + ": " + erros[0] : ""}` : `Pronto: ${n} foto(s) fora da vistoria; os arquivos continuam guardados.${erros.length ? " Não saíram " + erros.length + ": " + erros[0] : ""}` };
    },
  },
  remover_item: umRpc("rv_excluir_do_laudo", (a) => a.p_vistoria, (d) => `Pronto: item fora da vistoria${(d as Obj)?.fotos ? " com " + (d as Obj).fotos + " foto(s)" : ""}. Fica em "Excluídos do laudo", na revisão, e pode ser restaurado.`, true),
  renomear_item: umRpc("rv_renomear_item", (a) => a.p_vistoria, (d, a) => `Pronto: o item agora se chama "${(d as Obj)?.nome ?? a.p_nome}"${(d as Obj)?.antes ? ` (antes: "${(d as Obj).antes}")` : ""}. Já vale no laudo, no PDF e nos links.`, true),
  responder_contestacao: {
    equipe: true,
    fazer: async (token, _q, c) => {
      const itens: Obj[] = Array.isArray(c.args?.itens) ? c.args.itens.slice(0, 40) : [];
      if (!itens.length) return { ok: false, msg: "dados incompletos" };
      let n = 0; const erros: string[] = [];
      for (const x of itens) { const r = await chamarRpc(token, "rv_responder_apontamento", { apontamento_id: x.apontamento_id, resposta_situacao: x.resposta_situacao, resposta: x.resposta ?? null }); if (r.ok) n++; else erros.push(r.msg); }
      return { ok: n > 0, msg: erros[0] ?? "", alvo: `${n} apontamentos`, detalhe: { rpc: "rv_responder_apontamento", feitos: n, falhas: erros.length }, resposta: `Pronto: ${n} de ${itens.length} resposta(s) gravada(s). Com todos respondidos, a contestação fica respondida e a vistoria volta a liberada.${erros.length ? " Falharam " + erros.length + ": " + erros[0] : ""}` };
    },
  },
  fixin_vistoria: {
    equipe: true,
    fazer: async (token, _q, c) => {
      const r = await chamarFuncao(token, "devolucao", { acao: "fixin_vistoria_pedir", vistoria_id: c.args?.vistoria_id, novo: c.args?.novo === true }, 60000);
      const f = (r.dado?.fixin ?? null) as Obj;
      return { ok: r.ok && !f?.erro, msg: f?.erro ? `FixIn: ${f.erro}` : r.msg, alvo: c.args?.vistoria_id, detalhe: { funcao: "devolucao", novo: c.args?.novo === true }, resposta: r.ok && !f?.erro ? `Pronto: pedido enviado à FixIn (nº ${f?.numero ?? "—"}).` : undefined };
    },
  },
  fixin_pedido: {
    equipe: true,
    fazer: async (token, _q, c) => {
      const r = await chamarFuncao(token, "devolucao", { acao: "fixin_pedir", pedido_id: c.args?.pedido_id }, 60000);
      const f = (r.dado?.fixin ?? null) as Obj;
      return { ok: r.ok && !f?.erro, msg: f?.erro ? `FixIn: ${f.erro}` : r.msg, alvo: c.args?.pedido_id, detalhe: { funcao: "devolucao" }, resposta: r.ok && !f?.erro ? `Pronto: pedido enviado à FixIn${f?.numero ? " (nº " + f.numero + ")" : ""}.` : undefined };
    },
  },
};
