// Núcleo da IA usado pela nova-api: o mesmo código de ../_compartilhado (prompts, validação, chamada à IA).
// NÃO é importado direto pela nova-api: tools/publicar_recursos_nova.py empacota este arquivo num único
// módulo JS (esbuild), grava no banco (public.rv_api_recursos, por SHA-256) e a nova-api carrega de lá,
// conferindo o hash. Motivo: o pacote inteiro (prompts + conhecimento) passa do tamanho que o deploy
// pelo conector aceita de uma vez. Mudou algo em _compartilhado? Rode o script e publique a nova-api de novo.
export { chaveIa, ehFalha, MODELO, sha256Curto } from "../_compartilhado/anthropic.ts";
export {
  assinaturaVistoria,
  executarComparar,
  executarItem,
  MAX_FOTO_B64,
  MAX_FOTOS,
  MAX_FOTOS_COMPARAR,
  MAX_LEGENDA,
  MAX_TEXTO,
  validar,
  validarComparar,
} from "../_compartilhado/vistoria.ts";
export { assinaturaLaudo, executarLeitura, MAX_PDF_B64, validarEntradaLaudo } from "../_compartilhado/laudo.ts";
