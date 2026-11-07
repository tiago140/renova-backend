// Leitura das planilhas de fechamento das imobiliárias (porte fiel do parse.py + transform.py).
// Entrada: {fid, arquivo, regiao, abas:[{nome, v:[[célula,...],...]}]}; datas chegam como {d:'AAAA-MM-DDTHH:MM'}.
// Saída: {imob:{id,nome,regiao,fid,nova}, lotes:[...], grupos:[{m,i,a,fid,e,r:[[...]]}], ignoradas:[...]}

const MONTHS = ['JANEIRO','FEVEREIRO','MARCO','ABRIL','MAIO','JUNHO','JULHO','AGOSTO','SETEMBRO','OUTUBRO','NOVEMBRO','DEZEMBRO'];
const CUTOFF = '2025-12-01T00:00';

export const MAPA = {'AE PATRIMONIO':'1nacrz8oIKA43obtf0jm3wB3EBngs2puO','IMOBILIARIA BATISTELLA':'1bGL6irGqyewWizA_XZIAYXvEj0FjpYaX','BELA PROVINCIA NEGOCIOS IMOBILIARIOS':'1l5zV_h2AWnTuQIQIPzBZSHP-kT5_AHqf','BONON E AMARAL IMOVEIS':'1bvLqvGRBaJ9x5okxE-IuOoBHI2_pRmzJ','GONCALVES IMOVEIS':'1AFarEkhjiDRJfhJRbtk1iSdPCnkJbXYG','INFINI NEGOCIOS IMOBILIARIOS':'14lBD0AF3Yjz5372238XLYtyjeaLsh8RV','IMOBILIARIA SCHIAVINATO':'1PNmkOgGpJY_oRMic6zH6oWDWu79dFOwx','IMOBILIARIA SAO JUDAS TADEU':'1D72MIVyk09vxcWi1704F-yMkYPGVPZtC','DUO IMOVEIS':'1oGsJLCxU4XwtsrbNoUWseK4XkKRRrHFI','IMOBILIARIA JUNQUEIRA':'1dl2HvllKY2W5H_rCeKwULwYui5xCUIEi','LAG IMOBILIARIA':'1p97IpwqkUulw9chTOyuPlWtEtnEpSmZ9','LIMA FORTINI GESTAO IMOBILIARIA':'1ra8GGM7t0EfvjpKe7mLHwRnv1BthrXO2','LOPES ELEGANCE':'12IN6hLDXF-N5QAVMAJtXQOMPEpYXLJBS','LOPES LARA':'1WHK7tCH9ZXdumgg9r_MpcIyKVZ7kzUUX','MARTH CONSULTORIA IMOBILIARIA':'13QKvHwZ_w7zVec2j9vDxfBNaXfTNaOIg','MATTIAZZO IMOVEIS':'1kS5UMJDunh7WzO4tkvRhuSbuYvJrqj5i','MIGUEL IMOVEIS':'1M7-rFaQFItm8l5GfUon5_OmSLd7bP57V','PEDROSO IMOBILIARIA':'1NxwMHw-VxLFqV2yunHQpR7L4MdClpBYy','PRIME 7 CONSULTORIA IMOBILIARIA':'10cU72HpWzmCW_B_wuqxMF5_REW3SyzNE','RE MAX LIDER':'1uuyXG65Yn7Lz7BF22-7e_0CKW1SF0RrR','SABATINO BROKERS':'1OD2DkKExsek1O21G71p9VpjykLQuFZLF','THEMA CONSULTORIA IMOBILIARIA':'1_0lA0Bmh9dJQ8cyhBO1JbHBSOt9qNGii','VILA BOYES IMOVEIS':'1YmkKScKJfKfNH3PJtUExIYsYY0UKV3Ra','NOBILE IMOVEIS':'1-8nhUkPyS7RbEWp7-ocu4QjenfBXVnxL','ARBIX IMOBILIARIA':'18hIon1pqLqnL_0dPQg7TbBCHdFbXzeuM','VALORIZA ASSESSORIA IMOBILIARIA':'1zpjE9FOV8ITKU7pBLdmXXl7DF2r85bBn'};
const FID2ID = Object.fromEntries(Object.entries(MAPA).map(([k, v]) => [v, k.toLowerCase().replace(/ /g, '-')]));
const EXTRA = {'RENOVA VISTORIAS':['renova-vistorias','RENOVA VISTORIAS'],'FIXIN REFORMAS':['fixin-reformas','FIXIN REFORMAS'],'TRIUNFAI':['triunfai','TRIUNFAI']};

