-- =====================================================================
--  MAPA DA FORÇA • OPERAÇÕES  —  Banco de dados (Supabase / PostgreSQL)
--  Cole TUDO no "SQL Editor" do Supabase e clique em RUN (uma vez só).
--  Pode rodar de novo sem perder dados: o script é idempotente.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1. PERFIS (quem tem acesso ao painel de comando)
--    papel: pendente | comando | admin | bloqueado
--    Só vira ADMIN quem estiver na tabela admin_autorizado.
-- ---------------------------------------------------------------------
create table if not exists public.perfis (
  id          uuid primary key references auth.users(id) on delete cascade,
  nome        text not null default '',
  posto       text not null default '',
  matricula   text not null default '',
  telefone    text not null default '',
  papel       text not null default 'pendente'
              check (papel in ('pendente','comando','admin','bloqueado')),
  criado_em   timestamptz not null default now()
);

create or replace function public.papel_atual() returns text
language sql stable security definer set search_path = public as $$
  select papel from public.perfis where id = auth.uid()
$$;

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select papel in ('comando','admin') from public.perfis where id = auth.uid()), false)
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'admin' from public.perfis where id = auth.uid()), false)
$$;

-- Quem pode virar ADMIN sozinho ao se cadastrar: só os e-mails desta tabela.
-- O e-mail é inserido direto no SQL Editor (não fica neste arquivo público):
--   insert into public.admin_autorizado (email) values ('seu@email');
-- Todos os outros cadastros entram como PENDENTE (sem acesso) até o admin liberar.
create table if not exists public.admin_autorizado (email text primary key);
alter table public.admin_autorizado enable row level security;
revoke all on public.admin_autorizado from anon, authenticated;

-- DONO: só o(s) e-mail(s) de admin_autorizado. Único que carrega o cadastro de PMs.
create or replace function public.is_dono() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admin_autorizado a join auth.users u on lower(u.email) = lower(a.email) where u.id = auth.uid())
$$;
grant execute on function public.is_dono() to authenticated;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfis (id, nome, posto, matricula, telefone, papel)
  values (
    new.id,
    left(coalesce(new.raw_user_meta_data->>'nome', ''), 80),
    left(coalesce(new.raw_user_meta_data->>'posto', ''), 20),
    left(coalesce(new.raw_user_meta_data->>'matricula', ''), 20),
    left(coalesce(new.raw_user_meta_data->>'telefone', ''), 20),
    case when exists (select 1 from public.admin_autorizado a where lower(a.email) = lower(new.email)) then 'admin' else 'pendente' end
  )
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- 2. SERVIÇOS (cada turno de cada operação)
-- ---------------------------------------------------------------------
create or replace function public.gen_codigo() returns text
language plpgsql volatile as $$
declare
  alfabeto text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';  -- sem 0/O, 1/I
  r text := '';
  b bytea := gen_random_bytes(6);
begin
  for i in 0..5 loop
    r := r || substr(alfabeto, (get_byte(b, i) % 32) + 1, 1);
  end loop;
  return r;
end $$;

create table if not exists public.servicos (
  id            uuid primary key default gen_random_uuid(),
  operacao      text not null,
  data          date not null,
  turno         text not null default '2º TURNO',
  horario       text not null default '23h às 06h',
  pr            text not null default '',
  cpa_resp      text not null default '',
  coord         text not null default '',
  cmt_operacao  text not null default '',
  cpo           text not null default '',
  setores       text[] not null default '{}',
  codigos       jsonb  not null default '[
     {"c":"1/0","d":"","t":"neutro"},{"c":"1/1","d":"","t":"neutro"},
     {"c":"1/2","d":"","t":"neutro"},{"c":"1/3","d":"","t":"neutro"},
     {"c":"1/4","d":"","t":"neutro"},{"c":"1/5","d":"","t":"neutro"},
     {"c":"1/6","d":"","t":"neutro"},{"c":"1/7","d":"","t":"neutro"},
     {"c":"1/8","d":"","t":"neutro"},{"c":"1/9","d":"","t":"neutro"}]'::jsonb,
  produtividade jsonb  not null default '{}'::jsonb,
  info          text not null default '',
  codigo        text not null unique default public.gen_codigo(),
  estado        text not null default 'fechado'
                check (estado in ('aberto','fechado','encerrado')),
  criado_por    uuid default auth.uid(),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 3. VIATURAS / GUARNIÇÕES
-- ---------------------------------------------------------------------
create table if not exists public.viaturas (
  id            uuid primary key default gen_random_uuid(),
  servico_id    uuid not null references public.servicos(id) on delete cascade,
  prefixo       text not null check (length(trim(prefixo)) between 1 and 40),
  tipo          text not null default 'VTR',
  qtd           int  not null default 1 check (qtd between 1 and 50),
  opm           text not null default '',
  comando       text not null default '',
  setor         text not null default '',
  missao        text not null default '',
  integrantes   jsonb not null default '[]'::jsonb,
  obs           text not null default '',
  status        text not null default '',
  status_obs    text not null default '',
  status_em     timestamptz,
  ordem         int  not null default 0,
  origem        text not null default 'comando',
  token         uuid not null default gen_random_uuid(),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create unique index if not exists viaturas_prefixo_unico
  on public.viaturas (servico_id, upper(regexp_replace(prefixo, '\s', '', 'g')));
create index if not exists viaturas_servico on public.viaturas (servico_id);
create unique index if not exists viaturas_token on public.viaturas (token);

-- ---------------------------------------------------------------------
-- 4. EVENTOS (histórico de status/destinos de cada VTR)
-- ---------------------------------------------------------------------
create table if not exists public.eventos (
  id          bigint generated always as identity primary key,
  servico_id  uuid not null references public.servicos(id) on delete cascade,
  viatura_id  uuid references public.viaturas(id) on delete cascade,
  codigo      text not null default '',
  obs         text not null default '',
  autor       text not null default '',
  em          timestamptz not null default now()
);
create index if not exists eventos_servico on public.eventos (servico_id, em desc);

-- ---------------------------------------------------------------------
-- 5. CADASTRO DE POLICIAIS (autopreenchimento pela CI – Carteira de Identidade Militar)
--    Nunca fica exposto: só o comando lê; o PM só consegue buscar
--    a SUA CI, e apenas com o código de um serviço ativo.
-- ---------------------------------------------------------------------
create table if not exists public.policiais (
  matricula     text primary key,
  nome          text not null default '',
  nome_guerra   text not null default '',
  posto         text not null default '',
  telefone      text not null default '',
  atualizado_em timestamptz not null default now()
);
alter table public.policiais add column if not exists quadro   text not null default '';
alter table public.policiais add column if not exists opm      text not null default '';
alter table public.policiais add column if not exists opm_data text not null default '';
alter table public.policiais add column if not exists fonte    text not null default '';

-- Efetivo ativo do Portal da Transparência (nome completo + graduação).
-- Não tem CI: serve para achar o PM pelo nome quando a CI ainda não é conhecida.
create table if not exists public.efetivo (
  id        bigint generated always as identity primary key,
  nome      text not null,
  posto     text not null default '',
  lotacao   text not null default '',
  busca     text not null default ''
);
create index if not exists efetivo_busca on public.efetivo (busca text_pattern_ops);

-- ---------------------------------------------------------------------
-- 6. FUNÇÕES AUXILIARES
-- ---------------------------------------------------------------------
create or replace function public.touch() returns trigger
language plpgsql as $$ begin new.atualizado_em := now(); return new; end $$;

drop trigger if exists servicos_touch on public.servicos;
create trigger servicos_touch before update on public.servicos
  for each row execute function public.touch();
drop trigger if exists viaturas_touch on public.viaturas;
create trigger viaturas_touch before update on public.viaturas
  for each row execute function public.touch();

-- Normaliza a lista de integrantes (limites de tamanho, só campos esperados)
create or replace function public.limpa_integrantes(j jsonb) returns jsonb
language sql immutable as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'posto',     left(upper(trim(coalesce(e->>'posto',''))), 12),
      'nome',      left(upper(trim(coalesce(e->>'nome',''))), 60),
      'nome_completo', left(upper(trim(coalesce(e->>'nome_completo',''))), 90),
      'matricula', left(regexp_replace(coalesce(e->>'matricula',''), '[^0-9A-Za-z]', '', 'g'), 15),
      'telefone',  left(regexp_replace(coalesce(e->>'telefone',''), '[^0-9]', '', 'g'), 13),
      'cmt',       coalesce((e->>'cmt')::boolean, false),
      'funcao',    case when coalesce((e->>'cmt')::boolean, false) then 'cmt' when e->>'funcao' = 'mot' then 'mot' else 'pat' end
    ) order by ord), '[]'::jsonb)
  from jsonb_array_elements(case when jsonb_typeof(j) = 'array' then j else '[]'::jsonb end)
       with ordinality as t(e, ord)
  where ord <= 15 and trim(coalesce(e->>'nome','')) <> ''
$$;

-- CI que já está em OUTRA viatura do mesmo serviço (ou null)
create or replace function public.conflito_matricula(p_servico uuid, p_excluir uuid, p_integ jsonb)
returns text language sql stable security definer set search_path = public as $$
  select n.e->>'matricula' || ' (' || (n.e->>'posto') || ' ' || (n.e->>'nome') || ') já está na VTR ' || v.prefixo
  from jsonb_array_elements(p_integ) n(e)
  join public.viaturas v on v.servico_id = p_servico and v.id is distinct from p_excluir
  join lateral jsonb_array_elements(v.integrantes) o(e) on true
  where coalesce(n.e->>'matricula','') <> '' and o.e->>'matricula' = n.e->>'matricula'
  limit 1
$$;

