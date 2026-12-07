// asaas: cobrança (boleto/Pix) dos fechamentos aprovados e das vistorias avulsas, nota fiscal e baixa automática quando pagam.
// Chaves ficam só nos segredos do Supabase: ASAAS_API_KEY e ASAAS_WEBHOOK_TOKEN.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

const URL_SB = Deno.env.get('SUPABASE_URL')!;
const db = createClient(URL_SB, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const H = { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, asaas-access-token', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const res = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: H });
const MESES = ['janeiro', 'fevereiro', 'março', 'abril', 'maio', 'junho', 'julho', 'agosto', 'setembro', 'outubro', 'novembro', 'dezembro'];
const mesTxt = (m: string) => MESES[+m.slice(5, 7) - 1] + ' ' + m.slice(0, 4);
const soDig = (s: string) => String(s || '').replace(/\D/g, '');

async function log(assunto: string, detalhe: unknown, ok: boolean) {
  await db.from('portal_sync_log').insert({ origem: 'portal', destino: 'asaas', assunto, detalhe, ok });
}
async function cfg() { const { data } = await db.from('portal_cobranca_cfg').select('*').eq('id', 1).maybeSingle(); return data; }
function base(c: any) { return c?.ambiente === 'producao' ? 'https://api.asaas.com/v3' : 'https://api-sandbox.asaas.com/v3'; }
async function asaas(c: any, metodo: string, caminho: string, corpo?: unknown) {
  const key = Deno.env.get('ASAAS_API_KEY'); if (!key) throw new Error('Falta a chave do Asaas (segredo ASAAS_API_KEY no Supabase).');
  const r = await fetch(base(c) + caminho, { method: metodo, headers: { 'Content-Type': 'application/json', 'access_token': key, 'User-Agent': 'RenovaPortal' }, body: corpo ? JSON.stringify(corpo) : undefined });
  const t = await r.text(); let j: any = {}; try { j = t ? JSON.parse(t) : {}; } catch { j = { texto: t }; }
  if (!r.ok) throw new Error('Asaas: ' + (j?.errors?.map((e: any) => e.description).join('; ') || t.slice(0, 200) || r.status));
  return j;
}
const dia = (d: Date) => d.toISOString().slice(0, 10);
const NF_SEM_BOLETO_DESDE = '2026-11-17T12:00:00Z'; // nota sem boleto automática só para o que for aprovado daqui em diante

// Impostos da nota. Os quatro códigos da Reforma Tributária (NBS, situação tributária, classificação tributária e
// indicador de operação) só vão quando preenchidos em Configurações: quem define é o contador (19/11/2026).
function impostos(c: any) {
  const t: any = { retainIss: !!c.nf_retem_iss, iss: Number(c.nf_iss || 0), cofins: Number(c.nf_cofins || 0), csll: Number(c.nf_csll || 0), inss: Number(c.nf_inss || 0), ir: Number(c.nf_ir || 0), pis: Number(c.nf_pis || 0) };
  const cod = (v: unknown) => String(v ?? '').trim();
  if (cod(c.nf_nbs)) t.nbsCode = cod(c.nf_nbs);   // como foi digitado; criarNota tenta os outros formatos se o Asaas recusar
  if (cod(c.nf_cst)) t.taxSituationCode = cod(c.nf_cst);
  if (cod(c.nf_class_trib)) t.taxClassificationCode = cod(c.nf_class_trib);
  if (cod(c.nf_ind_op)) t.operationIndicatorCode = cod(c.nf_ind_op);
  return t;
}
// Pede a nota ao Asaas. Se ele recusar o código NBS (19/11/2026: "Código NBS inválido" com o código só em números),
// tenta de novo com o NBS em outro formato e, por último, sem o NBS (vale o que está no cadastro do serviço no Asaas).
// A recusa acontece antes de a nota existir, então repetir o pedido não cria nota em dobro.
async function criarNota(c: any, corpo: any) {
  const nbs = String(corpo?.taxes?.nbsCode || ''); if (!nbs) return await asaas(c, 'POST', '/invoices', corpo);
  const d = nbs.replace(/\D/g, '');
  const pontos = d.length === 9 ? `${d[0]}.${d.slice(1, 5)}.${d.slice(5, 7)}.${d.slice(7)}` : nbs;
  const formatos = [...new Set([nbs, pontos, d, ''])]; let ultimo: unknown = null;
  for (const f of formatos) {
    const taxes = { ...corpo.taxes }; if (f) taxes.nbsCode = f; else delete taxes.nbsCode;
    try { const n = await asaas(c, 'POST', '/invoices', { ...corpo, taxes }); if (f !== nbs) await log('asaas nota: NBS ajustado', { digitado: nbs, aceito: f || '(sem NBS: vale o do cadastro do serviço)' }, true); return n; }
    catch (e) { ultimo = e; if (!/NBS/i.test(String((e as any)?.message || e))) throw e; }
  }
  throw ultimo;
}
// ---- Nota fiscal livre: sem boleto, sem fechamento e sem avulsa (Tiago, 19/11/2026) ----
// O tomador é digitado (ou vem do cadastro de uma imobiliária) e fica guardado em portal_notas_livres.
async function clienteDaNota(c: any, t: any) {
  const doc = soDig(t.cpf_cnpj); if (doc.length !== 11 && doc.length !== 14) throw new Error('CPF ou CNPJ do tomador inválido.');
  const dados: any = { name: t.nome, cpfCnpj: doc, email: t.email || undefined, mobilePhone: soDig(t.telefone) || undefined, postalCode: soDig(t.cep) || undefined,
    address: t.endereco || undefined, addressNumber: t.numero || undefined, complement: t.complemento || undefined, province: t.bairro || undefined };
  const achado = await asaas(c, 'GET', '/customers?cpfCnpj=' + doc); const id = achado?.data?.[0]?.id;
  if (id) { await asaas(c, 'POST', '/customers/' + id, dados); return id; }
  return (await asaas(c, 'POST', '/customers', dados)).id;
}
async function notaLivre(c: any, reg: any) {
  if (!c.nf_ativo) throw new Error('Nota fiscal desligada em Configurações.');
  if (!c.nf_servico_nome || (!c.nf_servico_id && !c.nf_servico_codigo)) throw new Error('Configure o serviço da nota fiscal em Configurações → Cobrança pelo Asaas.');
  const t = reg.tomador || {};
  if (!String(t.nome || '').trim()) throw new Error('Informe o nome do tomador.');
  if (!t.cep || !t.endereco || !t.numero) throw new Error('Falta o endereço do tomador (CEP, rua e número) para emitir a nota fiscal.');
  const valor = Math.round(Number(reg.valor) * 100) / 100; if (!(valor > 0)) throw new Error('Informe o valor da nota.');
  const corpo: any = { customer: await clienteDaNota(c, t), serviceDescription: String(reg.descricao || '').slice(0, 1000), observations: reg.obs || c.nf_obs || '', value: valor, deductions: 0,
    effectiveDate: dia(new Date()), municipalServiceName: c.nf_servico_nome, externalReference: 'nf|' + reg.id, taxes: impostos(c) };
  if (c.nf_servico_id) corpo.municipalServiceId = c.nf_servico_id; else { corpo.municipalServiceId = null; corpo.municipalServiceCode = c.nf_servico_codigo; }
  const n = await criarNota(c, corpo);
  let st = n.status; try { const a = await asaas(c, 'POST', '/invoices/' + n.id + '/authorize'); st = a.status || st; } catch { /* fica agendada para hoje */ }
  const agora = new Date().toISOString();
  const nf = { id: n.id, status: st, criado_em: agora, pdf: n.pdfUrl || null, numero: n.number || null, valor, historico: [...(reg.nota_fiscal?.historico || []), { em: agora, ev: 'NOTA_PEDIDA' }].slice(-30) };
  await db.from('portal_notas_livres').update({ nota_fiscal: nf, atualizado: agora }).eq('id', reg.id);
  return nf;
}
async function clienteAsaas(c: any, im: any) {
  if (im.asaas_cliente) return im.asaas_cliente;
  const achado = await asaas(c, 'GET', '/customers?cpfCnpj=' + soDig(im.cnpj));
  let cliente = achado?.data?.[0]?.id;
  if (!cliente) cliente = (await asaas(c, 'POST', '/customers', { name: im.nome, cpfCnpj: soDig(im.cnpj), email: im.email_fin || undefined, externalReference: im.id })).id;
  await db.from('portal_imobiliarias').update({ asaas_cliente: cliente }).eq('id', im.id);
  return cliente;
}

// pendências antigas (débitos em aberto): à vista (boleto/Pix/cartão) ou parcelado no cartão
async function pagarPendencia(c: any, imobId: string, valor: number, forma: string, parcelas: number, quem: string, cnpj?: string) {
  const { data: im } = await db.from('portal_imobiliarias').select('id,nome,cnpj,email_fin,asaas_cliente').eq('id', imobId).maybeSingle();
  if (!im) throw new Error('Imobiliária não encontrada');
  if (!im.cnpj && cnpj) { const d = soDig(cnpj); if (d.length !== 14 && d.length !== 11) throw new Error('CNPJ inválido'); await db.from('portal_imobiliarias').update({ cnpj: d }).eq('id', imobId); im.cnpj = d; }
  if (!im.cnpj) throw new Error('Informe o CNPJ da imobiliária para gerar a cobrança.');
  const { data: ls } = await db.from('portal_pendencias').select('tipo,valor').eq('imob_id', imobId);
  const aberto = Math.round((ls || []).reduce((t: number, x: any) => t + (x.tipo === 'debito' ? 1 : -1) * Number(x.valor), 0) * 100) / 100;
  const { data: abertas } = await db.from('portal_pend_cobrancas').select('valor').eq('imob_id', imobId).eq('status', 'PENDING');
  const reservado = (abertas || []).reduce((t: number, x: any) => t + Number(x.valor), 0);
  valor = Math.round(Number(valor) * 100) / 100;
  if (!(valor >= 5)) throw new Error('Valor mínimo R$ 5,00');
  if (valor > aberto - reservado + 0.009) throw new Error(`O valor passa do que está em aberto (R$ ${(aberto - reservado).toFixed(2).replace('.', ',')}${reservado ? ', descontando cobranças já geradas' : ''}).`);
  parcelas = forma === 'CREDIT_CARD' ? Math.max(1, Math.min(Number(c.pend_max_parcelas || 12), Math.floor(Number(parcelas) || 1))) : 1;
  if (forma === 'CREDIT_CARD' && parcelas > 1 && valor / parcelas < 5) throw new Error('Cada parcela precisa ser de pelo menos R$ 5,00');
  const cliente = await clienteAsaas(c, im);
  const { data: reg, error } = await db.from('portal_pend_cobrancas').insert({ imob_id: imobId, valor, forma, parcelas, criado_por: quem }).select('id').single();
  if (error) throw new Error(error.message);
  const venc = new Date(Date.now() + (c.dias_vencimento || 5) * 864e5);
  const corpo: any = { customer: cliente, billingType: forma === 'CREDIT_CARD' ? 'CREDIT_CARD' : 'UNDEFINED', dueDate: dia(venc), externalReference: 'pend|' + reg.id,
    description: 'Renova Vistorias · pagamento de pendências' + (parcelas > 1 ? ` (${parcelas}x no cartão)` : '') };
  if (parcelas > 1) { corpo.installmentCount = parcelas; corpo.totalValue = valor; } else { corpo.value = valor; corpo.fine = { value: Number(c.multa_pct || 0) }; corpo.interest = { value: Number(c.juros_mes_pct || 0) }; }
  let p: any; try { p = await asaas(c, 'POST', '/payments', corpo); } catch (e) { await db.from('portal_pend_cobrancas').delete().eq('id', reg.id); throw e; }
  const up = { asaas_id: p.id, parcelamento_id: p.installment || null, link: p.invoiceUrl, status: 'PENDING', atualizado: new Date().toISOString() };
  await db.from('portal_pend_cobrancas').update(up).eq('id', reg.id);
  await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `${im.nome}: cobrança de pendências gerada`, p_texto: `R$ ${valor.toFixed(2).replace('.', ',')} · ${parcelas > 1 ? parcelas + 'x no cartão' : 'à vista'} · por ${quem}`, p_tab: 'pendencias', p_ref: imobId });
  await log('pendência: cobrança gerada ' + imobId, { id: reg.id, valor, forma, parcelas, asaas: p.id }, true);
  return { id: reg.id, ...up };
}

