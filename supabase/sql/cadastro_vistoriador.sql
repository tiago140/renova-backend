-- Cadastro de vistoriadores por link aberto (Tiago, 23/11/2026).
-- 1) Link público: portal.renovavistoria.com.br/cadastro-vistoriador.html — o próprio vistoriador preenche tudo
--    (pessoais, documentos, endereço, trabalho, Pix e conta, aceite LGPD) → rv_cad_vist_enviar (anon) grava um PEDIDO.
-- 2) Nada vale sem o Master: Cadastros › Vistoriadores › Pedidos de cadastro → Aprovar (função "cadastro",
--    acao aprovar_pedido: grava portal_membros + portal_membros_dados e cria o login com a senha provisória;
--    no 1º acesso ao portal ele é obrigado a trocar, e a nova senha vale no app) ou Recusar.
-- 3) Vistoriador que já existe (mesmo e-mail): o pedido atualiza os dados; Pix/conta diferentes aparecem em destaque.
-- Sem e-mail e sem WhatsApp: o Master avisa o vistoriador.

alter table public.portal_membros_dados add column if not exists extras jsonb not null default '{}'::jsonb;

create table if not exists public.rv_cad_vist_pedidos (
  id uuid primary key default gen_random_uuid(),
  criado_em timestamptz not null default now(),
  email text not null,
  cpf text not null,
  nome text not null,
  dados jsonb not null,
  situacao text not null default 'pendente' check (situacao in ('pendente', 'aprovado', 'recusado')),
  motivo text,
  decidido_por text,
  decidido_em timestamptz,
  origem jsonb
);
create index if not exists rv_cad_vist_pedidos_sit on public.rv_cad_vist_pedidos (situacao, criado_em desc);
alter table public.rv_cad_vist_pedidos enable row level security; -- só pelas funções abaixo
revoke all on public.rv_cad_vist_pedidos from anon, authenticated;

create or replace function public.rv_cad_eh_master()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.gestores g
                  where lower(g.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
                    and (g.papel = 'master' or 'master' = any(coalesce(g.papeis, '{}'))))
$$;

create or replace function public.rv_cpf_valido(p text)
returns boolean language plpgsql immutable set search_path = '' as $$
declare d text := regexp_replace(coalesce(p, ''), '\D', '', 'g'); s int; r int; i int;
begin
  if length(d) <> 11 or d ~ '^(\d)\1{10}$' then return false; end if;
  s := 0; for i in 1..9 loop s := s + substr(d, i, 1)::int * (11 - i); end loop;
  r := (s * 10) % 11; if r = 10 then r := 0; end if;
  if r <> substr(d, 10, 1)::int then return false; end if;
  s := 0; for i in 1..10 loop s := s + substr(d, i, 1)::int * (12 - i); end loop;
  r := (s * 10) % 11; if r = 10 then r := 0; end if;
  return r = substr(d, 11, 1)::int;
end $$;

