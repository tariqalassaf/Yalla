-- Tables live in "private": the website can never read them directly.
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table private.rooms(
  code text primary key,
  cat text not null check (cat in ('food','movie','do')),
  city text not null default '',
  filters jsonb not null default '{}',
  items int[] not null,
  deck int[] not null default '{}',
  status text not null default 'lobby' check (status in ('lobby','swiping','done')),
  game int not null default 0,
  round int not null default 0,
  winner int,
  closest boolean not null default false,
  host_id uuid,
  created_at timestamptz not null default now()
);
create table private.players(
  id uuid primary key default gen_random_uuid(),
  room_code text not null references private.rooms(code) on delete cascade,
  token uuid not null default gen_random_uuid(),
  name text not null,
  in_game boolean not null default false,
  joined_at timestamptz not null default clock_timestamp(),
  last_seen timestamptz not null default now()
);
create unique index players_name on private.players(room_code, lower(name));
create table private.votes(
  room_code text not null references private.rooms(code) on delete cascade,
  player_id uuid not null references private.players(id) on delete cascade,
  game int not null,
  round int not null,
  item int not null,
  yes boolean not null,
  primary key (player_id, game, round, item)
);
create index votes_room on private.votes(room_code, game, round, item);
alter table private.rooms enable row level security;
alter table private.players enable row level security;
alter table private.votes enable row level security;

-- Players who are in this game and were seen in the last 90 seconds.
create function private.active(p_code text) returns setof private.players
language sql stable set search_path = '' as $$
  select * from private.players where room_code = p_code and in_game and last_seen > now() - interval '90 seconds';
$$;

-- Cards still worth showing to one player: liked ones first; in round one refused ones drop out.
create function private.queue(p_code text, p_player uuid) returns int[]
language sql stable set search_path = '' as $$
  select coalesce(array_agg(d.item order by
           (select count(*) from private.votes v where v.room_code = r.code and v.game = r.game and v.round = r.round and v.item = d.item and v.yes) desc,
           d.ord), '{}')
  from private.rooms r cross join lateral unnest(r.deck) with ordinality d(item, ord)
  where r.code = p_code
    and not exists (select 1 from private.votes v where v.player_id = p_player and v.game = r.game and v.round = r.round and v.item = d.item);
$$;

-- Decides whether the game is over or moves to the final round. Caller holds the room lock.
create function private.advance(p_code text) returns void
language plpgsql set search_path = '' as $$
declare r private.rooms; n int; w int;
begin
  loop
    select * into r from private.rooms where code = p_code;
    if r.status <> 'swiping' then return; end if;
    select count(*) into n from private.active(p_code);
    if n < 2 then return; end if;

    select d.item into w from unnest(r.deck) with ordinality d(item, ord)
     where (select count(*) from private.votes v join private.active(p_code) a on a.id = v.player_id
             where v.game = r.game and v.round = r.round and v.item = d.item and v.yes) = n
     order by d.ord limit 1;
    if w is not null then
      update private.rooms set status = 'done', winner = w, closest = false where code = p_code;
      return;
    end if;

    if exists (select 1 from private.active(p_code) a where cardinality(private.queue(p_code, a.id)) > 0) then return; end if;

    if r.round = 0 then
      update private.rooms set round = 1, deck = array(
        select d.item from unnest(r.deck) d(item)
        order by (select count(*) from private.votes v where v.room_code = p_code and v.game = r.game and v.item = d.item and v.yes) desc, random()
        limit 5) where code = p_code;
    else
      select d.item into w from unnest(r.deck) d(item)
       order by (select count(*) from private.votes v where v.room_code = p_code and v.game = r.game and v.item = d.item and v.yes) desc, random()
       limit 1;
      update private.rooms set status = 'done', winner = w, closest = true where code = p_code;
      return;
    end if;
  end loop;
end $$;

-- Finds the caller, locks the room, and marks them as present.
create function private.me(p_code text, p_token uuid) returns private.players
language plpgsql set search_path = '' as $$
declare p private.players;
begin
  perform 1 from private.rooms where code = upper(p_code) for update;
  if not found then raise exception 'no_room'; end if;
  update private.players set last_seen = now() where room_code = upper(p_code) and token = p_token returning * into p;
  if p.id is null then raise exception 'not_in_room'; end if;
  return p;
end $$;

create function private.state(p_code text, p_player uuid) returns jsonb
language plpgsql set search_path = '' as $$
declare r private.rooms;
begin
  -- If the host has gone quiet for a minute, pass the role to the longest-standing player.
  update private.rooms set host_id = coalesce(
      (select id from private.players where room_code = p_code and last_seen > now() - interval '60 seconds' order by joined_at limit 1), host_id)
   where code = p_code and not exists (select 1 from private.players h where h.id = rooms.host_id and h.last_seen > now() - interval '60 seconds');
  perform private.advance(p_code);
  select * into r from private.rooms where code = p_code;
  return jsonb_build_object(
    'code', r.code, 'cat', r.cat, 'city', r.city, 'filters', r.filters, 'status', r.status,
    'game', r.game, 'round', r.round, 'winner', r.winner, 'closest', r.closest, 'me', p_player,
    'queue', case when r.status = 'swiping' and exists (select 1 from private.players where id = p_player and in_game)
                  then to_jsonb(private.queue(p_code, p_player)) else '[]'::jsonb end,
    'players', (select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'host', id = r.host_id, 'in_game', in_game,
                  'away', last_seen < now() - interval '90 seconds') order by joined_at)
                from private.players where room_code = p_code));
end $$;