/** Vencimento do fechamento do mês (Tiago, 28/11/2026): dia 12 (portal_cobranca_cfg.dia_vencimento) do mês em que a
 *  imobiliária aprova; aprovado no dia 12 ou depois, 5 dias após aprovar (dias_vencimento). Data de Brasília. */
export function vencimentoFechamento(c: any, agora = new Date()): Date {
  const br = new Date(agora.getTime() - 3 * 3600e3);
  const diaFixo = Math.min(28, Math.max(1, Number(c.dia_vencimento || 12)));
  if (br.getUTCDate() < diaFixo) return new Date(Date.UTC(br.getUTCFullYear(), br.getUTCMonth(), diaFixo, 15));
  return new Date(agora.getTime() + (Number(c.dias_vencimento) || 5) * 864e5);
}

async function cobrarLote(c: any, mes: string, imobId: string, totalCliente?: number) {
  const [{ data: lote }, { data: im }] = await Promise.all([
    db.from('portal_lotes').select('*').eq('mes', mes).eq('imob_id', imobId).maybeSingle(),
    db.from('portal_imobiliarias').select('id,nome,cnpj,email_fin,asaas_cliente').eq('id', imobId).maybeSingle()]);
  if (!lote) throw new Error('Fechamento não encontrado');
  if (lote.pix && !lote.recebido) throw new Error('Este fechamento já tem um Pix direto gerado. Cancele o Pix antes de gerar o boleto no Asaas.');
  if (lote.cobranca?.id && !['DELETED', 'REFUNDED', 'CANCELADA'].includes(lote.cobranca.status)) return { ja: true, cobranca: lote.cobranca };
  if (!im?.cnpj) throw new Error(`Cadastre o CNPJ de ${im?.nome || imobId} (Tabela de preços → dados de cobrança).`);
  const total = Number(totalCliente ?? (Number(lote.total) - Number(lote.desconto_portal || 0))); if (!(total > 0)) throw new Error('Fechamento sem valor total');
  const cliente = await clienteAsaas(c, im);
  const comNota = !!(c.nf_ativo && lote.quer_nota);
  const taxa = Number(c.taxa_emissao || 0) + (comNota ? Number(c.taxa_nota || 0) : 0); const venc = vencimentoFechamento(c);
  const p = await asaas(c, 'POST', '/payments', {
    customer: cliente, billingType: c.forma || 'UNDEFINED', value: Math.round((total + taxa) * 100) / 100, dueDate: dia(venc),
    description: String(c.descricao || 'Vistorias · {mes}').replace('{mes}', mesTxt(mes)) + (taxa ? ` (inclui ${c.taxa_rotulo}: R$ ${taxa.toFixed(2).replace('.', ',')})` : '') + (Number(lote.desconto_portal) > 0 ? ` · desconto${lote.desconto_pct ? ' de ' + String(lote.desconto_pct).replace('.', ',') + '%' : ''} já aplicado: R$ ${Number(lote.desconto_portal).toFixed(2).replace('.', ',')}${lote.desconto_motivo ? ' (' + lote.desconto_motivo + ')' : ''}` : ''),
    externalReference: mes + '|' + imobId, fine: { value: Number(c.multa_pct || 0) }, interest: { value: Number(c.juros_mes_pct || 0) } });
  const cob = { id: p.id, status: p.status, valor: p.value, taxa, com_nota: comNota, vencimento: p.dueDate, link: p.invoiceUrl, boleto: p.bankSlipUrl || null, ambiente: c.ambiente, criado_em: new Date().toISOString(), historico: [{ em: new Date().toISOString(), ev: 'CRIADA' }] };
  await db.from('portal_lotes').update({ cobranca: cob }).eq('mes', mes).eq('imob_id', imobId);
  if (comNota && c.nf_quando === 'criacao') { try { await emitirNota(c, mes, imobId, cob); } catch (e) { await falhaNota(mes, imobId, im.nome, e); } }
  await db.rpc('portal_notificar', { p_para: 'imob:' + imobId, p_titulo: `Cobrança de ${mesTxt(mes)} disponível`, p_texto: `Valor R$ ${Number(p.value).toFixed(2).replace('.', ',')} · vencimento ${p.dueDate.split('-').reverse().join('/')}. Boleto e Pix no link do portal (Financeiro).`, p_tab: 'financeiro', p_ref: mes });
  await log('cobrança criada ' + imobId, { mes, cobranca: cob }, true);
  return { cobranca: cob };
}