-- Aprende com cada cadastro: guarda nome/posto/telefone por CI
create or replace function public.aprende_policiais() returns trigger
language plpgsql security definer set search_path = public as $$
declare e jsonb;
begin
  for e in select * from jsonb_array_elements(new.integrantes) loop
    if coalesce(e->>'matricula','') <> '' then
      insert into public.policiais as p (matricula, nome, nome_guerra, posto, telefone)
      values (e->>'matricula', coalesce(e->>'nome_completo',''), coalesce(e->>'nome',''), coalesce(e->>'posto',''), coalesce(e->>'telefone',''))
      on conflict (matricula) do update set
        nome          = case when p.nome = '' then excluded.nome else p.nome end,
        nome_guerra   = case when p.nome_guerra = '' then excluded.nome_guerra else p.nome_guerra end,
        posto         = case when excluded.posto <> '' then excluded.posto else p.posto end,
        telefone      = case when excluded.telefone <> '' then excluded.telefone else p.telefone end,
        atualizado_em = now();
    end if;
  end loop;
  return new;
end $$;

drop trigger if exists viaturas_aprende on public.viaturas;
create trigger viaturas_aprende after insert or update of integrantes on public.viaturas
  for each row execute function public.aprende_policiais();

-- Dados de um serviço que podem ser vistos por quem tem o código
create or replace function public.servico_publico(s public.servicos) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', s.id, 'operacao', s.operacao, 'data', s.data, 'turno', s.turno,
    'horario', s.horario, 'pr', s.pr, 'setores', to_jsonb(s.setores),
    'codigos', s.codigos, 'estado', s.estado, 'codigo', s.codigo)
$$;

