-- Entrelinhas · notificações
-- Usa as mesmas chaves de envio do Rumo (rumo_push_cfg), mas tabelas e carteiro próprios.
-- Precisa da função "entrelinhas-push" publicada no Supabase (supabase/entrelinhas-push.ts).

create table if not exists public.el_push (
  endpoint text primary key,
  clube uuid not null,
  u smallint not null check (u in (0, 1)),
  sub jsonb not null,
  criado timestamptz not null default now()
);
create table if not exists public.el_avisos (
  id bigint generated always as identity primary key,
  clube uuid not null,
  u smallint not null,
  titulo text not null,
  corpo text,
  tag text,
  chave text,
  criado timestamptz not null default now(),
  enviado boolean not null default false,
  unique (clube, u, chave)
);
create index if not exists el_avisos_fila on public.el_avisos (enviado, criado);
alter table public.el_push enable row level security;
alter table public.el_avisos enable row level security;
revoke all on public.el_push from anon, authenticated;
revoke all on public.el_avisos from anon, authenticated;

-- ajudantes ---------------------------------------------------------------
create or replace function public.el_nome(c uuid, u int) returns text
language sql stable set search_path = public as $$
  select coalesce(nullif((select v->>'n' from el_docs where clube = c and k = 'u' || u), ''), 'Sua dupla')
$$;
create or replace function public.el_quer(c uuid, u int, chave text) returns boolean
language sql stable set search_path = public as $$
  select coalesce((select (v->'nt'->>chave)::boolean from el_docs where clube = c and k = 'u' || u), true)
$$;
create or replace function public.el_titulo(c uuid, b text) returns text
language sql stable set search_path = public as $$
  select coalesce((select v->>'t' from el_docs where clube = c and k = 'b:' || b), 'o livro')
$$;
create or replace function public.el_pag(c uuid, b text, pg numeric) returns text
language sql stable set search_path = public as $$
  select case when coalesce((select (v->>'p')::numeric from el_docs where clube = c and k = 'b:' || b), 0) > 0
    then 'p. ' || round(coalesce(pg, 0)) else round(coalesce(pg, 0)) || '%' end
$$;
create or replace function public.el_na(c uuid, b text, pg numeric) returns text
language sql stable set search_path = public as $$
  select case when coalesce((select (v->>'p')::numeric from el_docs where clube = c and k = 'b:' || b), 0) > 0
    then 'na p. ' || round(coalesce(pg, 0)) else 'em ' || round(coalesce(pg, 0)) || '%' end
$$;
create or replace function public.el_corta(t text, n int) returns text
language sql immutable as $$
  select case when length(coalesce(t, '')) > n then rtrim(left(t, n - 1)) || '…' else coalesce(t, '') end
$$;
create or replace function public.el_dia(d date) returns text
language sql immutable as $$
  select (array['domingo','segunda','terça','quarta','quinta','sexta','sábado'])[extract(dow from d)::int + 1]
    || ', ' || extract(day from d)::int || '/' || extract(month from d)::int
$$;
create or replace function public.el_avisar(c uuid, u int, chave text, titulo text, corpo text, tag text) returns int
language plpgsql set search_path = public as $$
begin
  insert into el_avisos (clube, u, chave, titulo, corpo, tag) values (c, u, chave, titulo, corpo, tag)
  on conflict do nothing;
  return 1;
end $$;
-- chama o carteiro na hora (se o pg_net não responder, o agendamento manda depois)
create or replace function public.el_chamar() returns void
language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://ekrpaspjjbdjmoxsblzq.supabase.co/functions/v1/entrelinhas-push',
    headers := '{"Content-Type":"application/json"}'::jsonb, body := '{}'::jsonb);
exception when others then null;
end $$;

-- junta duas versões do mesmo comentário: ninguém perde resposta nem reação da outra
create or replace function public.el_rx(v jsonb, n jsonb, eu int) returns jsonb
language sql immutable as $$
  select (coalesce(n, '{}'::jsonb) - (1 - eu)::text)
    || case when coalesce(v, '{}'::jsonb) ? (1 - eu)::text then jsonb_build_object((1 - eu)::text, v -> ((1 - eu)::text)) else '{}'::jsonb end