const stripAcc = s => String(s).normalize('NFD').replace(/\p{Mn}/gu, '');
const norm = s => stripAcc(s).toUpperCase().trim();
const norm2 = s => stripAcc(s ?? '').toUpperCase().replace(/[^A-Z0-9 ]+/g, ' ').replace(/\s+/g, ' ').trim();
const isDt = v => v && typeof v === 'object' && typeof v.d === 'string';
const isText = v => typeof v === 'string' && v.trim() !== '';
const isNum = v => typeof v === 'number' && Number.isFinite(v);
const str = v => isDt(v) ? v.d.replace('T', ' ') + ':00' : String(v);
const round2 = x => Math.round(x * 100 + (x >= 0 ? 1e-9 : -1e-9)) / 100;

/* difflib.SequenceMatcher(None, a, b).ratio() sem lixo (strings curtas) */
function matchBlocks(a, b){
  const out = [];
  const rec = (alo, ahi, blo, bhi) => {
    let bi = alo, bj = blo, bk = 0; let j2len = {};
    for (let i = alo; i < ahi; i++){
      const nj = {};
      for (let j = blo; j < bhi; j++){
        if (a[i] !== b[j]) continue;
        const k = (j2len[j - 1] || 0) + 1; nj[j] = k;
        if (k > bk){ bi = i - k + 1; bj = j - k + 1; bk = k; }
      }
      j2len = nj;
    }
    if (bk){ if (alo < bi && blo < bj) rec(alo, bi, blo, bj); out.push([bi, bj, bk]); if (bi + bk < ahi && bj + bk < bhi) rec(bi + bk, ahi, bj + bk, bhi); }
  };
  rec(0, a.length, 0, b.length);
  return out;
}
const ratio = (a, b) => { const t = a.length + b.length; if (!t) return 1; return 2 * matchBlocks(a, b).reduce((s, x) => s + x[2], 0) / t; };
function closeMatch(word, poss, cutoff){
  let best = null, bs = -1;
  for (const x of poss){ const r = ratio(x, word); if (r >= cutoff && r > bs){ bs = r; best = x; } }
  return best;
}

function tabMonths(name){
  const toks = norm(name).match(/[A-Z]+/g) || []; const found = [];
  for (const t of toks){
    if (t.length < 4) continue;
    let hit = MONTHS.findIndex(m => t === m || t.startsWith(m));
    if (hit >= 0){ found.push(hit + 1); continue; }
    let glued = false;
    for (const m of MONTHS){
      if (t.includes(m) && t.length > m.length){ MONTHS.forEach((m2, j) => { if (t.includes(m2)){ found.push(j + 1); glued = true; } }); break; }
    }
    if (glued) continue;
    const c = closeMatch(t, MONTHS, 0.75); if (c) found.push(MONTHS.indexOf(c) + 1);
  }
  return found.filter((f, i) => found.indexOf(f) === i);
}

