-- Homestead: Tournaments notifications. Run once in Supabase's SQL editor,
-- after homestead-tournaments-payout.sql and homestead-notifications-parts.sql
-- (homestead-all.sql has this too). Safe to run again.
--
-- Each is on unless switched off in Home -> Account -> Notifications:
--  * Round-up (at the morning summary time):
--      a league, on the day each week (or round) starts: last week's
--      results, the table so far and your game this week; the day after the
--      last one, the final table.
--      a sweepstake, once a week from its start date: who went out, how
--      many are still in, your teams, and games coming up.
--  * Scores (straight away): someone puts in the score for your game, or
--    says the one you put in is wrong; a sweepstake's winner.
-- Sweepstake teams get an optional "next game" (e.g. "v Iran" on a date)
-- that the organiser or treasurer fills in.

alter table homestead_notification_settings add column if not exists tournament_roundup boolean not null default true;
alter table homestead_notification_settings add column if not exists tournament_scores boolean not null default true;

alter table tournament_teams add column if not exists next_game text;
alter table tournament_teams add column if not exists next_date date;
alter table tournament_teams drop constraint if exists tournament_teams_next_len;
alter table tournament_teams add constraint tournament_teams_next_len check (next_game is null or char_length(next_game) <= 80);

-- The organiser or treasurer sets a team's next game (or clears it).
create or replace function tournament_team_next(p_team uuid, p_text text, p_date date)
returns void language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  select tournament_id into tid from tournament_teams where id = p_team;
  if tid is null then raise exception 'That team isn''t there any more'; end if;
  if coalesce(tournament_role(tid), '') not in ('organiser', 'treasurer') then
    raise exception 'Only the organiser or treasurer can update this';
  end if;
  update tournament_teams set next_game = left(nullif(btrim(p_text), ''), 80), next_date = p_date where id = p_team;
end;
$$;
revoke all on function tournament_team_next(uuid, text, date) from public, anon;
grant execute on function tournament_team_next(uuid, text, date) to authenticated;

-- A league's table, in the same order as the app's.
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
           coalesce(sum(case when r.f > r.a then t.win_points when r.f = r.a then t.draw_points else 0 end), 0)::int as pts,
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