$$;
create or replace function public.el_junta_com(v jsonb, n jsonb, eu int) returns jsonb
language plpgsql immutable as $$
declare vrx jsonb; res jsonb := '[]'; e jsonb; ne jsonb; chave text; vistos text[] := '{}';
begin
  if v is null or jsonb_typeof(n) <> 'object' then return n; end if;
  vrx := coalesce(v->'rx', (select jsonb_object_agg(x, '❤️') from jsonb_array_elements_text(coalesce(v->'l', '[]')) x), '{}');
  n := jsonb_set(n - 'l', '{rx}', el_rx(vrx, n->'rx', eu));
  for e in select * from jsonb_array_elements(coalesce(v->'re', '[]')) loop
    chave := (e->>'u') || ':' || (e->>'x'); ne := null;
    select x into ne from jsonb_array_elements(coalesce(n->'re', '[]')) x where (x->>'u') || ':' || (x->>'x') = chave limit 1;
    res := res || jsonb_build_array(case when ne is null then e else jsonb_set(ne, '{rx}', el_rx(e->'rx', ne->'rx', eu)) end);
    vistos := vistos || chave;
  end loop;
  for e in select * from jsonb_array_elements(coalesce(n->'re', '[]')) loop
    chave := (e->>'u') || ':' || (e->>'x');
    if not chave = any(vistos) then res := res || jsonb_build_array(e); vistos := vistos || chave; end if;
  end loop;
  return jsonb_set(n, '{re}', res);
end $$;

-- o que a outra precisa saber, a partir do que mudou --------------------------
create or replace function public.el_eventos(c uuid, eu int, k text, a jsonb, n jsonb) returns int
language plpgsql set search_path = public as $$
declare o int := 1 - eu; nome text; livro text; r jsonb; pd jsonb; pa jsonb; b text;
begin
  nome := el_nome(c, eu);
  if k like 'c:%' then
    b := n->>'b'; livro := el_titulo(c, b);
    if a is null and (n->>'u')::int = eu and el_quer(c, o, 'com') then
      if coalesce((n->>'sp')::boolean, false) then
        return el_avisar(c, o, null, nome || ' deixou um spoiler',
          'Em ' || livro || ', ' || el_pag(c, b, (n->>'pg')::numeric) || '. Fica trancado até você chegar lá.', null);
      end if;
      return el_avisar(c, o, null, nome || ' comentou em ' || livro,
        el_pag(c, b, (n->>'pg')::numeric) || ': “' || el_corta(n->>'x', 140) || '”', null);
    end if;
    if a is not null and (n->>'u')::int = o and coalesce(n->'rx'->>eu::text, '') <> '' and n->'rx'->>eu::text is distinct from a->'rx'->>eu::text and el_quer(c, o, 'com') then
      return el_avisar(c, o, null, nome || ' reagiu ' || (n->'rx'->>eu::text) || ' ao seu comentário', '“' || el_corta(n->>'x', 140) || '”', null);
    end if;
    if a is not null and jsonb_array_length(coalesce(n->'re', '[]')) > jsonb_array_length(coalesce(a->'re', '[]')) then
      r := n->'re'->-1;
      if (r->>'u')::int = eu and el_quer(c, o, 'com') then
        return el_avisar(c, o, null,
          nome || case when (n->>'u')::int = o or (r->>'para')::int = o then ' respondeu você' else ' respondeu em ' || livro end,
          '“' || el_corta(r->>'x', 140) || '”', null);
      end if;
    end if;
  elsif k like 'p:%:' || eu then
    b := split_part(k, ':', 2);
    if coalesce(a->>'fim', '') = '' and coalesce(n->>'fim', '') <> '' and el_quer(c, o, 'fim')
       and (select d.v->>'so' from el_docs d where d.clube = c and d.k = 'b:' || b) is null then
      return el_avisar(c, o, null, nome || ' terminou ' || el_titulo(c, b),
        case when jsonb_typeof(n->'op') = 'object' then 'A opinião dela já está lá, trancada até você dar a sua.'
             else 'Agora ela está esperando você chegar no fim.' end, null);
    end if;
  elsif k like 'b:%' then
    -- a outra entrou numa leitura que era só de uma
    if a is not null and a->>'so' is not null and n->>'so' is null and el_quer(c, o, 'novo') then
      return el_avisar(c, o, null, nome || ' entrou na sua leitura', coalesce(n->>'t', 'O livro') || ' agora é de vocês duas. A conversa já está aberta.', null);
    end if;
    if n->>'so' is null and n->>'st' = 'lendo' and coalesce(a->>'st', '') <> 'lendo' and el_quer(c, o, 'novo') then
      return el_avisar(c, o, null, nome || ' começou ' || coalesce(n->>'t', 'um livro novo'), 'É a próxima leitura de vocês. Boa leitura!', null);
    end if;
  elsif k = 'clube' then
    pd := n->'papo'; pa := a->'papo';
    if jsonb_typeof(pd) = 'object' and (pa is null or pa is distinct from pd) and el_quer(c, o, 'papo') then
      return el_avisar(c, o, null,
        case when jsonb_typeof(pa) = 'object' then 'Papo remarcado: ' else 'Papo marcado: ' end || el_dia((pd->>'d')::date) || ', ' || (pd->>'h'),
        nome || ' marcou. ' || el_titulo(c, pd->>'b') || ' até ' || el_pag(c, pd->>'b', (pd->>'pg')::numeric) || '.', 'papo');
    end if;
  end if;
  return 0;