const CPF_RE = /\s*[-–]?\s*CPF\s*[:.]?\s*[\d.\-/ ]*/gi;
const CPF_NUM = /\d{3}\.\d{3}\.\d{3}-\d{2}|\b\d{11}\b/g;
function cleanVist(v){ if (v == null) return null; let s = str(v).replace(CPF_RE, '').replace(CPF_NUM, ''); s = s.replace(/\s+/g, ' ').replace(/^[\s\-–]+|[\s\-–]+$/g, ''); return s || null; }
function scrub(s){ if (s == null) return null; s = str(s).replace(CPF_RE, ' ').replace(/\d{3}\.\d{3}\.\d{3}-\d{2}/g, ''); s = s.replace(/\s+/g, ' ').trim(); return s || null; }
function toNum(v){
  if (v == null || v === '' || typeof v === 'boolean' || isDt(v)) return null;
  if (isNum(v)) return v;
  let s = String(v).trim().toUpperCase().replace(/R\$/g, '').replace(/ /g, '');
  if (!s) return null;
  if (/^-?[\d.]+,\d+$/.test(s)) s = s.replace(/\./g, '').replace(',', '.');
  else if (/^-?\d+,\d+$/.test(s)) s = s.replace(',', '.');
  if (!/^[-+]?(\d+\.?\d*|\.\d+)(e[-+]?\d+)?$/i.test(s)) return null;
  const n = Number(s); return Number.isFinite(n) ? n : null;
}
const pad = n => String(n).padStart(2, '0');
function toDt(v){
  if (isDt(v)) return v.d.slice(0, 16);
  if (isNum(v) && v > 40000 && v < 50000){ const ms = Math.round(v * 864e5); const d = new Date(Date.UTC(1899, 11, 30) + ms); return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}T${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}`; }
  if (typeof v === 'string'){
    const m = v.match(/(\d{1,2})\/(\d{1,2})\/(\d{2,4})(?:\s+(\d{1,2})[:h](\d{2}))?/);
    if (m){ let d = +m[1], mo = +m[2], y = +m[3]; if (y < 100) y += 2000; const H = +(m[4] || 0), M = +(m[5] || 0);
      const t = new Date(Date.UTC(y, mo - 1, d, H, M)); if (t.getUTCFullYear() !== y || t.getUTCMonth() !== mo - 1 || t.getUTCDate() !== d || H > 23 || M > 59) return null;
      return `${String(y).padStart(4, '0')}-${pad(mo)}-${pad(d)}T${pad(H)}:${pad(M)}`; }
  }
  return null;
}
function m2raw(v){ if (v == null) return null; if (isNum(v)) return String(v); return str(v).trim(); }
const TIPOS = ['SAIDA','ENTRADA','REVISTORIA','CONSTATACAO','FRUSTRADA'];
function normTipo(v){ if (v == null || String(isDt(v) ? 'x' : v).trim() === '') return null; const n = norm(str(v)); if (TIPOS.includes(n)) return n; const c = closeMatch(n, TIPOS, 0.8); return c || str(v).trim(); }
const FOOT = new Set(['TOTAL','VALOR','FINAL','SUBTOTAL','VALOR TOTAL','TOTAL GERAL','TOTAL A PAGAR','VALOR FINAL','TOTAL FINAL']);

function parseSheet(grid){
  const rows = grid.map(r => r.map(c => (c === '' ? null : c)));
  let hdr = -1;
  for (let i = 0; i < Math.min(15, rows.length); i++) if (rows[i].some(v => isText(v) && ['IMOVEL','ENDERECO'].includes(norm(v)))){ hdr = i; break; }
  const notes = [];
  const P = r => r.concat(Array(12).fill(null));
  const dr = rows.slice(hdr + 1).map(P).filter(r => r[1] != null && toDt(r[6]));
  let shift = false;
  if (dr.length){ const nD = dr.filter(r => isNum(r[3])).length, eE = dr.filter(r => r[4] == null).length; if (nD > 0.6 * dr.length && eE > 0.6 * dr.length) shift = true; }
  const linhas = []; let block = []; const totals = []; let desconto = null, liquido = null;
  let footerSeen = false, sinceFooter = 99; const txtnum = [];
  for (let i = hdr + 1; i < rows.length; i++){
    const r = P(rows[i]); const [A, B, C, D, E, F, G, H] = r;
    if (isText(B) && ['IMOVEL','ENDERECO'].includes(norm(B))) continue;
    const r12 = r.slice(0, 12);
    const texts = r12.filter(isText).map(norm); const nums = r12.filter(isNum);
    const dt = toDt(G); sinceFooter++;
    if (texts.some(t => t.includes('DESCONTO')) && dt == null){
      if (nums.length){ if (texts.some(t => t.includes('COM'))){ liquido = nums[nums.length - 1]; if (totals.length) desconto = round2(liquido - totals.reduce((s, x) => s + (x || 0), 0)); } else desconto = -Math.abs(nums[nums.length - 1]); }
      sinceFooter = 0; continue;
    }
    const Bm = isText(B) && B.replace(/[^A-Za-z0-9]/g, '').length > 2 && !FOOT.has(norm(B));
    const Dl = isText(D) && !(FOOT.has(norm(D)) || norm(D).startsWith('TOTAL'));
    const isFoot = !isDt(G) && !Bm && !Dl && texts.some(t => FOOT.has(t) || t.startsWith('TOTAL'));
    if (!isFoot && !isText(B) && block.length && nums.length === 1 && texts.length === 1 && dt == null){
      const bs = round2(block.reduce((s, l) => s + (l.valor || 0) + (l.moveis || 0), 0));
      if (Math.abs(bs - nums[0]) < 0.01){ const lab = r12.filter(isText)[0].trim(); block.forEach(l => l.bloco = lab); totals.push(nums[0]); linhas.push(...block); block = []; continue; }
    }
    if (isFoot){
      let n = null; r12.forEach(v => { if (isNum(v)) n = v; });
      const errcell = r12.some(v => isText(v) && v.trim().startsWith('#'));
      if (texts.some(t => t === 'FINAL' || t === 'VALOR FINAL' || t === 'TOTAL FINAL') || (footerSeen && !block.length && sinceFooter <= 4)){ if (n != null) liquido = n; }
      else if (footerSeen && !block.length){ /* total isolado */ }
      else { if (n == null && errcell) totals.push(null); else if (n != null) totals.push(n); linhas.push(...block); block = []; }
      footerSeen = true; sinceFooter = 0; continue;
    }
    const dataLike = isText(B) || dt != null;
    if (!dataLike){
      if (!r12.some(v => v != null && String(isDt(v) ? 'x' : v).trim() !== '')) continue;
      if (footerSeen && sinceFooter <= 3 && nums.length === 1 && !texts.length){
        if (nums[0] < 0 && desconto == null){ desconto = nums[0]; sinceFooter = 0; continue; }
        if (nums[0] > 0 && desconto != null && liquido == null){ liquido = nums[0]; continue; }
      }
      if (footerSeen && sinceFooter <= 3 && nums.length === 1 && texts.length === 1 && nums[0] < 0 && desconto == null){ desconto = nums[0]; sinceFooter = 0; continue; }
      continue;
    }
    if (dt == null && D == null && E == null && C == null && F == null) continue;
    let val, tipo, Eu;
    if (shift){ if (isNum(D)){ val = D; tipo = null; Eu = D; } else { val = toNum(E); tipo = normTipo(D); Eu = E; } }
    else { val = toNum(E); tipo = normTipo(D); Eu = E; }
    const mov = toNum(F);
    if (isText(Eu) && val != null) txtnum.push(val);
    if (isText(F) && mov != null) txtnum.push(mov);
    block.push({empresa: A != null ? scrub(A) : null, imovel: scrub(B), m2: m2raw(C), tipo, valor: val, moveis: mov, vtxt: isText(Eu) ? Eu : null, mtxt: isText(F) ? F : null, data: dt || (G != null ? scrub(G) : null), vistoriador: cleanVist(H)});
  }
  if (block.length){ if (footerSeen) block.forEach(l => l.fora = true); linhas.push(...block); }
  const total = totals.length && !totals.includes(null) ? round2(totals.reduce((s, x) => s + x, 0)) : null;
  return {linhas, total, desconto, liquido, notes, txtnum};
}
const addMonth = (y, m, k) => { const t = y * 12 + (m - 1) + k; return [Math.floor(t / 12), t % 12 + 1]; };
const ym = (y, m) => `${String(y).padStart(4, '0')}-${pad(m)}`;

export function lerArquivo(arq){
  const abas = [], ign = [];
  for (const ws of arq.abas){
    const {linhas, total, desconto, liquido, notes, txtnum} = parseSheet(ws.v || []);
    const dts = linhas.map(l => l.data).filter(d => d && /^\d{4}-/.test(d));
    if (!linhas.length){ ign.push(ws.nome + ' (vazia)'); continue; }
    const maxd = dts.reduce((a, b) => (b > a ? b : a), '');
    if (!dts.length || maxd < CUTOFF){ ign.push(ws.nome + ' (sem datas recentes)'); continue; }
    const obs = [...notes]; const cnt = new Map();
    dts.forEach(d => { const k = d.slice(0, 7); cnt.set(k, (cnt.get(k) || 0) + 1); });
    const top = [...cnt.entries()].map((e, i) => [...e, i]).sort((a, b) => b[1] - a[1] || a[2] - b[2]);
    const [my, mm] = top[0][0].split('-').map(Number); const mesVist = top[0][0];
    const tm = tabMonths(ws.nome); const [ey, em] = addMonth(my, mm, 1);
    const mxY = +maxd.slice(0, 4), mxM = +maxd.slice(5, 7);
    let mf;
    if (tm.length === 1){
      const M = tm[0]; let y = ey - 1, best = Infinity;
      [ey - 1, ey, ey + 1].forEach(yy => { const d = Math.abs((yy * 12 + M) - (ey * 12 + em)); if (d < best){ best = d; y = yy; } });
      const diff = (y * 12 + M) - (my * 12 + mm);
      if (diff >= 0 && diff <= 2) mf = ym(y, M); else { mf = ym(ey, em); obs.push(`nome '${ws.nome}' incompatível com as datas (predominante ${mesVist}); mês do fechamento inferido`); }
    } else if (tm.length > 1){
      const L = tm[tm.length - 1]; let y = mxY - 1, best = Infinity;
      [mxY - 1, mxY, mxY + 1].forEach(yy => { const d = Math.abs((yy * 12 + L) - (mxY * 12 + mxM + 1)); if (d < best){ best = d; y = yy; } });
      if (y * 12 + L < mxY * 12 + mxM){ const [a, b] = addMonth(mxY, mxM, 1); mf = ym(a, b); } else mf = ym(y, L);
    } else { mf = ym(ey, em); obs.push('nome da aba sem mês; mês do fechamento inferido pelas datas'); }
    const dentro = linhas.filter(l => !l.fora);
    const soma = round2(dentro.reduce((s, l) => s + (l.valor || 0) + (l.moveis || 0), 0));
    const semval = dentro.filter(l => l.valor == null).length;
    if (semval === dentro.length) obs.push('VALOR não preenchido em nenhuma linha (fechamento ainda não precificado)'); else if (semval) obs.push(`${semval} linha(s) sem VALOR`);
    let confere = null, diferenca = null;
    if (total == null) obs.push('sem TOTAL numérico na planilha');
    else { diferenca = round2(total - soma); confere = Math.abs(diferenca) < 0.01; if (!confere && txtnum.length && Math.abs(total - (soma - txtnum.reduce((s, x) => s + x, 0))) < 0.01) obs.push(`diferença explicada por ${txtnum.length} valor(es) digitado(s) como texto`); }
    abas.push({aba: ws.nome, mf, total, desconto, liquido, soma, confere, diferenca, n: linhas.length, obs, linhas});
  }
  abas.forEach((x, i) => {
    const sx = JSON.stringify(x.linhas.map(l => [l.imovel || '', l.data || '']).sort(cmpT));
    abas.slice(0, i).forEach(y => { if (JSON.stringify(y.linhas.map(l => [l.imovel || '', l.data || '']).sort(cmpT)) === sx){ x.dup = y.aba; y.obs.push(`aba '${x.aba}' tem linhas idênticas`); } });
  });
  return {abas, ign};
}
function cmpT(a, b){ return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0; }

/* ---- transformação para o banco (mesmos uid do carregamento inicial) ---- */
export function imobDoArquivo(arq, cadastrada){
  if (FID2ID[arq.fid]) return {id: FID2ID[arq.fid], nova: false};
  if (cadastrada) return {id: cadastrada, nova: false}; // planilha ligada no cadastro do portal (portal_imobiliarias.arquivo_id)
  const k = norm2(String(arq.arquivo || '').replace(/\.xlsx$/i, ''));
  if (EXTRA[k]) return {id: EXTRA[k][0], nome: EXTRA[k][1], nova: true};
  return null;
}
export function transformar(arq, md5, cadastrada){
  const im = imobDoArquivo(arq, cadastrada); if (!im) return null;
  const {abas, ign} = lerArquivo(arq);
  const T = {ENTRADA:'E', SAIDA:'S', REVISTORIA:'R', CONSTATACAO:'C'};
  const lotes = new Map(), grupos = [], ignoradas = [...ign];
  for (const t of abas){
    if (t.dup){ ignoradas.push(`${t.aba} ignorada (cópia de ${t.dup})`); continue; }
    const m = t.mf; if (!m || !m.startsWith('2026')) continue;
    const seen = {}; const rows = [];
    for (const l of t.linhas){
      let tipo = l.tipo || ''; const fr = tipo === 'FRUSTRADA' || norm2(l.m2) === 'FRUSTRADA' || norm2(l.vtxt).startsWith('FRUSTR');
      const tipoMov = t => { const x = norm2(t); return x.startsWith('PLANEJ') ? 'planejado' : /^(MOVE|MOBIL)/.test(x) ? 'moveis' : null; };
      const mt = tipoMov(l.mtxt) || tipoMov(l.vtxt); // "moveis"/"planejado" pode vir na coluna F ou na E (VALOR)
      if (!['ENTRADA','SAIDA','REVISTORIA','CONSTATACAO'].includes(tipo)) tipo = fr ? 'SAIDA' : 'ENTRADA';
      const ch = norm2(l.imovel) + '|' + (l.data || '') + '|' + tipo; seen[ch] = (seen[ch] || 0) + 1;
      const u = 'pl' + md5(t.aba + '|' + ch + '|' + seen[ch]).slice(0, 14);
      const vist = String(l.vistoriador || '').replace(/\s*CPF:?\s*[\d.\-/]+/gi, '').trim();
      rows.push({u, e: l.empresa, im: l.imovel, d: l.data || '', t: T[tipo], m2: l.m2 == null ? '' : String(l.m2), v: l.valor, mv: l.moveis, f: fr ? 1 : 0, vi: vist, mt, x: l.fora ? {c: false, o: 'fora do total da planilha'} : null});
    }
    const cnt = {}; rows.forEach(r => cnt[r.e] = (cnt[r.e] || 0) + 1);
    const ec = Object.keys(cnt).sort((a, b) => cnt[b] - cnt[a])[0] ?? null;
    grupos.push({m, i: im.id, a: t.aba, fid: arq.fid, e: ec, r: rows.map(r => {
      const row = [r.u, r.im, r.d, r.t, r.m2, r.v ?? null, r.mv ?? null, r.f, r.vi];
      const extra = {}; if (r.e !== ec) extra.e = r.e; if (r.x) Object.assign(extra, r.x); if (r.mt) extra.mt = r.mt;
      if (Object.keys(extra).length) row.push(extra);
      return row;
    })});
    const k = m; const L = lotes.get(k) || {mes: m, imob: im.id, abas: [], fid: arq.fid, tot: 0, soma: 0, conf: true, dif: 0, desc: 0, sem: true, obs: [], n: 0};
    L.abas.push(t.aba); L.tot += (t.liquido || t.total || 0); L.soma += t.soma || 0; L.conf = L.conf && !!t.confere; L.dif += t.diferenca || 0;
    L.desc += Math.abs(t.desconto || 0); if ((t.soma || 0) > 0) L.sem = false; L.obs.push(...t.obs); L.n += t.n;
    lotes.set(k, L);
  }
  const lt = [...lotes.values()].map(L => ({...L, tot: round2(L.tot), soma: round2(L.soma), dif: round2(L.dif)}));
  return {imob: {...im, regiao: arq.regiao, fid: arq.fid}, lotes: lt, grupos, ignoradas};
}

/* ---- planilhas dos vistoriadores (demonstrativo do mês) ---- */
const TIPV = [['ENT','ENTRADA'],['SAI','SAIDA'],['REV','REVISTORIA'],['CON','CONSTATACAO'],['FRU','FRUSTRADA']];
const tipoV = v => { const t = norm2(isDt(v) ? '' : v); const h = TIPV.find(([k]) => t.startsWith(k)); return h ? h[1] : null; };
const EXTRAS_LB = {'PLACAS':'PLACAS','S REPAROS':'S.REPAROS','REPAROS':'S.REPAROS','GASOLINA':'GASOLINA','COMBUSTIVEL':'COMBUSTÍVEL','ADIANTAMENTO':'ADIANTAMENTO','VALE':'VALE','DESCONTO':'DESCONTO','BONUS':'BÔNUS'};
const NEG = new Set(['ADIANTAMENTO','VALE','DESCONTO']);
export function membroDoArquivo(nome, membros){
  const w = norm2(String(nome || '').replace(/\.xlsx$/i, '')).split(' ')[0];
  if (!w) return null;
  const c = membros.filter(m => [m.nome, ...(m.apelidos || [])].some(a => norm2(a).split(' ')[0] === w) || norm2(m.email.split('@')[0]).startsWith(w));
  return c.length === 1 ? c[0] : (c.find(m => norm2(m.email.split('@')[0]) === w) || null);
}
export function transformarVist(arq, membros){
  const m = membroDoArquivo(arq.arquivo, membros); if (!m) return null;
  const out = [];
  for (const ws of arq.abas){
    let hdr = null, aposTotal = false; const linhas = [], extras = [];
    for (const row0 of ws.v || []){
      const vals = row0.map(c => (c === '' ? null : c)); const ns = vals.map(v => (isDt(v) ? '' : norm2(v)));
      if (!hdr){ if (ns.includes('IMOVEL') && (ns.includes('CLIENTE') || ns.includes('EMPRESA'))){ hdr = {}; ns.forEach((n, j) => { if (n && !(n in hdr)) hdr[n] = j; }); } continue; }
      const g = (...ks) => { for (const k of ks) if (k in hdr && hdr[k] < vals.length) return vals[hdr[k]]; return null; };
      const li = ns.findIndex(n => n === 'TOTAL' || n in EXTRAS_LB);
      if (li >= 0){
        const n = ns[li]; if (n === 'TOTAL'){ aposTotal = true; continue; }
        const v = vals.slice(li + 1, li + 4).map(toNum).find(x => x != null);
        if (v != null && v !== 0) extras.push({desc: EXTRAS_LB[n], valor: NEG.has(n) ? -Math.abs(v) : v});
        continue;
      }
      if (aposTotal) continue;
      const emp = g('CLIENTE', 'EMPRESA'), imv = g('IMOVEL'); if (emp == null || imv == null) continue;
      let tp = tipoV(g('TIPO')), val = toNum(g('VALOR'));
      if (!tp){ const tv = tipoV(g('VALOR')); if (tv){ tp = tv; val = toNum(g('TIPO')); } }
      if (!tp){ const x = vals.find(v => typeof v === 'string' && tipoV(v)); tp = x ? tipoV(x) : ''; }
      let dt = g('DATA', 'INICIO'); dt = isDt(dt) ? dt.d.slice(0, 16) : (vals.find(isDt)?.d.slice(0, 16) || '');
      const m2 = g('M2', 'M', 'METRAGEM');
      linhas.push({empresa: str(emp).trim(), imovel: str(imv).trim(), m2: m2 == null ? '' : str(m2), tipo: tp, valor: val, moveis: toNum(g('MOVEIS PLANEJ', 'MOVEIS', 'ADICIONAL')), data: dt});
    }
    if (!linhas.length) continue;
    const cnt = new Map(); linhas.forEach(l => { if (l.data && l.data >= '2026-01'){ const k = l.data.slice(0, 7); cnt.set(k, (cnt.get(k) || 0) + 1); } });
    if (!cnt.size) continue;
    const mes = [...cnt.entries()].sort((a, b) => b[1] - a[1])[0][0];
    out.push({email: m.email, arquivo: arq.arquivo, aba: ws.nome, mes, linhas, extras});
  }
  const best = new Map(); out.forEach(e => { const k = e.mes; if (!best.has(k) || e.linhas.length > best.get(k).linhas.length) best.set(k, e); });
  return [...best.values()].map(e => ({...e, chave: 'xl:' + e.email + ':' + e.mes}));
}