-- Whose a sweepstake team is: you, someone in it, or a guest.
create or replace function tournament_team_who(p_owner uuid, p_guest uuid, p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when p_owner = p_user then 'you'
              when p_owner is not null then tournament_person(p_owner)
              when p_guest is not null then (select g.name from tournament_guests g where g.id = p_guest) end
$$;
revoke all on function tournament_team_who(uuid, uuid, uuid) from public, anon, authenticated;

-- A few names, then "and N more".
create or replace function tournament_list(p_items text[], p_max int default 4)
returns text language sql immutable as $$
  select case when coalesce(array_length(p_items, 1), 0) <= p_max then array_to_string(p_items, ', ')
              else array_to_string(p_items[1:p_max], ', ') || ' and ' || (array_length(p_items, 1) - p_max) || ' more' end
$$;

-- What Tournaments has to say to someone now (used by homestead_take_notifications).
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
         and ((x.status = 'submitted' and x.submitted_by is distinct from p_user)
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

-- The notifications job, as in homestead-notifications-parts.sql, plus Tournaments.
create or replace function homestead_take_notifications(p_secret text, p_now timestamptz default now())
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  local_ts timestamp := p_now at time zone 'Europe/London';
  today date := local_ts::date;
  t time := local_ts::time;
  out_list jsonb := '[]'::jsonb;
  u record;
  s homestead_notification_settings%rowtype;
  tokens text[];
  pending jsonb;
  titles text[];
  refs text[];
  all_timed boolean;
  n_over int; summary_bits text[];
  g record;
  my_email text;
  todo_on boolean; gift_on boolean; keeper_on boolean;
  eggs_today int; flock uuid;
begin
  if p_secret is null or p_secret is distinct from (select value from homestead_config where key = 'notify_secret') then
    raise exception 'Not allowed';
  end if;

  for u in select distinct d.user_id from homestead_devices d where d.push_token is not null loop
    select * into s from homestead_notification_settings where user_id = u.user_id;
    if not found then
      s.todo_due := true; s.todo_overdue := true; s.todo_priority := true;
      s.gift := true; s.summary := true; s.summary_time := '07:30';
      s.evening := true; s.evening_time := '19:00';
      s.todo_deadline := true; s.todo_start := true; s.allday_time := '09:00';
      s.summary_today := true; s.evening_overdue := true; s.evening_gift := true; s.evening_eggs := true;
      s.tournament_roundup := true; s.tournament_scores := true;
    end if;
    -- Apps turned off in Home -> Account send nothing (homestead-apps.sql).
    todo_on := homestead_app_on(u.user_id, 'todo');
    gift_on := homestead_app_on(u.user_id, 'gift');
    keeper_on := homestead_app_on(u.user_id, 'keeper');
    select array_agg(distinct d.push_token) into tokens
      from homestead_devices d where d.user_id = u.user_id and d.push_token is not null;
    select lower(au.email) into my_email from auth.users au where au.id = u.user_id;
    pending := '[]'::jsonb;

    -- Morning summary (once a day, from the chosen time): due today, then
    -- whichever of the ticks under it are on.
    if s.summary and t >= s.summary_time and t < s.summary_time + interval '3 hours'
       and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'summary' and l.ref = today::text) then
      summary_bits := array[]::text[];
      if todo_on then
        select array_agg(x.title order by x.shown desc, x.title) into titles
          from homestead_todo_shown(u.user_id, today) x where x.days_left = 0;
        if titles is not null and coalesce(s.summary_today, true) then summary_bits := summary_bits || ('Due today: ' || homestead_list_titles(titles)); end if;
        if s.todo_overdue then
          select array_agg(x.title order by x.deadline desc, x.title) into titles
            from homestead_todo_shown(u.user_id, today) x where x.days_left < 0;
          if titles is not null then summary_bits := summary_bits || ('Overdue: ' || homestead_list_titles(titles)); end if;
        end if;
        -- Raised to priority 5 by a deadline since the last summary.
        if s.todo_priority then
          select array_agg(x.title order by x.deadline, x.title), array_agg(x.id::text || ':' || x.deadline)
            into titles, refs
            from homestead_todo_shown(u.user_id, today) x
           where x.shown = 5 and x.priority < 5 and x.days_left > 0
             and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'priority5' and l.ref = x.id::text || ':' || x.deadline);
          if titles is not null then
            insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'priority5', r from unnest(refs) r on conflict do nothing;
            summary_bits := summary_bits || ('Now ASAP: ' || homestead_list_titles(titles));
          end if;
        end if;
      end if;
      if gift_on and s.gift then
        for g in
          select l.name, l.occasion_date - today as days,
                 (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
            from gift_lists l
           where l.occasion_date between today and today + 14
             and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
           order by l.occasion_date limit 2
        loop
          summary_bits := summary_bits || (g.name || case when g.days = 0 then ' is today' when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end
            || case when g.left_people > 0 then ' (' || g.left_people || ' still to do)' else '' end);
        end loop;
      end if;
      insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'summary', today::text);
      if array_length(summary_bits, 1) > 0 then
        pending := pending || jsonb_build_object('title', 'Good morning', 'body', array_to_string(summary_bits, ' · '),
          'thread', 'summary', 'path', '/index.html', 'time_sensitive', false);
      end if;
    end if;

    -- Evening summary (once a day, from the chosen time): due tomorrow and
    -- still overdue (as ticked), an occasion in the next week, today's eggs.
    if s.evening and t >= s.evening_time and t < s.evening_time + interval '3 hours'
       and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'evening' and l.ref = today::text) then
      summary_bits := array[]::text[];
      if todo_on then
        if s.todo_due then
          select array_agg(x.title order by x.shown desc, x.title) into titles
            from homestead_todo_shown(u.user_id, today) x where x.days_left = 1;
          if titles is not null then summary_bits := summary_bits || ('Due tomorrow: ' || homestead_list_titles(titles)); end if;
        end if;
        if coalesce(s.evening_overdue, true) then
          select count(*) into n_over from homestead_todo_shown(u.user_id, today) x where x.days_left < 0;
          if n_over > 0 then summary_bits := summary_bits || (n_over || ' still overdue'); end if;
        end if;
      end if;
      if gift_on and coalesce(s.evening_gift, true) then
        g := null;
        select l.name, l.occasion_date - today as days,
               (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
          into g
          from gift_lists l
         where l.occasion_date between today + 1 and today + 7
           and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
         order by l.occasion_date limit 1;
        if g.name is not null then
          summary_bits := summary_bits || (g.name || case when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end
            || case when g.left_people > 0 then ' (' || g.left_people || ' still to do)' else '' end);
        end if;
      end if;
      -- Keeper: your own flock, or else one shared with you (as the widget).
      flock := null;
      if keeper_on and coalesce(s.evening_eggs, true) then
        if exists (select 1 from eggs where owner_id = u.user_id) then
          flock := u.user_id;
        else
          select c.owner_id into flock from collaborators c
           where c.accepted_user_id = u.user_id and c.status = 'accepted' order by c.created_at limit 1;
        end if;
      end if;
      if flock is not null then
        select coalesce(sum(total), 0) into eggs_today from eggs where owner_id = flock and date = today;
        summary_bits := summary_bits || case when eggs_today = 0 then 'No eggs logged today'
                                              when eggs_today = 1 then '1 egg today' else eggs_today || ' eggs today' end;
      end if;
      insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'evening', today::text);
      if array_length(summary_bits, 1) > 0 then
        pending := pending || jsonb_build_object('title', 'Good evening', 'body', array_to_string(summary_bits, ' · '),
          'thread', 'summary', 'path', '/index.html', 'time_sensitive', false);
      end if;
    end if;

    -- Time-dependent, on their own: a task's deadline arriving, at its time
    -- (or the all-day time). Up to 3 hours late, e.g. if the phone was added
    -- just after, but no backlog.
    if todo_on and coalesce(s.todo_deadline, true) then
      select array_agg(i.title order by i.deadline_time nulls first, i.title),
             array_agg(i.id::text || ':' || i.deadline || ':' || coalesce(i.deadline_time::text, '')),
             bool_and(i.deadline_time is not null)
        into titles, refs, all_timed
        from todo_items i
       where i.owner_id = u.user_id and not i.done and i.deadline = today
         and t >= coalesce(i.deadline_time, s.allday_time, '09:00')
         and t < coalesce(i.deadline_time, s.allday_time, '09:00') + interval '3 hours'
         and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'deadline'
                          and l.ref = i.id::text || ':' || i.deadline || ':' || coalesce(i.deadline_time::text, ''));
      if titles is not null then
        insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'deadline', r from unnest(refs) r on conflict do nothing;
        pending := pending || jsonb_build_object(
          'title', case when array_length(titles, 1) = 1 then (case when all_timed then 'Due now' else 'Due today' end)
                        else array_length(titles, 1) || ' tasks ' || case when all_timed then 'due now' else 'due today' end end,
          'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
      end if;
    end if;

    -- And a task starting ("Show in your calendar from"), unless that's the
    -- same moment as its deadline (the deadline one covers it).
    if todo_on and coalesce(s.todo_start, true) then
      select array_agg(i.title order by i.cal_from_time nulls first, i.title),
             array_agg(i.id::text || ':' || i.cal_from || ':' || coalesce(i.cal_from_time::text, '')),
             bool_and(i.cal_from_time is not null)
        into titles, refs, all_timed
        from todo_items i
       where i.owner_id = u.user_id and not i.done and i.cal_from = today
         and t >= coalesce(i.cal_from_time, s.allday_time, '09:00')
         and t < coalesce(i.cal_from_time, s.allday_time, '09:00') + interval '3 hours'
         and not (i.deadline = i.cal_from and coalesce(i.deadline_time, s.allday_time, '09:00') = coalesce(i.cal_from_time, s.allday_time, '09:00'))
         and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'start'
                          and l.ref = i.id::text || ':' || i.cal_from || ':' || coalesce(i.cal_from_time::text, ''));
      if titles is not null then
        insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'start', r from unnest(refs) r on conflict do nothing;
        pending := pending || jsonb_build_object(
          'title', case when array_length(titles, 1) = 1 then (case when all_timed then 'Starting now' else 'Starting today' end)
                        else array_length(titles, 1) || ' tasks ' || case when all_timed then 'starting now' else 'starting today' end end,
          'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
      end if;
    end if;

    -- Tournaments: round-ups and scores (homestead-tournaments-notifications.sql).
    if homestead_app_on(u.user_id, 'tournaments') then
      pending := pending || tournament_notes(u.user_id, today, t, coalesce(s.summary_time, '07:30'),
                                             coalesce(s.tournament_roundup, true), coalesce(s.tournament_scores, true));
    end if;

    -- One copy per phone.
    if jsonb_array_length(pending) > 0 then
      select out_list || coalesce(jsonb_agg(p || jsonb_build_object('token', tok)), '[]'::jsonb)
        into out_list
        from jsonb_array_elements(pending) p, unnest(tokens) tok;
    end if;
  end loop;

  -- Keep the log small.
  delete from homestead_notification_log where sent_at < now() - interval '60 days';
  return out_list;
end;
$$;

revoke all on function homestead_take_notifications(text, timestamptz) from public;
grant execute on function homestead_take_notifications(text, timestamptz) to anon, authenticated;

notify pgrst, 'reload schema';
