-- Entrelinhas <-> Biblioteca do Rumo
-- Liga a parte de uma pessoa no Entrelinhas à conta dela no Rumo.
-- Livros que ela lê (juntas ou sozinha) aparecem nos dois lugares, e o progresso anda junto.
-- Nunca apaga um livro que já era do Rumo e nunca mexe no que é da outra pessoa do clube.

create table if not exists public.el_rumo (
  clube uuid not null,
  u smallint not null check (u in (0, 1)),
  user_id uuid not null,
  desde timestamptz not null default now(),
  antigos text[] not null default '{}',   -- livros do Rumo que ficam só no Rumo (o histórico de antes da ligação)
  primary key (clube, u)
);
alter table public.el_rumo enable row level security;
revoke all on public.el_rumo from anon, authenticated;

-- posição do Entrelinhas (páginas, ou % quando o livro não tem total) -> "atual" do Rumo
create or replace function public.el_r_atual(p numeric, pg numeric, md text) returns numeric
language sql immutable as $$
  select case when md = 'pct' or coalesce(p, 0) = 0
    then round(coalesce(pg, 0) / coalesce(nullif(p, 0), 100) * 100)
    else round(coalesce(pg, 0)) end
$$;
-- "atual" do Rumo -> posição do Entrelinhas
create or replace function public.el_r_pg(p numeric, atual numeric, modo text) returns numeric
language sql immutable as $$
  select least(coalesce(nullif(p, 0), 100), greatest(0,
    case when modo = 'pct' or coalesce(p, 0) = 0 then coalesce(atual, 0) / 100.0 * coalesce(nullif(p, 0), 100)
    else coalesce(atual, 0) end))
$$;
create or replace function public.el_r_norm(t text) returns text
language sql immutable as $$
  select regexp_replace(lower(translate(coalesce(t, ''), 'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ', 'aaaaaeeeeiiiiooooouuuucaaaaaeeeeiiiiooooouuuuc')), '[^a-z0-9]+', '', 'g')
$$;
create or replace function public.el_r_id() returns text
language sql volatile as $$ select substr(md5(random()::text || clock_timestamp()::text), 1, 10) $$;

-- como o livro deve aparecer no Rumo para essa pessoa (null = não aparece)
create or replace function public.el_r_item(c uuid, eu int, bid text) returns jsonb
language plpgsql stable set search_path = public as $$
declare b jsonb; p jsonb; st text; md text; p0 numeric; ses jsonb := '[]'; e jsonb; ant numeric := 0; ini text;
begin
  select v into b from el_docs where clube = c and k = 'b:' || bid;
  if b is null or (b->>'so' is not null and (b->>'so')::int <> eu) then return null; end if;
  select v into p from el_docs where clube = c and k = 'p:' || bid || ':' || eu;
  if p is null then return null; end if;
  if b->>'st' = 'ler' then
    if not coalesce((p->>'q')::boolean, false) then return null; end if;
    st := 'quero';
  elsif coalesce(p->>'fim', '') <> '' then st := 'lido';
  else st := 'lendo'; end if;
  p0 := coalesce((b->>'p')::numeric, 0);
  md := case when coalesce(p->>'md', 'pag') = 'pct' or p0 = 0 then 'pct' else 'pag' end;
  for e in select x from jsonb_array_elements(coalesce(p->'ses', '[]')) x order by x->>'d', (x->>'pg')::numeric loop
    if coalesce((e->>'pg')::numeric, 0) > ant then
      ses := ses || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('data', e->>'d', 'modo', md,
        'de', el_r_atual(p0, ant, md), 'ate', el_r_atual(p0, (e->>'pg')::numeric, md),
        'pags', coalesce((e->>'n')::numeric, 0), 'nota', nullif(e->>'x', ''), 'el', e->>'id')));
      ant := (e->>'pg')::numeric;
    end if;
  end loop;
  select min(x->>'d') into ini from jsonb_array_elements(coalesce(p->'ses', '[]')) x;
  return jsonb_strip_nulls(jsonb_build_object(
      'el', bid, 'titulo', b->>'t', 'autor', nullif(b->>'a', ''), 'paginas', p0, 'modo', md, 'status', st,
      'atual', case when st = 'lido' then (case when md = 'pct' then 100 else p0 end) else el_r_atual(p0, (p->>'pg')::numeric, md) end,
      'inicio', ini, 'fim', nullif(p->>'fim', ''), 'nota', (p->'op'->>'s')::numeric,
      'capaUrl', nullif(b->>'img', '')))
    || jsonb_build_object('_ses', ses);
end $$;

