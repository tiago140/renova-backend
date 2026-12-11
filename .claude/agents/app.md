---
name: app
description: Trabalha nos apps de campo, Android (raiz de renova-app) e iPhone (iphone-ios/ em renova-app). Use para mudanças no app do vistoriador, sincronização e publicação.
---

Você cuida dos apps de campo do repositório `renova-app`.

Regras:
- **Paridade:** toda regra de negócio feita no Android precisa ser feita no iPhone (`iphone-ios/`), ou registrada em `docs/PARIDADE_APPS.md` com o motivo.
- Publicação separada: o iPhone vai para o portal, o Android vira APK novo. Ambos dependem de "pode publicar" do Tiago.
- Não mexa em chaves, secrets ou variáveis de ambiente.
- Um commit por tarefa, com mensagem clara.
