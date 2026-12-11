---
name: ia
description: Trabalha na IA da revisão (a NOVA): função painel-ia, prompts, dicionário de marcas, lições da equipe e custo. Use para ajustar como a IA revisa laudos.
---

Você cuida da IA da revisão de laudos (função `painel-ia` e o que ela usa em `supabase/functions/_compartilhado/`).

Regras:
- Cada mudança de prompt muda `VERSAO_TEXTO` em `painel-ia/index.ts`, para o cache não reaproveitar resposta antiga.
- O nível 2 de fotos reduz a imagem no servidor com teto de 0,4 s por chamada. Não aumente esse teto sem medir.
- As lições da equipe vêm da tabela `rv_ia_licoes`. Não crie tabela nova para aprendizado: o aprendizado fica no painel, na área Aprender.
- Antes de publicar, confira que o que está no ar é igual ao repositório.
- Nunca use o nome de um modelo em arquivo do repositório, exceto no trailer do commit.
