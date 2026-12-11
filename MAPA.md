# Mapa do sistema Renova Vistorias

Estado em 11/12/2026. Este arquivo é a visão geral: cada repositório tem a sua área e este mapa mostra como se encaixam.

## Repositórios (GitHub: tiago140)

| Repositório | O que é | Como vai ao ar | Subagente |
|---|---|---|---|
| `renova-app` | App Android (raiz) e app do iPhone (`iphone-ios/`) | Android: APK. iPhone: copiado para o portal (`gestao/iphone`) | `app` |
| `renova-backend` | Banco, migrações e Edge Functions (Supabase) | Supabase (projeto "Painel Gestão") | `banco`, `ia` |
| `Painel-Renova_2027` | Portal (`gestao/`), **código do painel de gestão (`painel-src/`)** e app das escolas (raiz) | Vercel `plataforma-escolar-gestao` → portal.renovavistoria.com.br. O build do painel vai para `gestao/painel` | `portal`, `web` |
| `renova-web` | **Aposentado** (painel antigo, de 09/12). A fonte atual está em `Painel-Renova_2027/painel-src/` | — | nenhum |
| `renova-comparativo` | Comparativo avulso (versão antiga) | Vercel `renova-comparativo` → comparativo.renovavistoria.com.br | nenhum |
| `renova-vistoria` | Repositório original, mantido como cópia histórica. O branch `site-renova` publica o site público | Vercel `renova-site` → renovavistoria.com.br | nenhum |

Fora do Renova: `FixIn-App---test` (Vercel `fix-in-teste`, app.fixinreformas.com) e `saud-checklist` (envio manual, saudcardetail.app).

## Atenção: o que publica sozinho
- **Todo push no `main` do `Painel-Renova_2027` publica o portal em produção.** Teste em branch (gera só prévia).
- Todo push no branch `site-renova` do `renova-vistoria` publica o site público. **Não apague esse repositório nem esse branch.**
- `renova-app` e `renova-backend` não têm publicação automática. O `renova-web` está aposentado.
- O painel em `painel-src/` fica fora de `gestao/` de propósito: a Vercel só publica `gestao/`, então o código-fonte não fica exposto.

## Como as partes se ligam
- **App → banco:** o app envia vistorias e fotos para as tabelas `app_*` (e `rv_*` pelas funções). O formato do snapshot está em `renova-app/lib/dados/snapshot_vistoria.dart` e é lido em `Painel-Renova_2027/painel-src/src/dados/snapshot.ts`. **Os dois precisam mudar juntos.**
- **Painel → banco:** o painel lê e grava `rv_*` por funções (RPC) e chama a Edge Function `painel-ia`.
- **Portal → banco:** usa as tabelas `portal_*` e `rv_*` e as funções de laudo em `gestao/api/`.
- **IA:** `supabase/functions/painel-ia` usa o código compartilhado em `supabase/functions/_compartilhado/`. Mudar esse código afeta `painel-ia`, `descrever-item`, `nova-api` e outras: teste todas.
- **Fichas dos itens:** `renova-app/assets/fichas_itens.json` alimenta `_compartilhado/marcas.ts`. Se as fichas mudarem, regenere o `marcas.ts`.

## Banco
Veja `supabase/TABELAS.md` (tabelas por área) e `supabase/sql/INDICE.md` (scripts por área). Regras em `supabase/README.md`.

## Regras que valem para todos
- Nada vai para produção sem o "pode publicar" do Tiago.
- Banco: só mudanças aditivas; nada de DROP, DELETE ou TRUNCATE sem aprovação expressa.
- Chaves, secrets e variáveis de ambiente não mudam sem pedido. A chave de serviço nunca passa pelo chat.
- Dados de clientes não entram no git.
- Um commit por tarefa, com mensagem clara.
- Android e iPhone andam juntos (`renova-app/docs/PARIDADE_APPS.md`).

## Sessões de trabalho
- `GERAL - Organização`: visão do todo e organização.
- `APP - Android e iPhone` → `renova-app`.
- `BANCO - Supabase e IA` → `renova-backend` (única que aplica mudança no banco).
- `WEB + PORTAL` → `Painel-Renova_2027` (portal e painel juntos).

## Pendências que dependem de decisão
1. **Site público:** mover o branch `site-renova` para um repositório próprio (`renova-site`) e reapontar o projeto da Vercel. Só depois o `renova-vistoria` pode ser arquivado.
2. **Comparativo avulso:** o do portal já tem tudo e mais. Falta mover o endereço comparativo.renovavistoria.com.br para o projeto do portal (a regra de redirecionamento já existe em `gestao/vercel.json`) e, depois de uma semana, aposentar o projeto avulso.
3. **Projeto `renova-vistoria` na Vercel:** recompila o mesmo repositório do portal, não tem endereço e todos os deploys foram cancelados. Provável sobra; aguarda confirmação para remover.
4. **Scripts de publicação** (`Painel-Renova_2027/painel-src/scripts`, `renova-app/iphone-ios/scripts`): ajustados para aceitar a pasta nova do portal.
