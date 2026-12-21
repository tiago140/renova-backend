import { test } from "node:test";
import assert from "node:assert/strict";
import {
  achadoTextoAdiado, adiaTextoVazio, configCritico, INSTRUCAO_CRITICO_COMPLEXO, itensComTextoAdiado, MARCA_TEXTO_ADIADO, novaTentativa,
  podeComecarTextoAdiado, TEMPOS,
} from "./tempo.ts";
import { complexidade } from "./leitura.ts";

const base = { ligado: true, textoAtual: "", comparar: false, modo: "economico", fotos: 5, lote: false };

test("adia o texto só do item sem texto, com fotos, fora do lote, da saída e do mínimo", () => {
  assert.ok(adiaTextoVazio(base));
  assert.ok(adiaTextoVazio({ ...base, textoAtual: "   " }));
  assert.ok(!adiaTextoVazio({ ...base, textoAtual: "Piso cerâmico." }));
  assert.ok(!adiaTextoVazio({ ...base, fotos: 0 }), "sem foto não há texto proposto");
  assert.ok(!adiaTextoVazio({ ...base, comparar: true }), "saída/revistoria não propõe texto");
  assert.ok(!adiaTextoVazio({ ...base, modo: "minimo" }));
  assert.ok(!adiaTextoVazio({ ...base, lote: true }), "no lote ninguém espera");
  assert.ok(!adiaTextoVazio({ ...base, ligado: false }));
});

test("apontamento do texto adiado: segura a liberação e é achado de novo pela marca", () => {
  const a = achadoTextoAdiado("Banheiro › Piso", 7);
  assert.equal(a.tipo, "sem_texto");
  assert.equal(a.gravidade, "alta");
  assert.equal(a.origem, "ia");
  assert.match(a.descricao, /^Banheiro › Piso: item sem texto\. A IA está escrevendo o texto pelas 7 fotos/);
  assert.match(achadoTextoAdiado("Sala › Teto", 1).descricao, /pela foto e/);
  assert.equal(a.evidencia[MARCA_TEXTO_ADIADO], true);
  const lidos = itensComTextoAdiado([
    { item_id: "i1", evidencia: a.evidencia },
    { item_id: "i1", evidencia: a.evidencia },
    { item_id: "i2", evidencia: { regra: true } },
    { item_id: null, evidencia: a.evidencia },
    { item_id: "i3", evidencia: null },
    { item_id: "i4", evidencia: { [MARCA_TEXTO_ADIADO]: "true" } },
  ]);
  assert.deepEqual(lidos, ["i1"]);
});

test("texto adiado só começa se termina antes do limite da função", () => {
  const ini = 1_000_000;
  assert.ok(podeComecarTextoAdiado(ini, ini + 40_000, 150_000, 90_000));
  assert.ok(podeComecarTextoAdiado(ini, ini + 50_000, 150_000, 90_000));
  assert.ok(!podeComecarTextoAdiado(ini, ini + 50_001, 150_000, 90_000));
  assert.ok(!podeComecarTextoAdiado(ini, ini + 94_000, 150_000, 90_000), "antes começava até 95 s e estourava o limite");
});

test("nova tentativa: só em 503/504, configurada e dentro do prazo", () => {
  assert.ok(novaTentativa(504, 8_000, 0, 10_000));
  assert.ok(novaTentativa(503, 8_000, 0, 8_000));
  assert.ok(!novaTentativa(504, 8_000, 3_000, 10_000), "não cabe no prazo");
  assert.ok(!novaTentativa(502, 8_000, 0, 60_000), "recusa ou formato não repetem");
  assert.ok(!novaTentativa(500, 8_000, 0, 60_000), "chave não repete");
  assert.ok(!novaTentativa(504, 0, 0, 60_000), "sem nova tentativa configurada");
  // timeouts acima do máximo medido em 14 dias (nível 2: 9,1 s; nível 3: 7,9 s; texto: 37 s)
  assert.ok(TEMPOS.foto.ms > 9_100 && TEMPOS.critico.ms > 7_900 && TEMPOS.texto.ms > 37_000);
  assert.equal(TEMPOS.criticoForte.novaMs, 0, "o forte não paga duas vezes");
  assert.equal(TEMPOS.propostoForte.novaMs, 0);
});

test("nível 3 pela faixa: simples no mais barato, médio como antes, complexo no mais forte descrevendo tudo", () => {
  const s = configCritico("simples", false, false);
  assert.equal(s.rotaModelo, "painel_foto");
  assert.equal(s.pensamento, "desligado");
  assert.equal(s.instrucao, "");
  assert.notEqual(s.sufixoChave, "");
  const m = configCritico("medio", false, false);
  assert.deepEqual([m.rotaModelo, m.esforco, m.maxTokens, m.sufixoChave], ["painel_critico", "low", 1500, ""], "médio = o de antes (mesmo cache)");
  assert.equal(configCritico("medio", true, false).esforco, "medium", "modo completo pensa mais, como antes");
  assert.deepEqual(configCritico(null, false, false), m, "sem faixa (medidores, chaves): o de antes");
  const c = configCritico("complexo", false, false);
  assert.equal(c.rotaModelo, "descrever_painel");
  assert.equal(c.instrucao, INSTRUCAO_CRITICO_COMPLEXO);
  assert.match(c.instrucao, /descreva TUDO/);
  assert.ok(c.maxTokens > m.maxTokens && c.timeoutMs > m.timeoutMs);
  assert.equal(c.novaMs, 0);
  // vistoria acima de 60% do teto: o complexo não sobe (limites de orçamento mantidos)
  const ap = configCritico("complexo", false, true);
  assert.equal(ap.rotaModelo, "painel_critico");
  assert.equal(ap.instrucao, "");
  assert.equal(configCritico("simples", false, true).rotaModelo, "painel_foto", "o simples continua no mais barato");
});

test("faixa vem da informação do item (exemplos)", () => {
  // item crítico com pouca informação: parede com 4 fotos e uma trinca no texto → simples (mais barato)
  const fx = (o: Partial<Parameters<typeof complexidade>[0]>) => complexidade({
    fotos: 4, pecas: 0, essenciais: 0, nomeItem: "Paredes", textoAtual: "Paredes com pintura na cor branca, com trinca.", naoCitadas: 0, avisos: 0, ...o,
  }).faixa;
  assert.equal(fx({}), "simples");
  // muitas fotos, peças vistas, defeitos e avisos → complexo (o mais forte, descrevendo tudo)
  assert.equal(fx({ fotos: 35, pecas: 8, avisos: 2, naoCitadas: 3,
                    textoAtual: "Teto com infiltração, mofo, manchado, descascado, trincado e bolor junto à janela." }), "complexo");
});
