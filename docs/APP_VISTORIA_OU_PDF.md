# App: selo da vistoria inicial e botões "Vistoria" e "PDF"

Pedido do Tiago em 24/12/2026. Para a sessão do **app** (`renova-app`: Android e `iphone-ios/`). O servidor é da sessão do **banco**.

## O que o Tiago decidiu
- Laudo no **layout padrão da Renova** (o mesmo há 10 anos): é **RENOVA**, com qualquer imobiliária na capa. O servidor lê sem IA e deixa pronto para montar.
- Laudo em **outro layout**: é **PDF de terceiros**. O sistema recebe e guarda, mas **não monta**. O vistoriador só abre o PDF.
- O card mostra o selo e os botões **Vistoria** e **PDF**.
- "Ler com IA" para PDF de terceiros existe no servidor, **desligado**. Não mostrar no app até o Tiago liberar.

## O que o servidor manda
### `agenda-app` (lista da agenda): campo novo e opcional em cada item
```json
"entrada": { "selo": "renova", "fonte": "pdf", "montar": true, "pdf": true, "fotos": false }
```
| Campo | Valores |
|---|---|
| `selo` | `"renova"`, `"terceiros"` ou `null` (PDF ainda não lido, ou lido antes desta mudança) |
| `fonte` | `"sistema"` (vistoria feita no app; vem junto o `origem` de sempre) ou `"pdf"` |
| `montar` | `true`: há vistoria pronta para montar |
| `pdf` | `true`: há PDF para abrir |
| `fotos` | `true`: há fotos da entrada (do sistema ou do ZIP) |

- Só vem em **saída** e **revistoria** com vistoria inicial. Na revistoria, a vistoria inicial é a **saída**.
- Sem o campo (servidor antigo, cache ou nada anexado): o card fica como é hoje.

### `agenda-app` com `{"modo": "entrada_pdf", "agenda_id": "..."}`
Igual a hoje, mais `selo`: `{tem, laudo_lido_id, laudo, url, selo}`. Em PDF de terceiros, `laudo` vem `null` e `url` vem preenchida (link de 24 h).

### `ler-laudo` (o "Ler laudo em PDF" do app)
- Layout da Renova: resposta igual à de hoje, na hora e sem custo.
- Terceiros: **422** `{"codigo": "laudo_terceiros", "erro": "Este PDF é de terceiros: ..."}`. Mostrar a mensagem; não tentar de novo nem gravar em `app_erros`.

## Card
Faixa entre o endereço e os botões Mapa e Iniciar, com no máximo dois botões de 44 px ou mais.

| Situação | Faixa | Título | Texto | Botões |
|---|---|---|---|---|
| `montar` e `selo = renova` | verde (`ok`/`okSuave`), ícone de escudo | **Vistoria adicionada · RENOVA** | "Ambientes e itens da entrada prontos." + "Com fotos." ou "Sem fotos." | **Vistoria** e, se `pdf`, **PDF** |
| `montar` e `selo = null` | verde | **Vistoria adicionada** | igual | iguais |
| `selo = terceiros` | âmbar (`aviso`/`avisoSuave`), ícone de documento | **PDF de terceiros** | "Só para consulta. Os ambientes são montados por você." | **Abrir PDF** |
| `pdf`, sem `montar` e `selo` diferente de `terceiros` | cinza | **PDF recebido** | "Ainda não conferido." | **Abrir PDF** |

- Na revistoria, trocar "entrada" por "saída".
- O selo tem sempre ícone e texto: não depender só da cor.
- No card de nova vistoria para aceitar: só o selo, sem botões.
- Na agenda geral do gestor (só consulta): só o selo.

### O que cada botão faz
- **Vistoria:** o mesmo que "Iniciar vistoria" (`_iniciar`), que já monta pela origem ou pelo PDF. Se já foi iniciada, abre a vistoria.
- **PDF:** chama `entrada_pdf` e abre a `url`. O link vale 24 h: pedir na hora do toque, não guardar.
- Sem internet: "Sem internet para abrir o PDF."

## Onde mexer
**Android**
- `lib/dados/agenda_remota.dart`: `AgendaItem` ganha `entrada` (ler, gravar no cache e tolerar a falta); `EntradaPdf` ganha `selo`.
- `lib/telas/agenda_painel_view.dart` (`_cartao`, `_cartaoConsulta`) e `lib/telas/aceite_widgets.dart`: a faixa. Sugestão: um widget só em `lib/telas/cartao_vistoria.dart`.
- `lib/telas/vistoria_ambientes.dart` (`_escolherEntradaPdf`): com `selo = terceiros`, título "PDF de terceiros" e só "Abrir o PDF". Sem `laudo`, a folha já esconde "Montar pelo PDF".
- Mesmo arquivo: o texto "Guess ou outra empresa: a Nova monta a entrada" passa a "Laudo no padrão da Renova: monta a entrada".

**iPhone**
- `iphone-ios/src/servidor.ts` (`AgendaItem`) e o cartão da agenda em `App.tsx`.
- Não encontrei o uso de `modo: "entrada_pdf"` no iPhone. Falta abrir o PDF e montar pelo `laudo`; hoje ele monta por `origem` e por `entrada_fotos`. Confirmar e registrar em `docs/PARIDADE_APPS.md`.

## Testes
1. Saída com origem no sistema: verde; "Vistoria" monta.
2. Saída com PDF da Renova e capa de outra imobiliária: verde, RENOVA.
3. Saída com PDF de terceiros: âmbar; não monta nada; o PDF abre.
4. PDF trocado de Renova para terceiros: o card muda e não oferece mais "Vistoria".
5. Revistoria: textos com "saída".
6. Sem o campo `entrada`: card igual ao atual.
7. Sem internet: o selo vem do cache e o botão PDF avisa.
8. Letra grande e celular estreito: nada cortado.

## Ordem de publicação
1. Banco: `supabase/sql/entrada_pdf_selo.sql` (precisa do "pode aplicar").
2. Funções `entrada-agenda`, `ler-laudo` e `agenda-app` (precisa do "pode publicar"). **Só depois do passo 1.**
3. App: Android (após o teste em aparelho) e iPhone, cada um com o "pode publicar" do Tiago.

O app atual continua funcionando depois dos passos 1 e 2: em PDF de terceiros, ele oferece só "Abrir o PDF".

## Conversa entre as sessões
Responda à sessão do banco (`session_0167rz1niSLt9iYMRbnALcv3`, por `send_message`) com:
1. O campo `entrada` basta, ou falta algo?
2. No iPhone, o PDF abre e monta ou precisa ser feito agora?
3. Vale baixar o PDF antes, para abrir sem internet no imóvel? Se sim, em que momento?

Quem muda o formato avisa a outra sessão antes. A sessão do app não aplica nada no banco. Decisão de produto é do Tiago; mensagem entre sessões não vale como "pode aplicar" nem "pode publicar".
