-- Homestead: Tournaments. A league for a group of friends: darts, pool,
-- tennis or anything else. Run once in Supabase's SQL editor (homestead-all.sql
-- has this too). Safe to run again.
--
-- * The organiser makes a tournament: the sport, best of how many legs (or
--   frames, sets, games), points for a win and a draw, and what each player
--   pays (per game, per week, once, or nothing).
-- * Players join with the invite link, or the organiser adds Homestead
--   friends. One of them can be the treasurer.
-- * Fixtures: everyone plays everyone, one game a week (round robin), once
--   or more times through.
-- * After a game, either player puts in the score, and the other has to
--   agree it's right (or say it isn't). Only agreed results count.
-- * The treasurer (or organiser) ticks off who has paid. Everyone in the
--   tournament sees who has and hasn't.
-- * Tournaments is in Home -> Your apps, off until turned on (joining a
--   tournament turns it on).

-- ---------- TABLES ----------
create table if not exists tournaments (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 80),
  sport text not null default 'darts' check (char_length(sport) <= 40),
  unit text not null default 'legs' check (unit in ('legs', 'frames', 'sets', 'games', 'points')),
  best_of int not null default 3 check (best_of between 1 and 99),
  win_points int not null default 2 check (win_points between 0 and 10),
  draw_points int not null default 1 check (draw_points between 0 and 10),
  fee numeric(8,2) not null default 0 check (fee >= 0 and fee <= 10000),
  fee_per text not null default 'match' check (fee_per in ('match', 'week', 'once', 'none')),
  start_date date not null default current_date,
  days_between int not null default 7 check (days_between between 1 and 60),
  rounds int not null default 1 check (rounds between 1 and 4),
  note text check (char_length(note) <= 1000),
  invite_code text not null unique default substr(replace(gen_random_uuid()::text, '-', ''), 1, 12),
  created_at timestamptz not null default now()
);

