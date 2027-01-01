-- Homestead: stats for each game, and more ways to score the table. Run
-- once in Supabase's SQL editor, after homestead-tournaments-agree.sql
-- (homestead-all.sql has this too). Safe to run again.
--
-- Stats (darts: 3-dart average, 180s, highest checkout; snooker: highest
-- break): whoever puts in the score can add both players'; the other player
-- sees them when agreeing. Only known stats, in sensible ranges, are kept.
--
-- Points: as well as a win and a draw, points for a loss (for turning up)
-- and for each leg (frame, set...) won.

alter table tournaments add column if not exists loss_points int not null default 0 check (loss_points between 0 and 10);
alter table tournaments add column if not exists unit_points int not null default 0 check (unit_points between 0 and 5);

alter table tournament_matches add column if not exists stats jsonb;

-- Keeps only known stats with numbers in range:
-- {"home": {"avg": 54.2, "t180": 1, "co": 96}, "away": {...}}
create or replace function tournament_clean_stats(p jsonb)
returns jsonb language plpgsql immutable set search_path = public as $$
declare
  out_j jsonb := '{}'::jsonb;
  one jsonb;
  side text;
  r record;
  v numeric;
begin
  if p is null or jsonb_typeof(p) <> 'object' then return null; end if;
  foreach side in array array['home', 'away'] loop
    one := '{}'::jsonb;
    if jsonb_typeof(p -> side) = 'object' then
      for r in select * from (values ('avg', 180::numeric), ('t180', 99), ('co', 170), ('brk', 147)) x(k, lim) loop
        begin
          v := (p -> side ->> r.k)::numeric;
        exception when others then v := null;
        end;
        if v is not null and v >= 0 and v <= r.lim then
          one := one || jsonb_build_object(r.k, case when r.k = 'avg' then round(v, 2) else trunc(v) end);
        end if;
      end loop;
    end if;
    if one <> '{}'::jsonb then out_j := out_j || jsonb_build_object(side, one); end if;
  end loop;
  return nullif(out_j, '{}'::jsonb);
end;
$$;

-- As in homestead-tournaments-agree.sql, plus the stats (optional).
drop function if exists tournament_submit(uuid, int, int);
create or replace function tournament_submit(p_match uuid, p_home int, p_away int, p_stats jsonb default null)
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
  update tournament_matches set home_score = p_home, away_score = p_away, status = 'submitted',
         home_ok = (auth.uid() = m.home_id), away_ok = (auth.uid() = m.away_id),
         stats = tournament_clean_stats(p_stats),
         submitted_by = auth.uid(), submitted_at = now(),
         confirmed_by = null, confirmed_at = null, dispute_note = null
   where id = p_match;
  return 'submitted';
end;
$$;
revoke all on function tournament_submit(uuid, int, int, jsonb) from public, anon;
grant execute on function tournament_submit(uuid, int, int, jsonb) to authenticated;

create or replace function tournament_clear(p_match uuid)
returns void language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  select tournament_id into tid from tournament_matches where id = p_match;
  if tournament_role(tid) is distinct from 'organiser' then raise exception 'Only the organiser can clear a score'; end if;
  update tournament_matches set home_score = null, away_score = null, status = 'to_play', submitted_by = null,
         submitted_at = null, confirmed_by = null, confirmed_at = null, dispute_note = null,
         home_ok = false, away_ok = false, stats = null
   where id = p_match;
end;
$$;
revoke all on function tournament_clear(uuid) from public, anon;
grant execute on function tournament_clear(uuid) to authenticated;

-- The table (used by the notifications), with the new points.
create or replace function tournament_standings(p_t uuid)
returns table (user_id uuid, pos int, pts int, won int, diff int)
language sql stable security definer set search_path = public as $$
  with t as (select * from tournaments where id = p_t),
  r as (
    select x.uid, x.f, x.a from tournament_matches m,
      lateral (values (m.home_id, m.home_score, m.away_score), (m.away_id, m.away_score, m.home_score)) x(uid, f, a)
     where m.tournament_id = p_t and m.status = 'confirmed'
  ),
  p as (
    select mem.user_id as uid,
           coalesce(sum(case when r.f > r.a then t.win_points when r.f = r.a then t.draw_points else t.loss_points end
                        + r.f * t.unit_points), 0)::int as pts,
           count(*) filter (where r.f > r.a)::int as won,
           coalesce(sum(r.f - r.a), 0)::int as diff, coalesce(sum(r.f), 0)::int as goals_for
      from tournament_members mem cross join t
      left join r on r.uid = mem.user_id
     where mem.tournament_id = p_t and mem.plays
     group by mem.user_id
  )
  select uid, (row_number() over (order by pts desc, diff desc, goals_for desc, won desc, tournament_person(uid)))::int, pts, won, diff
    from p order by 2
$$;
revoke all on function tournament_standings(uuid) from public, anon, authenticated;

notify pgrst, 'reload schema';