-- Envio do formulário público. Valida o obrigatório, limita envios por aparelho/IP e grava o pedido.
create or replace function public.rv_cad_vist_enviar(p_dados jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_email text := lower(btrim(coalesce(p_dados ->> 'email', '')));
  v_cpf text := regexp_replace(coalesce(p_dados ->> 'cpf', ''), '\D', '', 'g');
  v_nome text := btrim(coalesce(p_dados ->> 'nome_completo', ''));
  ip text;
  v_chave text;
  v_n int;
  faltas text[] := '{}';
  campo text;
  v_id uuid;
begin
  if jsonb_typeof(p_dados) <> 'object' or length(p_dados::text) > 20000 then raise exception 'dados_invalidos'; end if;
  foreach campo in array array['nome_completo', 'apelido', 'cpf', 'rg', 'nascimento', 'whatsapp', 'email', 'cep', 'logradouro',
                               'numero', 'bairro', 'cidade', 'uf', 'regioes', 'veiculo', 'celular', 'pix_tipo', 'pix_chave',
                               'banco', 'agencia', 'conta', 'tipo_conta'] loop
    if btrim(coalesce(p_dados ->> campo, '')) = '' and coalesce(jsonb_array_length(case when jsonb_typeof(p_dados -> campo) = 'array' then p_dados -> campo end), 0) = 0 then
      faltas := faltas || campo;
    end if;
  end loop;
  if array_length(faltas, 1) > 0 then raise exception 'faltam: %', array_to_string(faltas, ', '); end if;
  if coalesce((p_dados ->> 'aceite_lgpd')::boolean, false) is not true then raise exception 'falta_aceite'; end if;
  if v_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$' then raise exception 'email_invalido'; end if;
  if not public.rv_cpf_valido(v_cpf) then raise exception 'cpf_invalido'; end if;
  if coalesce((p_dados ->> 'conta_de_outro')::boolean, false)
     and (btrim(coalesce(p_dados ->> 'titular_nome', '')) = '' or not public.rv_cpf_valido(p_dados ->> 'titular_cpf')
          and length(regexp_replace(coalesce(p_dados ->> 'titular_cpf', ''), '\D', '', 'g')) <> 14) then
    raise exception 'titular_invalido';
  end if;

  -- Limite: 5 envios por hora por IP; 200 por dia no total.
  begin
    ip := split_part(coalesce((current_setting('request.headers', true))::jsonb ->> 'x-forwarded-for', 'sem-ip'), ',', 1);
  exception when others then ip := 'sem-ip';
  end;
  foreach v_chave in array array['cadvist:ip:' || ip, 'cadvist:dia'] loop
    insert into public.rv_publico_limite as l (chave, janela, n)
    values (v_chave, case when v_chave = 'cadvist:dia' then date_trunc('day', now()) else date_trunc('hour', now()) end, 1)
    on conflict (chave, janela) do update set n = l.n + 1
    returning l.n into v_n;
    if v_n > (case when v_chave = 'cadvist:dia' then 200 else 5 end) then raise exception 'muitos_envios'; end if;
  end loop;

  -- Pedido pendente do mesmo e-mail ou CPF: substitui (a pessoa corrigiu algo).
  update public.rv_cad_vist_pedidos p set dados = p_dados, nome = v_nome, email = v_email, cpf = v_cpf,
         criado_em = now(), origem = jsonb_build_object('ip', ip)
   where p.situacao = 'pendente' and (lower(p.email) = v_email or p.cpf = v_cpf)
   returning p.id into v_id;
  if v_id is null then
    insert into public.rv_cad_vist_pedidos (email, cpf, nome, dados, origem)
    values (v_email, v_cpf, v_nome, p_dados, jsonb_build_object('ip', ip)) returning id into v_id;
  end if;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

-- Lista para o Master: pedidos com o que já existe do mesmo e-mail (para mostrar o que muda, em especial Pix e conta).
create or replace function public.rv_cad_vist_pedidos_listar(p_situacao text default 'pendente')
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.rv_cad_eh_master() then raise exception 'sem_permissao'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', p.id, 'criado_em', p.criado_em, 'email', p.email, 'cpf', p.cpf, 'nome', p.nome, 'dados', p.dados,
      'situacao', p.situacao, 'motivo', p.motivo, 'decidido_por', p.decidido_por, 'decidido_em', p.decidido_em,
      'existente', (select jsonb_build_object('nome', m.nome, 'regiao', m.regiao, 'ativo', m.ativo) from public.portal_membros m where lower(m.email) = lower(p.email)),
      'dados_atuais', (select to_jsonb(d) - 'email' from public.portal_membros_dados d where lower(d.email) = lower(p.email)),
      'tem_login', exists (select 1 from auth.users u where lower(u.email) = lower(p.email))
    ) order by p.criado_em desc)
    from public.rv_cad_vist_pedidos p
    where p_situacao = 'todos' or p.situacao = p_situacao
    limit 200), '[]'::jsonb);
end $$;

create or replace function public.rv_cad_vist_recusar(p_id uuid, p_motivo text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.rv_cad_eh_master() then raise exception 'sem_permissao'; end if;
  update public.rv_cad_vist_pedidos set situacao = 'recusado', motivo = nullif(btrim(coalesce(p_motivo, '')), ''),
         decidido_por = lower(auth.jwt() ->> 'email'), decidido_em = now()
   where id = p_id and situacao = 'pendente';
  if not found then raise exception 'pedido_nao_pendente'; end if;
end $$;

revoke all on function public.rv_cad_vist_enviar(jsonb) from public;
grant execute on function public.rv_cad_vist_enviar(jsonb) to anon, authenticated;
revoke all on function public.rv_cad_vist_pedidos_listar(text) from public, anon;
grant execute on function public.rv_cad_vist_pedidos_listar(text) to authenticated;
revoke all on function public.rv_cad_vist_recusar(uuid, text) from public, anon;
grant execute on function public.rv_cad_vist_recusar(uuid, text) to authenticated;
revoke all on function public.rv_cad_eh_master() from public, anon;
grant execute on function public.rv_cad_eh_master() to authenticated;
