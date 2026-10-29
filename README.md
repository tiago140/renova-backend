# Servidor Renova (Supabase)

## Descrição com IA (`descrever-item`)

O app manda os campos do item e até 8 fotos. O servidor pede à IA (Claude, da Anthropic) a descrição no padrão Renova e devolve o texto pronto. A chave da IA fica só no servidor: nunca vai dentro do app.

Código: `supabase/functions/descrever-item/index.ts`

### 1. Criar a chave da IA
1. Entre em **console.anthropic.com** e crie uma conta (ou entre com a da empresa).
2. Em **Billing**, cadastre um cartão e coloque créditos.
3. Em **API Keys**, clique em **Create Key**, dê um nome (ex.: "Renova vistoria") e copie a chave (começa com `sk-ant-`). Ela só aparece uma vez.

### 2. Colar a chave no Supabase
1. Abra o projeto no Supabase.
2. Vá em **Project Settings → Edge Functions → Secrets**.
3. Adicione um segredo com o nome **`ANTHROPIC_API_KEY`** e cole a chave como valor. Salve.

Sem esse segredo, o app recebe o aviso "Servidor sem a chave da IA".

### 3. Publicar a função
O assistente publica a função pela integração com o Supabase. Se preferir fazer no seu computador, com a [CLI do Supabase](https://supabase.com/docs/guides/cli) instalada e o projeto vinculado:

```
supabase functions deploy descrever-item
```

A função exige o login padrão do Supabase (o app manda a chave pública "anon" do projeto).

### 4. Ligar no app
O app precisa saber o endereço da função e a chave pública do projeto. Isso entra na hora de gerar o app:

```
flutter build apk --dart-define=IA_URL=https://<projeto>.supabase.co/functions/v1/descrever-item --dart-define=IA_CHAVE=<chave anon>
```

### Modos
A mesma função faz três coisas, escolhidas pelo campo `modo` (o `comparar` está descrito mais abaixo):

| Modo | O que faz | Esforço da IA | Quando é usado |
|---|---|---|---|
| `descrever` | Lê as fotos e os campos e escreve a descrição do item. | `low` (~5–8 s sem fotos) | Quando o app pede (`IaRemota.descrever`). Padrão se não vier texto. |
| `corrigir` | Revisa 100% do texto do vistoriador: ortografia e acentuação, palavras trocadas pelo ditado por voz ("levez" → "leves", "lugada" → "ligada"), concordância, pontuação e maiúsculas, termos não oficiais → oficiais ("pintura usada" → "em bom estado"/"velha", "ok" → "em bom estado", "funcionando perfeitamente" → "funcionando", "fazer limpeza" → "fazer faxina"), quantidades por extenso até dez e a ordem do padrão Renova quando a frase está bagunçada. **Não inventa nem tira informação** e faz a conferência dupla (todo fato do original continua no texto final); o que as fotos/ficha mostram de diferente vai em `avisos`, não no texto. Erro de ditado que muda fato ("queimada" × "quebrada") vem como **proposta** (`tipo: "fato"`), não aplicada. | `medium` (~10–20 s) | `IaRemota.corrigir`. Padrão quando vem `textoAtual` sem `modo`. |

### Tipos de vistoria (`tipoVistoria`)
| Tipo | Regra no texto |
|---|---|
| `entrada` (padrão) | Registra tudo: material → pintura → cor → componentes (quantidade + material + estado) → funcionamento e testes (voltagem, temperatura) → defeitos com localização. |
| `constatacao` | Igual à entrada, com foco no estado atual; deixa explícitas manutenções e benfeitorias. |
| `saida` | Só divergências, cada uma com motivo + reparo no imperativo ("Interruptor rachado, fazer substituição."). Sem divergência: "Sem divergências." |
| `revistoria` | Para cada apontamento da saída: `APROVADO` ou `REPROVADO` + observação (REPROVADO leva o reparo). |

Aceita também com acento/maiúscula ("Constatação", "Saída"). Outro valor → erro 400.

### Pedido (POST, JSON)
| Campo | Tipo | Obrigatório | Observação |
|---|---|---|---|
| `modo` | `"descrever"` \| `"corrigir"` | não | Sem ele: `corrigir` se houver `textoAtual`, senão `descrever`. |
| `tipoVistoria` | `"entrada"` \| `"saida"` \| `"constatacao"` \| `"revistoria"` | não (padrão `entrada`) | |
| `ambiente`, `item` | texto | só no `descrever` | |
| `textoAtual` | texto (até 6000) | só no `corrigir` | O texto a corrigir (no `descrever`, é aproveitado). |
| `quantidade` | inteiro 1–9999 | não | |
| `material`, `pintura`, `cor`, `estado` | texto (até 2000) | não | Campos simples do item. |
| `ficha` | objeto (até 6000 caracteres em JSON) | não | Respostas do formulário do item. Vai para a IA como dados estruturados. |
| `fichaId` | texto (até 80) | não (novo) | Id da ficha do item (`teto`, `parede`, `luminaria`…, ver `app/assets/fichas_itens.json`). |
| `camposEsperados` | lista de textos (até 40, 80 cada) | não (novo) | Rótulos dos campos da ficha daquele item ("Material", "Estado da pintura", "Temperatura medida"…). A IA usa como checklist e avisa o que faltou ("Faltou o estado da luminária."). Só na entrada e na constatação. |
| `fotos` | lista de JPEG em base64 (até **8**, 1,5 MB cada) | não | No `corrigir`, só para conferir e contar. O app manda cada foto com ~1024 px no lado maior, qualidade 75. |
| `legendas` | lista de textos (até 200 cada), na ordem das fotos | não (novo) | Marcações das fotos ("canto 1", "detalhe: tomada danificada"); ajudam a não contar duas vezes o mesmo objeto. |

### Resposta 200
```json
{
  "modo": "corrigir",
  "tipoVistoria": "entrada",
  "texto": "Bancada de granito preto em bom estado, torneira cromada queimada, pingando; gabinete de MDF com duas portas em bom estado.",
  "alteracoes": [
    {"de": "duas porta", "para": "duas portas", "motivo": "concordância", "tipo": "escrita"},
    {"de": "queimada", "para": "quebrada", "motivo": "reconhecimento de voz", "tipo": "fato"}
  ],
  "citados": ["bancada de granito preto", "torneira cromada", "gabinete de MDF"],
  "avisos": ["Faltou citar a cuba (material e estado)."],
  "defeitos": [{"descricao": "torneira cromada pingando", "reparo": "Trocar torneira"}],
  "contagem": [
    {"componente": "torneira", "quantidade": 1, "material": "metal cromado", "estado": "", "certeza": "alta", "observacao": "pingando"},
    {"componente": "porta de armário", "quantidade": 2, "material": "MDF", "estado": "em bom estado", "certeza": "alta", "observacao": ""}
  ],
  "modelo": "claude-opus-5-5"
}
```
- `alteracoes` (só no `corrigir`): cada troca; `motivo` é um de `ortografia`, `reconhecimento de voz`, `termo oficial`, `concordância`, `pontuação`, `clareza`, `padrão Renova`. **`tipo`** (novo):
  - `escrita` — não muda fato; já vem aplicada no `texto` (o app aplica sozinho);
  - `fato` — proposta que mudaria quantidade, defeito, material, cor, estado, funcionamento ou localização (só erro de reconhecimento de voz). **Não** vem aplicada: `de` é o trecho como está no `texto` e `para` é a proposta; o app pergunta e, se o vistoriador aceitar, troca `de` por `para` (`RespostaIa.textoComFatos`).
- `contagem` (novo, nos dois modos): componentes contados pelas fotos, pelo texto e pela ficha, uma linha por componente + estado (3 tomadas em bom estado + 1 danificada = duas linhas). `componente` no singular; `estado` termo oficial ou `""`; `certeza` `alta`/`media`/`baixa`. Lâmpada apagada na foto sem teste → certeza baixa + aviso "Lâmpada apagada na foto: testou?". Divergência entre texto e contagem vira aviso.
- `defeitos` (nos dois modos): para a seção "Sugestão de reparos" do laudo; `reparo` vem do vocabulário da apostila (Fazer pintura, Fazer reparo, Fazer faxina, Trocar a lâmpada, Fazer substituição, Trocar torneira, Trocar [item]).
- `avisos`: o que faltou, divergências e palavras duvidosas. No `corrigir`, o servidor ainda confere os números do texto original (acima de dez, ex.: 220 V, 12 disjuntores): se algum sumiu, entra o aviso "Confira: o número … não aparece no texto corrigido."
- Erro: status ≠ 200 com `{"erro": "mensagem em português"}`. A IA tem até 50 s para responder (depois: 504).
- Compatibilidade: campos novos do pedido são opcionais e os da resposta são só acréscimos — o APK v10 continua funcionando.

### Modo `comparar` — copiloto da saída (v6)
Compara o item na **saída** com a **entrada** e classifica cada divergência. Aditivo: os modos `descrever`/`corrigir` e os APKs já instalados não mudam.

Pedido (POST, JSON):
| Campo | Tipo | Observação |
|---|---|---|
| `modo` | `"comparar"` | obrigatório |
| `ambiente`, `item` | texto | obrigatórios |
| `textoEntrada` | texto (até 6000) | o que a entrada registrou do item |
| `textoSaida` | texto (até 6000) | o que o vistoriador escreveu/ditou na saída |
| `situacao` | `"igual"` \| `"alterado"` \| `""` | o que ele marcou (aceita também `sem_alteracao`/`com_alteracao`) |
| `fotosEntrada`, `fotosSaida` | listas de JPEG em base64 (até **4** cada, 1,5 MB cada) | o app reduz para ~1024 px |
| `legendasEntrada`, `legendasSaida` | listas de textos | na ordem das fotos |

Precisa de pelo menos um texto ou uma foto. Resposta 200:
```json
{
  "modo": "comparar",
  "texto": "Folhagem artificial da cerca danificada, fazer reparo.",
  "pendencias": [{
    "descricao": "folhagem artificial da cerca decorativa danificada",
    "reparo": "Fazer reparo",
    "classificacao": "dano",
    "certeza": "alta",
    "artigo": "Lei 8.245/91, art. 23, III e V",
    "regra": "Dano do locatário: cobra independente do estado de entrada",
    "fotoSaida": -1
  }],
  "avisos": [],
  "modelo": "claude-opus-5-5"
}
```
- `texto`: sugestão do texto da saída (motivo + reparo no imperativo, corrigido); **vazio** se nada mudou. Desgaste não entra no texto.
- `classificacao`: `dano` (cobra do locatário, art. 23, III e V) · `desgaste` (uso normal, não cobra, art. 23, III; `reparo` vazio) · `alteracao` (feita pelo locatário — cor da parede, tomadas trocadas, quadro mudado de lugar; o locador decide se fica, art. 23, VI e art. 36 — "Verificar") · `manutencao` (cabe ao locador, art. 22) · `faxina` (sujeira, "Fazer faxina").
- `certeza`: `alta` · `media` · `baixa` (confirmar no local). `regra`: a regra Renova aplicada. `fotoSaida`: índice da foto da saída que mostra a pendência, ou -1.
- Esforço `medium`; o servidor espera a IA até 80 s (o app, 95 s). System prompt e esquema próprios, também em cache.

## Leitor de laudos (`ler-laudo`)
Lê o PDF de **qualquer** laudo (Renova, Guess, outras empresas) e devolve tudo em JSON — para a saída puxar a entrada feita por outra empresa. Código: `supabase/functions/ler-laudo/index.ts` (JWT ligado). O PDF vai para a IA como bloco `document` e **não é guardado**.

Pedido (POST): `{"pdfBase64": "<PDF em base64>", "nomeArquivo": "entrada.pdf"}` — ou `{"texto": "<texto extraído>", "nomeArquivo": "..."}`. PDF até ~15 MB (20 MB em base64); texto até 400 mil caracteres.

Resposta 200: `{"id": "<uuid>|null", "salvo": true|false, "laudo": {...}, "modelo": "claude-opus-5-5"}`
```json
{
  "tipo": "entrada|saida|constatacao|revistoria|contestacao|outro",
  "data": "10/01/2025 09:00", "empresa": "...", "codigoImovel": "...", "endereco": "...",
  "tipoImovel": "Casa", "locatario": "...", "vistoriador": "",
  "ambientes": [{"numero": "1", "nome": "Sala", "itens": [
    {"numero": "1.1", "nome": "Teto", "texto": "(fiel ao laudo)", "subitem": false, "pai": ""},
    {"numero": "1.1.1", "nome": "Plafon", "texto": "...", "subitem": true, "pai": "1.1"}]}],
  "medidores": [{"tipo": "energia|agua|gas", "ligado": true, "numero": "", "leitura": "0012345", "naoPossui": false}],
  "chaves": {"quantidade": 3, "descricao": "..."},
  "consideracoes": "...", "avisos": ["..."], "confianca": "alta|media|baixa"
}
```
- Nunca descarta item; `texto` é cópia fiel (inclusive erros de digitação). Leitura de medidor só com números: se no lugar da leitura veio o número de série (ex.: letras e números), ele vai para `numero`, a leitura fica vazia e entra um aviso; "ILEGÍVEL" também vira aviso. `ligado` é `null` quando o laudo não diz; `chaves.quantidade` é `null` quando não informa.
- Com o JWT de um usuário logado, a leitura é gravada em `public.app_laudos_lidos` (id, criado_por, nome_arquivo, tipo, endereco, codigo_imovel, data_laudo, dados jsonb, confianca, criado_em; RLS: cada um insere/lê as suas, gestor — `public.is_gestor()` — lê todas). Com a chave anon, só devolve a leitura (`salvo: false`).
- Busca: RPC `app_buscar_laudos(busca text)` (endereço, código do imóvel, arquivo ou locatário; até 50, mais recentes primeiro; respeita a RLS).
- `max_tokens` 32000, esforço `medium`. Tempo medido: laudo de 3 páginas ~23 s; de 8 páginas/71 itens ~82 s (12,6 mil tokens de saída). O servidor espera a IA até 115 s e o app 120 s: laudos muito longos podem estourar — divida o PDF.
- App: `LeitorLaudo.ler / buscar / abrir` (`app/lib/dados/leitor_laudo.dart`).

SQL da tabela e da RPC (aplicar uma vez no SQL Editor, se ainda não existir):
```sql
create table if not exists public.app_laudos_lidos (
  id uuid primary key default gen_random_uuid(),
  criado_por uuid not null default auth.uid() references auth.users(id) on delete cascade,
  nome_arquivo text not null default '', tipo text not null default '', endereco text not null default '',
  codigo_imovel text not null default '', data_laudo text not null default '',
  dados jsonb not null default '{}'::jsonb, confianca text not null default '',
  criado_em timestamptz not null default now()
);
create index if not exists app_laudos_lidos_criado_por_idx on public.app_laudos_lidos (criado_por, criado_em desc);
create index if not exists app_laudos_lidos_criado_em_idx on public.app_laudos_lidos (criado_em desc);
alter table public.app_laudos_lidos enable row level security;
create policy app_laudos_lidos_insere on public.app_laudos_lidos
  for insert to authenticated with check (criado_por = (select auth.uid()));
create policy app_laudos_lidos_le on public.app_laudos_lidos
  for select to authenticated using (criado_por = (select auth.uid()) or (select public.is_gestor()));
revoke all on public.app_laudos_lidos from anon;
grant select, insert on public.app_laudos_lidos to authenticated;

create or replace function public.app_buscar_laudos(busca text default '')
returns table (id uuid, nome_arquivo text, tipo text, endereco text, codigo_imovel text,
               data_laudo text, confianca text, criado_em timestamptz, meu boolean)
language sql stable security invoker set search_path = public as $$
  select l.id, l.nome_arquivo, l.tipo, l.endereco, l.codigo_imovel, l.data_laudo, l.confianca, l.criado_em,
         l.criado_por = auth.uid()
  from public.app_laudos_lidos l
  where coalesce(trim(busca), '') = ''
     or l.endereco ilike '%' || trim(busca) || '%'
     or l.codigo_imovel ilike '%' || trim(busca) || '%'
     or l.nome_arquivo ilike '%' || trim(busca) || '%'
     or coalesce(l.dados->>'locatario', '') ilike '%' || trim(busca) || '%'
  order by l.criado_em desc limit 50;
$$;
revoke all on function public.app_buscar_laudos(text) from public, anon;
grant execute on function public.app_buscar_laudos(text) to authenticated;
```

### Custo
A Anthropic cobra por uso (cada descrição ou correção), não por mês. Para economizar, o app reduz cada foto para cerca de 1024 px no lado maior antes de enviar e manda no máximo 8 fotos por item. As instruções fixas da IA (~12 mil tokens: padrão Renova completo) ficam em cache por 5 minutos a cada uso: numa vistoria, do segundo item em diante essa parte custa ~5% do preço normal (nos logs da função, a linha `uso` mostra `cache_read_input_tokens` > 0 quando o cache funcionou). Acompanhe o gasto em console.anthropic.com → **Usage**. Lá você também pode definir um limite mensal.


## Situação atual (26/10/2026)
- Função `descrever-item` publicada no projeto **Painel Gestão** (Claude Opus 5.5), versão 6: quatro tipos de vistoria, contagem, alterações escrita/fato, campos esperados da ficha, até 8 fotos e o modo `comparar` (copiloto da saída).
- Função `ler-laudo` publicada (versão 1, JWT ligado).
- A chave da Anthropic está guardada criptografada no **Vault** do Supabase (`anthropic_api_key`),
  lida só pela função via `public.chave_ia_vistoria()` (permissão exclusiva da service_role).
- Para trocar a chave: no SQL Editor do Supabase, `select vault.update_secret((select id from vault.secrets where name = 'anthropic_api_key'), '<nova chave>');`
  — ou cadastre `ANTHROPIC_API_KEY` em Edge Functions → Secrets (tem prioridade sobre o Vault).

## Nuvem do app: fotos em segundo plano e vistoria em outro celular

SQL: `supabase/sql/nuvem_app.sql` (pode rodar de novo sem problema).

- **Bucket privado `vistorias`** (Storage): `{vistoria_id}/{foto_id}.jpg|.mp4` e a miniatura `{vistoria_id}/{foto_id}.mini.jpg`. Aceita só `image/jpeg` e `video/mp4`.
- **`app_vistorias`**: uma linha por vistoria (id = id do celular), com o `snapshot` completo (vistoria, ambientes, itens, medidores e fotos, formato `versao: 1`), `total_fotos` e `fotos_confirmadas` (contadas por gatilho).
- **`app_fotos`**: uma linha por foto/vídeo; `confirmada = true` só depois que o app conferiu que o tamanho guardado no servidor é igual ao do celular.
- **Quem vê o quê (RLS)**: o vistoriador lê e grava só as próprias linhas (`vistoriador_email` = e-mail do login); gestores (e-mail `@renovavistoria.com.br` ou em `public.gestores`) leem tudo. No Storage vale o mesmo: só o dono grava na pasta da vistoria; leem o dono, gestores e — só para **entradas e constatações** — outros vistoriadores da Renova (para montar a saída).
- **RPCs** (só logados): `app_buscar_entradas(busca)` (endereço sem acento/caixa, mais recentes primeiro, até 50) e `app_baixar_vistoria(p_id)` (snapshot).
- **Nada é apagado**: o app nunca apaga do servidor nem do celular sozinho.

### Criptografia
- **No caminho**: tudo vai por HTTPS (TLS 1.2+), do celular direto para o Supabase.
- **Guardado**: o Storage e o banco do Supabase ficam criptografados em repouso (AES-256, padrão da plataforma); o bucket é privado — sem login válido não se abre nenhuma foto (não há link público).
- **No celular**: as fotos ficam na pasta interna do app (o Android não deixa outros apps lerem).

### Como o envio funciona
- Fila no celular (tabela `fila_envio`): cada foto, miniatura e o snapshot de cada vistoria. Se cair a internet ou o app fechar, recomeça de onde parou; vídeos (> 2 MB) sobem em pedaços de 6 MB (TUS resumível) e continuam do último pedaço aceito.
- Erro: tenta de novo em 30 s, 1, 2, 4… até 30 min, para sempre. Erro que não adianta repetir logo (arquivo sumiu, servidor recusou) aparece em laranja com o motivo e não trava as outras fotos.
- Com o app fechado (Android): tarefa a cada 15 min (com rede; "só Wi-Fi" = rede sem franquia). Ela usa o login salvo, que vale cerca de 1 hora depois que o app foi para o fundo; depois disso o envio continua quando o app for aberto.

### Para o dono
1. Limite de tamanho de arquivo do Storage (Supabase → Storage → Settings → *Upload file size limit*): no plano gratuito é 50 MB. Vídeos maiores aparecem em laranja ("maior que o limite do servidor") até o limite ser aumentado (plano Pro).
2. Opcional: para o envio com app fechado durar mais que ~1 hora, aumente *JWT expiry* (Authentication → Sessions/JWT) para, por exemplo, 8 horas.