async function falhaNota(mes: string, imobId: string, nome: string, e: unknown, semBoleto = false) {
  const erro = String((e as any)?.message || e).replace(/^Asaas: /, '').slice(0, 300); const agora = new Date().toISOString();
  await db.from('portal_lotes').update({ nota_fiscal: { status: 'ERRO', erro, em: agora, ...(semBoleto ? { sem_boleto: true } : {}), historico: [{ em: agora, ev: 'INVOICE_ERROR' }] } }).eq('mes', mes).eq('imob_id', imobId);
  await log('erro nota fiscal ' + imobId, { mes, erro }, false);
  await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Nota fiscal não saiu · ${nome || imobId} · ${mesTxt(mes)}`, p_texto: erro, p_tab: 'cobrancas', p_ref: mes + '|' + imobId });
  if (/endere|CEP/i.test(erro)) await db.rpc('portal_notificar', { p_para: 'imob:' + imobId, p_titulo: 'Complete o endereço para a nota fiscal', p_texto: `Para emitirmos a nota de ${mesTxt(mes)}, informe o endereço (CEP, rua e número) no Financeiro do portal. A nota sai sozinha logo depois.`, p_tab: 'financeiro', p_ref: mes });
}

// nota fiscal (NFS-e) pelo Asaas: ligada à cobrança ou, sem boleto (crédito antecipado, Pix direto), avulsa para o cliente
async function emitirNota(c: any, mes: string, imobId: string, cob: any, valorSemBoleto?: number) {
  const { data: l } = await db.from('portal_lotes').select('nota_fiscal,total,desconto_portal,pix').eq('mes', mes).eq('imob_id', imobId).maybeSingle();
  if (l?.nota_fiscal?.id && !['ERROR', 'CANCELED', 'ERRO'].includes(l.nota_fiscal.status)) return l.nota_fiscal;
  const hist0 = l?.nota_fiscal?.historico || [];
  if (!c.nf_servico_nome || (!c.nf_servico_id && !c.nf_servico_codigo)) throw new Error('Configure o serviço da nota fiscal em Configurações → Cobrança pelo Asaas.');
  const { data: im } = await db.from('portal_imobiliarias').select('id,nome,cnpj,email_fin,asaas_cliente,cep,endereco,numero,complemento,bairro').eq('id', imobId).maybeSingle();
  if (!im?.cep || !im?.endereco || !im?.numero) throw new Error('Falta o endereço da imobiliária (CEP, rua e número) para emitir a nota fiscal.');
  const semBoleto = !cob?.id; let valor = Number(cob?.valor);
  if (semBoleto) {
    if (!im.cnpj) throw new Error(`Cadastre o CNPJ de ${im.nome || imobId} para emitir a nota fiscal.`);
    valor = Math.round(Number(valorSemBoleto ?? l?.pix?.valor ?? (Number(l?.total) - Number(l?.desconto_portal || 0))) * 100) / 100;
    if (!(valor > 0)) throw new Error('Fechamento sem valor para a nota fiscal.');
    im.asaas_cliente = await clienteAsaas(c, im);
  }
  if (im.asaas_cliente) await asaas(c, 'POST', '/customers/' + im.asaas_cliente, { postalCode: soDig(im.cep), address: im.endereco, addressNumber: im.numero, complement: im.complemento || undefined, province: im.bairro || undefined });
  const hoje = dia(new Date());
  const corpo: any = { ...(semBoleto ? { customer: im.asaas_cliente } : { payment: cob.id }), serviceDescription: String(c.nf_descricao || 'Vistorias imobiliárias · {mes}').replace('{mes}', mesTxt(mes)), observations: c.nf_obs || '',
    value: valor, deductions: 0, effectiveDate: hoje, municipalServiceName: c.nf_servico_nome, externalReference: mes + '|' + imobId,
    taxes: impostos(c) };
  if (c.nf_servico_id) corpo.municipalServiceId = c.nf_servico_id; else { corpo.municipalServiceId = null; corpo.municipalServiceCode = c.nf_servico_codigo; }
  const n = await criarNota(c, corpo);
  let st = n.status; try { const a = await asaas(c, 'POST', '/invoices/' + n.id + '/authorize'); st = a.status || st; } catch { /* fica agendada para hoje */ }
  const nf = { id: n.id, status: st, criado_em: new Date().toISOString(), pdf: n.pdfUrl || null, numero: n.number || null, ...(semBoleto ? { sem_boleto: true, valor } : {}), historico: [...hist0, { em: new Date().toISOString(), ev: 'NOTA_PEDIDA' }].slice(-30) };
  await db.from('portal_lotes').update({ nota_fiscal: nf }).eq('mes', mes).eq('imob_id', imobId);
  await log('nota fiscal pedida ' + imobId, { mes, nota: nf }, true);
  return nf;
}



/* ===================== CONCILIAÇÃO: extrato do Asaas × contas a pagar e receber ===================== */
// Dá baixa sozinho só quando bate exato: mesmo valor (centavos), mesmo sentido (saída = pagar, entrada = receber),
// data até 5 dias do vencimento e um único candidato dos dois lados. O resto fica para a pessoa conferir.
async function conciliar(c: any) {
  const hoje = new Date(), ini = new Date(hoje.getTime() - 35 * 864e5);
  const txs: any[] = []; for (let off = 0; off < 2000; off += 100) { const j = await asaas(c, 'GET', `/financialTransactions?startDate=${dia(ini)}&finishDate=${dia(hoje)}&limit=100&offset=${off}`); txs.push(...(j?.data || [])); if (!j?.hasMore) break; }
  const { data: fin } = await db.from('portal_financeiro').select('*');
  const usados = new Set((fin || []).map((f: any) => f.asaas_tx).filter(Boolean));
  const dd = (a: string, b: string) => Math.abs((new Date(a + 'T12:00:00Z').getTime() - new Date(b + 'T12:00:00Z').getTime()) / 864e5);
  const lim = dia(new Date(hoje.getTime() + 5 * 864e5)), lim0 = dia(new Date(ini.getTime() - 5 * 864e5));
  // itens em aberto: lançamentos avulsos + ocorrências mensais (recorrentes) ainda não quitadas
  const quit = new Set((fin || []).map((f: any) => f.chave).filter(Boolean));
  const itens: any[] = [];
  for (const f of fin || []) {
    if (String(f.chave || '').startsWith('rep|') || String(f.chave || '').startsWith('rec|')) continue;
    if (!f.recorrente) { if (!f.pago_em && f.vencimento && f.vencimento >= lim0 && f.vencimento <= lim) itens.push({ f, venc: f.vencimento, valor: Number(f.valor), tipo: f.tipo }); continue; }
    if (!f.vencimento) continue; const d = f.vencimento.slice(8, 10);
    for (const m of [dia(ini).slice(0, 7), dia(hoje).slice(0, 7)].filter((x, i, a) => a.indexOf(x) === i)) {
      const k = 'rec|' + f.id + '|' + m; const ult = new Date(Date.UTC(+m.slice(0, 4), +m.slice(5, 7), 0)).getUTCDate(); const venc = m + '-' + String(Math.min(+d, ult)).padStart(2, '0');
      if (quit.has(k) || venc < f.vencimento || (f.rec_ate && venc > f.rec_ate) || venc < lim0 || venc > lim) continue;
      itens.push({ f, rec: true, chave: k, venc, valor: Number(f.valor), tipo: f.tipo });
    }
  }
  const cand = (it: any) => txs.filter((t: any) => !usados.has(t.id) && Math.abs(Math.abs(Number(t.value)) - it.valor) < 0.005 && (it.tipo === 'pagar' ? Number(t.value) < 0 : Number(t.value) > 0) && dd(String(t.date).slice(0, 10), it.venc) <= 5);
  const feitos: any[] = [];
  for (const it of itens) {
    const cs = cand(it); if (cs.length !== 1) continue; const t = cs[0];
    if (itens.filter((o) => o !== it && cand(o).some((x: any) => x.id === t.id)).length) continue; // outro item disputa a mesma transação: deixa para a pessoa
    const pago = String(t.date).slice(0, 10), obs = `Baixa automática pelo extrato do Asaas em ${pago.split('-').reverse().join('/')}: ${String(t.description || '').slice(0, 80)}`;
    const r = it.rec
      ? await db.from('portal_financeiro').insert({ chave: it.chave, tipo: it.tipo, descricao: it.f.descricao, categoria: it.f.categoria, valor: it.valor, vencimento: it.venc, pago_em: pago, obs, asaas_tx: t.id, criado_por: 'conciliação Asaas' })
      : await db.from('portal_financeiro').update({ pago_em: pago, asaas_tx: t.id, obs: [it.f.obs, obs].filter(Boolean).join(' · ') }).eq('id', it.f.id).is('pago_em', null);
    if (r.error) continue;
    usados.add(t.id); feitos.push({ desc: it.f.descricao, valor: it.valor, tipo: it.tipo, data: pago });
  }
  await db.from('portal_cobranca_cfg').update({ conc_em: new Date().toISOString() }).eq('id', 1);
  if (feitos.length) {
    await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `${feitos.length} conta${feitos.length > 1 ? 's' : ''} baixada${feitos.length > 1 ? 's' : ''} pelo extrato do Asaas`, p_texto: feitos.slice(0, 4).map((x) => `${x.desc} R$ ${x.valor.toFixed(2).replace('.', ',')}`).join(' · '), p_tab: 'contas', p_ref: null });
    await log('conciliação Asaas', { baixas: feitos }, true);
  }
  return { baixas: feitos, transacoes: txs.length, abertos: itens.length };
}

/* ===================== VISTORIAS AVULSAS (clientes particulares, ambiente Renova Vistorias) ===================== */
const TIPO_TXT: Record<string, string> = { ENTRADA: 'entrada', SAIDA: 'saída', REVISTORIA: 'revistoria', CONSTATACAO: 'constatação' };
const fmtD = (s: string) => String(s || '').slice(0, 10).split('-').reverse().join('/');
function resumoAvulsa(av: any) {
  const vs = Array.isArray(av.vistorias) ? av.vistorias : [];
  const det = vs.map((v: any) => `vistoria de ${TIPO_TXT[v.tipo] || String(v.tipo || '').toLowerCase()}${v.frustrada ? ' (frustrada)' : ''} · ${String(v.imovel || '').replace(/^\d+\s*-\s*(COD\s*)?\d+\s*-\s*/i, '')} · ${fmtD(v.inicio)}`).join('; ');
  return (av.descricao || 'Vistoria imobiliária') + (det ? ' — ' + det : '');
}
async function clienteAvulso(c: any, cl: any) {
  const doc = soDig(cl.cpf_cnpj); if (doc.length !== 11 && doc.length !== 14) throw new Error('CPF ou CNPJ do cliente inválido.');
  const dados: any = { name: cl.nome, cpfCnpj: doc, email: cl.email || undefined, mobilePhone: soDig(cl.telefone) || undefined, postalCode: soDig(cl.cep) || undefined,
    address: cl.endereco || undefined, addressNumber: cl.numero || undefined, complement: cl.complemento || undefined, province: cl.bairro || undefined, externalReference: 'avulso|' + cl.id, notificationDisabled: false };
  let id = cl.asaas_cliente;
  if (!id) { const achado = await asaas(c, 'GET', '/customers?cpfCnpj=' + doc); id = achado?.data?.[0]?.id; }
  if (id) await asaas(c, 'POST', '/customers/' + id, dados); else id = (await asaas(c, 'POST', '/customers', dados)).id;
  if (id !== cl.asaas_cliente) await db.from('portal_clientes_avulsos').update({ asaas_cliente: id }).eq('id', cl.id);
  return id;
}
async function lerAvulsa(id: number) {
  const { data: av } = await db.from('portal_avulsas').select('*').eq('id', id).maybeSingle(); if (!av) throw new Error('Avulsa não encontrada');
  const { data: cl } = await db.from('portal_clientes_avulsos').select('*').eq('id', av.cliente_id).maybeSingle(); if (!cl) throw new Error('Cliente da avulsa não encontrado');
  return { av, cl };
}
async function notaAvulsa(c: any, av: any, cl: any, cob: any) {
  if (av.nota_fiscal?.id && !['ERROR', 'CANCELED', 'ERRO'].includes(av.nota_fiscal.status)) return av.nota_fiscal;
  if (!c.nf_servico_nome || (!c.nf_servico_id && !c.nf_servico_codigo)) throw new Error('Configure o serviço da nota fiscal em Configurações → Cobrança pelo Asaas.');
  if (!cl.cep || !cl.endereco || !cl.numero) throw new Error('Falta o endereço do cliente (CEP, rua e número) para emitir a nota fiscal.');
  const semBoleto = !cob?.id; const valor = semBoleto ? Math.round(Number(av.valor) * 100) / 100 : Number(cob.valor);
  if (semBoleto && !(valor > 0)) throw new Error('Avulsa sem valor para a nota fiscal.');
  const corpo: any = { ...(semBoleto ? { customer: await clienteAvulso(c, cl) } : { payment: cob.id }), serviceDescription: resumoAvulsa(av).slice(0, 1000), observations: c.nf_obs || '', value: valor, deductions: 0, effectiveDate: dia(new Date()),
    municipalServiceName: c.nf_servico_nome, externalReference: 'avulsa|' + av.id,
    taxes: impostos(c) };
  if (c.nf_servico_id) corpo.municipalServiceId = c.nf_servico_id; else { corpo.municipalServiceId = null; corpo.municipalServiceCode = c.nf_servico_codigo; }
  const n = await criarNota(c, corpo);
  let st = n.status; try { const a = await asaas(c, 'POST', '/invoices/' + n.id + '/authorize'); st = a.status || st; } catch { /* fica agendada para hoje */ }
  const nf = { id: n.id, status: st, criado_em: new Date().toISOString(), pdf: n.pdfUrl || null, numero: n.number || null, ...(semBoleto ? { sem_boleto: true, valor } : {}), historico: [...(av.nota_fiscal?.historico || []), { em: new Date().toISOString(), ev: 'NOTA_PEDIDA' }].slice(-30) };
  await db.from('portal_avulsas').update({ nota_fiscal: nf, atualizado: new Date().toISOString() }).eq('id', av.id);
  return nf;
}
async function cobrarAvulsa(c: any, id: number, quem: string) {
  const { av, cl } = await lerAvulsa(id);
  if (av.cobranca?.id && !['DELETED', 'REFUNDED'].includes(av.cobranca.status)) return { ja: true, cobranca: av.cobranca, nota_fiscal: av.nota_fiscal };
  const valor = Math.round(Number(av.valor) * 100) / 100; if (!(valor >= 5)) throw new Error('Valor mínimo R$ 5,00');
  const comNota = !!(c.nf_ativo && av.quer_nota);
  if (comNota && (!cl.cep || !cl.endereco || !cl.numero)) throw new Error('Para emitir a nota fiscal, preencha o endereço do cliente (CEP, rua e número).');
  const cliente = await clienteAvulso(c, cl);
  const hoje = dia(new Date()); let venc = av.vencimento ? String(av.vencimento).slice(0, 10) : dia(new Date(Date.now() + (c.dias_vencimento || 5) * 864e5)); if (venc < hoje) venc = hoje;
  const p = await asaas(c, 'POST', '/payments', { customer: cliente, billingType: c.forma || 'UNDEFINED', value: valor, dueDate: venc, description: resumoAvulsa(av).slice(0, 500),
    externalReference: 'avulsa|' + av.id, fine: { value: Number(c.multa_pct || 0) }, interest: { value: Number(c.juros_mes_pct || 0) } });
  const cob = { id: p.id, status: p.status, valor: p.value, com_nota: comNota, vencimento: p.dueDate, link: p.invoiceUrl, boleto: p.bankSlipUrl || null, ambiente: c.ambiente, criado_em: new Date().toISOString(), criado_por: quem, historico: [{ em: new Date().toISOString(), ev: 'CRIADA' }] };
  await db.from('portal_avulsas').update({ cobranca: cob, status: 'cobrada', vencimento: p.dueDate, atualizado: new Date().toISOString() }).eq('id', av.id);
  let nota: any = null;
  if (comNota) {
    try { nota = await notaAvulsa(c, { ...av, cobranca: cob }, cl, cob); }
    catch (e) { const erro = String((e as any)?.message || e).replace(/^Asaas: /, '').slice(0, 300); nota = { status: 'ERRO', erro, em: new Date().toISOString() };
      await db.from('portal_avulsas').update({ nota_fiscal: nota }).eq('id', av.id); await log('erro nota avulsa ' + av.id, { erro }, false); }
  }
  await log('avulsa cobrada ' + av.id, { cliente: cl.id, valor, cobranca: p.id, nota: nota?.id || nota?.status || null }, true);
  return { cobranca: cob, nota_fiscal: nota };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: H });
  if (req.method !== 'POST') return res({ ok: false }, 405);
  let b: any = {}; try { b = await req.json(); } catch { return res({ ok: false, motivo: 'JSON inválido' }, 400); }
  try {
    // 1a) webhook do Asaas: notas fiscais
    if (b.event && b.invoice) {
      const tok = Deno.env.get('ASAAS_WEBHOOK_TOKEN');
      if (!tok || req.headers.get('asaas-access-token') !== tok) return res({ ok: false }, 401);
      const inv = b.invoice; const { data: ls } = await db.from('portal_lotes').select('mes,imob_id,nota_fiscal').eq('nota_fiscal->>id', inv.id).limit(1);
      const l = ls?.[0];
      if (!l) { // nota de vistoria avulsa?
        const { data: avs } = await db.from('portal_avulsas').select('id,nota_fiscal').eq('nota_fiscal->>id', inv.id).limit(1);
        const av = avs?.[0];
        if (!av) { // nota livre (sem vínculo)?
          const { data: nls } = await db.from('portal_notas_livres').select('id,nota_fiscal,tomador').eq('nota_fiscal->>id', inv.id).limit(1);
          const nl = nls?.[0]; if (!nl) return res({ ok: true, ignorado: true });
          const agora = new Date().toISOString();
          const nfl = { ...nl.nota_fiscal, status: inv.status, pdf: inv.pdfUrl || nl.nota_fiscal.pdf || null, xml: inv.xmlUrl || null, numero: inv.number || nl.nota_fiscal.numero || null, erro: inv.statusDescription || null, atualizado: agora, historico: [...(nl.nota_fiscal.historico || []), { em: agora, ev: b.event }].slice(-30) };
          await db.from('portal_notas_livres').update({ nota_fiscal: nfl, atualizado: agora }).eq('id', nl.id);
          if (b.event === 'INVOICE_ERROR') await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Erro na nota fiscal de ${String(nl.tomador?.nome || 'tomador').slice(0, 60)}`, p_texto: String(inv.statusDescription || 'Veja no Asaas.').slice(0, 200), p_tab: 'nfs', p_ref: String(nl.id) });
          await log('asaas nota livre ' + b.event, { nota_livre: nl.id, nota: inv.id, status: inv.status }, b.event !== 'INVOICE_ERROR');
          return res({ ok: true });
        }
        const nf = { ...av.nota_fiscal, status: inv.status, pdf: inv.pdfUrl || av.nota_fiscal.pdf || null, xml: inv.xmlUrl || null, numero: inv.number || av.nota_fiscal.numero || null, erro: inv.statusDescription || null, atualizado: new Date().toISOString(), historico: [...(av.nota_fiscal.historico || []), { em: new Date().toISOString(), ev: b.event }].slice(-30) };
        await db.from('portal_avulsas').update({ nota_fiscal: nf, atualizado: new Date().toISOString() }).eq('id', av.id);
        if (b.event === 'INVOICE_ERROR') await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Erro na nota fiscal da avulsa nº ${av.id}`, p_texto: String(inv.statusDescription || 'Veja no Asaas.').slice(0, 200), p_tab: 'avulsas', p_ref: String(av.id) });
        await log('asaas avulsa ' + b.event, { avulsa: av.id, nota: inv.id, status: inv.status }, b.event !== 'INVOICE_ERROR');
        return res({ ok: true });
      }
      const nf = { ...l.nota_fiscal, status: inv.status, pdf: inv.pdfUrl || l.nota_fiscal.pdf || null, xml: inv.xmlUrl || null, numero: inv.number || l.nota_fiscal.numero || null, erro: inv.statusDescription || null, atualizado: new Date().toISOString(), historico: [...(l.nota_fiscal.historico || []), { em: new Date().toISOString(), ev: b.event }].slice(-30) };
      await db.from('portal_lotes').update({ nota_fiscal: nf }).eq('mes', l.mes).eq('imob_id', l.imob_id);
      if (b.event === 'INVOICE_AUTHORIZED') await db.rpc('portal_notificar', { p_para: 'imob:' + l.imob_id, p_titulo: `Nota fiscal de ${mesTxt(l.mes)} emitida`, p_texto: 'A nota fiscal está disponível no Financeiro do portal.', p_tab: 'financeiro', p_ref: l.mes });
      if (b.event === 'INVOICE_ERROR') await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Erro na nota fiscal · ${l.imob_id} · ${mesTxt(l.mes)}`, p_texto: String(inv.statusDescription || 'Veja no Asaas.').slice(0, 200), p_tab: 'fechamentos', p_ref: l.mes + '|' + l.imob_id });
      await log('asaas ' + b.event, { mes: l.mes, imob: l.imob_id, nota: inv.id, status: inv.status }, b.event !== 'INVOICE_ERROR');
      return res({ ok: true });
    }
    // 1b) webhook do Asaas: transferências (repasse dos vistoriadores por Pix)
    if (b.event && b.transfer) {
      const tok = Deno.env.get('ASAAS_WEBHOOK_TOKEN');
      if (!tok || req.headers.get('asaas-access-token') !== tok) return res({ ok: false }, 401);
      const tr = b.transfer; const { data: rms } = await db.from('portal_repasses_mes').select('*').eq('pagamento->>id', tr.id).limit(1);
      const rm = rms?.[0]; if (!rm) return res({ ok: true, ignorado: true });
      const pg = { ...rm.pagamento, status: tr.status, atualizado: new Date().toISOString(), falha: tr.failReason || null, comprovante: tr.transactionReceiptUrl || rm.pagamento?.comprovante || null, historico: [...(rm.pagamento?.historico || []), { em: new Date().toISOString(), ev: b.event }].slice(-20) };
      const up: any = { pagamento: pg, atualizado: new Date().toISOString() };
      if (tr.status === 'DONE') { up.status = 'pago'; up.pago_em = (tr.effectiveDate || tr.transferDate || dia(new Date())).slice(0, 10); }
      await db.from('portal_repasses_mes').update(up).eq('membro_email', rm.membro_email).eq('mes', rm.mes);
      if (tr.status === 'DONE') await db.rpc('portal_notificar', { p_para: 'vist:' + rm.membro_email, p_titulo: `Repasse de ${mesTxt(rm.mes)} pago`, p_texto: `R$ ${Number(tr.value).toFixed(2).replace('.', ',')} enviado por Pix.`, p_tab: 'vfin', p_ref: rm.mes });
      if (['FAILED', 'CANCELLED'].includes(tr.status)) await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Pix do repasse não saiu · ${rm.membro_email}`, p_texto: String(tr.failReason || tr.status).slice(0, 200), p_tab: 'repasses', p_ref: rm.mes });
      await log('asaas repasse ' + b.event, { membro: rm.membro_email, mes: rm.mes, transferencia: tr.id, status: tr.status }, !['FAILED', 'CANCELLED'].includes(tr.status));
      return res({ ok: true });
    }
    // 1) webhook do Asaas: cobranças
    if (b.event && b.payment) {
      const tok = Deno.env.get('ASAAS_WEBHOOK_TOKEN');
      if (!tok || req.headers.get('asaas-access-token') !== tok) return res({ ok: false }, 401);
      const pay = b.payment;
      if (String(pay.externalReference || '').startsWith('pend|')) {
        const pid = Number(String(pay.externalReference).split('|')[1]);
        const { data: pc } = await db.from('portal_pend_cobrancas').select('*').eq('id', pid).maybeSingle();
        if (!pc) return res({ ok: true, ignorado: true });
        const pago = ['PAYMENT_RECEIVED', 'PAYMENT_CONFIRMED', 'PAYMENT_RECEIVED_IN_CASH'].includes(b.event);
        if (pago) {
          const ref = pay.installmentNumber ? `Pagamento pelo portal · parcela ${pay.installmentNumber}/${pc.parcelas}` : 'Pagamento pelo portal';
          await db.from('portal_pendencias').upsert({ imob_id: pc.imob_id, tipo: 'pagamento', referencia: ref, valor: pay.value, data: (pay.paymentDate || pay.clientPaymentDate || pay.confirmedDate || dia(new Date())).slice(0, 10), asaas_id: pay.id, origem: 'asaas' }, { onConflict: 'asaas_id', ignoreDuplicates: true });
        }
        if (['PAYMENT_REFUNDED', 'PAYMENT_DELETED'].includes(b.event)) await db.from('portal_pendencias').delete().eq('asaas_id', pay.id);
        const st = pago ? 'RECEIVED' : b.event === 'PAYMENT_OVERDUE' ? 'OVERDUE' : b.event === 'PAYMENT_DELETED' ? 'DELETED' : b.event === 'PAYMENT_REFUNDED' ? 'REFUNDED' : pc.status;
        await db.from('portal_pend_cobrancas').update({ status: st, atualizado: new Date().toISOString() }).eq('id', pid);
        if (pago && (!pay.installmentNumber || pay.installmentNumber === 1)) { const { data: im } = await db.from('portal_imobiliarias').select('nome').eq('id', pc.imob_id).maybeSingle(); await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Pendência paga · ${im?.nome || pc.imob_id}`, p_texto: `R$ ${Number(pc.valor).toFixed(2).replace('.', ',')}${pc.parcelas > 1 ? ' em ' + pc.parcelas + 'x no cartão' : ''} · baixa automática`, p_tab: 'pendencias', p_ref: pc.imob_id }); await db.rpc('portal_notificar', { p_para: 'imob:' + pc.imob_id, p_titulo: 'Pagamento recebido', p_texto: 'Obrigado! O pagamento das pendências já foi abatido no portal.', p_tab: 'pendencias', p_ref: null }); }
        await log('asaas pendência ' + b.event, { id: pid, pagamento: pay.id, valor: pay.value }, true);
        return res({ ok: true });
      }
      if (String(pay.externalReference || '').startsWith('avulsa|')) {
        const aid = Number(String(pay.externalReference).split('|')[1]);
        const { data: av } = await db.from('portal_avulsas').select('id,cobranca,status,cliente_id,valor').eq('id', aid).maybeSingle();
        if (!av || av.cobranca?.id !== pay.id) return res({ ok: true, ignorado: true });
        const pago = ['PAYMENT_RECEIVED', 'PAYMENT_CONFIRMED', 'PAYMENT_RECEIVED_IN_CASH'].includes(b.event);
        const cob = { ...av.cobranca, status: pay.status, atualizado: new Date().toISOString(), pago_em: pay.paymentDate || pay.clientPaymentDate || av.cobranca.pago_em || null, boleto: pay.bankSlipUrl || av.cobranca.boleto || null, historico: [...(av.cobranca.historico || []), { em: new Date().toISOString(), ev: b.event }].slice(-30) };
        const st = pago ? 'paga' : b.event === 'PAYMENT_OVERDUE' ? 'vencida' : ['PAYMENT_DELETED', 'PAYMENT_REFUNDED'].includes(b.event) ? 'cancelada' : av.status;
        await db.from('portal_avulsas').update({ cobranca: cob, status: st, atualizado: new Date().toISOString() }).eq('id', av.id);
        if (pago && av.status !== 'paga') { const { data: cl } = await db.from('portal_clientes_avulsos').select('nome').eq('id', av.cliente_id).maybeSingle(); await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Avulsa paga · ${cl?.nome || 'cliente'}`, p_texto: `R$ ${Number(av.valor).toFixed(2).replace('.', ',')} · baixa automática pelo Asaas`, p_tab: 'avulsas', p_ref: String(av.id) }); }
        await log('asaas avulsa ' + b.event, { avulsa: av.id, pagamento: pay.id, status: pay.status }, true);
        return res({ ok: true });
      }
      const [mes, imob] = String(pay.externalReference || '').split('|');
      if (!mes || !imob) return res({ ok: true, ignorado: true });
      const { data: lote } = await db.from('portal_lotes').select('cobranca,recebido,quer_nota').eq('mes', mes).eq('imob_id', imob).maybeSingle();
      if (!lote || lote.cobranca?.id !== pay.id) return res({ ok: true, ignorado: true });
      const cob = { ...lote.cobranca, status: pay.status, atualizado: new Date().toISOString(), pago_em: pay.paymentDate || pay.clientPaymentDate || lote.cobranca.pago_em || null, boleto: pay.bankSlipUrl || lote.cobranca.boleto || null, historico: [...(lote.cobranca.historico || []), { em: new Date().toISOString(), ev: b.event }].slice(-30) };
      const up: any = { cobranca: cob };
      if (['PAYMENT_RECEIVED', 'PAYMENT_CONFIRMED', 'PAYMENT_RECEIVED_IN_CASH'].includes(b.event) && !lote.recebido) { up.recebido = true; up.recebido_em = (pay.paymentDate || pay.clientPaymentDate || dia(new Date())).slice(0, 10); up.conferido = true; }
      await db.from('portal_lotes').update(up).eq('mes', mes).eq('imob_id', imob);
      if (b.event === 'PAYMENT_OVERDUE') await db.rpc('portal_notificar', { p_para: 'imob:' + imob, p_titulo: `Cobrança de ${mesTxt(mes)} vencida`, p_texto: 'O boleto venceu. O link no portal continua valendo, com multa e juros.', p_tab: 'financeiro', p_ref: mes });
      if (up.recebido && lote.cobranca?.com_nota) { const c2 = await cfg(); if (c2?.nf_ativo && c2.nf_quando === 'pagamento') { try { await emitirNota(c2, mes, imob, cob); } catch (e) { await falhaNota(mes, imob, imob, e); } } }
      if (up.recebido) await db.rpc('portal_notificar', { p_para: 'equipe', p_titulo: `Pagamento recebido · ${imob} · ${mesTxt(mes)}`, p_texto: 'Baixa automática pelo Asaas.', p_tab: 'fechamentos', p_ref: mes + '|' + imob });
      await log('asaas ' + b.event, { mes, imob, pagamento: pay.id, status: pay.status }, true);
      return res({ ok: true });
    }
    const c = await cfg();
    // 2) automático (o script do Drive chama a cada minuto com o token da integração)
    if (b.acao === 'auto') {
      const { data: integ } = await db.from('portal_integracao').select('token').limit(1).maybeSingle();
      if (!integ?.token || b.token !== integ.token) return res({ ok: false }, 401);
      if (!c?.ativo || !c?.automatico || !Deno.env.get('ASAAS_API_KEY')) return res({ ok: true, desligado: true });
      const { data: ls } = await db.from('portal_lotes').select('mes,imob_id,cobranca').eq('aprovado', true).eq('recebido', false).is('cobranca', null).is('pix', null).limit(5);
      const feitos: string[] = []; for (const l of ls || []) { try { await cobrarLote(c, l.mes, l.imob_id); feitos.push(l.imob_id + ' ' + l.mes); } catch (e) { await db.from('portal_lotes').update({ cobranca: { status: 'ERRO', erro: String((e as any).message || e).slice(0, 300), em: new Date().toISOString() } }).eq('mes', l.mes).eq('imob_id', l.imob_id); await log('erro cobrança ' + l.imob_id, { mes: l.mes, erro: String((e as any).message || e) }, false); } }
      // cobranças já geradas com desconto: escreve o desconto na descrição do Asaas (uma vez)
      { const { data: ds } = await db.from('portal_lotes').select('mes,imob_id,cobranca,desconto_portal,desconto_pct,desconto_motivo').gt('desconto_portal', 0).not('cobranca', 'is', null).limit(50);
        for (const l of (ds || []).filter((l: any) => l.cobranca?.id && l.cobranca.status === 'PENDING' && !l.cobranca.desc_desconto).slice(0, 3)) {
          try { const p0 = await asaas(c, 'GET', '/payments/' + l.cobranca.id); const add = ` · desconto${l.desconto_pct ? ' de ' + String(l.desconto_pct).replace('.', ',') + '%' : ''} já aplicado: R$ ${Number(l.desconto_portal).toFixed(2).replace('.', ',')}${l.desconto_motivo ? ' (' + l.desconto_motivo + ')' : ''}`;
            if (!String(p0.description || '').includes('desconto')) await asaas(c, 'POST', '/payments/' + l.cobranca.id, { description: String(p0.description || '') + add });
            await db.from('portal_lotes').update({ cobranca: { ...l.cobranca, desc_desconto: true } }).eq('mes', l.mes).eq('imob_id', l.imob_id); feitos.push('desc ' + l.imob_id);
          } catch (e) { await db.from('portal_lotes').update({ cobranca: { ...l.cobranca, desc_desconto: 'erro' } }).eq('mes', l.mes).eq('imob_id', l.imob_id); await log('erro descrição desconto ' + l.imob_id, { erro: String((e as any).message || e) }, false); } } }
      // notas que falharam: tenta de novo quando o endereço da imobiliária foi preenchido/alterado depois do erro
      if (c.nf_ativo) {
        const { data: ns } = await db.from('portal_lotes').select('mes,imob_id,cobranca,nota_fiscal,recebido').eq('quer_nota', true).not('cobranca', 'is', null).limit(200);
        const cand = (ns || []).filter((l: any) => l.cobranca?.id && l.cobranca?.com_nota && !['DELETED', 'REFUNDED'].includes(l.cobranca.status) && (c.nf_quando === 'criacao' || l.recebido) && (!l.nota_fiscal || l.nota_fiscal.status === 'ERRO'));
        if (cand.length) {
          const { data: ims } = await db.from('portal_imobiliarias').select('id,nome,cep,endereco_em').in('id', [...new Set(cand.map((l: any) => l.imob_id))]);
          const mi = new Map((ims || []).map((i: any) => [i.id, i]));
          for (const l of cand.filter((l: any) => { const i: any = mi.get(l.imob_id); return i?.cep && (!l.nota_fiscal || (i.endereco_em && new Date(i.endereco_em).getTime() > new Date(l.nota_fiscal.em || 0).getTime())); }).slice(0, 3)) {
            try { await emitirNota(c, l.mes, l.imob_id, l.cobranca); feitos.push('nota ' + l.imob_id + ' ' + l.mes); } catch (e) { await falhaNota(l.mes, l.imob_id, (mi.get(l.imob_id) as any)?.nome, e); }
          }
        }
      }
      // nota sem boleto: a imobiliária pediu nota ao aprovar e o fechamento não tem boleto (crédito antecipado ou Pix direto).
      // Crédito: sai ao aprovar. Pix direto: segue "quando emitir" das Configurações (na criação ou depois de recebido).
      // Só fechamentos aprovados a partir de NF_SEM_BOLETO_DESDE: nada de nota retroativa.
      if (c.nf_ativo) {
        const { data: ns } = await db.from('portal_lotes').select('mes,imob_id,nota_fiscal,recebido,pago_credito,pix,aprovado_em').eq('quer_nota', true).eq('aprovado', true).is('cobranca', null).gte('aprovado_em', NF_SEM_BOLETO_DESDE).limit(200);
        const cand = (ns || []).filter((l: any) => (l.pago_credito || (l.pix && (c.nf_quando === 'criacao' || l.recebido))) && (!l.nota_fiscal || (l.nota_fiscal.status === 'ERRO' && l.nota_fiscal.sem_boleto)));
        if (cand.length) {
          const { data: ims } = await db.from('portal_imobiliarias').select('id,nome,cep,endereco_em').in('id', [...new Set(cand.map((l: any) => l.imob_id))]);
          const mi = new Map((ims || []).map((i: any) => [i.id, i]));
          for (const l of cand.filter((l: any) => { const i: any = mi.get(l.imob_id); return !l.nota_fiscal || (i?.endereco_em && new Date(i.endereco_em).getTime() > new Date(l.nota_fiscal.em || 0).getTime()); }).slice(0, 1)) {
            try { await emitirNota(c, l.mes, l.imob_id, null); feitos.push('nota sem boleto ' + l.imob_id + ' ' + l.mes); } catch (e) { await falhaNota(l.mes, l.imob_id, (mi.get(l.imob_id) as any)?.nome, e, true); }
          }
        }
      }
      if (!c.conc_em || Date.now() - new Date(c.conc_em).getTime() > 60 * 60e3) { try { const r = await conciliar(c); if (r.baixas.length) feitos.push('conciliação ' + r.baixas.length); } catch (e) { await db.from('portal_cobranca_cfg').update({ conc_em: new Date().toISOString() }).eq('id', 1); await log('erro conciliação', { erro: String((e as any).message || e) }, false); } }
      return res({ ok: true, feitos });
    }
    // 2b) pendências: a própria imobiliária (administradora) ou a equipe gera a cobrança
    if (b.acao === 'pendencia_pagar' || b.acao === 'pendencia_cancelar') {
      const auth0 = req.headers.get('Authorization') || '';
      const u0 = createClient(URL_SB, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: auth0 } }, auth: { persistSession: false } });
      const [{ data: ehAdm }, { data: minha }, { data: admImob }, { data: eu }] = await Promise.all([u0.rpc('portal_adm'), u0.rpc('portal_minha_imob'), u0.rpc('portal_imob_admin'), u0.auth.getUser()]);
      const imobId = ehAdm ? String(b.imob || '') : (admImob ? minha : null);
      if (!imobId) return res({ ok: false, motivo: 'sem permissão' }, 403);
      if (!c?.ativo || !Deno.env.get('ASAAS_API_KEY')) return res({ ok: false, motivo: 'Pagamento online indisponível no momento. Fale com a Renova.' }, 400);
      if (b.acao === 'pendencia_cancelar') {
        const { data: pc } = await db.from('portal_pend_cobrancas').select('*').eq('id', Number(b.id)).eq('imob_id', imobId).maybeSingle();
        if (!pc || pc.status !== 'PENDING') return res({ ok: false, motivo: 'Essa cobrança não pode mais ser cancelada.' }, 400);
        try { if (pc.parcelamento_id) await asaas(c, 'DELETE', '/installments/' + pc.parcelamento_id); else if (pc.asaas_id) await asaas(c, 'DELETE', '/payments/' + pc.asaas_id); } catch (e) { await log('pendência: erro ao cancelar', { id: pc.id, erro: String((e as any).message || e) }, false); }
        await db.from('portal_pend_cobrancas').update({ status: 'DELETED', atualizado: new Date().toISOString() }).eq('id', pc.id);
        return res({ ok: true });
      }
      const r = await pagarPendencia(c, imobId, Number(b.valor), b.forma === 'CREDIT_CARD' ? 'CREDIT_CARD' : 'UNDEFINED', Number(b.parcelas) || 1, eu?.user?.email || (ehAdm ? 'equipe' : 'imobiliária'), b.cnpj);
      return res({ ok: true, cobranca: r });
    }
    // 3) ações da equipe (precisa estar logado como administrador da Renova)
    const auth = req.headers.get('Authorization') || '';
    const user = createClient(URL_SB, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
    const { data: adm } = await user.rpc('portal_adm'); if (!adm) return res({ ok: false, motivo: 'sem permissão' }, 403);
    if (!c?.ativo) return res({ ok: false, motivo: 'Cobrança pelo Asaas desligada em Configurações.' }, 400);
    if (b.acao === 'cobrar') { const r = await cobrarLote(c, b.mes, b.imob, b.total); return res({ ok: true, ...r }); }
    if (b.acao === 'conciliar') { const r = await conciliar(c); return res({ ok: true, ...r }); }
    if (b.acao === 'repasse_pagar') {
      const { data: eu } = await user.auth.getUser(); const quem = eu?.user?.email || 'equipe';
      const email = String(b.email || '').toLowerCase(), mes = String(b.mes || ''); const valor = Math.round(Number(b.valor) * 100) / 100;
      if (!email || !/^\d{4}-\d{2}$/.test(mes)) throw new Error('Repasse inválido');
      if (!(valor > 0) || valor > 50000) throw new Error('Valor do repasse inválido');
      const { data: rm } = await db.from('portal_repasses_mes').select('*').eq('membro_email', email).eq('mes', mes).maybeSingle();
      if (!rm || rm.status !== 'ok') throw new Error('O vistoriador ainda não deu OK neste demonstrativo.');
      if (rm.pagamento?.id && !['FAILED', 'CANCELLED'].includes(rm.pagamento.status)) throw new Error('Já existe um Pix deste repasse (' + rm.pagamento.status + ').');
      const { data: d } = await db.from('portal_membros_dados').select('*').eq('email', email).maybeSingle();
      const TP: Record<string, string> = { cpf: 'CPF', cnpj: 'CNPJ', email: 'EMAIL', telefone: 'PHONE', celular: 'PHONE', aleatoria: 'EVP', 'aleatória': 'EVP', evp: 'EVP' };
      const tipo = TP[String(d?.pix_tipo || '').toLowerCase()]; let chave = String(d?.pix_chave || '').trim();
      if (!tipo || !chave) throw new Error('Cadastre a chave Pix do vistoriador (Cadastros → planilha ou ficha).');
      if (['CPF', 'CNPJ', 'PHONE'].includes(tipo)) chave = soDig(chave);
      const t = await asaas(c, 'POST', '/transfers', { value: valor, operationType: 'PIX', pixAddressKey: chave, pixAddressKeyType: tipo, description: 'Repasse Renova Vistorias · ' + mesTxt(mes), externalReference: 'repasse|' + email + '|' + mes });
      const masc = chave.length > 6 ? chave.slice(0, 3) + '•••' + chave.slice(-3) : '•••';
      const pg = { id: t.id, status: t.status, valor, chave: masc, tipo, autorizado: t.authorized ?? null, em: new Date().toISOString(), por: quem, comprovante: t.transactionReceiptUrl || null, historico: [{ em: new Date().toISOString(), ev: 'CRIADA' }] };
      const up: any = { pagamento: pg, atualizado: new Date().toISOString() };
      if (t.status === 'DONE') { up.status = 'pago'; up.pago_em = dia(new Date()); up.total = valor; }
      await db.from('portal_repasses_mes').update(up).eq('membro_email', email).eq('mes', mes);
      await log('repasse por Pix ' + email, { mes, valor, transferencia: t.id, status: t.status, por: quem }, true);
      return res({ ok: true, pagamento: pg });
    }
    if (b.acao === 'avulsa_cobrar') { const { data: eu } = await user.auth.getUser(); const r = await cobrarAvulsa(c, Number(b.id), eu?.user?.email || 'equipe'); return res({ ok: true, ...r }); }
    if (b.acao === 'avulsa_nota') {
      // sem cobrança: nota avulsa para o cliente (a equipe pede; não gera boleto)
      const { av, cl } = await lerAvulsa(Number(b.id)); if (!c.nf_ativo) throw new Error('Nota fiscal desligada em Configurações.');
      const cobAv = av.cobranca?.id && !['DELETED', 'REFUNDED'].includes(av.cobranca.status) ? av.cobranca : null;
      try { const nf = await notaAvulsa(c, av, cl, cobAv); if (!cobAv && !av.quer_nota) await db.from('portal_avulsas').update({ quer_nota: true }).eq('id', av.id); return res({ ok: true, nota_fiscal: nf }); }
      catch (e) { const erro = String((e as any)?.message || e).replace(/^Asaas: /, '').slice(0, 300); await db.from('portal_avulsas').update({ nota_fiscal: { status: 'ERRO', erro, em: new Date().toISOString() } }).eq('id', av.id); throw e; }
    }
    if (b.acao === 'nf_livre_emitir') {
      const { data: eu } = await user.auth.getUser(); const quem = eu?.user?.email || 'equipe';
      let reg: any;
      if (b.id) { // tentar de novo uma que deu erro
        const { data } = await db.from('portal_notas_livres').select('*').eq('id', Number(b.id)).maybeSingle(); reg = data;
        if (!reg) throw new Error('Nota não encontrada.');
        if (reg.nota_fiscal?.id && !['ERROR', 'CANCELED', 'ERRO'].includes(reg.nota_fiscal.status)) throw new Error('Esta nota já foi pedida ao Asaas.');
      } else {
        const t = b.tomador || {}; const lim = (v: unknown, n: number) => String(v ?? '').trim().slice(0, n);
        const tomador = { nome: lim(t.nome, 160), cpf_cnpj: soDig(t.cpf_cnpj), email: lim(t.email, 160).toLowerCase(), telefone: soDig(t.telefone), cep: soDig(t.cep), endereco: lim(t.endereco, 160), numero: lim(t.numero, 20), complemento: lim(t.complemento, 80), bairro: lim(t.bairro, 80), cidade: lim(t.cidade, 80) };
        const descricao = lim(b.descricao, 1000); if (descricao.length < 5) throw new Error('Escreva a descrição do serviço que vai na nota.');
        const valor = Math.round(Number(b.valor) * 100) / 100; if (!(valor > 0)) throw new Error('Informe o valor da nota.');
        if (tomador.cpf_cnpj.length !== 11 && tomador.cpf_cnpj.length !== 14) throw new Error('CPF ou CNPJ do tomador inválido.');
        const ins = await db.from('portal_notas_livres').insert({ criado_por: quem, imob_id: b.imob_id || null, tomador, descricao, valor, obs: lim(b.obs, 500) || null }).select('*').single();
        if (ins.error) throw ins.error; reg = ins.data;
      }
      try { const nf = await notaLivre(c, reg); await log('asaas nota livre pedida', { nota_livre: reg.id, nota: nf.id, valor: nf.valor, por: quem }, true); return res({ ok: true, id: reg.id, nota_fiscal: nf }); }
      catch (e) { const erro = String((e as any)?.message || e).replace(/^Asaas: /, '').slice(0, 300); await db.from('portal_notas_livres').update({ nota_fiscal: { status: 'ERRO', erro, em: new Date().toISOString() }, atualizado: new Date().toISOString() }).eq('id', reg.id); return res({ ok: false, id: reg.id, motivo: erro }, 400); }
    }
    if (b.acao === 'nf_livre_atualizar') { // consulta no Asaas as notas ainda sem resposta (para quando o aviso automático não chega)
      const { data: regs } = await db.from('portal_notas_livres').select('id,nota_fiscal').not('nota_fiscal->>id', 'is', null).order('id', { ascending: false }).limit(60);
      let mudou = 0; const agora = new Date().toISOString();
      for (const reg of (regs || [])) {
        const nf = reg.nota_fiscal; if (b.id ? reg.id !== Number(b.id) : (['AUTHORIZED', 'CANCELED'].includes(nf.status) && nf.pdf)) continue;
        try { const inv = await asaas(c, 'GET', '/invoices/' + nf.id);
          if (inv.status !== nf.status || (inv.pdfUrl && inv.pdfUrl !== nf.pdf) || (inv.number && String(inv.number) !== String(nf.numero || ''))) {
            await db.from('portal_notas_livres').update({ nota_fiscal: { ...nf, status: inv.status, pdf: inv.pdfUrl || nf.pdf || null, xml: inv.xmlUrl || nf.xml || null, numero: inv.number || nf.numero || null, erro: inv.statusDescription || null, atualizado: agora, historico: [...(nf.historico || []), { em: agora, ev: 'CONSULTA_' + inv.status }].slice(-30) }, atualizado: agora }).eq('id', reg.id); mudou++; }
        } catch { /* segue para a próxima */ }
      }
      return res({ ok: true, mudou });
    }
    if (b.acao === 'nf_livre_cancelar') {
      const { data: reg } = await db.from('portal_notas_livres').select('*').eq('id', Number(b.id)).maybeSingle(); if (!reg) throw new Error('Nota não encontrada.');
      const agora = new Date().toISOString();
      if (reg.nota_fiscal?.id && !['CANCELED', 'ERROR', 'ERRO'].includes(reg.nota_fiscal.status)) {
        const r = await asaas(c, 'POST', '/invoices/' + reg.nota_fiscal.id + '/cancel');
        await db.from('portal_notas_livres').update({ nota_fiscal: { ...reg.nota_fiscal, status: r?.status || 'PROCESSING_CANCELLATION', atualizado: agora, historico: [...(reg.nota_fiscal.historico || []), { em: agora, ev: 'CANCELAMENTO_PEDIDO' }].slice(-30) }, atualizado: agora }).eq('id', reg.id);
        return res({ ok: true, status: r?.status || 'PROCESSING_CANCELLATION' });
      }
      await db.from('portal_notas_livres').update({ nota_fiscal: { ...(reg.nota_fiscal || {}), status: 'CANCELED', atualizado: agora }, atualizado: agora }).eq('id', reg.id);
      return res({ ok: true, status: 'CANCELED' });
    }
    if (b.acao === 'avulsa_cancelar') {
      const { av } = await lerAvulsa(Number(b.id)); const avisos: string[] = [];
      if (av.cobranca?.id && !['RECEIVED', 'CONFIRMED', 'RECEIVED_IN_CASH'].includes(av.cobranca.status)) await asaas(c, 'DELETE', '/payments/' + av.cobranca.id);
      if (av.nota_fiscal?.id && !['CANCELED', 'ERROR'].includes(av.nota_fiscal.status)) {
        if (av.nota_fiscal.status === 'AUTHORIZED') avisos.push('A nota fiscal já foi autorizada pela prefeitura: cancele no Asaas se precisar.');
        else { try { await asaas(c, 'POST', '/invoices/' + av.nota_fiscal.id + '/cancel'); } catch (e) { avisos.push('Não consegui cancelar a nota agendada: ' + String((e as any).message || e).slice(0, 120)); } }
      }
      await db.from('portal_avulsas').update({ status: 'cancelada', cobranca: av.cobranca ? { ...av.cobranca, status: 'DELETED' } : null, atualizado: new Date().toISOString() }).eq('id', av.id);
      await db.from('portal_vistorias').update({ avulsa_id: null }).eq('avulsa_id', av.id);
      await log('avulsa cancelada ' + av.id, { cobranca: av.cobranca?.id || null, avisos }, true);
      return res({ ok: true, avisos });
    }
    if (b.acao === 'cancelar') {
      const { data: lote } = await db.from('portal_lotes').select('cobranca').eq('mes', b.mes).eq('imob_id', b.imob).maybeSingle();
      if (lote?.cobranca?.id) { await asaas(c, 'DELETE', '/payments/' + lote.cobranca.id); }
      await db.from('portal_lotes').update({ cobranca: null }).eq('mes', b.mes).eq('imob_id', b.imob);
      await log('cobrança cancelada ' + b.imob, { mes: b.mes, id: lote?.cobranca?.id }, true);
      return res({ ok: true });
    }
    if (b.acao === 'servicos') {
      const j = await asaas(c, 'GET', '/fiscalInfo/services?limit=100' + (b.q ? '&description=' + encodeURIComponent(b.q) : ''));
      return res({ ok: true, servicos: (j?.data || []).map((x: any) => ({ id: x.id, descricao: x.description, iss: x.issTax })) });
    }
    if (b.acao === 'importar_fiscal') {
      // lê do Asaas: dados fiscais da conta, serviços da prefeitura e a última nota emitida (alíquotas e serviço usados)
      const out: any = {}; const up: any = {};
      try { out.fiscal = await asaas(c, 'GET', '/fiscalInfo'); } catch (e) { out.erro_fiscal = String((e as any).message || e); }
      try { const iv = await asaas(c, 'GET', '/invoices?limit=5'); out.ultima = (iv?.data || []).find((x: any) => x.status === 'AUTHORIZED') || iv?.data?.[0] || null; } catch (e) { out.ultima = null; }
      const u = out.ultima, f = out.fiscal || {};
      if (u) {
        if (u.municipalServiceId) { up.nf_servico_id = String(u.municipalServiceId); up.nf_servico_codigo = null; } else if (u.municipalServiceCode) { up.nf_servico_codigo = String(u.municipalServiceCode); up.nf_servico_id = null; }
        if (u.municipalServiceName) up.nf_servico_nome = u.municipalServiceName;
        const t = u.taxes || {}; ['iss', 'cofins', 'csll', 'inss', 'ir', 'pis'].forEach(k => { if (t[k] != null) up['nf_' + k] = Number(t[k]); }); if (t.retainIss != null) up.nf_retem_iss = !!t.retainIss;
      }
      // sem nota anterior: procura na lista da prefeitura o serviço do cadastro fiscal (item da lista + CNAE)
      if (!up.nf_servico_nome && (f.serviceListItem || f.cnae)) {
        const dig = (x: any) => String(x || '').replace(/\D/g, '');
        const busca = async (q: string) => { try { const r = await asaas(c, 'GET', '/fiscalInfo/services?limit=100&description=' + encodeURIComponent(q)); return r?.data || []; } catch { return []; } };
        let cands = [...(f.cnae ? await busca(dig(f.cnae)) : []), ...(f.serviceListItem ? await busca(String(f.serviceListItem)) : [])];
        const item = String(f.serviceListItem || ''), cn = dig(f.cnae);
        const nota = (x: any) => { const d = String(x.description || ''); return (cn && dig(d.split('|')[0]).startsWith(cn) ? 2 : 0) + (item && d.includes('| ' + item + ' ') ? 2 : item && d.includes(item) ? 1 : 0); };
        cands = cands.filter((x: any, i: number, arr: any[]) => arr.findIndex((y: any) => y.id === x.id) === i).sort((x: any, y: any) => nota(y) - nota(x));
        const topo = cands.length ? nota(cands[0]) : 0, empate = cands.filter((x: any) => nota(x) === topo).length;
        const best = cands.length === 1 ? cands[0] : topo >= 3 && empate === 1 ? cands[0] : null; // empate (ex.: 821999900 e 821999901): a pessoa escolhe
        if (best) { up.nf_servico_id = String(best.id); up.nf_servico_nome = best.description; up.nf_servico_codigo = null; if (best.issTax != null) up.nf_iss = Number(best.issTax); out.escolhido = best.description; }
        else { out.candidatos = cands.slice(0, 30).map((x: any) => ({ id: x.id, descricao: x.description, iss: x.issTax })); up.nf_servico_id = null; up.nf_servico_nome = null; if (item) up.nf_servico_codigo = item; }
      }
      if (Object.keys(up).length) await db.from('portal_cobranca_cfg').update(up).eq('id', 1);
      await log('cadastro fiscal importado do Asaas', { campos: Object.keys(up), escolhido: out.escolhido || null, ultima_nota: u?.id || null }, true);
      return res({ ok: true, aplicado: up, fiscal: { municipio: f.city || f.municipality || f.cityName || null, inscricao: f.municipalInscription || null, simples: f.simplesNacional ?? null, cnae: f.cnae || null, item_lista: f.serviceListItem || null, regime: f.specialTaxRegime || null, email: f.email || null },
        servicos: out.candidatos || [], escolhido: out.escolhido || null, ultima_nota: u ? { numero: u.number, valor: u.value, servico: u.municipalServiceName, status: u.status } : null, erro_fiscal: out.erro_fiscal || null });
    }
    if (b.acao === 'financeiro') {
      // saldo, extrato dos últimos dias e cobranças em aberto/vencidas/recebidas (todas da conta, não só as do portal)
      const hoje = new Date(), ini = new Date(hoje.getTime() - (Number(b.dias) || 120) * 864e5);
      const pag = async (path: string, max = 500) => { const out: any[] = []; for (let off = 0; off < max; off += 100) { const j = await asaas(c, 'GET', path + (path.includes('?') ? '&' : '?') + 'limit=100&offset=' + off); out.push(...(j?.data || [])); if (!j?.hasMore) break; } return out; };
      const [saldo, extrato, abertas, vencidas, recebidas] = await Promise.all([
        asaas(c, 'GET', '/finance/balance').catch(() => null),
        pag('/financialTransactions?startDate=' + dia(ini) + '&finishDate=' + dia(hoje), 1000).catch(() => []),
        pag('/payments?status=PENDING').catch(() => []), pag('/payments?status=OVERDUE').catch(() => []),
        pag('/payments?status=RECEIVED&paymentDate[ge]=' + dia(ini), 1000).catch(() => [])]);
      const cobr = (x: any) => ({ id: x.id, valor: x.value, liquido: x.netValue, venc: x.dueDate, pago: x.paymentDate || x.clientPaymentDate || null, status: x.status, desc: String(x.description || '').slice(0, 120), ref: x.externalReference || null, cliente: x.customer, link: x.invoiceUrl, forma: x.billingType });
      return res({ ok: true, saldo: saldo?.balance ?? null, extrato: extrato.map((t: any) => ({ id: t.id, data: t.date, valor: t.value, saldo: t.balance, tipo: t.type, desc: String(t.description || '').slice(0, 140) })),
        abertas: abertas.map(cobr), vencidas: vencidas.map(cobr), recebidas: recebidas.map(cobr), em: new Date().toISOString() });
    }
    if (b.acao === 'nota') {
      const { data: lote } = await db.from('portal_lotes').select('cobranca,aprovado,recebido,quer_nota').eq('mes', b.mes).eq('imob_id', b.imob).maybeSingle();
      if (!lote) throw new Error('Fechamento não encontrado');
      if (!c.nf_ativo) throw new Error('Nota fiscal desligada em Configurações.');
      const cobL = lote.cobranca?.id && !['DELETED', 'REFUNDED', 'CANCELADA'].includes(lote.cobranca.status) ? lote.cobranca : null;
      if (!cobL) { // sem boleto: só com o fechamento aprovado ou recebido, e pedida pela equipe
        if (!lote.aprovado && !lote.recebido) throw new Error('Aprove o fechamento antes de emitir a nota fiscal.');
        const total = Number(b.total); const nf = await emitirNota(c, b.mes, b.imob, null, total > 0 ? total : undefined);
        if (!lote.quer_nota) await db.from('portal_lotes').update({ quer_nota: true }).eq('mes', b.mes).eq('imob_id', b.imob);
        await log('nota fiscal sem boleto pedida ' + b.imob, { mes: b.mes, nota: nf.id, valor: nf.valor }, true);
        return res({ ok: true, nota_fiscal: nf });
      }
      // Regra: com boleto, a nota sai sozinha no pagamento. Antes disso, só quem está na lista de emissão antecipada (Tiago, 07/12/2026).
      const pago = ['RECEIVED', 'CONFIRMED', 'RECEIVED_IN_CASH'].includes(cobL.status) || !!lote.recebido;
      if (!pago && c.nf_quando !== 'criacao') {
        const { data: pode } = await user.rpc('portal_pode_emitir_nota');
        if (pode !== true) return res({ ok: false, motivo: 'A nota deste fechamento sai sozinha quando o boleto for pago. Antes disso, só quem está na lista de emissão antecipada pode emitir.' }, 403);
        const { data: eu } = await user.auth.getUser(); await log('nota fiscal antecipada pedida ' + b.imob, { mes: b.mes, por: eu?.user?.email || 'equipe' }, true);
      }
      const nf = await emitirNota(c, b.mes, b.imob, cobL); return res({ ok: true, nota_fiscal: nf });
    }
    if (b.acao === 'testar') {
      let nome = ''; try { const j = await asaas(c, 'GET', '/myAccount/commercialInfo'); nome = j?.companyName || j?.name || j?.email || ''; } catch { /* segue para o saldo */ }
      const s = await asaas(c, 'GET', '/finance/balance');
      return res({ ok: true, conta: (nome ? nome + ' · ' : '') + 'saldo R$ ' + Number(s?.balance || 0).toFixed(2).replace('.', ','), ambiente: c.ambiente });
    }
    return res({ ok: false, motivo: 'ação desconhecida' }, 400);
  } catch (e) {
    const m = String((e as any)?.message || e).slice(0, 400);
    await log('erro asaas', { acao: b.acao || b.event, erro: m }, false);
    return res({ ok: false, motivo: m }, 500);
  }
});