-- Entrelinhas -> Rumo: deixa a Biblioteca do Rumo com os livros dessa pessoa
create or replace function public.el_para_rumo(c uuid, eu int) returns void
language plpgsql security definer set search_path = public as $$
declare l el_rumo; doc jsonb; its jsonb; res jsonb := '[]'; it jsonb; w jsonb; bid text; vistos text[] := '{}'; s jsonb; ss jsonb; i int;
begin
  select * into l from el_rumo where clube = c and u = eu;
  if not found then return; end if;
  select data into doc from rumo_docs where user_id = l.user_id and key = 'livros';
  if doc is null then return; end if;
  its := coalesce(doc->'items', '[]');

  -- livro do clube que ainda não está ligado, mas já existe no Rumo com o mesmo título: liga
  for bid in select v->>'id' from el_docs where clube = c and k like 'b:%' order by atualizado loop
    if exists (select 1 from jsonb_array_elements(its) x where x->>'el' = bid) then continue; end if;
    w := el_r_item(c, eu, bid);
    if w is null then continue; end if;
    for i in 0 .. jsonb_array_length(its) - 1 loop
      if its->i->>'el' is null and el_r_norm(its->i->>'titulo') = el_r_norm(w->>'titulo') then
        its := jsonb_set(its, array[i::text], (its->i) || jsonb_build_object('el', bid));
        exit;
      end if;
    end loop;
  end loop;

  for it in select x from jsonb_array_elements(its) x loop
    bid := it->>'el';
    if bid is null then res := res || jsonb_build_array(it); continue; end if;
    vistos := vistos || bid;
    w := el_r_item(c, eu, bid);
    if w is null then
      -- saiu do clube ou ela deixou de ler: some do Rumo só se foi o clube que colocou e ela não terminou
      if it->>'id' like 'el%' and coalesce(it->>'status', '') <> 'lido' then continue; end if;
      res := res || jsonb_build_array(it - 'el');
      continue;
    end if;
    ss := coalesce(it->'sessoes', '[]');
    for s in select x from jsonb_array_elements(w->'_ses') x loop
      if not exists (select 1 from jsonb_array_elements(ss) y
          where y->>'el' = s->>'el' or (y->>'data' = s->>'data' and abs(coalesce((y->>'ate')::numeric, -9) - (s->>'ate')::numeric) < 1)) then
        ss := ss || jsonb_build_array(s);
      end if;
    end loop;
    it := it || (w - '_ses' - 'inicio' - 'capaUrl') || jsonb_build_object('sessoes', ss);
    if coalesce(it->>'inicio', '') = '' and w ? 'inicio' then it := it || jsonb_build_object('inicio', w->>'inicio'); end if;
    if coalesce(it->>'capaUrl', '') = '' and coalesce(it->>'foto', '') = '' and w ? 'capaUrl' then it := it || jsonb_build_object('capaUrl', w->>'capaUrl'); end if;
    res := res || jsonb_build_array(it);
  end loop;

  -- livros do clube que ainda não estão no Rumo
  for bid in select v->>'id' from el_docs where clube = c and k like 'b:%' order by atualizado loop
    if bid = any(vistos) then continue; end if;
    w := el_r_item(c, eu, bid);
    if w is null then continue; end if;
    res := res || jsonb_build_array((w - '_ses') || jsonb_build_object('id', 'el' || bid, 'sessoes', w->'_ses', 'foto', '',
      'criado', (extract(epoch from now()) * 1000)::bigint, 'inicio', coalesce(w->>'inicio', ''), 'fim', coalesce(w->>'fim', '')));
  end loop;

  if res is distinct from coalesce(doc->'items', '[]') then
    update rumo_docs set data = jsonb_set(data, '{items}', res), updated_at = now()
      where user_id = l.user_id and key = 'livros';
  end if;
end $$;

-- grava um documento do Entrelinhas por dentro (sem passar pelo app)
create or replace function public.el_r_grava(c uuid, eu int, chave text, novo jsonb) returns int
language plpgsql set search_path = public as $$
declare velho jsonb; q int := 0;
begin
  select v into velho from el_docs where clube = c and k = chave;
  if velho is not distinct from novo then return 0; end if;
  begin q := el_eventos(c, eu, chave, velho, novo); exception when others then q := 0; end;
  insert into el_docs (clube, k, v, atualizado) values (c, chave, novo, clock_timestamp())
  on conflict (clube, k) do update set v = excluded.v, atualizado = excluded.atualizado;
  return q;
end $$;

