-- Homestead: a score the organiser puts in has to be agreed by both players.
-- Run once in Supabase's SQL editor (homestead-all.sql has this too). Safe
-- to run again.
--
-- Before: a score the organiser put in (for a game they're not playing in)
-- counted straight away. Now each player agrees it. A score one player puts
-- in still needs just the other player (or the organiser) to agree.

alter table tournament_matches add column if not exists home_ok boolean not null default false;
alter table tournament_matches add column if not exists away_ok boolean not null default false;
-- Scores already in: whoever put it in has agreed it; agreed ones by both.
update tournament_matches set home_ok = (status = 'confirmed' or submitted_by = home_id),
                              away_ok = (status = 'confirmed' or submitted_by = away_id)
 where status <> 'to_play' and not home_ok and not away_ok;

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
  -- Whoever puts it in has agreed it; the organiser (not playing) agrees for
  -- neither player, so both are asked.
  update tournament_matches set home_score = p_home, away_score = p_away, status = 'submitted',
         home_ok = (auth.uid() = m.home_id), away_ok = (auth.uid() = m.away_id),
         submitted_by = auth.uid(), submitted_at = now(),
         confirmed_by = null, confirmed_at = null, dispute_note = null
   where id = p_match;
  return 'submitted';
end;
$$;
revoke all on function tournament_submit(uuid, int, int) from public, anon;
grant execute on function tournament_submit(uuid, int, int) to authenticated;

-- A player agrees (p_ok) or says it's wrong (with a note). Agreed once both
-- players have. The organiser (not playing) can settle a score a player put
-- in, but not one they put in themselves.
create or replace function tournament_confirm(p_match uuid, p_ok boolean, p_note text default null)
returns text language plpgsql security definer set search_path = public as $$
declare m tournament_matches%rowtype; role text; me_home boolean; me_away boolean; h boolean; a boolean;
begin
  select * into m from tournament_matches where id = p_match for update;
  if m.id is null then raise exception 'That game has gone'; end if;
  role := tournament_role(m.tournament_id);
  if m.status not in ('submitted', 'disputed') then raise exception 'There''s no score waiting to be agreed'; end if;
  me_home := auth.uid() = m.home_id; me_away := auth.uid() = m.away_id;
  if coalesce(me_home or me_away, false) then
    if (me_home and m.home_ok) or (me_away and m.away_ok) then
      raise exception '%', case when m.submitted_by = auth.uid() then 'The other player has to agree it' else 'You''ve agreed it. Waiting for the other player' end;
    end if;
  elsif role is distinct from 'organiser' then
    raise exception 'Only the players (or the organiser) can agree it';
  elsif m.submitted_by = auth.uid() then
    raise exception 'Both players have to agree a score you put in';
  end if;
  if not p_ok then
    update tournament_matches set status = 'disputed', confirmed_by = null, confirmed_at = null,
           dispute_note = left(nullif(btrim(p_note), ''), 300)
     where id = p_match;
    return 'disputed';
  end if;
  h := m.home_ok or coalesce(me_home, false); a := m.away_ok or coalesce(me_away, false);
  if not coalesce(me_home or me_away, false) then h := true; a := true; end if;   -- the organiser settles it
  update tournament_matches set home_ok = h, away_ok = a,
         status = case when h and a then 'confirmed' else 'submitted' end,
         confirmed_by = case when h and a then auth.uid() end,
         confirmed_at = case when h and a then now() end,
         dispute_note = null
   where id = p_match;
  return case when h and a then 'confirmed' else 'submitted' end;
end;
$$;
revoke all on function tournament_confirm(uuid, boolean, text) from public, anon;
grant execute on function tournament_confirm(uuid, boolean, text) to authenticated;

create or replace function tournament_clear(p_match uuid)
returns void language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  select tournament_id into tid from tournament_matches where id = p_match;
  if tournament_role(tid) is distinct from 'organiser' then raise exception 'Only the organiser can clear a score'; end if;
  update tournament_matches set home_score = null, away_score = null, status = 'to_play', submitted_by = null,
         submitted_at = null, confirmed_by = null, confirmed_at = null, dispute_note = null, home_ok = false, away_ok = false
   where id = p_match;
end;
$$;
revoke all on function tournament_clear(uuid) from public, anon;
grant execute on function tournament_clear(uuid) to authenticated;

-- Scores waiting for you to agree (for Home).
create or replace function tournament_to_confirm()
returns int language sql stable security definer set search_path = public as $$
  select count(*)::int from tournament_matches m
   where m.status = 'submitted' and auth.uid() in (m.home_id, m.away_id)
     and not (case when m.home_id = auth.uid() then m.home_ok else m.away_ok end)
$$;
revoke all on function tournament_to_confirm() from public, anon;
grant execute on function tournament_to_confirm() to authenticated;

-- Notifications: ask each player who hasn't agreed yet.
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
      word := case when tr.days_between = 7 then 'Week' else 'Round' end;
      select max(round) into r_last from tournament_matches where tournament_id = tr.id;
      continue when r_last is null;
      select min(week_start) into last_start from tournament_matches where tournament_id = tr.id and round = r_last;
      select round into r_now from tournament_matches where tournament_id = tr.id group by round having min(week_start) = p_today limit 1;
      is_final := r_now is null and p_today = last_start + tr.days_between;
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
