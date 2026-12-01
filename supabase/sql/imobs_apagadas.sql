-- Imobiliárias apagadas do cadastro a pedido do Tiago em 30/11/2026:
-- Mendes Dutra, Arbix, Pedroso, SAC, Eden, Lopes Lara e MS Terrazzo (a FixIn ficou).
-- Antes de apagar, tudo o que estava ligado a cada uma foi copiado para rv_imobs_apagadas (jsonb), que não aparece em
-- tela nenhuma e só o service role lê. Lopes Lara, Pedroso e Arbix saíram também do mapa da planilha (sync-drive/parse.js)
-- para o fechamento noturno não trazer as vistorias de volta.
create table if not exists public.rv_imobs_apagadas (imob_id text primary key, nome text, apagada_em timestamptz not null default now(), por text, dados jsonb not null);
alter table public.rv_imobs_apagadas enable row level security;
revoke all on public.rv_imobs_apagadas from anon, authenticated;
