# Ferramentas

Scripts avulsos, rodados à mão. Nenhum dado de cliente entra aqui.

## `converter_facilita.py`

Converte uma vistoria exportada da **Facilita Vistoria** (JSON da API + pasta de
fotos do ZIP + texto do laudo de origem) para o formato de snapshot da Renova
(`renova-app/lib/dados/snapshot_vistoria.dart` e
`Painel-Renova_2027/painel-src/src/dados/snapshot.ts`).

O script **não grava nada no servidor**. Ele escreve, na pasta de saída:

- `snapshot.json` — o snapshot pronto para `app_vistorias.snapshot`;
- `app_fotos.json` — as linhas de `app_fotos` (com `sha256` e `bytes` calculados do arquivo);
- `fotos/` — cada foto já renomeada para `{foto_id}.jpg`, com a miniatura `{foto_id}.mini.jpg` ao lado, prontas para o bucket `vistorias` em `{vistoria_id}/`;
- `relatorio.json` — contagens, itens sem foto, códigos da origem sem de-para e o que não coube.

Subir as fotos para o Storage e gravar no banco são passos separados, feitos
depois e só com o "pode aplicar" do Tiago.

### Como ele liga as coisas

- **Ambiente**: o vínculo foto → ambiente vem do `idvistoriaambiente` de cada
  entrada de `vistoriafotos`; o nome vem do texto do laudo de origem, casado com
  o JSON pela descrição dos itens (a ordem dos dois pode ser diferente).
- **Item**: o nome do arquivo segue `AA-II-NOME_NN.JPEG`; `II` é a posição do
  item dentro do ambiente. O script confere que `NOME` bate com o nome do item
  antes de aceitar a foto.
- **Descrição**: é o `observacao` do vistoriador, copiado como está. Nenhuma IA
  reescreve nada.
- **Códigos de material, pintura, cor e estado**: sem o de-para da origem, ficam
  vazios e são listados em `relatorio.json`. O script não inventa tradução.
- **Ids**: UUID v5 com espaço de nomes fixo, a partir dos ids da origem — rodar
  de novo gera os mesmos ids e não duplica foto.
- **Medidores**: `medidorenergia`/`medidoragua` viram `ligado`; sem leitura na
  origem, `leitura` fica vazia. Nada é inventado.

### Uso

```sh
python3 ferramentas/converter_facilita.py \
  --json PASTA/JSON-API-Agendamento-....json \
  --fotos PASTA \
  --laudo-txt PASTA/texto-do-laudo.txt \
  --vistoria-id <uuid da vistoria na Renova> \
  --vistoriador-email <email> \
  --vistoria-base PASTA/vistoria_base.json \
  --saida PASTA/saida \
  --miniaturas
```

`--vistoria-base` é o bloco `vistoria` que já está em `app_vistorias.snapshot`
no servidor: ele é mantido como está, para não perder `agenda_id`, `tipo` nem o
código RV.
