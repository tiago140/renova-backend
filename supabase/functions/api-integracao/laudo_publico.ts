// Laudo da Renova (app_vistorias.snapshot) → JSON público da API de integração (docs/INTEGRACAO_PARCEIROS.md, 5.6).
// Função pura: nada de rede nem banco aqui. Itens numerados como no laudo: ambiente "01", item "1.2", subitem "1.2.1".
type J = Record<string, unknown>;
const txt = (v: unknown) => (v === null || v === undefined ? "" : String(v)).trim();
const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : Number.isFinite(Number(v)) && v !== null && v !== "" ? Number(v) : null);

export function laudoPublico(v: J | null, r: J): J {
  const s = (v?.snapshot ?? {}) as { vistoria?: J; ambientes?: J[]; itens?: J[]; medidores?: J[]; fotos?: J[] };
  const vi = s.vistoria ?? {};
  const fotos = (s.fotos ?? []).filter((f) => !f.oculta);
  const fotosDe = new Map<string, string[]>();
  for (const f of fotos) {
    const k = txt(f.item_id) || "_geral";
    if (!fotosDe.has(k)) fotosDe.set(k, []);
    fotosDe.get(k)!.push(txt(f.id));
  }
  const itens = [...(s.itens ?? [])].sort((a, b) => (num(a.ordem) ?? 0) - (num(b.ordem) ?? 0));
  const filhosDe = (pai: string | null, amb: string) => itens.filter((i) => txt(i.ambiente_id) === amb && (txt(i.pai_id) || null) === pai);
  const item = (i: J, numero: string, amb: string): J => ({
    id: i.id, numero, nome: txt(i.nome), quantidade: num(i.quantidade) ?? 1,
    material: txt(i.material) || null, pintura: txt(i.pintura) || null, cor: txt(i.cor) || null, estado: txt(i.estado) || null,
    descricao: txt(i.descricao), fotos: fotosDe.get(txt(i.id)) ?? [],
    subitens: filhosDe(txt(i.id), amb).map((x, k) => item(x, `${numero}.${k + 1}`, amb)),
  });
  const ambientes = [...(s.ambientes ?? [])].sort((a, b) => (num(a.ordem) ?? 0) - (num(b.ordem) ?? 0)).map((a, ia) => ({
    id: a.id, numero: String(ia + 1).padStart(2, "0"), nome: [txt(a.nome), txt(a.complemento)].filter(Boolean).join(" "),
    observacao: txt(a.observacao) || null,
    itens: filhosDe(null, txt(a.id)).map((x, k) => item(x, `${ia + 1}.${k + 1}`, txt(a.id))),
  }));
  const medidores = (s.medidores ?? []).map((m) => {
    const tipo = txt(m.tipo);
    return {
      tipo: tipo.toUpperCase(), situacao: Number(m.nao_possui) === 1 ? "NAO_POSSUI" : m.ligado === 1 ? "LIGADO" : m.ligado === 0 ? "DESLIGADO" : null,
      numero: txt(m.numero) || null, leitura: txt(m.leitura) || null, fotos: fotosDe.get(`medidor:${txt(v?.id)}:${tipo}`) ?? [],
    };
  });
  return {
    id: v?.id ?? r.vistoria_id, codigo_rv: r.codigo_rv ?? vi.codigo_rv ?? null, tipo: v?.tipo ?? vi.tipo ?? null,
    situacao: r.situacao, liberada_em: r.liberada_em ?? null, data_laudo: r.data_laudo ?? null,
    agendamento_id: v?.agenda_id ?? null, imobiliaria_id_renova: r.imob_id ?? null,
    imovel: { descricao: txt(v?.endereco) || txt(vi.endereco), metragem: num(vi.metragem), tipo: txt(vi.tipo_imovel) || null },
    vistoriador: txt(vi.vistoriador) || null, inicio: vi.inicio ?? null, fim: vi.fim ?? null,
    observacoes: txt(vi.observacoes) || null,
    chaves: { quantidade: num(vi.qtd_chaves) ?? 0, descricao: txt(vi.desc_chaves) || null, fotos: fotosDe.get(`chaves:${txt(v?.id)}`) ?? [] },
    ambientes, medidores, fotos_gerais: fotosDe.get("_geral") ?? [], total_fotos: fotos.length,
  };
}
