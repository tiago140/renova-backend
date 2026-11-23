-- Cadastro de novos clientes (imobiliárias) por link aberto (Tiago, 23/11/2026).
-- Página pública: portal.renovavistoria.com.br/cadastro-cliente — a imobiliária preenche empresa (CNPJ com busca na
-- Receita), endereço, responsável (vira o login ADM), financeiro (e-mail e WhatsApp da cobrança, nota fiscal),
-- operação (região, volume, contato que agenda) e manda o cartão CNPJ (obrigatório), contrato social e documento do
-- responsável. Função pública "cadastro-cliente" (sem JWT): busca CNPJ, prepara o upload (bucket privado "cadastros")
-- e grava o PEDIDO. Nada vale sem o Master: Cadastros › Imobiliárias › Pedidos (função "cadastro", aprovar_cliente:
-- cria a imobiliária com os preços padrão + o login ADM do responsável e devolve o link "Criar minha senha").

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('cadastros', 'cadastros', false, 10485760,
        array['application/pdf', 'image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

create table if not exists public.rv_cad_cliente_pedidos (
  id uuid primary key,
  criado_em timestamptz not null default now(),
  cnpj text not null,
  razao text not null,
  nome text not null,
  email_admin text not null,
  dados jsonb not null,
  docs jsonb not null default '{}'::jsonb,
  situacao text not null default 'pendente' check (situacao in ('pendente', 'aprovado', 'recusado')),
  motivo text,
  decidido_por text,
  decidido_em timestamptz,
  imob_id text,
  origem jsonb
);
create index if not exists rv_cad_cliente_pedidos_sit on public.rv_cad_cliente_pedidos (situacao, criado_em desc);
alter table public.rv_cad_cliente_pedidos enable row level security; -- só pelas funções
revoke all on public.rv_cad_cliente_pedidos from anon, authenticated;

-- Contador de uso para páginas públicas (só a função do servidor chama). true = pode seguir.
create or replace function public.rv_publico_bater(p_chave text, p_max int, p_hora boolean default true)
returns boolean language plpgsql security definer set search_path = '' as $$
declare v_n int;
begin
  insert into public.rv_publico_limite as l (chave, janela, n)
  values (p_chave, case when p_hora then date_trunc('hour', now()) else date_trunc('day', now()) end, 1)
  on conflict (chave, janela) do update set n = l.n + 1
  returning l.n into v_n;
  return v_n <= p_max;
end $$;
revoke all on function public.rv_publico_bater(text, int, boolean) from public, anon, authenticated;
grant execute on function public.rv_publico_bater(text, int, boolean) to service_role;

create or replace function public.rv_cad_cli_listar(p_situacao text default 'pendente')
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.rv_cad_eh_master() then raise exception 'sem_permissao'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', p.id, 'criado_em', p.criado_em, 'cnpj', p.cnpj, 'razao', p.razao, 'nome', p.nome, 'email_admin', p.email_admin,
      'dados', p.dados, 'docs', p.docs, 'situacao', p.situacao, 'motivo', p.motivo, 'imob_id', p.imob_id,
      'ja_cliente', (select jsonb_build_object('id', i.id, 'nome', i.nome) from public.portal_imobiliarias i
                      where regexp_replace(coalesce(i.cnpj, ''), '\D', '', 'g') = p.cnpj limit 1),
      'tem_login', exists (select 1 from auth.users u where lower(u.email) = lower(p.email_admin))
    ) order by p.criado_em desc)
    from public.rv_cad_cliente_pedidos p
    where p_situacao = 'todos' or p.situacao = p_situacao), '[]'::jsonb);
end $$;

create or replace function public.rv_cad_cli_recusar(p_id uuid, p_motivo text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.rv_cad_eh_master() then raise exception 'sem_permissao'; end if;
  update public.rv_cad_cliente_pedidos set situacao = 'recusado', motivo = nullif(btrim(coalesce(p_motivo, '')), ''),
         decidido_por = lower(auth.jwt() ->> 'email'), decidido_em = now()
   where id = p_id and situacao = 'pendente';
  if not found then raise exception 'pedido_nao_pendente'; end if;
end $$;

revoke all on function public.rv_cad_cli_listar(text) from public, anon;
grant execute on function public.rv_cad_cli_listar(text) to authenticated;
revoke all on function public.rv_cad_cli_recusar(uuid, text) from public, anon;
grant execute on function public.rv_cad_cli_recusar(uuid, text) to authenticated;
