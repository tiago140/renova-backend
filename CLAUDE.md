# Renova Backend: regras do repositório

Este repositório é o banco (Supabase "Painel Gestão") e as Edge Functions. Leia `MAPA.md` primeiro.

- Mudança de banco só aditiva. Nada de DROP, DELETE ou TRUNCATE sem aprovação expressa do Tiago.
- Nada vai para produção sem "pode aplicar" do Tiago. Escreva o SQL, mostre, espere.
- Não remova nem altere chaves, secrets ou variáveis de ambiente. A chave de serviço nunca passa pelo chat.
- Dados de clientes não entram no git.
- Um commit por tarefa, com mensagem clara.
- Código em `supabase/functions/_compartilhado/` é usado por várias funções: teste todas as que o importam.
- Depois de publicar uma função, baixe de volta o que ficou no ar e confira que é igual ao repositório.
- Não escreva nome de modelo de IA em arquivo do repositório.
- Subagentes: `.claude/agents/` (`banco`, `ia`).
