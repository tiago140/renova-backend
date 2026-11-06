// Converte o laudo do parceiro (contrato padrão, tipos.ts) no "retrato" (snapshot, versão 1) que o app da Renova já sabe importar
// (app/lib/dados/snapshot_vistoria.dart › importarVistoria). Função pura: nada de rede nem banco aqui.
//
// Formato do snapshot (mesmo das vistorias feitas no app):
//   { versao: 1, vistoria: {...}, ambientes: [...], itens: [...], medidores: [...], fotos: [...] }
// Ligações: item.ambiente_id → ambiente.id · item.pai_id → item principal (subitem) · foto.item_id → item.id
//           (medidor: 'medidor:<vistoria>:<energia|agua|gas>' · chaves: 'chaves:<vistoria>').
// As fotos ficam no bucket 'vistorias' em '<vistoria_id>/<foto_id>.jpg|mp4' (copiadas pela ponte antes).
import type { FotoExt, ItemExt, LaudoExt } from "./tipos.ts";

export const VERSAO_SNAPSHOT = 1;

/** UUID estável a partir de um texto (SHA-256, formato v5): reimportar a mesma vistoria gera os mesmos ids. */
export async function uuidDe(texto: string, parceiro = "guess"): Promise<string> {
  const h = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${parceiro}:${texto}`)));
  h[6] = (h[6] & 0x0f) | 0x50;
  h[8] = (h[8] & 0x3f) | 0x80;
  const x = [...h.slice(0, 16)].map((b) => b.toString(16).padStart(2, "0")).join("");
  return `${x.slice(0, 8)}-${x.slice(8, 12)}-${x.slice(12, 16)}-${x.slice(16, 20)}-${x.slice(20, 32)}`;
}

/** "00862 - AVENIDA EUCLIDES FIGUEIREDO, 139, SANTA TEREZINHA, PIRACICABA": o código na frente é o que a
 *  agenda-app usa para ligar a saída à entrada (codigoImovel), igual às vistorias feitas no app. */
export function enderecoRenova(l: LaudoExt): string {
  const i = l.imovel;
  const partes = [i.endereco, i.complemento, i.bairro, i.cidade].map((s) => (s ?? "").trim()).filter(Boolean);
  const cod = (i.codigo ?? "").trim();
  return (cod ? `${cod} - ` : "") + partes.join(", ").toUpperCase();
}

const tipoRenova = (t: string) =>
  ({ ENTRADA: "entrada", SAIDA: "saida", CONSTATACAO: "constatacao", REVISTORIA: "revistoria" } as Record<string, string>)[t] ??
    "entrada";

/** Texto do item como o laudo da Renova mostra: o texto da Guess; sem texto, monta pelas abas. */
export function textoItem(i: ItemExt): string {
  const t = (i.texto ?? "").trim();
  if (t) return [t, (i.observacao ?? "").trim()].filter(Boolean).join(" ");
  const abas = [i.material, i.pintura, i.cor, i.estado].map((s) => (s ?? "").trim()).filter(Boolean);
  return [abas.join(", "), (i.observacao ?? "").trim()].filter(Boolean).join(". ");
}

export interface FotoCopiada {
  foto_ext: string;
  foto_id: string;
  storage_path: string;
  sha256: string;
  bytes: number;
}

export interface Snapshot {
  versao: number;
  vistoria: Record<string, unknown>;
  ambientes: Record<string, unknown>[];
  itens: Record<string, unknown>[];
  medidores: Record<string, unknown>[];
  fotos: Record<string, unknown>[];
}

/**
 * Monta o snapshot. [vistoriaId] = uuid da vistoria na Renova (uuidDe(laudo.id)). [fotos] = lista da Guess;
 * [copiadas] = as que a ponte já copiou para o bucket (foto sem cópia fica de fora e a vistoria volta para a
 * fila). Devolve também os ids das fotos que faltam.
 */
export async function montarSnapshot(
  l: LaudoExt,
  vistoriaId: string,
  fotos: FotoExt[],
  copiadas: Map<string, FotoCopiada>,
  opcoes: { parceiro?: string; imobiliariaRenova?: string | null } = {},
): Promise<{ snapshot: Snapshot; faltam: string[] }> {
  const parceiro = opcoes.parceiro ?? "guess";
  const uid = (t: string) => uuidDe(t, parceiro);
  const ambientes: Record<string, unknown>[] = [];
  const itens: Record<string, unknown>[] = [];
  const nomeItem = new Map<string, { item: string; ambiente: string; itemId: string }>();

  for (const [ia, a] of l.ambientes.entries()) {
    const ambId = await uid(`${l.id}/amb/${a.id}`);
    ambientes.push({
      id: ambId, vistoria_id: vistoriaId, nome: a.nome, ordem: ia, complemento: "", observacao: a.observacao ?? "",
      faxina: null, faxina_texto: "",
    });
    let ordem = 0;
    const porItem = async (it: ItemExt, pai: string | null) => {
      const itemId = await uid(`${l.id}/item/${it.id}`);
      itens.push({
        id: itemId, ambiente_id: ambId, pai_id: pai, nome: it.nome, quantidade: it.quantidade ?? 1,
        material: it.material ?? "", pintura: it.pintura ?? "", cor: it.cor ?? "", estado: it.estado ?? "",
        descricao: textoItem(it), ordem: ordem++, subitem: pai ? 1 : 0, cantos: 0, ficha: "{}", situacao: "",
        reparo: "", classificacao: "", entrada_texto: "", entrada_item_id: null, copiloto: null,
      });
      nomeItem.set(it.id, { item: it.nome, ambiente: a.nome, itemId });
      for (const s of it.subitens ?? []) await porItem(s, itemId);
    };
    for (const it of a.itens) await porItem(it, null);
  }

  const medidores = (l.medidores ?? []).map((m) => ({
    vistoria_id: vistoriaId,
    tipo: ({ ENERGIA: "energia", AGUA: "agua", GAS: "gas" } as Record<string, string>)[m.tipo] ?? m.tipo.toLowerCase(),
    ligado: m.situacao === "LIGADO" ? 1 : m.situacao === "DESLIGADO" ? 0 : null,
    nao_possui: m.situacao === "NAO_POSSUI" ? 1 : 0,
    numero: m.numero ?? "",
    leitura: m.leitura ?? "",
  }));
  // Fotos de medidor e de chaves: a Guess manda os ids nas listas próprias; o app usa ids fixos de item.
  const fotoEspecial = new Map<string, { item: string; ambiente: string; itemId: string }>();
  for (const [im, m] of (l.medidores ?? []).entries()) {
    const tipo = medidores[im].tipo;
    for (const f of m.fotos ?? []) {
      fotoEspecial.set(f, { item: `Medidor de ${tipo === "agua" ? "água" : tipo === "gas" ? "gás" : "energia"}`, ambiente: "Medidores", itemId: `medidor:${vistoriaId}:${tipo}` });
    }
  }
  for (const f of l.chaves?.fotos ?? []) fotoEspecial.set(f, { item: "Chaves", ambiente: "Geral", itemId: `chaves:${vistoriaId}` });

  const lista: Record<string, unknown>[] = [];
  const faltam: string[] = [];
  for (const f of [...fotos].sort((a, b) => a.ordem - b.ordem)) {
    const c = copiadas.get(f.id);
    if (!c) {
      faltam.push(f.id);
      continue;
    }
    const lig = fotoEspecial.get(f.id) ?? (f.item_id ? nomeItem.get(f.item_id) : undefined);
    const amb = l.ambientes.find((a) => a.id === f.ambiente_id);
    lista.push({
      id: c.foto_id, vistoria_id: vistoriaId,
      ambiente: lig?.ambiente ?? amb?.nome ?? "Geral",
      item: lig?.item ?? f.legenda ?? "Foto geral",
      item_id: lig?.itemId ?? null,
      midia: f.midia, sha256: c.sha256, bytes: c.bytes,
      capturada_em: f.capturada_em ?? l.inicio ?? l.atualizado_em,
      lente: "", oculta: 0, origem: parceiro, origem_id: f.id, storage_path: c.storage_path,
      grupo_id: null, marcacao: null, nitidez: null, assinatura: null, duracao_ms: null,
    });
  }

  const vistoria = {
    id: vistoriaId, tipo: tipoRenova(l.tipo), status: "enviada", endereco: enderecoRenova(l),
    solicitante: opcoes.imobiliariaRenova || l.imobiliaria.nome, vistoriador: l.vistoriador.nome,
    agendada_para: l.agendado_para ?? l.inicio ?? null, inicio: l.inicio ?? null, fim: l.fim ?? null,
    metragem: l.imovel.m2 ?? null, tipo_imovel: l.imovel.tipo ?? "", observacoes: l.consideracoes ?? "",
    com_chaves: (l.chaves?.quantidade ?? 0) > 0 ? 1 : 0, qtd_chaves: l.chaves?.quantidade ?? 0,
    desc_chaves: l.chaves?.descricao ?? "", motivo_sem_chaves: "", faxinado: 0,
    agenda_id: null, codigo_rv: null, entrada_id: null, origem_remota: null, entrada_resumo: "",
    latitude: null, longitude: null, raio_m: 300, excecao_local: 0, distancia_conclusao: null,
    // Rastro da origem (o app ignora colunas que não conhece)
    origem_externa: parceiro, vistoria_ext: l.id, versao_ext: l.versao, imobiliaria_ext: l.imobiliaria.id,
    codigo_imovel: l.imovel.codigo,
  };

  return {
    snapshot: { versao: VERSAO_SNAPSHOT, vistoria, ambientes, itens, medidores, fotos: lista },
    faltam,
  };
}
