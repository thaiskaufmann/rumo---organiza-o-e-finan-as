-- Entrelinhas · clube do livro de duas pessoas
-- Fica separado do Rumo: tabelas próprias (el_*), que ninguém lê direto.
-- Só as funções abaixo acessam, e cada uma exige o código de quem entrou.
-- Os códigos não ficam neste arquivo: o app cria na primeira vez.

create table if not exists public.el_membros (
  codigo text primary key,
  clube uuid not null,
  u smallint not null check (u in (0, 1)),
  criado timestamptz not null default now(),
  unique (clube, u)
);

create table if not exists public.el_docs (
  clube uuid not null,
  k text not null,
  v jsonb not null,
  atualizado timestamptz not null default clock_timestamp(),
  primary key (clube, k)
);
create index if not exists el_docs_atualizado on public.el_docs (clube, atualizado);

alter table public.el_membros enable row level security;
alter table public.el_docs enable row level security;
revoke all on public.el_membros from anon, authenticated;
revoke all on public.el_docs from anon, authenticated;

create or replace function public.el_norm(p text) returns text
language sql immutable set search_path = public as $$
  select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g'))
$$;

create or replace function public.el_novo_codigo() returns text
language plpgsql volatile set search_path = public as $$
declare
  abc constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  b bytea := uuid_send(gen_random_uuid());
  r text := '';
begin
  for i in 0..7 loop
    r := r || substr(abc, (get_byte(b, i) % 31) + 1, 1);
  end loop;
  return r;
end $$;

-- Primeira vez: cria o clube e devolve os dois códigos. Só funciona uma vez.
create or replace function public.el_criar() returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare c uuid := gen_random_uuid(); a text; b text;
begin
  perform pg_advisory_xact_lock(hashtext('entrelinhas_criar'));
  if exists (select 1 from el_membros) then
    raise exception 'O clube já foi criado. Entre com o seu código.';
  end if;
  a := el_novo_codigo();
  loop b := el_novo_codigo(); exit when b <> a; end loop;
  insert into el_membros (codigo, clube, u) values (a, c, 0), (b, c, 1);
  return jsonb_build_object('u', 0, 'codigo', a, 'dupla', b);
end $$;

-- Confere o código. Devolve quem é (0 ou 1), ou nada se o código não existe.
create or replace function public.el_entrar(p_codigo text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('u', m.u, 'codigo', m.codigo,
    'dupla', case when m.u = 0 then (select d.codigo from el_membros d where d.clube = m.clube and d.u = 1) end)
  from el_membros m where m.codigo = el_norm(p_codigo)
$$;

-- Lê o que mudou desde p_desde (ou tudo), mais a lista de todas as chaves.
create or replace function public.el_ler(p_codigo text, p_desde timestamptz default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare m el_membros;
begin
  select * into m from el_membros where codigo = el_norm(p_codigo);
  if not found then raise exception 'codigo_invalido'; end if;
  return jsonb_build_object(
    'agora', clock_timestamp(),
    'docs', coalesce((select jsonb_agg(jsonb_build_object('k', k, 'v', v)) from el_docs
                      where clube = m.clube and (p_desde is null or atualizado > p_desde)), '[]'::jsonb),
    'chaves', coalesce((select jsonb_agg(k) from el_docs where clube = m.clube), '[]'::jsonb));
end $$;

-- Grava e apaga documentos do clube de quem entrou.
create or replace function public.el_salvar(p_codigo text, p_docs jsonb default '[]', p_apagar text[] default '{}') returns timestamptz
language plpgsql volatile security definer set search_path = public as $$
declare m el_membros; d jsonb;
begin
  select * into m from el_membros where codigo = el_norm(p_codigo);
  if not found then raise exception 'codigo_invalido'; end if;
  if jsonb_typeof(p_docs) <> 'array' or jsonb_array_length(p_docs) > 200 or coalesce(array_length(p_apagar, 1), 0) > 500 then
    raise exception 'pedido_grande';
  end if;
  for d in select * from jsonb_array_elements(p_docs) loop
    if length(d->>'k') not between 1 and 120 or pg_column_size(d->'v') > 1500000 then
      raise exception 'documento_invalido';
    end if;
    insert into el_docs (clube, k, v, atualizado) values (m.clube, d->>'k', d->'v', clock_timestamp())
    on conflict (clube, k) do update set v = excluded.v, atualizado = clock_timestamp();
  end loop;
  if (select count(*) from el_docs where clube = m.clube) > 5000 then
    raise exception 'clube_cheio';
  end if;
  delete from el_docs where clube = m.clube and k = any (p_apagar);
  return clock_timestamp();
end $$;

revoke all on function public.el_norm(text), public.el_novo_codigo(), public.el_criar(),
  public.el_entrar(text), public.el_ler(text, timestamptz), public.el_salvar(text, jsonb, text[]) from public;
grant execute on function public.el_criar(), public.el_entrar(text), public.el_ler(text, timestamptz),
  public.el_salvar(text, jsonb, text[]) to anon, authenticated;