create function private.check_setup(p_city text, p_filters jsonb, p_items int[]) returns void
language plpgsql set search_path = '' as $$
begin
  if p_city is null or length(p_city) > 30 or p_filters is null or length(p_filters::text) > 300
     or coalesce(cardinality(p_items), 0) not between 1 and 200 then raise exception 'bad_input'; end if;
end $$;

-- The only doors the website can use.
create function public.create_room(p_name text, p_cat text, p_city text, p_filters jsonb, p_items int[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c text; p private.players; letters constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  p_name := btrim(p_name);
  if coalesce(length(p_name), 0) not between 1 and 14 then raise exception 'bad_input'; end if;
  perform private.check_setup(p_city, p_filters, p_items);
  delete from private.rooms where created_at < now() - interval '24 hours';
  if (select count(*) from private.rooms) >= 2000 then raise exception 'busy'; end if;
  loop
    select string_agg(substr(letters, 1 + floor(random() * length(letters))::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from private.rooms where code = c);
  end loop;
  insert into private.rooms(code, cat, city, filters, items) values (c, p_cat, p_city, p_filters, p_items);
  insert into private.players(room_code, name) values (c, p_name) returning * into p;
  update private.rooms set host_id = p.id where code = c;
  return jsonb_build_object('code', c, 'token', p.token);
end $$;

create function public.join_room(p_code text, p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare p private.players;
begin
  p_code := upper(btrim(p_code)); p_name := btrim(p_name);
  if coalesce(length(p_name), 0) not between 1 and 14 then raise exception 'bad_input'; end if;
  perform 1 from private.rooms where code = p_code for update;
  if not found then raise exception 'no_room'; end if;
  if exists (select 1 from private.players where room_code = p_code and lower(name) = lower(p_name)) then raise exception 'name_taken'; end if;
  if (select count(*) from private.players where room_code = p_code) >= 12 then raise exception 'room_full'; end if;
  insert into private.players(room_code, name) values (p_code, p_name) returning * into p;
  return jsonb_build_object('code', p_code, 'token', p.token);
end $$;

create function public.get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare p private.players := private.me(p_code, p_token);
begin return private.state(p.room_code, p.id); end $$;

create function public.update_room(p_code text, p_token uuid, p_cat text, p_city text, p_filters jsonb, p_items int[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare p private.players := private.me(p_code, p_token);
begin
  if not exists (select 1 from private.rooms where code = p.room_code and host_id = p.id) then raise exception 'not_host'; end if;
  perform private.check_setup(p_city, p_filters, p_items);
  update private.rooms set cat = p_cat, city = p_city, filters = p_filters, items = p_items, status = 'lobby', winner = null, closest = false
   where code = p.room_code;
  return private.state(p.room_code, p.id);
end $$;

create function public.start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare p private.players := private.me(p_code, p_token);
begin
  if not exists (select 1 from private.rooms where code = p.room_code and host_id = p.id) then raise exception 'not_host'; end if;
  if exists (select 1 from private.rooms where code = p.room_code and status = 'lobby') then
    update private.players set in_game = (last_seen > now() - interval '90 seconds') where room_code = p.room_code;
    if (select count(*) from private.active(p.room_code)) < 2 then raise exception 'need_two'; end if;
    update private.rooms set status = 'swiping', game = game + 1, round = 0, winner = null, closest = false,
      deck = array(select i from (select distinct unnest(items) as i) x order by random() limit 10)
     where code = p.room_code;
  end if;
  return private.state(p.room_code, p.id);
end $$;

create function public.cast_vote(p_code text, p_token uuid, p_game int, p_round int, p_item int, p_yes boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare p private.players := private.me(p_code, p_token);
begin
  insert into private.votes(room_code, player_id, game, round, item, yes)
  select r.code, p.id, r.game, r.round, p_item, p_yes from private.rooms r
   where r.code = p.room_code and r.status = 'swiping' and p.in_game and r.game = p_game and r.round = p_round and p_item = any(r.deck)
  on conflict do nothing;
  return private.state(p.room_code, p.id);
end $$;

create function public.remove_player(p_code text, p_token uuid, p_player uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare p private.players := private.me(p_code, p_token);
begin
  if not exists (select 1 from private.rooms where code = p.room_code and host_id = p.id) or p_player = p.id then raise exception 'not_host'; end if;
  delete from private.players where id = p_player and room_code = p.room_code;
  return private.state(p.room_code, p.id);
end $$;

create function public.leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare p private.players := private.me(p_code, p_token);
begin
  delete from private.players where id = p.id;
  if not exists (select 1 from private.players where room_code = p.room_code) then
    delete from private.rooms where code = p.room_code;
  else
    update private.rooms set host_id = (select id from private.players where room_code = p.room_code order by last_seen > now() - interval '60 seconds' desc, joined_at limit 1)
     where code = p.room_code and host_id = p.id;
    perform private.advance(p.room_code);
  end if;
end $$;

revoke execute on all functions in schema private from public, anon, authenticated;
revoke execute on function public.create_room(text,text,text,jsonb,int[]), public.join_room(text,text), public.get_state(text,uuid),
  public.update_room(text,uuid,text,text,jsonb,int[]), public.start_game(text,uuid), public.cast_vote(text,uuid,int,int,int,boolean),
  public.remove_player(text,uuid,uuid), public.leave_room(text,uuid) from public;
grant execute on function public.create_room(text,text,text,jsonb,int[]), public.join_room(text,text), public.get_state(text,uuid),
  public.update_room(text,uuid,text,text,jsonb,int[]), public.start_game(text,uuid), public.cast_vote(text,uuid,int,int,int,boolean),
  public.remove_player(text,uuid,uuid), public.leave_room(text,uuid) to anon, authenticated;