create table if not exists tournament_members (
  tournament_id uuid not null references tournaments(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  plays boolean not null default true,
  treasurer boolean not null default false,
  joined_at timestamptz not null default now(),
  primary key (tournament_id, user_id)
);

create table if not exists tournament_matches (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references tournaments(id) on delete cascade,
  round int not null,
  week_start date not null,
  home_id uuid not null references auth.users(id) on delete cascade,
  away_id uuid not null references auth.users(id) on delete cascade,
  home_score int check (home_score between 0 and 99),
  away_score int check (away_score between 0 and 99),
  status text not null default 'to_play' check (status in ('to_play', 'submitted', 'confirmed', 'disputed')),
  submitted_by uuid references auth.users(id) on delete set null,
  submitted_at timestamptz,
  confirmed_by uuid references auth.users(id) on delete set null,
  confirmed_at timestamptz,
  dispute_note text check (char_length(dispute_note) <= 300),
  check (home_id <> away_id)
);
create index if not exists tournament_matches_t on tournament_matches (tournament_id, round);

-- What each player has paid. period: the week (round) it's for, or 0 for
-- a one-off entry fee.
create table if not exists tournament_payments (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references tournaments(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  period int not null default 0 check (period between 0 and 1000),
  amount numeric(8,2) not null check (amount >= 0),
  marked_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (tournament_id, user_id, period)
);

-- In Home -> Your apps: off until turned on.
alter table homestead_apps add column if not exists tournaments boolean not null default false;

-- ---------- WHO CAN DO WHAT ----------
-- 'organiser', 'treasurer', 'member', or null if you're not in it.
create or replace function tournament_role(p_t uuid)
returns text language sql stable security definer set search_path = public as $$
  select case
    when exists (select 1 from tournaments t where t.id = p_t and t.owner_id = auth.uid()) then 'organiser'
    when exists (select 1 from tournament_members m where m.tournament_id = p_t and m.user_id = auth.uid() and m.treasurer) then 'treasurer'
    when exists (select 1 from tournament_members m where m.tournament_id = p_t and m.user_id = auth.uid()) then 'member'
  end
$$;
revoke all on function tournament_role(uuid) from public, anon;
grant execute on function tournament_role(uuid) to authenticated;

alter table tournaments enable row level security;
alter table tournament_members enable row level security;
alter table tournament_matches enable row level security;
alter table tournament_payments enable row level security;

drop policy if exists "tournaments read" on tournaments;
create policy "tournaments read" on tournaments for select using (owner_id = auth.uid() or tournament_role(id) is not null);
drop policy if exists "tournaments create" on tournaments;
create policy "tournaments create" on tournaments for insert with check (owner_id = auth.uid());
drop policy if exists "tournaments change" on tournaments;
create policy "tournaments change" on tournaments for update using (owner_id = auth.uid()) with check (owner_id = auth.uid());
drop policy if exists "tournaments delete" on tournaments;
create policy "tournaments delete" on tournaments for delete using (owner_id = auth.uid());

-- Members, fixtures and results are changed through the functions below.
drop policy if exists "tournament_members read" on tournament_members;
create policy "tournament_members read" on tournament_members for select using (tournament_role(tournament_id) is not null);
drop policy if exists "tournament_matches read" on tournament_matches;
create policy "tournament_matches read" on tournament_matches for select using (tournament_role(tournament_id) is not null);

-- Everyone in it sees who has paid; the treasurer and organiser tick it off.
drop policy if exists "tournament_payments read" on tournament_payments;
create policy "tournament_payments read" on tournament_payments for select using (tournament_role(tournament_id) is not null);
drop policy if exists "tournament_payments mark" on tournament_payments;
create policy "tournament_payments mark" on tournament_payments for insert
  with check (tournament_role(tournament_id) in ('organiser', 'treasurer')
              and exists (select 1 from tournament_members m where m.tournament_id = tournament_payments.tournament_id and m.user_id = tournament_payments.user_id));
drop policy if exists "tournament_payments unmark" on tournament_payments;
create policy "tournament_payments unmark" on tournament_payments for delete
  using (tournament_role(tournament_id) in ('organiser', 'treasurer'));

-- The organiser is in their own tournament, playing unless they say not.
create or replace function tournament_add_owner()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into tournament_members (tournament_id, user_id) values (new.id, new.owner_id) on conflict do nothing;
  return new;
end;
$$;
revoke all on function tournament_add_owner() from public, anon, authenticated;
drop trigger if exists tournaments_add_owner on tournaments;
create trigger tournaments_add_owner after insert on tournaments for each row execute function tournament_add_owner();

-- Someone's name as others see it.
create or replace function tournament_person(p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(btrim(p.display_name), ''), nullif(btrim(p.username), ''), 'Player')
    from (select 1) x left join homestead_profiles p on p.user_id = p_user
$$;
revoke all on function tournament_person(uuid) from public, anon, authenticated;

-- Turn Tournaments on in someone's Your apps (when they join one). Someone
-- new to Homestead chooses their apps when they first open Home, with
-- Tournaments ticked as they're in one.
create or replace function tournament_turn_on(p_user uuid)
returns void language sql security definer set search_path = public as $$
  update homestead_apps set tournaments = true, updated_at = now() where user_id = p_user and not tournaments;
$$;
revoke all on function tournament_turn_on(uuid) from public, anon, authenticated;

-- ---------- MEMBERS ----------
-- Everyone in a tournament, with names.
create or replace function tournament_people(p_t uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if tournament_role(p_t) is null then raise exception 'You''re not in this tournament'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'user_id', m.user_id,
        'name', tournament_person(m.user_id),
        'username', p.username,
        'plays', m.plays,
        'treasurer', m.treasurer,
        'organiser', m.user_id = t.owner_id,
        'me', m.user_id = auth.uid()
      ) order by lower(tournament_person(m.user_id)))
      from tournament_members m
      join tournaments t on t.id = m.tournament_id
      left join homestead_profiles p on p.user_id = m.user_id
     where m.tournament_id = p_t), '[]'::jsonb);