-- ---------------------------------------------------------------------
-- 7. FUNÇÕES PÚBLICAS (usadas pelo PM sem login, com código/token)
-- ---------------------------------------------------------------------
create or replace function public.pub_servico(p_codigo text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.servicos;
begin
  select * into s from public.servicos where codigo = upper(trim(p_codigo));
  if not found or s.estado = 'encerrado' then
    raise exception 'Código inválido ou serviço encerrado.';
  end if;
  return public.servico_publico(s);
end $$;

create or replace function public.pub_lookup(p_codigo text, p_matricula text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p public.policiais;
begin
  if not exists (select 1 from public.servicos where codigo = upper(trim(p_codigo)) and estado <> 'encerrado') then
    return null;
  end if;
  select * into p from public.policiais
   where matricula = regexp_replace(coalesce(p_matricula,''), '[^0-9A-Za-z]', '', 'g');
  if not found then return null; end if;
  return jsonb_build_object('nome', coalesce(nullif(p.nome_guerra,''), ''), 'nome_completo', p.nome, 'posto', p.posto, 'opm', p.opm);
end $$;

-- Busca pelo nome completo no efetivo do Portal da Transparência
create or replace function public.pub_busca_nome(p_codigo text, p_q text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare q text := upper(trim(translate(coalesce(p_q,''),
  'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ',
  'aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC')));
begin
  if not public.is_staff() and not exists (select 1 from public.servicos where codigo = upper(trim(p_codigo)) and estado <> 'encerrado') then
    return '[]'::jsonb;
  end if;
  if length(q) < 4 then return '[]'::jsonb; end if;
  -- 1º: cadastro com CI (boletins); 2º: efetivo do Portal da Transparência (sem CI)
  return coalesce((
    select jsonb_agg(r) from (
      select * from (
        select jsonb_build_object('ci', p.matricula, 'nome', p.nome, 'nome_guerra', p.nome_guerra, 'posto', p.posto, 'lotacao', p.opm) r, 0 o, p.nome n
        from public.policiais p
        where (select bool_and(upper(translate(p.nome, 'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ', 'aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC')) like '%' || x || '%')
               from unnest(string_to_array(q, ' ')) x where x <> '')
        order by p.nome limit 8
      ) a
      union all
      select * from (
        select jsonb_build_object('ci', '', 'nome', e.nome, 'nome_guerra', '', 'posto', e.posto, 'lotacao', e.lotacao) r, 1 o, e.nome n
        from public.efetivo e
        where (select bool_and(e.busca like '%' || x || '%') from unnest(string_to_array(q, ' ')) x where x <> '')
          and not exists (select 1 from public.policiais p where upper(p.nome) = upper(e.nome))
        order by e.nome limit 8
      ) b
      order by o, n limit 8
    ) t), '[]'::jsonb);
end $$;

create or replace function public.pub_submit(p_codigo text, p_dados jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  s public.servicos;
  v public.viaturas;
  integ jsonb := public.limpa_integrantes(p_dados->'integrantes');
  conflito text;
begin
  select * into s from public.servicos where codigo = upper(trim(p_codigo));
  if not found then raise exception 'Código inválido.'; end if;
  if s.estado <> 'aberto' then raise exception 'O preenchimento está fechado. Fale com o comando da operação.'; end if;
  if trim(coalesce(p_dados->>'prefixo','')) = '' then raise exception 'Informe o prefixo da viatura.'; end if;
  if jsonb_array_length(integ) = 0 then raise exception 'Informe ao menos um integrante.'; end if;
  if exists (select 1 from public.viaturas where servico_id = s.id
             and upper(regexp_replace(prefixo,'\s','','g')) = upper(regexp_replace(p_dados->>'prefixo','\s','','g'))) then
    raise exception 'A VTR % já foi cadastrada neste serviço. Se precisar corrigir, use o link de edição ou fale com o comando.', upper(trim(p_dados->>'prefixo'));
  end if;
  conflito := public.conflito_matricula(s.id, null, integ);
  if conflito is not null then raise exception 'CI %', conflito; end if;

  insert into public.viaturas (servico_id, prefixo, tipo, qtd, opm, comando, setor, missao, integrantes, obs, origem, horario, modalidade)
  values (s.id,
    left(upper(trim(p_dados->>'prefixo')), 40),
    left(upper(coalesce(nullif(trim(p_dados->>'tipo'),''),'VTR')), 15),
    greatest(1, least(50, coalesce((p_dados->>'qtd')::int, 1))),
    left(upper(trim(coalesce(p_dados->>'opm',''))), 40),
    left(upper(trim(coalesce(p_dados->>'comando',''))), 40),
    left(upper(trim(coalesce(p_dados->>'setor',''))), 80),
    left(upper(trim(coalesce(p_dados->>'missao',''))), 80),
    integ,
    left(trim(coalesce(p_dados->>'obs','')), 300),
    'publico',
    left(trim(coalesce(p_dados->>'horario','')), 30),
    left(upper(trim(coalesce(p_dados->>'modalidade',''))), 30))
  returning * into v;

  insert into public.eventos (servico_id, viatura_id, codigo, obs, autor)
  values (s.id, v.id, 'CADASTRO', 'Cadastrada pela guarnição', 'GU ' || v.prefixo);

  return jsonb_build_object('id', v.id, 'token', v.token);
end $$;

create or replace function public.pub_get(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v public.viaturas; s public.servicos;
begin
  select * into v from public.viaturas where token = p_token;
  if not found then raise exception 'Cadastro não encontrado (pode ter sido removido pelo comando).'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
  return jsonb_build_object(
    'servico', public.servico_publico(s),
    'viatura', to_jsonb(v) - 'token');
end $$;

create or replace function public.pub_update(p_token uuid, p_dados jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  v public.viaturas; s public.servicos;
  integ jsonb := public.limpa_integrantes(p_dados->'integrantes');
  conflito text;
begin
  select * into v from public.viaturas where token = p_token;
  if not found then raise exception 'Cadastro não encontrado.'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado <> 'aberto' then raise exception 'O preenchimento está fechado. Alterações só pelo comando.'; end if;
  if trim(coalesce(p_dados->>'prefixo','')) = '' then raise exception 'Informe o prefixo da viatura.'; end if;
  if jsonb_array_length(integ) = 0 then raise exception 'Informe ao menos um integrante.'; end if;
  if exists (select 1 from public.viaturas where servico_id = s.id and id <> v.id
             and upper(regexp_replace(prefixo,'\s','','g')) = upper(regexp_replace(p_dados->>'prefixo','\s','','g'))) then
    raise exception 'Já existe outra VTR % neste serviço.', upper(trim(p_dados->>'prefixo'));
  end if;
  conflito := public.conflito_matricula(s.id, v.id, integ);
  if conflito is not null then raise exception 'CI %', conflito; end if;

  update public.viaturas set
    prefixo = left(upper(trim(p_dados->>'prefixo')), 40),
    tipo    = left(upper(coalesce(nullif(trim(p_dados->>'tipo'),''),'VTR')), 15),
    qtd     = greatest(1, least(50, coalesce((p_dados->>'qtd')::int, 1))),
    opm     = left(upper(trim(coalesce(p_dados->>'opm',''))), 40),
    comando = left(upper(trim(coalesce(p_dados->>'comando',''))), 40),
    setor   = case when v.setor_fixo then v.setor else left(upper(trim(coalesce(p_dados->>'setor',''))), 80) end,
    missao  = left(upper(trim(coalesce(p_dados->>'missao',''))), 80),
    integrantes = integ,
    obs     = left(trim(coalesce(p_dados->>'obs','')), 300),
    horario = left(trim(coalesce(p_dados->>'horario','')), 30),
    modalidade = left(upper(trim(coalesce(p_dados->>'modalidade',''))), 30)
  where id = v.id;
  return jsonb_build_object('ok', true);
end $$;

-- Status / destino: comando a qualquer momento; guarnição pelo token
create or replace function public.set_status(p_viatura uuid, p_token uuid, p_codigo text, p_obs text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; s public.servicos; autor text;
begin
  if public.is_staff() and p_viatura is not null then
    select * into v from public.viaturas where id = p_viatura;
    select coalesce(nullif(trim(posto || ' ' || nome), ''), 'COMANDO') into autor from public.perfis where id = auth.uid();
  else
    select * into v from public.viaturas where token = p_token;
    autor := 'GU ' || coalesce(v.prefixo, '');
  end if;
  if v.id is null then raise exception 'Viatura não encontrada.'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;

  update public.viaturas set
    status = left(trim(coalesce(p_codigo,'')), 12),
    status_obs = left(trim(coalesce(p_obs,'')), 160),
    status_em = now()
  where id = v.id;

  insert into public.eventos (servico_id, viatura_id, codigo, obs, autor)
  values (s.id, v.id, left(trim(coalesce(p_codigo,'')), 12), left(trim(coalesce(p_obs,'')), 160), autor);
  return jsonb_build_object('ok', true, 'em', now());
end $$;

-- ---------------------------------------------------------------------
-- 8. SEGURANÇA (RLS) — ninguém lê nada sem ser comando/admin
-- ---------------------------------------------------------------------
alter table public.perfis    enable row level security;
alter table public.servicos  enable row level security;
alter table public.viaturas  enable row level security;
alter table public.eventos   enable row level security;
alter table public.policiais enable row level security;
alter table public.efetivo   enable row level security;

drop policy if exists efetivo_sel on public.efetivo;
create policy efetivo_sel on public.efetivo for select using (public.is_staff());
drop policy if exists efetivo_adm on public.efetivo;
create policy efetivo_adm on public.efetivo for all using (public.is_dono()) with check (public.is_dono());

drop policy if exists perfis_sel on public.perfis;
create policy perfis_sel on public.perfis for select using (id = auth.uid() or public.is_admin());
drop policy if exists perfis_upd on public.perfis;
create policy perfis_upd on public.perfis for update using (public.is_admin()) with check (public.is_admin());
drop policy if exists perfis_del on public.perfis;
create policy perfis_del on public.perfis for delete using (public.is_admin() and id <> auth.uid());

drop policy if exists servicos_sel on public.servicos;
create policy servicos_sel on public.servicos for select using (public.is_staff());
drop policy if exists servicos_ins on public.servicos;
create policy servicos_ins on public.servicos for insert with check (public.is_staff());
drop policy if exists servicos_upd on public.servicos;
create policy servicos_upd on public.servicos for update using (public.is_staff()) with check (public.is_staff());
drop policy if exists servicos_del on public.servicos;
create policy servicos_del on public.servicos for delete using (public.is_admin());

drop policy if exists viaturas_all on public.viaturas;
create policy viaturas_all on public.viaturas for all using (public.is_staff()) with check (public.is_staff());

drop policy if exists eventos_sel on public.eventos;
create policy eventos_sel on public.eventos for select using (public.is_staff());
drop policy if exists eventos_ins on public.eventos;
create policy eventos_ins on public.eventos for insert with check (public.is_staff());

drop policy if exists policiais_sel on public.policiais;
create policy policiais_sel on public.policiais for select using (public.is_staff());
drop policy if exists policiais_adm on public.policiais;
create policy policiais_adm on public.policiais for all using (public.is_dono()) with check (public.is_dono());

-- Permissões das funções
revoke all on function public.pub_servico(text)            from public;
revoke all on function public.pub_lookup(text, text)       from public;
revoke all on function public.pub_submit(text, jsonb)      from public;
revoke all on function public.pub_get(uuid)                from public;
revoke all on function public.pub_update(uuid, jsonb)      from public;
revoke all on function public.set_status(uuid, uuid, text, text) from public;
revoke all on function public.conflito_matricula(uuid, uuid, jsonb) from public;
grant execute on function public.pub_servico(text)         to anon, authenticated;
grant execute on function public.pub_lookup(text, text)    to anon, authenticated;
revoke all on function public.pub_busca_nome(text, text)   from public;
grant execute on function public.pub_busca_nome(text, text) to anon, authenticated;
grant execute on function public.pub_submit(text, jsonb)   to anon, authenticated;
grant execute on function public.pub_get(uuid)             to anon, authenticated;
grant execute on function public.pub_update(uuid, jsonb)   to anon, authenticated;
grant execute on function public.set_status(uuid, uuid, text, text) to anon, authenticated;
grant execute on function public.conflito_matricula(uuid, uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------
-- 9. TEMPO REAL (o painel atualiza sozinho)
-- ---------------------------------------------------------------------
do $$
begin
  begin alter publication supabase_realtime add table public.servicos;  exception when others then null; end;
  begin alter publication supabase_realtime add table public.viaturas;  exception when others then null; end;
  begin alter publication supabase_realtime add table public.eventos;   exception when others then null; end;
end $$;


-- ---------------------------------------------------------------------
-- 10. COMANDO E CONTROLE: roteiro, previsão, mapa, ocorrências, modelos
-- ---------------------------------------------------------------------
alter table public.servicos add column if not exists previsto    jsonb not null default '[]'::jsonb;
alter table public.servicos add column if not exists roteiro     jsonb not null default '[]'::jsonb;
alter table public.servicos add column if not exists pontos      jsonb not null default '[]'::jsonb;
alter table public.servicos add column if not exists contatos    jsonb not null default '[]'::jsonb;
alter table public.servicos add column if not exists materiais   jsonb not null default '{}'::jsonb;
alter table public.servicos add column if not exists observacoes jsonb not null default '{}'::jsonb;
alter table public.servicos add column if not exists extras      jsonb not null default '{}'::jsonb;

-- pontos (sem os alvos) e área do serviço para o mapa da guarnição
create or replace function public.servico_publico(s public.servicos) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', s.id, 'operacao', s.operacao, 'data', s.data, 'turno', s.turno,
    'horario', s.horario, 'pr', s.pr, 'setores', to_jsonb(s.setores),
    'codigos', s.codigos, 'estado', s.estado, 'codigo', s.codigo,
    'pontos', coalesce((select jsonb_agg(p) from jsonb_array_elements(s.pontos) p where p->>'tipo' <> 'alvo'), '[]'::jsonb),
    'extras', jsonb_build_object('area', coalesce(s.extras->>'area', ''), 'gps_tol', coalesce(s.extras->>'gps_tol', ''),
                                 'cartoes', coalesce(s.extras->'cartoes', '[]'::jsonb),
                                 'cart_area', coalesce(s.extras->>'cart_area', ''), 'cart_foco', coalesce(s.extras->'cart_foco', 'true'::jsonb),
                                 'area_int', s.extras->'area_int', 'area_int_nome', coalesce(s.extras->>'area_int_nome', ''), 'cart_zonas', s.extras->'cart_zonas'))
$$;

alter table public.viaturas add column if not exists lat      double precision;
alter table public.viaturas add column if not exists lng      double precision;
alter table public.viaturas add column if not exists pos_prec real;
alter table public.viaturas add column if not exists pos_em   timestamptz;
alter table public.viaturas add column if not exists parado_desde timestamptz;
alter table public.viaturas add column if not exists setor_fixo boolean not null default false;
alter table public.viaturas add column if not exists gps_off boolean not null default false;
alter table public.viaturas add column if not exists substituicoes jsonb not null default '[]'::jsonb;
alter table public.viaturas add column if not exists gps_gu_off boolean not null default false;

create table if not exists public.registros (
  id          bigint generated always as identity primary key,
  servico_id  uuid not null references public.servicos(id) on delete cascade,
  tipo        text not null check (tipo in ('ocorrencia','falta','atraso','nota')),
  dados       jsonb not null default '{}'::jsonb,
  autor       text not null default '',
  criado_em   timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create index if not exists registros_servico on public.registros (servico_id, criado_em desc);
drop trigger if exists registros_touch on public.registros;
create trigger registros_touch before update on public.registros for each row execute function public.touch();

create table if not exists public.posicoes (
  id          bigint generated always as identity primary key,
  servico_id  uuid not null references public.servicos(id) on delete cascade,
  viatura_id  uuid not null references public.viaturas(id) on delete cascade,
  lat double precision not null, lng double precision not null, prec real,
  em          timestamptz not null default now()
);
create index if not exists posicoes_vtr on public.posicoes (viatura_id, em desc);

create table if not exists public.modelos (
  id          uuid primary key default gen_random_uuid(),
  nome        text not null,
  dados       jsonb not null default '{}'::jsonb,
  atualizado_em timestamptz not null default now()
);

alter table public.registros enable row level security;
alter table public.posicoes  enable row level security;
alter table public.modelos   enable row level security;
drop policy if exists registros_all on public.registros;
create policy registros_all on public.registros for all using (public.is_staff()) with check (public.is_staff());
drop policy if exists posicoes_sel on public.posicoes;
create policy posicoes_sel on public.posicoes for select using (public.is_staff());
drop policy if exists modelos_all on public.modelos;
create policy modelos_all on public.modelos for all using (public.is_staff()) with check (public.is_staff());

-- Posição enviada pela guarnição (link da VTR) ou pelo comando
create or replace function public.pub_posicao(p_token uuid, p_lat double precision, p_lng double precision, p_prec real)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; s public.servicos;
begin
  select * into v from public.viaturas where token = p_token;
  if not found then raise exception 'Viatura não encontrada.'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
  if v.gps_off then raise exception 'Localização encerrada pelo comando.'; end if;
  if p_lat is null or p_lng is null or abs(p_lat) > 90 or abs(p_lng) > 180 then raise exception 'Posição inválida.'; end if;
  if v.pos_em is not null and v.pos_em > now() - interval '20 seconds' then return jsonb_build_object('ok', true, 'ignorado', true); end if;
  update public.viaturas set lat = p_lat, lng = p_lng, pos_prec = p_prec, pos_em = now(), gps_gu_off = false,
    parado_desde = case when v.lat is null or v.parado_desde is null
      or sqrt(power((p_lat - v.lat) * 111320, 2) + power((p_lng - v.lng) * 111320 * cos(radians(p_lat)), 2)) > 50
      then now() else v.parado_desde end
  where id = v.id;
  insert into public.posicoes (servico_id, viatura_id, lat, lng, prec) values (s.id, v.id, p_lat, p_lng, p_prec);
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.pub_posicao(uuid, double precision, double precision, real) from public;
grant execute on function public.pub_posicao(uuid, double precision, double precision, real) to anon, authenticated;

do $$
begin
  begin alter publication supabase_realtime add table public.registros; exception when others then null; end;
end $$;


-- ---------------------------------------------------------------------
-- 11. SERVIÇO ORDINÁRIO E PRODUTIVIDADE POR GUARNIÇÃO
-- ---------------------------------------------------------------------
alter table public.viaturas add column if not exists horario text not null default '';
alter table public.viaturas add column if not exists modalidade text not null default '';
alter table public.viaturas add column if not exists produtividade jsonb not null default '{}'::jsonb;
alter table public.registros drop constraint if exists registros_tipo_check;
alter table public.registros add constraint registros_tipo_check
  check (tipo in ('ocorrencia','falta','atraso','dispensa','funcao','nao_montada','nota'));

-- A guarnição lança a produtividade da própria VTR pelo link
create or replace function public.pub_prod(p_token uuid, p_dados jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; s public.servicos; limpo jsonb := '{}'::jsonb; k text; val text;
begin
  select * into v from public.viaturas where token = p_token;
  if not found then raise exception 'Viatura não encontrada.'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
  for k, val in select key, value #>> '{}' from jsonb_each(coalesce(p_dados, '{}'::jsonb)) loop
    if k ~ '^[a-z_]{1,30}$' and val ~ '^[0-9]{1,6}$' and val::int > 0 then limpo := limpo || jsonb_build_object(k, val::int); end if;
  end loop;
  update public.viaturas set produtividade = limpo where id = v.id;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.pub_prod(uuid, jsonb) from public;
grant execute on function public.pub_prod(uuid, jsonb) to anon, authenticated;

-- FIM. Depois de rodar: abra a página, clique em "Comando" > "Criar conta".
-- A primeira conta criada vira ADMINISTRADOR.

-- ---------------------------------------------------------------------
-- 12. PERMISSÕES DA API (projetos novos não expõem tabelas automaticamente)
--     O acesso real continua controlado pelas regras RLS acima.
-- ---------------------------------------------------------------------
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
revoke all on public.admin_autorizado from anon, authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- recuperar o link da VTR: CI + telefone de um integrante (os dois precisam bater)
create or replace function public.pub_recupera(p_codigo text, p_ci text, p_tel text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.servicos;
  m text := regexp_replace(coalesce(p_ci,''), '[^0-9]', '', 'g');
  t text := right(regexp_replace(coalesce(p_tel,''), '[^0-9]', '', 'g'), 9);
begin
  select * into s from public.servicos where codigo = upper(trim(p_codigo));
  if not found or s.estado = 'encerrado' then raise exception 'Serviço não encontrado ou encerrado.'; end if;
  if length(m) < 3 or length(t) < 8 then raise exception 'Informe a CI e o telefone.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('token', v.token, 'prefixo', v.prefixo, 'tipo', v.tipo, 'opm', v.opm))
    from public.viaturas v
    where v.servico_id = s.id and exists (
      select 1 from jsonb_array_elements(v.integrantes) i
      where regexp_replace(coalesce(i->>'matricula',''), '[^0-9]', '', 'g') = m
        and right(regexp_replace(coalesce(i->>'telefone',''), '[^0-9]', '', 'g'), 9) = t)), '[]'::jsonb);
end $$;
revoke all on function public.pub_recupera(text, text, text) from public;
grant execute on function public.pub_recupera(text, text, text) to anon, authenticated;


-- ===================== convites para acompanhar o serviço (só leitura) =====================
create table if not exists public.convites (
  id            uuid primary key default gen_random_uuid(),
  token         uuid not null unique default gen_random_uuid(),
  servico_id    uuid not null references public.servicos(id) on delete cascade,
  ci            text not null,
  posto         text,
  nome          text,
  funcao        text,
  telefone      text,
  ver_telefones boolean not null default true,
  ver_alvos     boolean not null default false,
  expira_em     timestamptz not null,
  revogado      boolean not null default false,
  criado_por    text,
  criado_em     timestamptz not null default now(),
  ultimo_acesso timestamptz
);
create index if not exists convites_servico on public.convites(servico_id);
alter table public.convites enable row level security;
drop policy if exists convites_all on public.convites;
create policy convites_all on public.convites for all using (public.is_staff()) with check (public.is_staff());

create or replace function public.pub_convite(p_token uuid, p_ci text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare c public.convites; s public.servicos; vs jsonb; rs jsonb; sv jsonb;
begin
  select * into c from public.convites where token = p_token;
  if not found then raise exception 'Convite inválido.'; end if;
  if c.revogado then raise exception 'Convite revogado pelo comando.'; end if;
  if c.expira_em < now() then raise exception 'Convite expirado.'; end if;
  if regexp_replace(coalesce(p_ci, ''), '\D', '', 'g') <> regexp_replace(c.ci, '\D', '', 'g') then raise exception 'A CI não confere com a do convite.'; end if;
  select * into s from public.servicos where id = c.servico_id;
  update public.convites set ultimo_acesso = now() where id = c.id;
  select coalesce(jsonb_agg(case when c.ver_telefones then to_jsonb(v) - 'token'
      else (to_jsonb(v) - 'token') || jsonb_build_object('integrantes', (select coalesce(jsonb_agg(i - 'telefone'), '[]'::jsonb) from jsonb_array_elements(v.integrantes) i)) end
      order by v.comando, v.opm, v.ordem, v.criado_em), '[]'::jsonb)
    into vs from public.viaturas v where v.servico_id = s.id;
  select coalesce(jsonb_agg(to_jsonb(r) order by r.criado_em desc), '[]'::jsonb) into rs from public.registros r where r.servico_id = s.id;
  sv := (to_jsonb(s) - 'codigo') || jsonb_build_object('pontos', case when c.ver_alvos then s.pontos
          else coalesce((select jsonb_agg(p) from jsonb_array_elements(s.pontos) p where p->>'tipo' <> 'alvo'), '[]'::jsonb) end);
  if not c.ver_telefones then sv := sv - 'contatos'; end if;
  return jsonb_build_object(
    'convite', jsonb_build_object('posto', c.posto, 'nome', c.nome, 'funcao', c.funcao, 'expira_em', c.expira_em, 'ver_telefones', c.ver_telefones),
    'servico', sv, 'viaturas', vs, 'registros', rs);
end $$;
revoke all on function public.pub_convite(uuid, text) from public;
grant execute on function public.pub_convite(uuid, text) to anon, authenticated;


-- a guarnição desligou o compartilhamento: o comando vê na hora (não fica "online" até vencer)
create or replace function public.pub_gps_off(p_token uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  update public.viaturas set gps_gu_off = true where token = p_token;
  if not found then raise exception 'Viatura não encontrada.'; end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.pub_gps_off(uuid) from public;
grant execute on function public.pub_gps_off(uuid) to anon, authenticated;


-- ===================== convite de acesso: conta de COMANDO já autorizada =====================
create table if not exists public.convites_acesso (
  id          uuid primary key default gen_random_uuid(),
  token       uuid not null unique default gen_random_uuid(),
  ci          text not null,
  posto       text,
  nome        text,
  telefone    text,
  papel       text not null default 'comando' check (papel in ('comando')),
  expira_em   timestamptz not null,
  revogado    boolean not null default false,
  usado_em    timestamptz,
  usado_por   uuid,
  usado_email text,
  criado_por  text,
  criado_em   timestamptz not null default now()
);
alter table public.convites_acesso enable row level security;
drop policy if exists convites_acesso_adm on public.convites_acesso;
create policy convites_acesso_adm on public.convites_acesso for all using (public.is_admin()) with check (public.is_admin());

-- dados mínimos do convite para a tela de aceite (sem expor a CI)
create or replace function public.pub_convite_acesso(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c public.convites_acesso;
begin
  select * into c from public.convites_acesso where token = p_token;
  if not found then raise exception 'Convite inválido.'; end if;
  if c.revogado then raise exception 'Convite revogado pelo administrador.'; end if;
  if c.usado_em is not null then raise exception 'Este convite já foi utilizado. Entre com o e-mail e a senha cadastrados.'; end if;
  if c.expira_em < now() then raise exception 'Convite expirado. Peça um novo ao administrador.'; end if;
  return jsonb_build_object('posto', c.posto, 'nome', c.nome, 'papel', c.papel, 'expira_em', c.expira_em, 'telefone', c.telefone);
end $$;
revoke all on function public.pub_convite_acesso(uuid) from public;
grant execute on function public.pub_convite_acesso(uuid) to anon, authenticated;

-- novo usuário: se veio com convite válido e a CI confere, já entra com a função do convite
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_papel text; cv public.convites_acesso; tk uuid;
begin
  v_papel := case when exists (select 1 from public.admin_autorizado a where lower(a.email) = lower(new.email)) then 'admin' else 'pendente' end;
  if v_papel = 'pendente' and (new.raw_user_meta_data ? 'convite') then
    begin tk := (new.raw_user_meta_data->>'convite')::uuid; exception when others then tk := null; end;
    if tk is not null then
      select * into cv from public.convites_acesso where token = tk and not revogado and usado_em is null and expira_em > now() for update;
      if found and regexp_replace(coalesce(new.raw_user_meta_data->>'matricula', ''), '\D', '', 'g') = regexp_replace(cv.ci, '\D', '', 'g') then
        v_papel := cv.papel;
        update public.convites_acesso set usado_em = now(), usado_por = new.id, usado_email = new.email where id = cv.id;
      end if;
    end if;
  end if;
  insert into public.perfis (id, nome, posto, matricula, telefone, papel)
  values (
    new.id,
    left(coalesce(new.raw_user_meta_data->>'nome', ''), 80),
    left(coalesce(new.raw_user_meta_data->>'posto', ''), 20),
    left(coalesce(new.raw_user_meta_data->>'matricula', ''), 20),
    left(coalesce(new.raw_user_meta_data->>'telefone', ''), 20),
    v_papel
  )
  on conflict (id) do nothing;
  return new;
end $$;

-- quem já tem conta (pendente) aceita o convite depois de entrar
create or replace function public.aceita_convite_acesso(p_token uuid, p_ci text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare cv public.convites_acesso; pf public.perfis;
begin
  if auth.uid() is null then raise exception 'Entre com a sua conta primeiro.'; end if;
  select * into cv from public.convites_acesso where token = p_token for update;
  if not found or cv.revogado or cv.usado_em is not null or cv.expira_em < now() then raise exception 'Convite inválido, usado ou expirado.'; end if;
  if regexp_replace(coalesce(p_ci, ''), '\D', '', 'g') <> regexp_replace(cv.ci, '\D', '', 'g') then raise exception 'A CI não confere com a do convite.'; end if;
  select * into pf from public.perfis where id = auth.uid();
  if pf.papel in ('admin', 'bloqueado') then raise exception 'Esta conta não pode usar o convite.'; end if;
  update public.perfis set papel = cv.papel, matricula = coalesce(nullif(matricula, ''), regexp_replace(p_ci, '\D', '', 'g')),
    posto = coalesce(nullif(posto, ''), cv.posto), nome = coalesce(nullif(nome, ''), cv.nome) where id = auth.uid();
  update public.convites_acesso set usado_em = now(), usado_por = auth.uid(), usado_email = (select email from auth.users where id = auth.uid()) where id = cv.id;
  return jsonb_build_object('ok', true, 'papel', cv.papel);
end $$;
revoke all on function public.aceita_convite_acesso(uuid, text) from public;
grant execute on function public.aceita_convite_acesso(uuid, text) to authenticated;

-- ===================== PERMISSÕES POR USUÁRIO (restrito) =====================
-- papel: comando (opera, com permissões por item) | leitor (só acompanha, por RPC e sem acesso às tabelas)
-- perms: {criar_servico, editar_servico, editar_vtr, status, ocorrencias, cartoes, mapa, telefones, alvos} (comando: ausente = permitido)
-- servicos: null = todos; lista = só esses serviços. acesso_ate: depois disso o acesso some sozinho.
alter table public.perfis drop constraint if exists perfis_papel_check;
alter table public.perfis add constraint perfis_papel_check check (papel in ('pendente','comando','leitor','admin','bloqueado'));
alter table public.perfis add column if not exists perms jsonb;
alter table public.perfis add column if not exists servicos uuid[];
alter table public.perfis add column if not exists acesso_ate timestamptz;

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'admin' or (papel = 'comando' and (acesso_ate is null or acesso_ate > now())) from public.perfis where id = auth.uid()), false)
$$;
create or replace function public.is_leitor() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'leitor' and (acesso_ate is null or acesso_ate > now()) from public.perfis where id = auth.uid()), false)
$$;
create or replace function public.pode(p text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select case when papel = 'admin' then true
                               when papel = 'comando' and (acesso_ate is null or acesso_ate > now()) then coalesce((perms->>p)::boolean, true)
                               when papel = 'leitor' and (acesso_ate is null or acesso_ate > now()) and p in ('telefones','alvos','ocorrencias_ver') then coalesce((perms->>p)::boolean, false)
                               else false end from public.perfis where id = auth.uid()), false)
$$;
create or replace function public.pode_servico(sid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'admin' or (papel in ('comando','leitor') and (acesso_ate is null or acesso_ate > now()) and (servicos is null or sid = any(servicos)))
                   from public.perfis where id = auth.uid()), false)
$$;
grant execute on function public.is_leitor() to authenticated;
grant execute on function public.pode(text) to authenticated;
grant execute on function public.pode_servico(uuid) to authenticated;

-- tabelas: leitura só dos serviços liberados; escrita conforme a permissão
drop policy if exists servicos_sel on public.servicos;
create policy servicos_sel on public.servicos for select using (public.is_staff() and public.pode_servico(id));
drop policy if exists servicos_ins on public.servicos;
create policy servicos_ins on public.servicos for insert with check (public.pode('criar_servico'));
drop policy if exists servicos_upd on public.servicos;
create policy servicos_upd on public.servicos for update using (public.is_staff() and public.pode_servico(id)) with check (public.is_staff() and public.pode_servico(id));

drop policy if exists viaturas_all on public.viaturas;
drop policy if exists viaturas_sel on public.viaturas;
create policy viaturas_sel on public.viaturas for select using (public.is_staff() and public.pode_servico(servico_id));
drop policy if exists viaturas_ins on public.viaturas;
create policy viaturas_ins on public.viaturas for insert with check (public.pode('editar_vtr') and public.pode_servico(servico_id));
drop policy if exists viaturas_upd on public.viaturas;
create policy viaturas_upd on public.viaturas for update using (public.is_staff() and public.pode_servico(servico_id)) with check (public.is_staff() and public.pode_servico(servico_id));
drop policy if exists viaturas_del on public.viaturas;
create policy viaturas_del on public.viaturas for delete using (public.pode('editar_vtr') and public.pode_servico(servico_id));

drop policy if exists eventos_sel on public.eventos;
create policy eventos_sel on public.eventos for select using (public.is_staff() and public.pode_servico(servico_id));
drop policy if exists eventos_ins on public.eventos;
create policy eventos_ins on public.eventos for insert with check (public.is_staff() and public.pode_servico(servico_id));

drop policy if exists registros_all on public.registros;
drop policy if exists registros_sel on public.registros;
create policy registros_sel on public.registros for select using (public.is_staff() and public.pode_servico(servico_id));
drop policy if exists registros_esc on public.registros;
create policy registros_esc on public.registros for insert with check (public.pode('ocorrencias') and public.pode_servico(servico_id));
drop policy if exists registros_upd on public.registros;
create policy registros_upd on public.registros for update using (public.pode('ocorrencias') and public.pode_servico(servico_id)) with check (public.pode('ocorrencias') and public.pode_servico(servico_id));
drop policy if exists registros_del on public.registros;
create policy registros_del on public.registros for delete using (public.pode('ocorrencias') and public.pode_servico(servico_id));

drop policy if exists posicoes_sel on public.posicoes;
create policy posicoes_sel on public.posicoes for select using (public.is_staff() and public.pode_servico(servico_id));

drop policy if exists modelos_all on public.modelos;
drop policy if exists modelos_sel on public.modelos;
create policy modelos_sel on public.modelos for select using (public.is_staff());
drop policy if exists modelos_esc on public.modelos;
create policy modelos_esc on public.modelos for all using (public.pode('criar_servico')) with check (public.pode('criar_servico'));

drop policy if exists policiais_sel on public.policiais;
create policy policiais_sel on public.policiais for select using (public.is_admin() or public.pode('editar_vtr'));
drop policy if exists efetivo_sel on public.efetivo;
create policy efetivo_sel on public.efetivo for select using (public.is_admin() or public.pode('editar_vtr'));

drop policy if exists convites_all on public.convites;
create policy convites_all on public.convites for all using (public.is_admin()) with check (public.is_admin());

-- trava por coluna: cada alteração exige a permissão correspondente (RPCs internas não passam por aqui)
create or replace function public.trava_servico() returns trigger
language plpgsql set search_path = public as $$
declare k text; o jsonb := to_jsonb(old); n jsonb := to_jsonb(new); ek text;
  cart text[] := array['cartoes','cartoes_info','cart_area','cart_foco','cart_zonas','area_int','area_int_nome'];
begin
  if current_user not in ('authenticated') or public.is_admin() then return new; end if;
  for k in select jsonb_object_keys(n) loop
    continue when k in ('atualizado_em') or (o->k) is not distinct from (n->k);
    if k = 'pontos' then
      if not public.pode('mapa') then raise exception 'Sem permissão para alterar os pontos do mapa.'; end if;
    elsif k = 'roteiro' then
      if not (public.pode('status') or public.pode('editar_servico')) then raise exception 'Sem permissão para alterar o roteiro.'; end if;
    elsif k = 'extras' then
      for ek in select jsonb_object_keys(coalesce(o->'extras','{}'::jsonb) || coalesce(n->'extras','{}'::jsonb)) loop
        continue when (o->'extras'->ek) is not distinct from (n->'extras'->ek);
        if ek = any(cart) then
          if not public.pode('cartoes') then raise exception 'Sem permissão para alterar os cartões-programa.'; end if;
        elsif not public.pode('editar_servico') then raise exception 'Sem permissão para alterar os dados do serviço.'; end if;
      end loop;
    elsif not public.pode('editar_servico') then
      raise exception 'Sem permissão para alterar os dados do serviço.';
    end if;
  end loop;
  return new;
end $$;
drop trigger if exists trava_servico on public.servicos;
create trigger trava_servico before update on public.servicos for each row execute function public.trava_servico();

create or replace function public.trava_viatura() returns trigger
language plpgsql set search_path = public as $$
declare k text; o jsonb := to_jsonb(old); n jsonb := to_jsonb(new);
begin
  if current_user not in ('authenticated') or public.is_admin() or public.pode('editar_vtr') then return new; end if;
  for k in select jsonb_object_keys(n) loop
    continue when k in ('atualizado_em') or (o->k) is not distinct from (n->k);
    if k in ('setor','setor_fixo') and public.pode('cartoes') then continue; end if;
    raise exception 'Sem permissão para alterar os dados da viatura.';
  end loop;
  return new;
end $$;
drop trigger if exists trava_viatura on public.viaturas;
create trigger trava_viatura before update on public.viaturas for each row execute function public.trava_viatura();

-- status pelo comando exige a permissão "status"
create or replace function public.set_status(p_viatura uuid, p_token uuid, p_codigo text, p_obs text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; s public.servicos; autor text;
begin
  if public.is_staff() and p_viatura is not null then
    select * into v from public.viaturas where id = p_viatura;
    if v.id is null or not public.pode_servico(v.servico_id) then raise exception 'Viatura não encontrada.'; end if;
    if not public.pode('status') then raise exception 'Sem permissão para alterar o status das viaturas.'; end if;
    select coalesce(nullif(trim(posto || ' ' || nome), ''), 'COMANDO') into autor from public.perfis where id = auth.uid();
  else
    select * into v from public.viaturas where token = p_token;
    autor := 'GU ' || coalesce(v.prefixo, '');
  end if;
  if v.id is null then raise exception 'Viatura não encontrada.'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
  update public.viaturas set status = left(trim(coalesce(p_codigo,'')), 12), status_obs = left(trim(coalesce(p_obs,'')), 160), status_em = now() where id = v.id;
  insert into public.eventos (servico_id, viatura_id, codigo, obs, autor)
  values (s.id, v.id, left(trim(coalesce(p_codigo,'')), 12), left(trim(coalesce(p_obs,'')), 160), autor);
  return jsonb_build_object('ok', true, 'em', now());
end $$;

-- leitor (só acompanha): lista e leitura sanitizada, sem acesso direto às tabelas
create or replace function public.leitor_lista() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not (public.is_leitor() or public.is_staff()) then raise exception 'Sem acesso.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'operacao', s.operacao, 'data', s.data, 'turno', s.turno, 'horario', s.horario, 'estado', s.estado) order by s.data desc)
    from public.servicos s where public.pode_servico(s.id) and s.data >= current_date - 7), '[]'::jsonb);
end $$;
create or replace function public.leitor_servico(p_sid uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.servicos; pf public.perfis; tel boolean; alv boolean; vs jsonb; rs jsonb; sv jsonb;
begin
  if not (public.is_leitor() or public.is_staff()) or not public.pode_servico(p_sid) then raise exception 'Sem acesso a este serviço.'; end if;
  select * into pf from public.perfis where id = auth.uid();
  select * into s from public.servicos where id = p_sid; if not found then raise exception 'Serviço não encontrado.'; end if;
  tel := public.pode('telefones'); alv := public.pode('alvos');
  select coalesce(jsonb_agg(case when tel then to_jsonb(v) - 'token'
      else (to_jsonb(v) - 'token') || jsonb_build_object('integrantes', (select coalesce(jsonb_agg(i - 'telefone'), '[]'::jsonb) from jsonb_array_elements(v.integrantes) i)) end
      order by v.comando, v.opm, v.ordem, v.criado_em), '[]'::jsonb) into vs from public.viaturas v where v.servico_id = s.id;
  select coalesce(jsonb_agg(to_jsonb(r) order by r.criado_em desc), '[]'::jsonb) into rs from public.registros r where r.servico_id = s.id;
  sv := (to_jsonb(s) - 'codigo') || jsonb_build_object('pontos', case when alv then s.pontos
          else coalesce((select jsonb_agg(p) from jsonb_array_elements(s.pontos) p where p->>'tipo' <> 'alvo'), '[]'::jsonb) end);
  if not tel then sv := sv - 'contatos'; sv := jsonb_set(sv, '{extras}', coalesce(sv->'extras', '{}'::jsonb) - 'tel_func'); end if;
  return jsonb_build_object('convite', jsonb_build_object('posto', pf.posto, 'nome', pf.nome, 'funcao', coalesce(pf.perms->>'funcao', ''), 'expira_em', pf.acesso_ate, 'ver_telefones', tel),
    'servico', sv, 'viaturas', vs, 'registros', rs);
end $$;
grant execute on function public.leitor_lista() to authenticated;
grant execute on function public.leitor_servico(uuid) to authenticated;

-- convite de acesso: preso ao e-mail (conta Google) e à CI de quem foi convidado
alter table public.convites_acesso add column if not exists email text;
alter table public.convites_acesso add column if not exists perms jsonb;
alter table public.convites_acesso add column if not exists servicos uuid[];
alter table public.convites_acesso add column if not exists acesso_ate timestamptz;
alter table public.convites_acesso drop constraint if exists convites_acesso_papel_check;
alter table public.convites_acesso add constraint convites_acesso_papel_check check (papel in ('comando','leitor'));

create or replace function public.pub_convite_acesso(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c public.convites_acesso;
begin
  select * into c from public.convites_acesso where token = p_token;
  if not found then raise exception 'Convite inválido.'; end if;
  if c.revogado then raise exception 'Convite revogado pelo administrador.'; end if;
  if c.usado_em is not null then raise exception 'Este convite já foi utilizado.'; end if;
  if c.expira_em < now() then raise exception 'Convite expirado. Peça um novo ao administrador.'; end if;
  return jsonb_build_object('posto', c.posto, 'nome', c.nome, 'papel', c.papel, 'expira_em', c.expira_em,
    'email_dica', case when c.email is null then null else left(c.email, 2) || '•••@' || split_part(c.email, '@', 2) end);
end $$;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_papel text; cv public.convites_acesso; tk uuid;
begin
  v_papel := case when exists (select 1 from public.admin_autorizado a where lower(a.email) = lower(new.email)) then 'admin' else 'pendente' end;
  if v_papel = 'pendente' and (new.raw_user_meta_data ? 'convite') then
    begin tk := (new.raw_user_meta_data->>'convite')::uuid; exception when others then tk := null; end;
    if tk is not null then
      select * into cv from public.convites_acesso where token = tk and not revogado and usado_em is null and expira_em > now() for update;
      if found and cv.email is not null and lower(cv.email) = lower(new.email)
         and regexp_replace(coalesce(new.raw_user_meta_data->>'matricula', ''), '\D', '', 'g') = regexp_replace(cv.ci, '\D', '', 'g') then
        v_papel := cv.papel;
        update public.convites_acesso set usado_em = now(), usado_por = new.id, usado_email = new.email where id = cv.id;
      else cv := null; end if;
    end if;
  end if;
  insert into public.perfis (id, nome, posto, matricula, telefone, papel, perms, servicos, acesso_ate)
  values (new.id,
    left(coalesce(cv.nome, new.raw_user_meta_data->>'nome', ''), 80), left(coalesce(cv.posto, new.raw_user_meta_data->>'posto', ''), 20),
    left(coalesce(cv.ci, new.raw_user_meta_data->>'matricula', ''), 20), left(coalesce(new.raw_user_meta_data->>'telefone', ''), 20),
    v_papel, cv.perms, cv.servicos, cv.acesso_ate)
  on conflict (id) do nothing;
  return new;
end $$;

create or replace function public.aceita_convite_acesso(p_token uuid, p_ci text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare cv public.convites_acesso; pf public.perfis; em text;
begin
  if auth.uid() is null then raise exception 'Entre com a sua conta primeiro.'; end if;
  select email into em from auth.users where id = auth.uid();
  select * into cv from public.convites_acesso where token = p_token for update;
  if not found or cv.revogado or cv.usado_em is not null or cv.expira_em < now() then raise exception 'Convite inválido, usado ou expirado.'; end if;
  if cv.email is null or lower(cv.email) <> lower(em) then raise exception 'Este convite não é para a conta %. Entre com a conta Google que recebeu o convite.', em; end if;
  if regexp_replace(coalesce(p_ci, ''), '\D', '', 'g') <> regexp_replace(cv.ci, '\D', '', 'g') then raise exception 'A CI não confere com a do convite.'; end if;
  select * into pf from public.perfis where id = auth.uid();
  if pf.papel in ('admin', 'bloqueado') then raise exception 'Esta conta não pode usar o convite.'; end if;
  update public.perfis set papel = cv.papel, perms = cv.perms, servicos = cv.servicos, acesso_ate = cv.acesso_ate,
    matricula = cv.ci, posto = coalesce(nullif(cv.posto, ''), posto), nome = coalesce(nullif(cv.nome, ''), nome) where id = auth.uid();
  update public.convites_acesso set usado_em = now(), usado_por = auth.uid(), usado_email = em where id = cv.id;
  return jsonb_build_object('ok', true, 'papel', cv.papel);
end $$;
revoke execute on function public.pub_convite(uuid, text) from anon;

-- ===================== convite sem e-mail: a primeira conta que usar fica presa e aguarda a confirmação do administrador =====================
alter table public.convites_acesso add column if not exists usado_nome text;
alter table public.convites_acesso add column if not exists confirmado_em timestamptz;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_papel text; cv public.convites_acesso; tk uuid; aplica boolean := false; usa boolean := false;
begin
  v_papel := case when exists (select 1 from public.admin_autorizado a where lower(a.email) = lower(new.email)) then 'admin' else 'pendente' end;
  if v_papel = 'pendente' and (new.raw_user_meta_data ? 'convite') then
    begin tk := (new.raw_user_meta_data->>'convite')::uuid; exception when others then tk := null; end;
    if tk is not null then
      select * into cv from public.convites_acesso where token = tk and not revogado and usado_em is null and expira_em > now() for update;
      if found and regexp_replace(coalesce(new.raw_user_meta_data->>'matricula', ''), '\D', '', 'g') = regexp_replace(cv.ci, '\D', '', 'g') then
        if cv.email is not null and lower(cv.email) = lower(new.email) then
          aplica := true; usa := true; v_papel := cv.papel;
          update public.convites_acesso set usado_em = now(), usado_por = new.id, usado_email = new.email, confirmado_em = now() where id = cv.id;
        elsif cv.email is null then
          usa := true;
          update public.convites_acesso set usado_em = now(), usado_por = new.id, usado_email = new.email, usado_nome = left(coalesce(new.raw_user_meta_data->>'nome', ''), 80) where id = cv.id;
        end if;
      end if;
    end if;
  end if;
  insert into public.perfis (id, nome, posto, matricula, telefone, papel, perms, servicos, acesso_ate)
  values (new.id,
    left(case when usa then cv.nome else coalesce(new.raw_user_meta_data->>'nome', '') end, 80),
    left(case when usa then cv.posto else coalesce(new.raw_user_meta_data->>'posto', '') end, 20),
    left(case when usa then cv.ci else coalesce(new.raw_user_meta_data->>'matricula', '') end, 20),
    left(coalesce(new.raw_user_meta_data->>'telefone', ''), 20),
    v_papel, case when aplica then cv.perms end, case when aplica then cv.servicos end, case when aplica then cv.acesso_ate end)
  on conflict (id) do nothing;
  return new;
end $$;

create or replace function public.aceita_convite_acesso(p_token uuid, p_ci text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare cv public.convites_acesso; pf public.perfis; em text; nm text;
begin
  if auth.uid() is null then raise exception 'Entre com a sua conta primeiro.'; end if;
  select email, coalesce(raw_user_meta_data->>'full_name', raw_user_meta_data->>'name', '') into em, nm from auth.users where id = auth.uid();
  select * into cv from public.convites_acesso where token = p_token for update;
  if not found or cv.revogado or cv.usado_em is not null or cv.expira_em < now() then raise exception 'Convite inválido, já utilizado ou expirado.'; end if;
  if regexp_replace(coalesce(p_ci, ''), '\D', '', 'g') <> regexp_replace(cv.ci, '\D', '', 'g') then raise exception 'A CI não confere com a do convite.'; end if;
  select * into pf from public.perfis where id = auth.uid();
  if pf.papel in ('admin', 'bloqueado') then raise exception 'Esta conta não pode usar o convite.'; end if;
  if cv.email is not null then
    if lower(cv.email) <> lower(em) then raise exception 'Este convite não é para a conta %. Entre com a conta Google que recebeu o convite.', em; end if;
    update public.perfis set papel = cv.papel, perms = cv.perms, servicos = cv.servicos, acesso_ate = cv.acesso_ate,
      matricula = cv.ci, posto = coalesce(nullif(cv.posto, ''), posto), nome = coalesce(nullif(cv.nome, ''), nome) where id = auth.uid();
    update public.convites_acesso set usado_em = now(), usado_por = auth.uid(), usado_email = em, usado_nome = left(nm, 80), confirmado_em = now() where id = cv.id;
    return jsonb_build_object('ok', true, 'papel', cv.papel);
  end if;
  -- sem e-mail no convite: prende a esta conta e aguarda o administrador confirmar
  update public.convites_acesso set usado_em = now(), usado_por = auth.uid(), usado_email = em, usado_nome = left(nm, 80) where id = cv.id;
  return jsonb_build_object('ok', true, 'aguardando', true);
end $$;

-- o administrador confirma (ou recusa) a conta que usou o convite
create or replace function public.confirma_convite_acesso(p_id uuid, p_ok boolean) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare cv public.convites_acesso;
begin
  if not public.is_admin() then raise exception 'Somente o administrador.'; end if;
  select * into cv from public.convites_acesso where id = p_id for update;
  if not found or cv.usado_por is null or cv.confirmado_em is not null or cv.revogado then raise exception 'Nada a confirmar neste convite.'; end if;
  if p_ok then
    update public.perfis set papel = cv.papel, perms = cv.perms, servicos = cv.servicos, acesso_ate = cv.acesso_ate,
      matricula = cv.ci, posto = coalesce(nullif(cv.posto, ''), posto), nome = coalesce(nullif(cv.nome, ''), nome) where id = cv.usado_por;
    update public.convites_acesso set confirmado_em = now() where id = cv.id;
  else
    update public.perfis set papel = 'bloqueado' where id = cv.usado_por and papel <> 'admin';
    update public.convites_acesso set revogado = true where id = cv.id;
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.confirma_convite_acesso(uuid, boolean) from public;
grant execute on function public.confirma_convite_acesso(uuid, boolean) to authenticated;

-- permissões de tabela para as tabelas criadas depois do grant geral (o RLS continua decidindo quem vê o quê)
grant select, insert, update, delete on public.convites_acesso to authenticated;
grant select, insert, update, delete on public.convites to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- ===================== link da VTR pessoal: vale para um aparelho só =====================

alter table public.viaturas add column if not exists link_token uuid;
alter table public.viaturas add column if not exists link_usado_em timestamptz;
update public.viaturas set link_token = token where link_token is null;
alter table public.viaturas alter column link_token set default gen_random_uuid();
alter table public.viaturas alter column link_token set not null;
create unique index if not exists viaturas_link_token on public.viaturas (link_token);

-- abre o link: na primeira vez troca a chave secreta e prende ao aparelho; o mesmo link em outro aparelho é recusado
create or replace function public.pub_ativa_link(p_link uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; s public.servicos; nt uuid;
begin
  select * into v from public.viaturas where link_token = p_link for update;
  if found then
    if v.link_usado_em is not null then raise exception 'Este link já foi aberto em outro aparelho. O link da VTR é pessoal e não pode ser repassado. Peça ao comando para reenviar o link.'; end if;
    select * into s from public.servicos where id = v.servico_id;
    if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
    nt := gen_random_uuid();
    update public.viaturas set token = nt, link_usado_em = now() where id = v.id;
    return jsonb_build_object('token', nt);
  end if;
  select * into v from public.viaturas where token = p_link for update;
  if found then
    update public.viaturas set link_usado_em = coalesce(link_usado_em, now()) where id = v.id;
    return jsonb_build_object('token', v.token);
  end if;
  raise exception 'Link inválido ou VTR removida pelo comando.';
end $$;
revoke all on function public.pub_ativa_link(uuid) from public;
grant execute on function public.pub_ativa_link(uuid) to anon, authenticated;

-- o comando gera um link novo (para outro aparelho); o aparelho anterior perde o acesso quando o novo link for aberto
create or replace function public.novo_link_vtr(p_id uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; nl uuid := gen_random_uuid();
begin
  select * into v from public.viaturas where id = p_id;
  if not found then raise exception 'VTR não encontrada.'; end if;
  if not (public.is_admin() or (public.pode('editar_vtr') and public.pode_servico(v.servico_id))) then raise exception 'Sem permissão para reenviar o link.'; end if;
  update public.viaturas set link_token = nl, link_usado_em = null where id = p_id;
  return jsonb_build_object('link_token', nl);
end $$;
revoke all on function public.novo_link_vtr(uuid) from public;
grant execute on function public.novo_link_vtr(uuid) to authenticated;

create or replace function public.pub_get(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v public.viaturas; s public.servicos;
begin
  select * into v from public.viaturas where token = p_token;
  if not found then raise exception 'Cadastro não encontrado (pode ter sido removido pelo comando).'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
  return jsonb_build_object(
    'servico', public.servico_publico(s),
    'viatura', to_jsonb(v) - 'token' - 'link_token');
end $$;

create or replace function public.pub_convite(p_token uuid, p_ci text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare c public.convites; s public.servicos; vs jsonb; rs jsonb; sv jsonb;
begin
  select * into c from public.convites where token = p_token;
  if not found then raise exception 'Convite inválido.'; end if;
  if c.revogado then raise exception 'Convite revogado pelo comando.'; end if;
  if c.expira_em < now() then raise exception 'Convite expirado.'; end if;
  if regexp_replace(coalesce(p_ci, ''), '\D', '', 'g') <> regexp_replace(c.ci, '\D', '', 'g') then raise exception 'A CI não confere com a do convite.'; end if;
  select * into s from public.servicos where id = c.servico_id;
  update public.convites set ultimo_acesso = now() where id = c.id;
  select coalesce(jsonb_agg(case when c.ver_telefones then to_jsonb(v) - 'token' - 'link_token'
      else (to_jsonb(v) - 'token' - 'link_token') || jsonb_build_object('integrantes', (select coalesce(jsonb_agg(i - 'telefone'), '[]'::jsonb) from jsonb_array_elements(v.integrantes) i)) end
      order by v.comando, v.opm, v.ordem, v.criado_em), '[]'::jsonb)
    into vs from public.viaturas v where v.servico_id = s.id;
  select coalesce(jsonb_agg(to_jsonb(r) order by r.criado_em desc), '[]'::jsonb) into rs from public.registros r where r.servico_id = s.id;
  sv := (to_jsonb(s) - 'codigo') || jsonb_build_object('pontos', case when c.ver_alvos then s.pontos
          else coalesce((select jsonb_agg(p) from jsonb_array_elements(s.pontos) p where p->>'tipo' <> 'alvo'), '[]'::jsonb) end);
  if not c.ver_telefones then sv := sv - 'contatos'; end if;
  return jsonb_build_object(
    'convite', jsonb_build_object('posto', c.posto, 'nome', c.nome, 'funcao', c.funcao, 'expira_em', c.expira_em, 'ver_telefones', c.ver_telefones),
    'servico', sv, 'viaturas', vs, 'registros', rs);
end $$;

create or replace function public.leitor_servico(p_sid uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.servicos; pf public.perfis; tel boolean; alv boolean; vs jsonb; rs jsonb; sv jsonb;
begin
  if not (public.is_leitor() or public.is_staff()) or not public.pode_servico(p_sid) then raise exception 'Sem acesso a este serviço.'; end if;
  select * into pf from public.perfis where id = auth.uid();
  select * into s from public.servicos where id = p_sid; if not found then raise exception 'Serviço não encontrado.'; end if;
  tel := public.pode('telefones'); alv := public.pode('alvos');
  select coalesce(jsonb_agg(case when tel then to_jsonb(v) - 'token' - 'link_token'
      else (to_jsonb(v) - 'token' - 'link_token') || jsonb_build_object('integrantes', (select coalesce(jsonb_agg(i - 'telefone'), '[]'::jsonb) from jsonb_array_elements(v.integrantes) i)) end
      order by v.comando, v.opm, v.ordem, v.criado_em), '[]'::jsonb) into vs from public.viaturas v where v.servico_id = s.id;
  select coalesce(jsonb_agg(to_jsonb(r) order by r.criado_em desc), '[]'::jsonb) into rs from public.registros r where r.servico_id = s.id;
  sv := (to_jsonb(s) - 'codigo') || jsonb_build_object('pontos', case when alv then s.pontos
          else coalesce((select jsonb_agg(p) from jsonb_array_elements(s.pontos) p where p->>'tipo' <> 'alvo'), '[]'::jsonb) end);
  if not tel then sv := sv - 'contatos'; sv := jsonb_set(sv, '{extras}', coalesce(sv->'extras', '{}'::jsonb) - 'tel_func'); end if;
  return jsonb_build_object('convite', jsonb_build_object('posto', pf.posto, 'nome', pf.nome, 'funcao', coalesce(pf.perms->>'funcao', ''), 'expira_em', pf.acesso_ate, 'ver_telefones', tel),
    'servico', sv, 'viaturas', vs, 'registros', rs);
end $$;

create or replace function public.pub_recupera(p_codigo text, p_ci text, p_tel text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare s public.servicos;
  m text := regexp_replace(coalesce(p_ci,''), '[^0-9]', '', 'g');
  t text := right(regexp_replace(coalesce(p_tel,''), '[^0-9]', '', 'g'), 9);
begin
  select * into s from public.servicos where codigo = upper(trim(p_codigo));
  if not found or s.estado = 'encerrado' then raise exception 'Serviço não encontrado ou encerrado.'; end if;
  if length(m) < 3 or length(t) < 8 then raise exception 'Informe a CI e o telefone.'; end if;
  update public.viaturas v set token = gen_random_uuid(), link_usado_em = coalesce(link_usado_em, now())
    where v.servico_id = s.id and exists (
      select 1 from jsonb_array_elements(v.integrantes) i
      where regexp_replace(coalesce(i->>'matricula',''), '[^0-9]', '', 'g') = m
        and right(regexp_replace(coalesce(i->>'telefone',''), '[^0-9]', '', 'g'), 9) = t);
  return coalesce((select jsonb_agg(jsonb_build_object('token', v.token, 'prefixo', v.prefixo, 'tipo', v.tipo, 'opm', v.opm))
    from public.viaturas v
    where v.servico_id = s.id and exists (
      select 1 from jsonb_array_elements(v.integrantes) i
      where regexp_replace(coalesce(i->>'matricula',''), '[^0-9]', '', 'g') = m
        and right(regexp_replace(coalesce(i->>'telefone',''), '[^0-9]', '', 'g'), 9) = t)), '[]'::jsonb);
end $$;

-- ===================== funções liberadas à guarnição por serviço (extras.mods); sem configuração, todas liberadas =====================
create or replace function public.mod_on(s public.servicos, k text) returns boolean
language sql immutable as $$ select coalesce((s.extras->'mods'->>k)::boolean, true) $$;

create or replace function public.servico_publico(s public.servicos) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', s.id, 'operacao', s.operacao, 'data', s.data, 'turno', s.turno,
    'horario', s.horario, 'pr', s.pr, 'setores', to_jsonb(s.setores),
    'codigos', s.codigos, 'estado', s.estado, 'codigo', s.codigo,
    'pontos', coalesce((select jsonb_agg(p) from jsonb_array_elements(s.pontos) p where p->>'tipo' <> 'alvo'), '[]'::jsonb),
    'extras', jsonb_build_object('area', coalesce(s.extras->>'area', ''), 'gps_tol', coalesce(s.extras->>'gps_tol', ''),
                                 'cartoes', case when public.mod_on(s, 'cartoes') then coalesce(s.extras->'cartoes', '[]'::jsonb) else '[]'::jsonb end,
                                 'cart_area', coalesce(s.extras->>'cart_area', ''), 'cart_foco', coalesce(s.extras->'cart_foco', 'true'::jsonb),
                                 'area_int', s.extras->'area_int', 'area_int_nome', coalesce(s.extras->>'area_int_nome', ''), 'cart_zonas', s.extras->'cart_zonas', 'tipos', s.extras->'tipos', 'mods', s.extras->'mods'))
$$;

create or replace function public.pub_posicao(p_token uuid, p_lat double precision, p_lng double precision, p_prec real)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; s public.servicos;
begin
  select * into v from public.viaturas where token = p_token;
  if not found then raise exception 'Viatura não encontrada.'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
  if not public.mod_on(s, 'gps') then raise exception 'Localização não liberada pelo comando neste serviço.'; end if;
  if v.gps_off then raise exception 'Localização encerrada pelo comando.'; end if;
  if p_lat is null or p_lng is null or abs(p_lat) > 90 or abs(p_lng) > 180 then raise exception 'Posição inválida.'; end if;
  if v.pos_em is not null and v.pos_em > now() - interval '20 seconds' then return jsonb_build_object('ok', true, 'ignorado', true); end if;
  update public.viaturas set lat = p_lat, lng = p_lng, pos_prec = p_prec, pos_em = now(), gps_gu_off = false,
    parado_desde = case when v.lat is null or v.parado_desde is null
      or sqrt(power((p_lat - v.lat) * 111320, 2) + power((p_lng - v.lng) * 111320 * cos(radians(p_lat)), 2)) > 50
      then now() else v.parado_desde end
  where id = v.id;
  insert into public.posicoes (servico_id, viatura_id, lat, lng, prec) values (s.id, v.id, p_lat, p_lng, p_prec);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.set_status(p_viatura uuid, p_token uuid, p_codigo text, p_obs text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare v public.viaturas; s public.servicos; autor text;
begin
  if public.is_staff() and p_viatura is not null then
    select * into v from public.viaturas where id = p_viatura;
    if v.id is null or not public.pode_servico(v.servico_id) then raise exception 'Viatura não encontrada.'; end if;
    if not public.pode('status') then raise exception 'Sem permissão para alterar o status das viaturas.'; end if;
    select coalesce(nullif(trim(posto || ' ' || nome), ''), 'COMANDO') into autor from public.perfis where id = auth.uid();
  else
    select * into v from public.viaturas where token = p_token;
    autor := 'GU ' || coalesce(v.prefixo, '');
  end if;
  if v.id is null then raise exception 'Viatura não encontrada.'; end if;
  select * into s from public.servicos where id = v.servico_id;
  if s.estado = 'encerrado' then raise exception 'Serviço encerrado.'; end if;
  if not (public.is_staff() and p_viatura is not null) and not public.mod_on(s, 'status') then raise exception 'Status pela guarnição não liberado pelo comando neste serviço.'; end if;
  update public.viaturas set status = left(trim(coalesce(p_codigo,'')), 12), status_obs = left(trim(coalesce(p_obs,'')), 160), status_em = now() where id = v.id;
  insert into public.eventos (servico_id, viatura_id, codigo, obs, autor)
  values (s.id, v.id, left(trim(coalesce(p_codigo,'')), 12), left(trim(coalesce(p_obs,'')), 160), autor);
  return jsonb_build_object('ok', true, 'em', now());
end $$;

-- preenchimento automático pela CI/nome para a guarnição: desligável por serviço (extras.mods.autofill)
create or replace function public.pub_lookup(p_codigo text, p_matricula text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p public.policiais;
begin
  if not exists (select 1 from public.servicos s where s.codigo = upper(trim(p_codigo)) and s.estado <> 'encerrado' and public.mod_on(s, 'autofill')) then
    return null;
  end if;
  select * into p from public.policiais
   where matricula = regexp_replace(coalesce(p_matricula,''), '[^0-9A-Za-z]', '', 'g');
  if not found then return null; end if;
  return jsonb_build_object('nome', coalesce(nullif(p.nome_guerra,''), ''), 'nome_completo', p.nome, 'posto', p.posto, 'opm', p.opm);
end $$;

create or replace function public.pub_busca_nome(p_codigo text, p_q text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare q text := upper(trim(translate(coalesce(p_q,''),
  'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ',
  'aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC')));
begin
  if not public.is_staff() and not exists (select 1 from public.servicos s where s.codigo = upper(trim(p_codigo)) and s.estado <> 'encerrado' and public.mod_on(s, 'autofill')) then
    return '[]'::jsonb;
  end if;
  if length(q) < 4 then return '[]'::jsonb; end if;
  -- 1º: cadastro com CI (boletins); 2º: efetivo do Portal da Transparência (sem CI)
  return coalesce((
    select jsonb_agg(r) from (
      select * from (
        select jsonb_build_object('ci', p.matricula, 'nome', p.nome, 'nome_guerra', p.nome_guerra, 'posto', p.posto, 'lotacao', p.opm) r, 0 o, p.nome n
        from public.policiais p
        where (select bool_and(upper(translate(p.nome, 'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ', 'aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC')) like '%' || x || '%')
               from unnest(string_to_array(q, ' ')) x where x <> '')
        order by p.nome limit 8
      ) a
      union all
      select * from (
        select jsonb_build_object('ci', '', 'nome', e.nome, 'nome_guerra', '', 'posto', e.posto, 'lotacao', e.lotacao) r, 1 o, e.nome n
        from public.efetivo e
        where (select bool_and(e.busca like '%' || x || '%') from unnest(string_to_array(q, ' ')) x where x <> '')
          and not exists (select 1 from public.policiais p where upper(p.nome) = upper(e.nome))
        order by e.nome limit 8
      ) b
      order by o, n limit 8
    ) t), '[]'::jsonb);
end $$;
