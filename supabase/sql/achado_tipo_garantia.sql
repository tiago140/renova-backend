-- Apontamento de garantia na revisão geral (Tiago, 20/12/2026: "Aceitar 'garantia' no banco").
-- A painel-ia grava achados do tipo 'garantia', que a regra de tipos de rv_ia_achados não aceitava: a gravação da
-- revisão geral inteira falhava (47 falhas de 08/12 a 18/12). Aqui a regra passa a aceitar 'garantia'.
-- Só amplia a lista de valores aceitos: troca a regra (drop + add da mesma restrição com um valor a mais), sem tocar em dado.
alter table public.rv_ia_achados drop constraint if exists rv_ia_achados_tipo_check;
alter table public.rv_ia_achados add constraint rv_ia_achados_tipo_check check (tipo = any (array[
  'foto_sem_texto', 'texto_sem_foto', 'divergencia', 'faltou_descrever', 'estado', 'quantidade', 'padrao',
  'mudanca_nao_descrita', 'reparo_ausente', 'item_faltando', 'ambiente_vazio', 'nao_verificado', 'sem_texto', 'sem_foto',
  'fotos_em_x', 'medidor', 'chaves', 'contradicao', 'outro', 'garantia']));