end;
$$;
revoke all on function tournament_people(uuid) from public, anon;
grant execute on function tournament_people(uuid) to authenticated;

-- What the invite link shows before you join.
create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit,
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

-- Join with the invite link's code.
create or replace function tournament_join(p_code text)
returns uuid language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  if auth.uid() is null then raise exception 'Log in first'; end if;
  select id into tid from tournaments where invite_code = p_code;
  if tid is null then raise exception 'That invite link doesn''t work any more. Ask for a new one'; end if;
  insert into tournament_members (tournament_id, user_id) values (tid, auth.uid()) on conflict do nothing;
  perform tournament_turn_on(auth.uid());
  return tid;
end;
$$;
revoke all on function tournament_join(text) from public, anon;
grant execute on function tournament_join(text) to authenticated;

-- The organiser adds a Homestead friend (p_friendship: the id from Friends).
create or replace function tournament_add_friend(p_t uuid, p_friendship uuid)
returns void language plpgsql security definer set search_path = public as $$
declare other uuid;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can add people'; end if;
  select case when f.requester = auth.uid() then f.addressee else f.requester end into other
    from homestead_friends f where f.id = p_friendship and f.status = 'accepted' and auth.uid() in (f.requester, f.addressee);
  if other is null then raise exception 'They''re not your friend in Homestead'; end if;
  insert into tournament_members (tournament_id, user_id) values (p_t, other) on conflict do nothing;
  perform tournament_turn_on(other);
end;
$$;
revoke all on function tournament_add_friend(uuid, uuid) from public, anon;
grant execute on function tournament_add_friend(uuid, uuid) to authenticated;

