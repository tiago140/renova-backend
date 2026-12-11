# Banco de dados (Supabase, projeto "Painel Gestão")

Este repositório é a **fonte da verdade do banco**: tabelas, funções, políticas (RLS), migrações e Edge Functions.

## Regras de mudança
- **Só mudanças aditivas.** Nada de DROP, DELETE ou TRUNCATE sem aprovação expressa do Tiago.
- **Nada vai para produção sem "pode aplicar" do Tiago.** Escreva o SQL, mostre, espere a aprovação.
- **Chave de serviço (service_role) nunca passa pelo chat.**
- **Dados de clientes não entram no git.** Use marcadores.
- Toda mudança de tabela que o app usa precisa de nota em `docs/PARIDADE_APPS.md` (no repositório `renova-app`).

## Onde fica cada coisa
- `supabase/sql/`: scripts SQL. Índice por área em `supabase/sql/INDICE.md`.
- `supabase/functions/`: Edge Functions. Índice em `supabase/functions/INDICE.md`.
- `.claude/agents/`: subagentes por área (banco, ia, app, web, portal).

## Áreas (prefixos das tabelas)
- `rv_`: Renova Vistorias (laudos, revisões, IA, links, equipe)
- `portal_`: portal das imobiliárias (vistorias, financeiro, rescisões)
- `app_`: dados que chegam do aparelho
- `saud_`: saúde · `crm_`: comercial · `fin_`: financeiro
- `bkp_`, `*_backup_*`, `*_2026MMDD`: cópias de segurança. Ficam fora do uso normal.

## Pendências conhecidas
- 17 tabelas `bkp_treino_*` e `rv_backup_snapshot_jatobas_20261207` sem proteção de acesso (RLS desligado). Hoje estão vazias. Correção pronta, aguardando aprovação.