end $$;

-- el_salvar agora também avisa a outra --------------------------------------
create or replace function public.el_salvar(p_codigo text, p_docs jsonb default '[]', p_apagar text[] default '{}') returns timestamptz
language plpgsql volatile security definer set search_path = public as $$
declare m el_membros; d jsonb; velho jsonb; q int := 0;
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
    select v into velho from el_docs where clube = m.clube and k = d->>'k';
    if d->>'k' like 'c:%' and velho is not null then
      d := jsonb_set(d, '{v}', el_junta_com(velho, d->'v', m.u));
    end if;
    begin
      q := q + el_eventos(m.clube, m.u, d->>'k', velho, d->'v');
    exception when others then null; -- um aviso com problema nunca impede de salvar
    end;
    insert into el_docs (clube, k, v, atualizado) values (m.clube, d->>'k', d->'v', clock_timestamp())
    on conflict (clube, k) do update set v = excluded.v, atualizado = clock_timestamp();
  end loop;
  if (select count(*) from el_docs where clube = m.clube) > 5000 then
    raise exception 'clube_cheio';
  end if;
  delete from el_docs where clube = m.clube and k = any (p_apagar);
  if q > 0 and exists (select 1 from el_push where clube = m.clube and u = 1 - m.u) then perform el_chamar(); end if;
  return clock_timestamp();
end $$;

-- lembretes: roda de hora em hora, manda no máximo um por dia, na hora escolhida ----
create or replace function public.el_lembretes() returns int
language plpgsql security definer set search_path = public as $$
declare
  r record; lb record; agora timestamp := now() at time zone 'America/Sao_Paulo'; hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  ud jsonb; nt jsonb; papo jsonb; hora int; dias int; ult date; meu numeric; dela numeric; falta numeric; soma numeric; meta numeric; q int := 0; ch text;
begin
  for r in select distinct clube, u from el_push loop
    select v into ud from el_docs where clube = r.clube and k = 'u' || r.u;
    nt := coalesce(ud->'nt', '{}');
    hora := least(21, greatest(8, coalesce(nullif(split_part(nt->>'hora', ':', 1), '')::int, 20)));
    if extract(hour from agora)::int <> hora then continue; end if;
    ch := 'lembrete:' || hoje;
    if exists (select 1 from el_avisos where clube = r.clube and u = r.u and chave = ch) then continue; end if;

    -- véspera do papo
    select v->'papo' into papo from el_docs where clube = r.clube and k = 'clube';
    if coalesce((nt->>'vespera')::boolean, true) and jsonb_typeof(papo) = 'object' and (papo->>'d')::date = hoje + 1 then
      meu := coalesce((select (v->>'pg')::numeric from el_docs where clube = r.clube and k = 'p:' || (papo->>'b') || ':' || r.u), 0);
      falta := (papo->>'pg')::numeric - meu;
      q := q + el_avisar(r.clube, r.u, ch, 'Amanhã tem papo, ' || (papo->>'h'),
        case when falta > 0.5 then 'Você está ' || el_na(r.clube, papo->>'b', meu) || ' e o combinado é até ' || el_pag(r.clube, papo->>'b', (papo->>'pg')::numeric) || '. Dá tempo!'
             else 'Você já chegou em ' || el_pag(r.clube, papo->>'b', (papo->>'pg')::numeric) || '. Agora é só aparecer.' end, 'lembrete');
      continue;
    end if;

    -- muitos dias sem ler
    if coalesce((nt->>'parado')::boolean, true) then
      dias := coalesce(nullif(nt->>'dias', '')::int, 3);
      select b.v as bv, p.v as pv into lb from el_docs b
        join el_docs p on p.clube = b.clube and p.k = 'p:' || (b.v->>'id') || ':' || r.u
        where b.clube = r.clube and b.k like 'b:%' and b.v->>'st' = 'lendo' and coalesce(p.v->>'fim', '') = ''
          and (b.v->>'so' is null or (b.v->>'so')::int = r.u)
        order by (b.v->>'o')::bigint desc nulls last limit 1;
      if found then
        select max((e->>'d')::date) into ult from jsonb_array_elements(coalesce(ud->'log', '[]')) e;
        ult := coalesce(ult, (to_timestamp(coalesce((lb.bv->>'o')::bigint, 0) / 1000.0) at time zone 'America/Sao_Paulo')::date);
        if hoje - ult >= dias and (hoje - ult) % dias = 0 then
          meu := coalesce((lb.pv->>'pg')::numeric, 0);
          dela := coalesce((select (v->>'pg')::numeric from el_docs where clube = r.clube and k = 'p:' || (lb.bv->>'id') || ':' || (1 - r.u)), 0);
          q := q + el_avisar(r.clube, r.u, ch, (hoje - ult) || ' dias sem ' || (lb.bv->>'t'),
            'Você parou ' || el_na(r.clube, lb.bv->>'id', meu)
            || case when dela > meu then ' e ' || el_nome(r.clube, 1 - r.u) || ' está ' || el_na(r.clube, lb.bv->>'id', dela) else '' end
            || '. Dez páginas hoje já contam.', 'lembrete');
          continue;
        end if;
      end if;
    end if;

    -- meta da semana, no domingo
    if coalesce((nt->>'meta')::boolean, true) and extract(dow from hoje) = 0 then
      select coalesce(sum((e->>'n')::numeric), 0) into soma from jsonb_array_elements(coalesce(ud->'log', '[]')) e where (e->>'d')::date > hoje - 7;
      meta := coalesce((ud->>'sem')::numeric, 100);
      if soma < meta and soma >= meta * 0.6 then
        q := q + el_avisar(r.clube, r.u, ch, 'Faltam ' || round(meta - soma) || ' páginas pra sua meta', 'A semana fecha hoje. Dá pra bater antes de dormir.', 'lembrete');
      end if;
    end if;
  end loop;
  if q > 0 then perform el_chamar(); end if;
  return q;
