-- Homestead: how often games are played, guest players in leagues, and
-- bringing in a league that's already under way. Run once in Supabase's SQL
-- editor, after homestead-tournaments-stats.sql (homestead-all.sql has this
-- too). Safe to run again.
--
-- * How often: as well as one game every so many days, games on set days of
--   the week (twice a week on Tuesdays and Thursdays, say).
-- * Guests: leagues can have players without the app, by name. The
--   organiser puts in and agrees their scores, and when they join, the
--   organiser can hand them their place.
-- * Bringing in: the organiser puts in the games already played (they count
--   straight away) and any already arranged, then Homestead makes the rest.

-- ---------- HOW OFTEN ----------
-- Days of the week games start on (1 Monday ... 7 Sunday), or null for one
-- game every days_between days.
alter table tournaments add column if not exists play_days int[];
alter table tournaments drop constraint if exists tournaments_play_days;
alter table tournaments add constraint tournaments_play_days check (
  play_days is null or (cardinality(play_days) between 1 and 7 and play_days <@ array[1, 2, 3, 4, 5, 6, 7]));

-- The date round p_round starts.
create or replace function tournament_round_date(p_start date, p_gap int, p_days int[], p_round int)
returns date language plpgsql immutable set search_path = public as $$
declare offs int[]; n int;
begin
  if p_days is null or cardinality(p_days) = 0 then
    return p_start + (p_round - 1) * p_gap;
  end if;
  -- Days after the start date each play day falls, in order.
  select array_agg(o order by o) into offs
    from (select distinct ((d - extract(isodow from p_start)::int + 7) % 7) as o from unnest(p_days) d) x;
  n := cardinality(offs);
  return p_start + ((p_round - 1) / n) * 7 + offs[((p_round - 1) % n) + 1];
end;
$$;
grant execute on function tournament_round_date(date, int, int[], int) to authenticated;

create or replace function tournament_redate()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.start_date is distinct from old.start_date or new.days_between is distinct from old.days_between
     or new.play_days is distinct from old.play_days then
    update tournament_matches set week_start = tournament_round_date(new.start_date, new.days_between, new.play_days, round)
     where tournament_id = new.id;
  end if;
  return new;
end;
$$;
revoke all on function tournament_redate() from public, anon, authenticated;

-- ---------- GUESTS IN LEAGUES ----------
-- A game's players can be guests (by their tournament_guests id), so the
-- player columns no longer point at accounts. Games are only ever written
-- by the functions here, which check who's in the tournament. Someone who
-- deletes their account keeps their played games in the table, as a former
-- player.
do $$
declare c text;
begin
  for c in select conname from pg_constraint
            where conrelid = 'tournament_matches'::regclass and contype = 'f'
              and conkey && array[(select attnum from pg_attribute where attrelid = 'tournament_matches'::regclass and attname = 'home_id'),
                                  (select attnum from pg_attribute where attrelid = 'tournament_matches'::regclass and attname = 'away_id')]::smallint[]
  loop
    execute format('alter table tournament_matches drop constraint %I', c);
  end loop;
end $$;
alter table tournament_matches add column if not exists imported boolean not null default false;

-- Is this a player (with the app, or a guest) in this tournament?
create or replace function tournament_is_player(p_t uuid, p_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from tournament_members where tournament_id = p_t and user_id = p_id)
      or exists (select 1 from tournament_guests where tournament_id = p_t and id = p_id)
$$;
revoke all on function tournament_is_player(uuid, uuid) from public, anon, authenticated;

create or replace function tournament_is_guest(p_t uuid, p_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from tournament_guests where tournament_id = p_t and id = p_id)
$$;
revoke all on function tournament_is_guest(uuid, uuid) from public, anon, authenticated;

-- Names, guests included.
create or replace function tournament_person(p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(btrim(p.display_name), ''), nullif(btrim(p.username), ''),
                  (select g.name from tournament_guests g where g.id = p_user), 'Player')
    from (select 1) x left join homestead_profiles p on p.user_id = p_user
$$;
revoke all on function tournament_person(uuid) from public, anon, authenticated;

-- A guest taken out: their games still to play go too (played ones stay).
create or replace function tournament_guest_gone()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  delete from tournament_matches where tournament_id = old.tournament_id and status <> 'confirmed'
     and old.id in (home_id, away_id);
  return old;