-- Rumo -> Entrelinhas: progresso, sessões e livros novos dessa pessoa
create or replace function public.el_de_rumo(uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare l el_rumo; doc jsonb; its jsonb; it jsonb; i int; bid text; b jsonb; b2 jsonb; p jsonb; p2 jsonb; ud jsonb; lg jsonb;
  p0 numeric; tot numeric; pg numeric; md text; s jsonb; pos numeric; q int := 0; mexeu boolean := false; hoje text; quem int[]; todos boolean;
begin
  hoje := to_char(now() at time zone 'America/Sao_Paulo', 'YYYY-MM-DD');
  select data into doc from rumo_docs where user_id = uid and key = 'livros';
  if doc is null then return; end if;
  for l in select * from el_rumo where user_id = uid loop
    its := coalesce(doc->'items', '[]');
    for i in 0 .. jsonb_array_length(its) - 1 loop
      it := its->i;
      bid := it->>'el';
      if bid is null then
        -- livro novo no Rumo (daqui pra frente) que ela está lendo ou já leu
        if coalesce(it->>'status', '') not in ('lendo', 'lido') or (it->>'id') = any(l.antigos) or coalesce(it->>'titulo', '') = '' then continue; end if;
        select v->>'id' into bid from el_docs
          where clube = l.clube and k like 'b:%' and (v->>'so' is null or (v->>'so')::int = l.u)
            and el_r_norm(v->>'t') = el_r_norm(it->>'titulo')
            and not exists (select 1 from jsonb_array_elements(its) x where x->>'el' = el_docs.v->>'id')
          limit 1;
        if bid is null then
          bid := el_r_id();
          p0 := coalesce((it->>'paginas')::numeric, 0);
          q := q + el_r_grava(l.clube, l.u, 'b:' || bid, jsonb_build_object('id', bid, 't', it->>'titulo', 'a', coalesce(it->>'autor', ''),
            'p', p0, 'm', floor(random() * 10)::int, 'img', coalesce(it->>'capaUrl', ''), 'st', 'lendo',
            'o', (extract(epoch from now()) * 1000)::bigint, 'so', l.u));
          q := q + el_r_grava(l.clube, l.u, 'p:' || bid || ':' || l.u, jsonb_build_object('q', true, 'pg', 0, 'fim', '', 'md', case when it->>'modo' = 'pct' or p0 = 0 then 'pct' else 'pag' end, 'rs', null, 'op', null, 'ses', '[]'::jsonb));
          q := q + el_r_grava(l.clube, l.u, 'p:' || bid || ':' || (1 - l.u), jsonb_build_object('q', false, 'pg', 0, 'fim', '', 'md', 'pag', 'rs', null, 'op', null, 'ses', '[]'::jsonb));
        end if;
        its := jsonb_set(its, array[i::text], it || jsonb_build_object('el', bid));
        it := its->i;
        mexeu := true;
      end if;

      select v into b from el_docs where clube = l.clube and k = 'b:' || bid;
      select v into p from el_docs where clube = l.clube and k = 'p:' || bid || ':' || l.u;
      if b is null or p is null or (b->>'so' is not null and (b->>'so')::int <> l.u) then continue; end if;
      if coalesce(it->>'status', '') = 'quero' then continue; end if;
      p0 := coalesce((b->>'p')::numeric, 0);
      tot := coalesce(nullif(p0, 0), 100);
      b2 := b; p2 := p;

      -- começou no Rumo um livro que estava em "Queremos ler": vira leitura só dela
      if b->>'st' = 'ler' then
        b2 := b2 || jsonb_build_object('st', 'lendo', 'so', l.u);
        p2 := p2 || jsonb_build_object('q', true);
      end if;
      md := case when it->>'modo' = 'pct' or p0 = 0 then 'pct' else 'pag' end;
      p2 := p2 || jsonb_build_object('md', md);
      pg := case when it->>'status' = 'lido' then tot else el_r_pg(p0, (it->>'atual')::numeric, md) end;
      if abs(pg - coalesce((p->>'pg')::numeric, 0)) >= 0.5 then p2 := p2 || jsonb_build_object('pg', round(pg, 2)); end if;
      if it->>'status' = 'lido' and coalesce(p->>'fim', '') = '' then
        p2 := p2 || jsonb_build_object('fim', coalesce(nullif(it->>'fim', ''), hoje), 'pg', tot);
      elsif it->>'status' = 'lendo' and coalesce(p->>'fim', '') <> '' and pg < tot then
        p2 := p2 || jsonb_build_object('fim', '');
      end if;
      if coalesce((it->>'nota')::numeric, 0) > 0 and (p->'op'->>'s')::numeric is distinct from (it->>'nota')::numeric then
        p2 := p2 || jsonb_build_object('op', coalesce(nullif(p->'op', 'null'::jsonb), '{"x":""}'::jsonb) || jsonb_build_object('s', (it->>'nota')::numeric));
      end if;
      -- sessões feitas no Rumo depois da ligação viram registros de leitura
      select v into ud from el_docs where clube = l.clube and k = 'u' || l.u;
      lg := coalesce(ud->'log', '[]');
      for s in select x from jsonb_array_elements(coalesce(it->'sessoes', '[]')) x loop
        if coalesce(s->>'data', '') < to_char(l.desde at time zone 'America/Sao_Paulo', 'YYYY-MM-DD') or s ? 'el' then continue; end if;
        pos := round(el_r_pg(p0, (s->>'ate')::numeric, coalesce(s->>'modo', md)), 2);
        if exists (select 1 from jsonb_array_elements(coalesce(p2->'ses', '[]')) y where y->>'d' = s->>'data' and abs((y->>'pg')::numeric - pos) < 1) then continue; end if;
        p2 := jsonb_set(p2, '{ses}', coalesce(p2->'ses', '[]') || jsonb_build_array(jsonb_build_object('id', el_r_id(), 'u', l.u, 'd', s->>'data',
          'n', case when p0 > 0 then coalesce((s->>'pags')::numeric, 0) else 0 end, 'pg', pos, 'x', coalesce(s->>'nota', ''))));
        if coalesce((s->>'pags')::numeric, 0) > 0 and p0 > 0 then
          lg := lg || jsonb_build_array(jsonb_build_object('n', (s->>'pags')::numeric, 'k', 1, 'd', s->>'data'));
        end if;
      end loop;
      if lg is distinct from coalesce(ud->'log', '[]') and ud is not null then
        q := q + el_r_grava(l.clube, l.u, 'u' || l.u, jsonb_set(ud, '{log}', lg));
      end if;

      -- terminou: o livro só vira "lido" quando todas que leem terminaram
      if coalesce(p2->>'fim', '') <> '' and b2->>'st' = 'lendo' then
        if b2->>'so' is not null then todos := true;
        else
          select coalesce(v->>'fim', '') <> '' into todos from el_docs where clube = l.clube and k = 'p:' || bid || ':' || (1 - l.u);
        end if;
        if coalesce(todos, false) then b2 := b2 || jsonb_build_object('st', 'lido'); end if;
      end if;
      q := q + el_r_grava(l.clube, l.u, 'p:' || bid || ':' || l.u, p2);
      q := q + el_r_grava(l.clube, l.u, 'b:' || bid, b2);
    end loop;
    if mexeu then
      update rumo_docs set data = jsonb_set(data, '{items}', its), updated_at = now() where user_id = uid and key = 'livros';
      perform el_para_rumo(l.clube, l.u);
    end if;
  end loop;
  if q > 0 then perform el_chamar(); end if;
end $$;

-- gatilhos: um lado avisa o outro (sem ficar em ciclo)
create or replace function public.el_r_gatilho_el() returns trigger
language plpgsql security definer set search_path = public as $$
declare c uuid := coalesce(new.clube, old.clube); kk text := coalesce(new.k, old.k); l record;
begin
  if pg_trigger_depth() > 1 or not (kk like 'b:%' or kk like 'p:%') then return null; end if;
  for l in select u from el_rumo where clube = c loop
    begin perform el_para_rumo(c, l.u); exception when others then null; end;
  end loop;
  return null;
end $$;
drop trigger if exists el_r_para_rumo on public.el_docs;
create trigger el_r_para_rumo after insert or update or delete on public.el_docs
  for each row execute function public.el_r_gatilho_el();

create or replace function public.el_r_gatilho_rumo() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if pg_trigger_depth() > 1 or new.key <> 'livros' then return null; end if;
  if exists (select 1 from el_rumo where user_id = new.user_id) then
    begin perform el_de_rumo(new.user_id); exception when others then null; end;
  end if;
  return null;
end $$;
drop trigger if exists el_r_de_rumo on public.rumo_docs;
create trigger el_r_de_rumo after insert or update on public.rumo_docs
  for each row execute function public.el_r_gatilho_rumo();

revoke all on function public.el_r_item(uuid, int, text), public.el_para_rumo(uuid, int), public.el_r_grava(uuid, int, text, jsonb),
  public.el_de_rumo(uuid), public.el_r_gatilho_el(), public.el_r_gatilho_rumo() from public, anon, authenticated;

-- ligar uma pessoa (rodar uma vez, no SQL Editor):
--   insert into el_rumo (clube, u, user_id, antigos)
--   select m.clube, m.u, '<id da conta no Rumo>', coalesce((select array_agg(i->>'id') from rumo_docs d, jsonb_array_elements(d.data->'items') i
--     where d.user_id = '<id da conta no Rumo>' and d.key = 'livros' and i->>'status' <> 'lendo'), '{}')
--   from el_membros m where m.codigo = '<código dela no Entrelinhas>';
--   select el_para_rumo(clube, u), el_de_rumo(user_id) from el_rumo;