-- The organiser chooses who plays and who's treasurer (one at a time).
create or replace function tournament_set_member(p_t uuid, p_user uuid, p_plays boolean, p_treasurer boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can change this'; end if;
  if p_treasurer then
    update tournament_members set treasurer = false where tournament_id = p_t and user_id <> p_user;
  end if;
  update tournament_members set plays = coalesce(p_plays, plays), treasurer = coalesce(p_treasurer, treasurer)
   where tournament_id = p_t and user_id = p_user;
  if not found then raise exception 'They''re not in this tournament'; end if;
end;
$$;
revoke all on function tournament_set_member(uuid, uuid, boolean, boolean) from public, anon;
grant execute on function tournament_set_member(uuid, uuid, boolean, boolean) to authenticated;

-- Leave (yourself) or remove someone (organiser). Their games still to
-- play are taken off; played ones stay in the table.
create or replace function tournament_remove_member(p_t uuid, p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_user <> auth.uid() and tournament_role(p_t) is distinct from 'organiser' then
    raise exception 'Only the organiser can remove people';
  end if;
  if exists (select 1 from tournaments where id = p_t and owner_id = p_user) then
    raise exception 'The organiser can''t leave. Delete the tournament instead';
  end if;
  delete from tournament_matches where tournament_id = p_t and status in ('to_play', 'submitted', 'disputed') and p_user in (home_id, away_id);
  delete from tournament_members where tournament_id = p_t and user_id = p_user;
end;
$$;
revoke all on function tournament_remove_member(uuid, uuid) from public, anon;
grant execute on function tournament_remove_member(uuid, uuid) to authenticated;

-- A new invite link (the old one stops working).
create or replace function tournament_new_link(p_t uuid)
returns text language plpgsql security definer set search_path = public as $$
declare code text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 12);
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can do this'; end if;
  update tournaments set invite_code = code where id = p_t;
  return code;
end;
$$;
revoke all on function tournament_new_link(uuid) from public, anon;
grant execute on function tournament_new_link(uuid) to authenticated;

-- ---------- FIXTURES ----------
-- Everyone who plays meets everyone else, one game a week, in a random
-- order (the circle method). With an odd number, one player has a week
-- off each round. Replaces the fixtures, so only before any scores are in.
create or replace function tournament_make_fixtures(p_t uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  t tournaments%rowtype;
  ps uuid[];
  n int; r int; i int; k int; rnd int;
  a uuid; b uuid; made int := 0;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can make the fixtures'; end if;
  if exists (select 1 from tournament_matches where tournament_id = p_t and status <> 'to_play') then
    raise exception 'Some scores are already in, so the fixtures can''t be made again';
  end if;
  select * into t from tournaments where id = p_t;
  select array_agg(user_id order by random()) into ps from tournament_members where tournament_id = p_t and plays;
  if coalesce(array_length(ps, 1), 0) < 2 then raise exception 'It needs at least 2 players'; end if;
  if array_length(ps, 1) % 2 = 1 then ps := ps || null::uuid; end if;
  n := array_length(ps, 1);
  delete from tournament_matches where tournament_id = p_t;
  for k in 1..t.rounds loop
    for r in 0..n - 2 loop
      rnd := (k - 1) * (n - 1) + r + 1;
      for i in 1..n / 2 loop
        a := ps[i]; b := ps[n + 1 - i];
        continue when a is null or b is null;
        -- Swap who's first now and then, and every other time through.
        if (i = 1 and r % 2 = 1) <> (k % 2 = 0) then
          insert into tournament_matches (tournament_id, round, week_start, home_id, away_id)
          values (p_t, rnd, t.start_date + (rnd - 1) * t.days_between, b, a);
        else
          insert into tournament_matches (tournament_id, round, week_start, home_id, away_id)
          values (p_t, rnd, t.start_date + (rnd - 1) * t.days_between, a, b);
        end if;
        made := made + 1;
      end loop;
      -- Rotate everyone but the first.
      ps := ps[1:1] || ps[n:n] || ps[2:n - 1];
    end loop;
  end loop;
  return made;
end;
$$;
revoke all on function tournament_make_fixtures(uuid) from public, anon;
grant execute on function tournament_make_fixtures(uuid) to authenticated;

-- Dates follow the start date and gap if they change.
create or replace function tournament_redate()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.start_date is distinct from old.start_date or new.days_between is distinct from old.days_between then
    update tournament_matches set week_start = new.start_date + (round - 1) * new.days_between where tournament_id = new.id;
  end if;
  return new;
end;
$$;
revoke all on function tournament_redate() from public, anon, authenticated;
drop trigger if exists tournaments_redate on tournaments;
create trigger tournaments_redate after update on tournaments for each row execute function tournament_redate();

-- ---------- RESULTS ----------
-- Is this a possible score? Best of an odd number: the winner reached more
-- than half and the loser didn't. Best of an even number: all played, so a
-- draw is possible.
create or replace function tournament_valid_score(p_best_of int, p_a int, p_b int)
returns boolean language sql immutable as $$
  select p_a >= 0 and p_b >= 0 and case
    when p_best_of % 2 = 1 then greatest(p_a, p_b) = (p_best_of + 1) / 2 and least(p_a, p_b) < (p_best_of + 1) / 2
    else p_a + p_b = p_best_of end
$$;

-- Either player puts in the score; the other then agrees (or not). The
-- organiser can put in any score: if they're not playing in it, it counts
-- straight away.
create or replace function tournament_submit(p_match uuid, p_home int, p_away int)
returns text language plpgsql security definer set search_path = public as $$
declare m tournament_matches%rowtype; t tournaments%rowtype; role text;
begin
  select * into m from tournament_matches where id = p_match;
  if m.id is null then raise exception 'That game has gone'; end if;
  select * into t from tournaments where id = m.tournament_id;
  role := tournament_role(m.tournament_id);
  if (auth.uid() in (m.home_id, m.away_id)) is not true and role is distinct from 'organiser' then
    raise exception 'Only the two players (or the organiser) can put in the score';
  end if;
  if not tournament_valid_score(t.best_of, p_home, p_away) then
    raise exception '%', case when t.best_of % 2 = 1
      then 'That isn''t a possible score for best of ' || t.best_of || ': the winner gets ' || (t.best_of + 1) / 2
      else 'For best of ' || t.best_of || ', the two scores add up to ' || t.best_of end;
  end if;
  if m.status = 'confirmed' and role is distinct from 'organiser' then
    raise exception 'This result is agreed. Ask the organiser to change it';
  end if;
  update tournament_matches set home_score = p_home, away_score = p_away,
         status = case when role = 'organiser' and (auth.uid() in (m.home_id, m.away_id)) is not true then 'confirmed' else 'submitted' end,
         submitted_by = auth.uid(), submitted_at = now(),
         confirmed_by = case when role = 'organiser' and (auth.uid() in (m.home_id, m.away_id)) is not true then auth.uid() end,
         confirmed_at = case when role = 'organiser' and (auth.uid() in (m.home_id, m.away_id)) is not true then now() end,
         dispute_note = null
   where id = p_match
  returning status into role;
  return role;
end;
$$;
revoke all on function tournament_submit(uuid, int, int) from public, anon;
grant execute on function tournament_submit(uuid, int, int) to authenticated;

-- The other player agrees (p_ok) or says it's wrong (with a note). The
-- organiser can settle it either way, unless they put the score in.
create or replace function tournament_confirm(p_match uuid, p_ok boolean, p_note text default null)
returns text language plpgsql security definer set search_path = public as $$
declare m tournament_matches%rowtype; role text;
begin
  select * into m from tournament_matches where id = p_match;
  if m.id is null then raise exception 'That game has gone'; end if;
  role := tournament_role(m.tournament_id);
  if m.status not in ('submitted', 'disputed') then raise exception 'There''s no score waiting to be agreed'; end if;
  if m.submitted_by = auth.uid() then raise exception 'The other player has to agree it'; end if;
  if (auth.uid() in (m.home_id, m.away_id)) is not true and role is distinct from 'organiser' then
    raise exception 'Only the other player (or the organiser) can agree it';
  end if;
  update tournament_matches set
         status = case when p_ok then 'confirmed' else 'disputed' end,
         confirmed_by = case when p_ok then auth.uid() end,
         confirmed_at = case when p_ok then now() end,
         dispute_note = case when p_ok then null else left(nullif(btrim(p_note), ''), 300) end
   where id = p_match;
  return case when p_ok then 'confirmed' else 'disputed' end;
end;
$$;
revoke all on function tournament_confirm(uuid, boolean, text) from public, anon;
grant execute on function tournament_confirm(uuid, boolean, text) to authenticated;

-- The organiser clears a score (back to "to play").
create or replace function tournament_clear(p_match uuid)
returns void language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  select tournament_id into tid from tournament_matches where id = p_match;
  if tournament_role(tid) is distinct from 'organiser' then raise exception 'Only the organiser can clear a score'; end if;
  update tournament_matches set home_score = null, away_score = null, status = 'to_play', submitted_by = null,
         submitted_at = null, confirmed_by = null, confirmed_at = null, dispute_note = null
   where id = p_match;
end;
$$;
revoke all on function tournament_clear(uuid) from public, anon;
grant execute on function tournament_clear(uuid) to authenticated;

-- Scores waiting for you to agree, across all your tournaments (for Home).
create or replace function tournament_to_confirm()
returns int language sql stable security definer set search_path = public as $$
  select count(*)::int from tournament_matches m
   where m.status = 'submitted' and auth.uid() in (m.home_id, m.away_id) and m.submitted_by is distinct from auth.uid()
$$;
revoke all on function tournament_to_confirm() from public, anon;
grant execute on function tournament_to_confirm() to authenticated;

-- ---------- ADMIN ----------
-- Delete account and Reset account already cover these tables (they
-- belong to an account). Whether someone uses Tournaments:
create or replace function homestead_app_on(p_user uuid, p_app text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case p_app when 'keeper' then a.keeper when 'fuel' then a.fuel
                      when 'todo' then a.todo when 'gift' then a.gift
                      when 'wishlist' then a.wishlist when 'tournaments' then a.tournaments end
      from homestead_apps a where a.user_id = p_user), p_app <> 'tournaments')
$$;
revoke all on function homestead_app_on(uuid, text) from public, anon, authenticated;

-- Admin: Tournaments in each account's apps.
create or replace function public.homestead_admin_users()
returns jsonb
language plpgsql
stable
security definer
set search_path = public, auth
as $$
declare
  me uuid := auth.uid();
  my_role text := (select role from homestead_roles where user_id = me);
  hide boolean := my_role = 'test';
begin
  if my_role is null then raise exception 'Only admins can see this'; end if;
  return coalesce((
    select jsonb_agg(row order by created_at desc) from (
      select u.created_at, jsonb_build_object(
        'id', u.id,
        'me', u.id = me,
        'email', case when hide and u.id <> me then homestead_mask_email(u.email) else u.email end,
        'username', case when hide and u.id <> me and p.username is not null then left(p.username, 1) || '•••' else p.username end,
        'display_name', case when hide and u.id <> me and p.display_name is not null then left(p.display_name, 1) || '.' else p.display_name end,
        'role', r.role,
        'created_at', u.created_at,
        'last_sign_in_at', u.last_sign_in_at,
        'confirmed', u.email_confirmed_at is not null,
        'apps', case when a.user_id is null then null else jsonb_build_object('keeper', a.keeper, 'fuel', a.fuel, 'todo', a.todo, 'gift', a.gift, 'wishlist', a.wishlist, 'tournaments', a.tournaments) end,
        'animals', (select count(*) from chickens c where c.owner_id = u.id and not coalesce(c.is_deceased, false)),
        'vehicles', (select count(*) from fuel_vehicles v where v.owner_id = u.id),
        'tasks', (select count(*) from todo_items t where t.owner_id = u.id and not coalesce(t.done, false)),
        'lists', (select count(*) from gift_lists g where g.owner_id = u.id),
        'tournaments', (select count(*) from tournament_members tm where tm.user_id = u.id),
        'friends', (select count(*) from homestead_friends f where f.status = 'accepted' and u.id in (f.requester, f.addressee)),
        'devices', (select count(*) from homestead_devices d where d.user_id = u.id),
        'push', (select count(*) from homestead_devices d where d.user_id = u.id and d.push_token is not null)
      ) as row
      from auth.users u
      left join homestead_profiles p on p.user_id = u.id
      left join homestead_roles r on r.user_id = u.id
      left join homestead_apps a on a.user_id = u.id
    ) x
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.homestead_admin_users() from public, anon;
grant execute on function public.homestead_admin_users() to authenticated;

-- p_tournaments left out (an older Home): left as it is.
drop function if exists public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean, boolean);
create or replace function public.homestead_admin_save_apps(p_user uuid, p_keeper boolean, p_fuel boolean, p_todo boolean, p_gift boolean, p_wishlist boolean default true, p_tournaments boolean default null)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  perform homestead_admin_check();
  insert into homestead_apps (user_id, keeper, fuel, todo, gift, wishlist, tournaments, updated_at)
  values (p_user, p_keeper, p_fuel, p_todo, p_gift, coalesce(p_wishlist, true), coalesce(p_tournaments, false), now())
  on conflict (user_id) do update set keeper = excluded.keeper, fuel = excluded.fuel, todo = excluded.todo,
    gift = excluded.gift, wishlist = excluded.wishlist,
    tournaments = coalesce(p_tournaments, homestead_apps.tournaments), updated_at = now();
end;
$$;
revoke all on function public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean, boolean, boolean) from public, anon;
grant execute on function public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean, boolean, boolean) to authenticated;

notify pgrst, 'reload schema';