end;
$$;
revoke all on function tournament_guest_gone() from public, anon, authenticated;
drop trigger if exists tournament_guests_gone on tournament_guests;
create trigger tournament_guests_gone after delete on tournament_guests for each row execute function tournament_guest_gone();

-- A guest has joined: give them the guest's place (games, payments, teams).
create or replace function tournament_guest_claim(p_guest uuid, p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
declare g tournament_guests%rowtype;
begin
  select * into g from tournament_guests where id = p_guest;
  if g.id is null then raise exception 'That guest has gone'; end if;
  if tournament_role(g.tournament_id) is distinct from 'organiser' then raise exception 'Only the organiser can do this'; end if;
  if not exists (select 1 from tournament_members where tournament_id = g.tournament_id and user_id = p_user) then
    raise exception 'They need to join the tournament first';
  end if;
  update tournament_matches set home_id = p_user where tournament_id = g.tournament_id and home_id = p_guest;
  update tournament_matches set away_id = p_user where tournament_id = g.tournament_id and away_id = p_guest;
  update tournament_matches set submitted_by = p_user where tournament_id = g.tournament_id and submitted_by = p_guest;
  delete from tournament_payments p where p.tournament_id = g.tournament_id and p.guest_id = p_guest
     and exists (select 1 from tournament_payments q where q.tournament_id = g.tournament_id and q.user_id = p_user and q.period = p.period);
  update tournament_payments set user_id = p_user, guest_id = null where tournament_id = g.tournament_id and guest_id = p_guest;
  update tournament_teams set owner_id = p_user, guest_id = null where tournament_id = g.tournament_id and guest_id = p_guest;
  update tournament_members set plays = plays or g.plays where tournament_id = g.tournament_id and user_id = p_user;
  delete from tournament_guests where id = p_guest;
end;
$$;
revoke all on function tournament_guest_claim(uuid, uuid) from public, anon;
grant execute on function tournament_guest_claim(uuid, uuid) to authenticated;

-- Putting in a score: the organiser speaks for guests, so a guest's side is
-- agreed when the organiser puts it in. Agreed straight away if that covers
-- both players.
create or replace function tournament_submit(p_match uuid, p_home int, p_away int, p_stats jsonb default null)
returns text language plpgsql security definer set search_path = public as $$
declare m tournament_matches%rowtype; t tournaments%rowtype; role text; h boolean; a boolean;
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
  h := auth.uid() = m.home_id or (role = 'organiser' and tournament_is_guest(m.tournament_id, m.home_id));
  a := auth.uid() = m.away_id or (role = 'organiser' and tournament_is_guest(m.tournament_id, m.away_id));
  update tournament_matches set home_score = p_home, away_score = p_away,
         status = case when h and a then 'confirmed' else 'submitted' end,
         home_ok = h, away_ok = a,
         stats = tournament_clean_stats(p_stats),
         submitted_by = auth.uid(), submitted_at = now(),
         confirmed_by = case when h and a then auth.uid() end, confirmed_at = case when h and a then now() end,
         dispute_note = null
   where id = p_match;
  return case when h and a then 'confirmed' else 'submitted' end;
end;
$$;
revoke all on function tournament_submit(uuid, int, int, jsonb) from public, anon;
grant execute on function tournament_submit(uuid, int, int, jsonb) to authenticated;

-- Scores waiting for you to agree (for Home): yours, and, for an organiser,
-- a guest's.
create or replace function tournament_to_confirm()
returns int language sql stable security definer set search_path = public as $$
  select count(*)::int from tournament_matches m
   where m.status = 'submitted' and (
         (auth.uid() in (m.home_id, m.away_id) and not (case when m.home_id = auth.uid() then m.home_ok else m.away_ok end))
      or (exists (select 1 from tournaments t where t.id = m.tournament_id and t.owner_id = auth.uid())
          and m.submitted_by is distinct from auth.uid()
          and ((not m.home_ok and tournament_is_guest(m.tournament_id, m.home_id))
            or (not m.away_ok and tournament_is_guest(m.tournament_id, m.away_id)))))
$$;
revoke all on function tournament_to_confirm() from public, anon;
grant execute on function tournament_to_confirm() to authenticated;

-- The table, with guests.
create or replace function tournament_standings(p_t uuid)
returns table (user_id uuid, pos int, pts int, won int, diff int)
language sql stable security definer set search_path = public as $$
  with t as (select * from tournaments where id = p_t),
  who as (
    select mem.user_id as uid from tournament_members mem where mem.tournament_id = p_t and mem.plays
    union select g.id from tournament_guests g where g.tournament_id = p_t and g.plays
  ),
  r as (
    select x.uid, x.f, x.a from tournament_matches m,
      lateral (values (m.home_id, m.home_score, m.away_score), (m.away_id, m.away_score, m.home_score)) x(uid, f, a)
     where m.tournament_id = p_t and m.status = 'confirmed'
  ),
  p as (
    select who.uid,
           coalesce(sum(case when r.f > r.a then t.win_points when r.f = r.a then t.draw_points else t.loss_points end
                        + r.f * t.unit_points), 0)::int as pts,
           count(*) filter (where r.f > r.a)::int as won,
           coalesce(sum(r.f - r.a), 0)::int as diff, coalesce(sum(r.f), 0)::int as goals_for
      from who cross join t
      left join r on r.uid = who.uid
     group by who.uid
  )
  select uid, (row_number() over (order by pts desc, diff desc, goals_for desc, won desc, tournament_person(uid)))::int, pts, won, diff
    from p order by 2
$$;
revoke all on function tournament_standings(uuid) from public, anon, authenticated;

-- ---------- PUTTING IN GAMES ----------
-- Who makes the fixtures: Homestead ('app'), or the organiser ('me').
alter table tournaments add column if not exists fixtures_by text not null default 'app';
alter table tournaments drop constraint if exists tournaments_fixtures_by;
alter table tournaments add constraint tournaments_fixtures_by check (fixtures_by in ('app', 'me'));

-- p_games: [{id?, round, home, away, home_score?, away_score?}], players by
-- their id (account or guest). With a score it's played and counts straight
-- away; without, it's to play that round. A game with an id changes that
-- game (not one already agreed). p_replace (the organiser's own fixtures):
-- games to play that aren't in the list are taken off. Otherwise (bringing
-- in games), the first time, fixtures Homestead made are cleared, to be made
-- again around these. Nobody can be in two games in a round.
drop function if exists tournament_import(uuid, jsonb);
create or replace function tournament_import(p_t uuid, p_games jsonb, p_replace boolean default false)
returns int language plpgsql security definer set search_path = public as $$
declare
  t tournaments%rowtype; g jsonb; n int := 0; done uuid[] := '{}';
  rnd int; h uuid; a uuid; hs int; aws int; mid uuid; bad record;
begin
  select * into t from tournaments where id = p_t;
  if t.id is null then raise exception 'That tournament has gone'; end if;
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can put in games'; end if;
  if coalesce(t.format, 'league') <> 'league' then raise exception 'This is for leagues'; end if;
  if jsonb_typeof(p_games) is distinct from 'array' then raise exception 'There are no games'; end if;
  if jsonb_array_length(p_games) > 2000 then raise exception 'That''s too many games at once'; end if;
  if not p_replace and jsonb_array_length(p_games) = 0 then raise exception 'There are no games to bring in'; end if;
  if not p_replace and not exists (select 1 from tournament_matches where tournament_id = p_t and (status <> 'to_play' or imported)) then
    delete from tournament_matches where tournament_id = p_t;
  end if;
  for g in select * from jsonb_array_elements(p_games) loop
    rnd := (g->>'round')::int; h := (g->>'home')::uuid; a := (g->>'away')::uuid;
    hs := (g->>'home_score')::int; aws := (g->>'away_score')::int;
    if rnd is null or rnd < 1 or rnd > 500 then raise exception 'Each game needs a week (or round) number'; end if;
    if h is null or a is null or h = a then raise exception 'Each game needs two different players'; end if;
    if not tournament_is_player(p_t, h) or not tournament_is_player(p_t, a) then raise exception 'Someone in those games isn''t in this tournament'; end if;
    if (hs is null) <> (aws is null) then raise exception 'A game has only one score'; end if;
    if hs is not null and not tournament_valid_score(t.best_of, hs, aws) then
      raise exception 'Round % (% v %): % – % isn''t a possible score for best of %', rnd, tournament_person(h), tournament_person(a), hs, aws, t.best_of;
    end if;
    mid := null;
    if g ? 'id' then
      select id into mid from tournament_matches where id = (g->>'id')::uuid and tournament_id = p_t;
      if mid is not null and exists (select 1 from tournament_matches where id = mid and status = 'confirmed') then
        done := done || mid; n := n + 1; continue;   -- agreed: left as it is
      end if;
    end if;
    if mid is null then
      -- The same two already down for that round (not yet played): fill it in.
      select id into mid from tournament_matches
       where tournament_id = p_t and round = rnd and status <> 'confirmed' and not (id = any(done))
         and ((home_id = h and away_id = a) or (home_id = a and away_id = h))
       limit 1;
    end if;
    if mid is null then
      insert into tournament_matches (tournament_id, round, week_start, home_id, away_id, imported)
      values (p_t, rnd, tournament_round_date(t.start_date, t.days_between, t.play_days, rnd), h, a, true)
      returning id into mid;
    end if;
    update tournament_matches set round = rnd, week_start = tournament_round_date(t.start_date, t.days_between, t.play_days, rnd),
           home_id = h, away_id = a, imported = true
     where id = mid;
    if hs is not null then
      update tournament_matches set home_score = hs, away_score = aws, status = 'confirmed', home_ok = true, away_ok = true,
             submitted_by = auth.uid(), submitted_at = now(), confirmed_by = auth.uid(), confirmed_at = now(),
             dispute_note = null
       where id = mid and (home_score is distinct from hs or away_score is distinct from aws or status <> 'confirmed');
    elsif p_replace then
      null;   -- a score already waiting to be agreed stays
    end if;
    done := done || mid; n := n + 1;
  end loop;
  if p_replace then
    delete from tournament_matches where tournament_id = p_t and status = 'to_play' and not (id = any(done));
  end if;
  -- Nobody in two games in one round.
  select x.round, x.who into bad from (
    select round, home_id as who from tournament_matches where tournament_id = p_t
    union all select round, away_id from tournament_matches where tournament_id = p_t) x
   group by x.round, x.who having count(*) > 1 order by x.round limit 1;
  if bad.who is not null then
    raise exception '% has more than one game in round %', tournament_person(bad.who), bad.round;
  end if;
  return n;
end;
$$;
revoke all on function tournament_import(uuid, jsonb, boolean) from public, anon;
grant execute on function tournament_import(uuid, jsonb, boolean) to authenticated;

-- ---------- FIXTURES ----------
-- Everyone who plays (guests too) meets everyone else, in a random order
-- (the circle method). With an odd number, one player sits out each round.
-- Before any scores are in, it starts again. After that (or once games have
-- been brought in), games already played or brought in stay, and the games
-- still needed are put in the rounds from now on, each player once a round.
create or replace function tournament_make_fixtures(p_t uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  t tournaments%rowtype;
  ps uuid[]; pairs uuid[] := '{}'; need jsonb := '{}'; left_n int;
  n int; r int; i int; k int; rnd int; ok int;
  a uuid; b uuid; made int := 0; keep boolean; key text;
  busy uuid[]; j int;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can make the fixtures'; end if;
  select * into t from tournaments where id = p_t;
  select array_agg(x order by random()) into ps from (
    select user_id as x from tournament_members where tournament_id = p_t and plays
    union select id from tournament_guests where tournament_id = p_t and plays) q;
  if coalesce(array_length(ps, 1), 0) < 2 then raise exception 'It needs at least 2 players'; end if;
  keep := exists (select 1 from tournament_matches where tournament_id = p_t and (status <> 'to_play' or imported));
  if array_length(ps, 1) % 2 = 1 then ps := ps || null::uuid; end if;
  n := array_length(ps, 1);

  if not keep then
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
            values (p_t, rnd, tournament_round_date(t.start_date, t.days_between, t.play_days, rnd), b, a);
          else
            insert into tournament_matches (tournament_id, round, week_start, home_id, away_id)
            values (p_t, rnd, tournament_round_date(t.start_date, t.days_between, t.play_days, rnd), a, b);
          end if;
          made := made + 1;
        end loop;
        ps := ps[1:1] || ps[n:n] || ps[2:n - 1];
      end loop;
    end loop;
    return made;
  end if;

  -- Keep what's played or brought in; make the rest again.
  delete from tournament_matches where tournament_id = p_t and status = 'to_play' and not imported;
  -- The games still needed, in circle-method order (home first, away second).
  for k in 1..t.rounds loop
    for r in 0..n - 2 loop
      for i in 1..n / 2 loop
        a := ps[i]; b := ps[n + 1 - i];
        continue when a is null or b is null;
        if (i = 1 and r % 2 = 1) <> (k % 2 = 0) then pairs := pairs || b || a; else pairs := pairs || a || b; end if;
      end loop;
      ps := ps[1:1] || ps[n:n] || ps[2:n - 1];
    end loop;
  end loop;
  -- How many times each pair already has a game.
  for a, b in select home_id, away_id from tournament_matches where tournament_id = p_t loop
    key := least(a::text, b::text) || greatest(a::text, b::text);
    need := jsonb_set(need, array[key], to_jsonb(coalesce((need->>key)::int, 0) + 1));
  end loop;
  -- Drop the pairs already covered.
  left_n := 0;
  for j in 1..coalesce(array_length(pairs, 1), 0) / 2 loop
    a := pairs[2 * j - 1]; b := pairs[2 * j];
    key := least(a::text, b::text) || greatest(a::text, b::text);
    if coalesce((need->>key)::int, 0) > 0 then
      need := jsonb_set(need, array[key], to_jsonb((need->>key)::int - 1));
      pairs[2 * j - 1] := null; pairs[2 * j] := null;
    else
      left_n := left_n + 1;
    end if;
  end loop;
  -- From the round after the last one played or brought in, or this
  -- round, whichever's later.
  select coalesce(max(round), 0) + 1 into rnd from tournament_matches where tournament_id = p_t and (status <> 'to_play' or imported);
  r := 1;
  while tournament_round_date(t.start_date, t.days_between, t.play_days, r + 1) <= current_date and r < 1000 loop r := r + 1; end loop;
  if tournament_round_date(t.start_date, t.days_between, t.play_days, r) <= current_date then rnd := greatest(rnd, r); end if;
  -- Fill the rounds, each player once a round.
  while left_n > 0 and rnd <= 1000 loop
    select coalesce(array_agg(x), '{}') into busy from (
      select home_id as x from tournament_matches where tournament_id = p_t and round = rnd
      union all select away_id from tournament_matches where tournament_id = p_t and round = rnd) q;
    for j in 1..array_length(pairs, 1) / 2 loop
      a := pairs[2 * j - 1]; b := pairs[2 * j];
      continue when a is null or a = any(busy) or b = any(busy);
      insert into tournament_matches (tournament_id, round, week_start, home_id, away_id)
      values (p_t, rnd, tournament_round_date(t.start_date, t.days_between, t.play_days, rnd), a, b);
      busy := busy || a || b; made := made + 1; left_n := left_n - 1;
      pairs[2 * j - 1] := null; pairs[2 * j] := null;
    end loop;
    rnd := rnd + 1;
  end loop;
  return made;
end;
$$;
revoke all on function tournament_make_fixtures(uuid) from public, anon;
grant execute on function tournament_make_fixtures(uuid) to authenticated;

-- Notifications: rounds on set days of the week, too.
create or replace function tournament_notes(p_user uuid, p_today date, p_t time, p_at time, p_roundup boolean, p_scores boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  out_list jsonb := '[]'::jsonb;
  tr record; m record; tm record;
  r_now int; r_last int; last_start date; is_final boolean;
  word text; bits text[]; items text[]; mine text[];
  n_left int; n_all int; n_wait int; me_pos int; me_pts int;
  v_ref text; title text;
begin
  -- Scores, straight away: put in by the other player, or said to be wrong.
  if p_scores then
    for m in
      select x.*, t.name as tname from tournament_matches x join tournaments t on t.id = x.tournament_id
       where p_user in (x.home_id, x.away_id) and x.submitted_at > now() - interval '2 days'
         and ((x.status = 'submitted' and not (case when x.home_id = p_user then x.home_ok else x.away_ok end))
           or (x.status = 'disputed' and x.submitted_by = p_user))
    loop
      v_ref := m.id::text || ':' || m.status || ':' || m.submitted_at;
      continue when exists (select 1 from homestead_notification_log l where l.user_id = p_user and l.kind = 'tn-score' and l.ref = v_ref);
      insert into homestead_notification_log (user_id, kind, ref) values (p_user, 'tn-score', v_ref) on conflict do nothing;
      out_list := out_list || jsonb_build_object(
        'title', m.tname,
        'body', case when m.status = 'submitted'
          then tournament_person(m.submitted_by) || ' put in the score for your game: ' || tournament_person(m.home_id) || ' ' || m.home_score || '–' || m.away_score || ' ' || tournament_person(m.away_id) || '. Is that right?'
          else tournament_person(case when m.home_id = p_user then m.away_id else m.home_id end) || ' says the score you put in isn''t right'
               || coalesce(': "' || nullif(btrim(m.dispute_note), '') || '"', '') || '. Put in the right one.' end,
        'thread', 'tournaments', 'path', '/tournaments/index.html', 'time_sensitive', false);
    end loop;
    -- A sweepstake's winner.
    for tm in
      select x.*, t.name as tname from tournament_teams x join tournaments t on t.id = x.tournament_id
        join tournament_members mem on mem.tournament_id = t.id and mem.user_id = p_user
       where x.status = 'winner' and x.out_at > now() - interval '2 days'
    loop
      v_ref := 'win:' || tm.id;
      continue when exists (select 1 from homestead_notification_log l where l.user_id = p_user and l.kind = 'tn-score' and l.ref = v_ref);
      insert into homestead_notification_log (user_id, kind, ref) values (p_user, 'tn-score', v_ref) on conflict do nothing;
      out_list := out_list || jsonb_build_object('title', '🏆 ' || tm.tname,
        'body', tm.name || ' won' || case when tm.owner_id = p_user then ', so you win the sweepstake!'
          when tm.owner_id is not null or tm.guest_id is not null then ', so ' || tournament_team_who(tm.owner_id, tm.guest_id, p_user) || ' wins the sweepstake.'
          else '. Nobody had them in the draw.' end,
        'thread', 'tournaments', 'path', '/tournaments/index.html', 'time_sensitive', false);
    end loop;
  end if;

  -- Round-ups, at the morning summary time.
  if not p_roundup or p_t < p_at or p_t >= p_at + interval '3 hours' then return out_list; end if;
  for tr in
    select t.*, mem.plays as i_play from tournaments t join tournament_members mem on mem.tournament_id = t.id and mem.user_id = p_user
  loop
    bits := array[]::text[];
    if coalesce(tr.format, 'league') = 'league' then
      word := case when tr.days_between = 7 and tr.play_days is null then 'Week' else 'Round' end;
      select max(round) into r_last from tournament_matches where tournament_id = tr.id;
      continue when r_last is null;
      select min(week_start) into last_start from tournament_matches where tournament_id = tr.id and round = r_last;
      select round into r_now from tournament_matches where tournament_id = tr.id group by round having min(week_start) = p_today limit 1;
      is_final := r_now is null and p_today = tournament_round_date(tr.start_date, tr.days_between, tr.play_days, r_last + 1);
      continue when r_now is null and not is_final;
      v_ref := tr.id || ':' || coalesce(r_now::text, 'final');
      continue when exists (select 1 from homestead_notification_log l where l.user_id = p_user and l.kind = 'tn-round' and l.ref = v_ref);
      -- Last week's results.
      if coalesce(r_now, r_last + 1) > 1 then
        select array_agg(tournament_person(x.home_id) || ' ' || x.home_score || '–' || x.away_score || ' ' || tournament_person(x.away_id) order by x.confirmed_at)
          into items
          from tournament_matches x where x.tournament_id = tr.id and x.round = coalesce(r_now, r_last + 1) - 1 and x.status = 'confirmed';
        select count(*) into n_wait from tournament_matches x
         where x.tournament_id = tr.id and x.round = coalesce(r_now, r_last + 1) - 1 and x.status <> 'confirmed'
           and x.home_id is not null and x.away_id is not null;
        bits := bits || (coalesce((case when is_final then 'Last ' || lower(word) || ': ' else 'Results: ' end) || tournament_list(items), 'No scores agreed last ' || lower(word))
          || case when n_wait > 0 then ' (' || n_wait || ' still to come in)' else '' end);
        -- The table.
        select array_agg(case when s.pos = 1 then (case when s.user_id = p_user then 'You' else tournament_person(s.user_id) end)
                                   || case when is_final then ' win' || case when s.user_id = p_user then '' else 's' end || ' with ' else ' on ' end
                                   || s.pts || case when s.pts = 1 then ' point' else ' points' end
                              else (case when s.user_id = p_user then 'you' else tournament_person(s.user_id) end) || ' ' || s.pts end order by s.pos)
          into items from tournament_standings(tr.id) s where s.pos <= 3;
        select s.pos, s.pts into me_pos, me_pts from tournament_standings(tr.id) s where s.user_id = p_user;
        if items is not null then
          bits := bits || ((case when is_final then 'Final table: ' else 'Top of the table: ' end) || items[1]
            || coalesce(', then ' || array_to_string(items[2:3], ', '), '')
            || case when me_pos > 3 then '. You''re ' || me_pos || case when me_pos % 100 between 11 and 13 then 'th' when me_pos % 10 = 1 then 'st' when me_pos % 10 = 2 then 'nd' when me_pos % 10 = 3 then 'rd' else 'th' end || ' with ' || me_pts else '' end);
        end if;
      end if;
      -- This week.
      if r_now is not null then
        if tr.i_play then
          select array_agg(tournament_person(case when x.home_id = p_user then x.away_id else x.home_id end)) into items
            from tournament_matches x where x.tournament_id = tr.id and x.round = r_now and p_user in (x.home_id, x.away_id)
             and x.home_id is not null and x.away_id is not null;
          bits := bits || case when items is null then 'This ' || lower(word) || ' you''re sitting out' else 'This ' || lower(word) || ' you play ' || array_to_string(items, ' and ') end;
        else
          bits := bits || ((select count(*) from tournament_matches x where x.tournament_id = tr.id and x.round = r_now and x.home_id is not null and x.away_id is not null) || ' games this ' || lower(word));
        end if;
      end if;
      title := tr.name || ' · ' || case when is_final then 'Final table' when r_now = 1 then 'It starts today' else word || ' ' || r_now end;
    else
      -- A sweepstake: weekly from its start date, once the draw's done and until there's a winner.
      continue when tr.drawn_at is null or p_today <= tr.start_date or (p_today - tr.start_date) % 7 <> 0;
      continue when exists (select 1 from tournament_teams x where x.tournament_id = tr.id and x.status = 'winner');
      v_ref := tr.id || ':' || p_today;
      continue when exists (select 1 from homestead_notification_log l where l.user_id = p_user and l.kind = 'tn-round' and l.ref = v_ref);
      select array_agg(x.name || coalesce(' (' || tournament_team_who(x.owner_id, x.guest_id, p_user) || ')', '') order by x.out_at)
        into items from tournament_teams x where x.tournament_id = tr.id and x.status = 'out' and x.out_at >= (p_today - 7)::timestamp;
      bits := bits || coalesce('Out this week: ' || tournament_list(items, 6), 'Nobody went out this week');
      select count(*) filter (where x.status = 'in'), count(*) into n_left, n_all from tournament_teams x where x.tournament_id = tr.id;
      bits := bits || (n_left || ' of ' || n_all || ' teams still in');
      select array_agg(x.name order by x.name) filter (where x.status = 'in'), array_agg(x.name) into mine, items
        from tournament_teams x where x.tournament_id = tr.id and x.owner_id = p_user;
      if items is not null then bits := bits || coalesce('Yours: ' || array_to_string(mine, ', '), 'Yours are all out'); end if;
      select array_agg(x.name || ' ' || x.next_game || ' ' || to_char(x.next_date, 'Dy') || coalesce(' (' || tournament_team_who(x.owner_id, x.guest_id, p_user) || ')', '') order by x.next_date, x.name) into items
        from tournament_teams x where x.tournament_id = tr.id and x.status = 'in' and x.next_game is not null
         and x.next_date between p_today and p_today + 6;
      if items is not null then bits := bits || ('Coming up: ' || tournament_list(items, 5)); end if;
      title := tr.name || ' · this week';
    end if;
    insert into homestead_notification_log (user_id, kind, ref) values (p_user, 'tn-round', v_ref) on conflict do nothing;
    out_list := out_list || jsonb_build_object('title', title, 'body', array_to_string(bits, '. ') || '.',
      'thread', 'tournaments', 'path', '/tournaments/index.html', 'time_sensitive', false);
  end loop;
  return out_list;
end;
$$;
revoke all on function tournament_notes(uuid, date, time, time, boolean, boolean) from public, anon, authenticated;

notify pgrst, 'reload schema';
