# Tabelas do banco por área

Banco: projeto Supabase "Painel Gestão". Levantamento de 11/12/2026: **255 tabelas**, todas com proteção de acesso (RLS) ligada.

| Área | Tabelas | Com proteção |
|---|---|---|
| painel-rv (rv_ — laudos, revisões, links, equipe) | 113 | 113 |
| portal (portal_ — imobiliárias, financeiro, rescisões) | 62 | 62 |
| backup (bkp_, *_backup_*, *_2026MMDD) | 26 | 26 |
| ia (rv_ia_*, correções, dicionário, lições) | 17 | 17 |
| saúde (saud_) | 10 | 10 |
| crm (crm_) | 9 | 9 |
| financeiro (fin_) | 5 | 5 |
| app (app_ — dados do aparelho) | 5 | 5 |
| outras | 8 | 8 |

## Observações
- As tabelas de backup (`bkp_*`, `*_backup_*`, `*_2026MMDD`) ficam fora do uso normal. 17 delas estavam sem proteção e foram corrigidas em 11/12/2026.
- Não há tabela para as conversas nem para o aprendizado novo: o conhecimento entra pela área Aprender do painel.
- A contagem de linhas não é publicada aqui. Para ver os números atuais, consulte o banco.

## Regras
Veja `supabase/README.md`. Mudança só aditiva, aprovada pelo Tiago, e conferida contra quem usa a tabela (app, painel, portal e Edge Functions).