end $$;

-- o que o app chama ----------------------------------------------------------
create or replace function public.el_chave() returns text
language sql stable security definer set search_path = public as $$
  select publica from rumo_push_cfg where id = 1
$$;
create or replace function public.el_inscrever(p_codigo text, p_sub jsonb) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare m el_membros;
begin
  select * into m from el_membros where codigo = el_norm(p_codigo);
  if not found then raise exception 'codigo_invalido'; end if;
  if coalesce(p_sub->>'endpoint', '') !~ '^https://' or pg_column_size(p_sub) > 4000 then raise exception 'inscricao_invalida'; end if;
  insert into el_push (endpoint, clube, u, sub) values (p_sub->>'endpoint', m.clube, m.u, p_sub)
  on conflict (endpoint) do update set clube = excluded.clube, u = excluded.u, sub = excluded.sub;
  return true;
end $$;
create or replace function public.el_desinscrever(p_codigo text, p_endpoint text) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare m el_membros;
begin
  select * into m from el_membros where codigo = el_norm(p_codigo);
  if not found then raise exception 'codigo_invalido'; end if;
  delete from el_push where endpoint = p_endpoint and clube = m.clube;
  return true;
end $$;
create or replace function public.el_teste(p_codigo text) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare m el_membros;
begin
  select * into m from el_membros where codigo = el_norm(p_codigo);
  if not found then raise exception 'codigo_invalido'; end if;
  perform el_avisar(m.clube, m.u, null, 'Notificações ligadas', 'É assim que o Entrelinhas vai te avisar.', 'teste');
  perform el_chamar();
  return true;
end $$;

revoke all on function public.el_rx(jsonb, jsonb, int), public.el_junta_com(jsonb, jsonb, int), public.el_nome(uuid, int), public.el_quer(uuid, int, text), public.el_titulo(uuid, text),
  public.el_pag(uuid, text, numeric), public.el_na(uuid, text, numeric), public.el_avisar(uuid, int, text, text, text, text), public.el_chamar(),
  public.el_eventos(uuid, int, text, jsonb, jsonb), public.el_lembretes(), public.el_chave(),
  public.el_inscrever(text, jsonb), public.el_desinscrever(text, text), public.el_teste(text) from public;
grant execute on function public.el_chave(), public.el_inscrever(text, jsonb), public.el_desinscrever(text, text),
  public.el_teste(text) to anon, authenticated;
grant execute on function public.el_salvar(text, jsonb, text[]) to anon, authenticated;

-- agendamentos: lembretes de hora em hora, e o carteiro de reserva a cada 5 minutos
create extension if not exists pg_cron;
create extension if not exists pg_net;
select cron.unschedule(jobname) from cron.job where jobname in ('entrelinhas-lembretes', 'entrelinhas-carteiro');
select cron.schedule('entrelinhas-lembretes', '2 * * * *', $$ select public.el_lembretes() $$);
select cron.schedule('entrelinhas-carteiro', '*/5 * * * *',
  $$ select public.el_chamar() where exists (select 1 from public.el_avisos where not enviado and criado > now() - interval '2 hours') $$);
