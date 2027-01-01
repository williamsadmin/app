-- Homestead: everything the apps need in Supabase, in one file.
--
-- Run it in the Supabase SQL editor (paste it all, then Run). It's safe to run
-- again at any time: it only adds what's missing and updates functions, and
-- never deletes your data.
--
-- It includes, in order:
--   To Do repeating tasks, deadline times and calendar ranges
--   homestead-setup.sql          the home screen widgets
--   homestead-calendar.sql       the calendar feed
--   homestead-notifications.sql  notifications
--   homestead-sharing.sql        Keeper's smallholding choice and sharing Fuel vehicles
--   homestead-apps.sql           which apps you use (Home → Account)
--   homestead-friends.sql        Friends (usernames, and picking friends to share with)
--   homestead-friends-block.sql  blocking people in Friends
--   homestead-admin.sql          the Admin tab in Home (admins and test accounts)
--   homestead-notifications-urgent.sql  the Time Sensitive switch, everything else on by default
--   ...then Wishlists, Tournaments and the rest, and last
--   homestead-security.sql       the January 2027 security fixes (Keeper sharing, profiles, Occasions)
--   homestead-share.sql          sharing through Home → Friends, and only with friends
--
-- Needs the apps' own tables first (each app's db-setup.sql), which you've
-- already run.

-- ======== To Do: repeating tasks ========
alter table todo_items add column if not exists repeat_unit text check (repeat_unit in ('day', 'week', 'month', 'year'));
alter table todo_items add column if not exists repeat_every smallint check (repeat_every between 1 and 365);
-- To Do: an optional time on the deadline, and when the calendar starts
-- showing a task (it shows from then until the deadline).
alter table todo_items add column if not exists deadline_time time;
alter table todo_items add column if not exists cal_from date;
alter table todo_items add column if not exists cal_from_time time;


-- ======== homestead-setup.sql ========
-- Homestead (the iPhone app): server side for the home screen widgets.
--
-- Run once in the Supabase SQL editor. Safe to run again.
--
-- Each phone the app is logged in on registers a long random "widget key".
-- The widgets send that key (not your password) to homestead_widget_data(),
-- which returns a small summary of your To Do, Gift, Fuel and Keeper data,
-- so they can refresh in the background without the app being open.

create table if not exists homestead_devices (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  widget_key text not null unique check (length(widget_key) >= 32),
  push_token text,             -- for notifications (a later update)
  created_at timestamptz not null default now()
);

alter table homestead_devices enable row level security;

drop policy if exists "homestead_devices own rows" on homestead_devices;
create policy "homestead_devices own rows" on homestead_devices for all
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- Everything a widget shows, for whoever owns the key (null if the key
-- isn't registered). Dates are UK dates, like the apps.
create or replace function homestead_widget_data(p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid;
  my_email text;
  today date := (now() at time zone 'Europe/London')::date;
  d5 int := 2; d4 int := 4; d3 int := 6; d2 int := 8; d1 int := 10;
  todo jsonb; gift jsonb; fuel jsonb; keeper jsonb;
  flock uuid;
  veh uuid;
begin
  if p_key is null or length(p_key) < 32 then return null; end if;
  select user_id into uid from homestead_devices where widget_key = p_key;
  if uid is null then return null; end if;
  select lower(email) into my_email from auth.users where id = uid;

  -- To Do: open tasks in the same order as the app. A task shows the higher
  -- of the priority it was given and the level its deadline has reached.
  select s.days_to_5, s.days_to_4, s.days_to_3, s.days_to_2, s.days_to_1
    into d5, d4, d3, d2, d1
    from todo_settings s where s.owner_id = uid;
  if not found then d5 := 2; d4 := 4; d3 := 6; d2 := 8; d1 := 10; end if;

  with t as (
    select i.title, i.priority, i.deadline, i.created_at, c.name as category, c.colour,
           (i.deadline - today) as days_left
      from todo_items i
      left join todo_categories c on c.id = i.category_id
     where i.owner_id = uid and not i.done
  ), s as (
    select *, greatest(priority, case
        when days_left is null then 0
        when d5 is not null and days_left <= d5 then 5
        when d4 is not null and days_left <= d4 then 4
        when d3 is not null and days_left <= d3 then 3
        when d2 is not null and days_left <= d2 then 2
        when d1 is not null and days_left <= d1 then 1
        else 0 end) as shown
      from t
  )
  select jsonb_build_object(
      'open', (select count(*) from s),
      'overdue', (select count(*) from s where days_left < 0),
      'tasks', coalesce((select jsonb_agg(x) from (
          select title, shown, days_left, category, colour
            from s
           order by shown desc, days_left asc nulls last, priority desc, created_at
           limit 8) x), '[]'::jsonb))
    into todo;

  -- Gift: the next occasion on a list you made or that's shared with you.
  select jsonb_build_object(
      'name', l.name,
      'date', l.occasion_date,
      'days', l.occasion_date - today,
      'people', (select count(*) from gift_people p where p.list_id = l.id),
      'done', (select count(*) from gift_people p where p.list_id = l.id and p.done),
      'budget', (select sum(p.budget) from gift_people p where p.list_id = l.id),
      'spent', coalesce((select sum(i.price) from gift_items i where i.list_id = l.id), 0))
    into gift
    from gift_lists l
   where (l.owner_id = uid or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
     and l.occasion_date >= today
   order by l.occasion_date, l.created_at
   limit 1;

  -- Fuel: the vehicle filled up most recently. Average MPG runs from its
  -- first full-tank fill-up to its latest one (litres put in after the first),
  -- and cost per mile is what was paid for that fuel.
  select f.vehicle_id into veh from fuel_fillups f
   where exists (select 1 from fuel_vehicles v where v.id = f.vehicle_id and v.owner_id = uid)
      or exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = f.vehicle_id and s.accepted_user_id = uid)
   order by f.date desc, f.odometer desc limit 1;
  if veh is not null then
    with fills as (select * from fuel_fillups where vehicle_id = veh),
    ends as (
      select min(odometer) filter (where full_tank) as first_full,
             max(odometer) filter (where full_tank) as last_full
        from fills
    ), span as (
      select e.first_full, e.last_full, (e.last_full - e.first_full) as miles,
             (select sum(litres) from fills where odometer > e.first_full and odometer <= e.last_full) as litres,
             (select sum(total_cost) from fills where odometer >= e.first_full and odometer < e.last_full) as cost
        from ends e
    ), last as (
      select date, total_cost, litres from fills order by date desc, odometer desc limit 1
    )
    select jsonb_build_object(
        'vehicle', (select name from fuel_vehicles where id = veh),
        'mpg', case when sp.miles > 0 and sp.litres > 0 then round((sp.miles / (sp.litres / 4.54609))::numeric, 1) end,
        'ppm', case when sp.miles > 0 and sp.cost > 0 then round((sp.cost * 100 / sp.miles)::numeric, 1) end,
        'last_date', la.date,
        'last_days', today - la.date,
        'last_cost', la.total_cost,
        'last_litres', la.litres,
        'month_spend', coalesce((select sum(total_cost) from fills where date >= date_trunc('month', today)::date), 0))
      into fuel
      from span sp, last la;
  end if;

  -- Keeper: your own flock, or else one shared with you.
  if exists (select 1 from eggs where owner_id = uid) then
    flock := uid;
  else
    select owner_id into flock from collaborators
     where accepted_user_id = uid and status = 'accepted' order by created_at limit 1;
  end if;
  if flock is not null then
    select jsonb_build_object(
        'today', coalesce((select sum(total) from eggs where owner_id = flock and date = today), 0),
        'week', coalesce((select sum(total) from eggs where owner_id = flock and date > today - 7 and date <= today), 0),
        'days', (select jsonb_agg(coalesce(e.n, 0) order by g.d)
                   from generate_series(today - 6, today, interval '1 day') as g(d)
                   left join (select date, sum(total) as n from eggs where owner_id = flock group by date) e
                     on e.date = g.d::date))
      into keeper;
  end if;

  -- Apps turned off in Home → Account aren't shown (homestead-apps.sql).
  return jsonb_build_object(
    'todo', case when homestead_app_on(uid, 'todo') then todo end,
    'gift', case when homestead_app_on(uid, 'gift') then gift end,
    'fuel', case when homestead_app_on(uid, 'fuel') then fuel end,
    'keeper', case when homestead_app_on(uid, 'keeper') then keeper end,
    'off', (select coalesce(jsonb_agg(a), '[]'::jsonb) from unnest(array['todo', 'gift', 'fuel', 'keeper']) a
             where not homestead_app_on(uid, a)),
    'updated', now());
end;
$$;

-- The widgets call this with only the public key and their widget key.
revoke all on function homestead_widget_data(text) from public;
grant execute on function homestead_widget_data(text) to anon, authenticated;

notify pgrst, 'reload schema';

-- ======== homestead-calendar.sql ========
-- Homestead calendar feed: your To Do deadlines, Gift occasions and Keeper
-- withdrawal end dates as a calendar you can subscribe to (Apple Calendar,
-- Google Calendar, Outlook...).
--
-- Run once in the Supabase SQL editor. Safe to run again. The feed itself is
-- served by the "calendar" Edge Function (supabase/functions/calendar).
--
-- Each person gets one private calendar key. Anyone with the link can see
-- those dates, so it can be replaced from Home if it's ever shared by mistake.

create table if not exists homestead_calendar_keys (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  calendar_key text not null unique check (length(calendar_key) >= 32),
  created_at timestamptz not null default now()
);

alter table homestead_calendar_keys enable row level security;

drop policy if exists "homestead_calendar_keys own row" on homestead_calendar_keys;
create policy "homestead_calendar_keys own row" on homestead_calendar_keys for select
  using (user_id = auth.uid());

-- Your calendar key, made the first time it's asked for. With p_reset, a new
-- one replaces it (the old link stops working).
create or replace function homestead_calendar_key(p_reset boolean default false)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  k text;
begin
  if auth.uid() is null then raise exception 'Not logged in'; end if;
  if not p_reset then
    select calendar_key into k from homestead_calendar_keys where user_id = auth.uid();
    if k is not null then return k; end if;
  end if;
  k := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  insert into homestead_calendar_keys (user_id, calendar_key) values (auth.uid(), k)
    on conflict (user_id) do update set calendar_key = excluded.calendar_key, created_at = now();
  return k;
end;
$$;

revoke all on function homestead_calendar_key(boolean) from public;
grant execute on function homestead_calendar_key(boolean) to authenticated;

-- Every dated thing for whoever owns the key, as a list of all-day events
-- (null if the key isn't known). Called by the calendar Edge Function.
create or replace function homestead_calendar_events(p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid;
  my_email text;
  today date := (now() at time zone 'Europe/London')::date;
  d5 int := 2; d4 int := 4; d3 int := 6; d2 int := 8; d1 int := 10;
  flock uuid;
  todo jsonb; gift jsonb; keeper jsonb;
begin
  if p_key is null or length(p_key) < 32 then return null; end if;
  select user_id into uid from homestead_calendar_keys where calendar_key = p_key;
  if uid is null then return null; end if;
  select lower(email) into my_email from auth.users where id = uid;

  -- To Do: open tasks with a deadline, on their due date. The priority shown
  -- is today's, as in the app (raised as the deadline gets close).
  select s.days_to_5, s.days_to_4, s.days_to_3, s.days_to_2, s.days_to_1
    into d5, d4, d3, d2, d1
    from todo_settings s where s.owner_id = uid;
  if not found then d5 := 2; d4 := 4; d3 := 6; d2 := 8; d1 := 10; end if;

  with t as (
    select i.id, i.title, i.notes, i.priority, i.deadline, i.deadline_time, i.cal_from, i.cal_from_time,
           c.name as category, (i.deadline - today) as days_left
      from todo_items i
      left join todo_categories c on c.id = i.category_id
     where i.owner_id = uid and not i.done and i.deadline is not null
  ), s as (
    select *, greatest(priority, case
        when d5 is not null and days_left <= d5 then 5
        when d4 is not null and days_left <= d4 then 4
        when d3 is not null and days_left <= d3 then 3
        when d2 is not null and days_left <= d2 then 2
        when d1 is not null and days_left <= d1 then 1
        else 0 end) as shown
      from t
  -- Shown on the deadline, or from "Show in your calendar from" (More
  -- settings) until the deadline. With a time it's a timed event (London
  -- time, sent as UTC); without a time on either end it's all-day.
  ), w as (
    select s.*,
           least(coalesce(cal_from, deadline), deadline) as first_day,
           (deadline_time is not null or (cal_from is not null and cal_from_time is not null)) as timed,
           (deadline + coalesce(deadline_time, time '24:00')) as end_ts,
           case when cal_from is not null then cal_from + coalesce(cal_from_time, time '00:00') end as start_ts
      from s
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'uid', 'todo-' || id,
      'date', first_day,
      'until', deadline,
      'start_at', case when timed then to_char((least(coalesce(start_ts, end_ts), end_ts) at time zone 'Europe/London') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') end,
      'end_at', case when timed then to_char((end_ts at time zone 'Europe/London') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') end,
      'title', title,
      'app', 'To Do',
      'details', concat_ws(E'\n',
          case when cal_from is not null or deadline_time is not null
               then 'Due ' || to_char(deadline, 'FMDy FMDD Mon') || coalesce(' at ' || to_char(deadline_time, 'HH24:MI'), '') end,
          'Priority ' || shown || ' (' || (array['Whenever','Low','Normal','Important','Very important','ASAP'])[shown + 1] || ')',
          case when category is not null then 'Category: ' || category end,
          case when days_left < 0 then 'Overdue' end,
          nullif(notes, ''))
    ) order by deadline, deadline_time), '[]'::jsonb)
    into todo
    from w;

  -- Gift: occasions on lists you made or that are shared with you.
  select coalesce(jsonb_agg(jsonb_build_object(
      'uid', 'gift-' || l.id,
      'date', l.occasion_date,
      'title', l.name,
      'app', 'Gift',
      'details', concat_ws(E'\n',
          case when p.people > 0 then (p.people - p.done) || ' of ' || p.people || ' people still to do' end,
          case when p.budget is not null then '£' || trim(to_char(p.budget - coalesce(sp.spent, 0), 'FM999999990.00')) || ' left of £' || trim(to_char(p.budget, 'FM999999990.00')) end)
    ) order by l.occasion_date), '[]'::jsonb)
    into gift
    from gift_lists l
    left join lateral (
      select count(*) as people, count(*) filter (where done) as done, sum(budget) as budget
        from gift_people where list_id = l.id) p on true
    left join lateral (select sum(price) as spent from gift_items where list_id = l.id) sp on true
   where l.occasion_date is not null
     and l.occasion_date >= today - 60
     and (l.owner_id = uid or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email));

  -- Keeper: the day each treatment's withdrawal period ends (your own flock,
  -- or else one shared with you).
  if exists (select 1 from treatments where owner_id = uid) or exists (select 1 from eggs where owner_id = uid) then
    flock := uid;
  else
    select owner_id into flock from collaborators
     where accepted_user_id = uid and status = 'accepted' order by created_at limit 1;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
      'uid', 'keeper-withdrawal-' || t.id,
      'date', t.date + t.withdrawal_days,
      'title', 'Withdrawal ends: ' || t.product,
      'app', 'Keeper',
      'details', concat_ws(E'\n',
          'Treated ' || to_char(t.date, 'FMDD Mon YYYY') || ', ' || t.withdrawal_days || ' day withdrawal',
          case when nullif(t.reason, '') is not null then 'Reason: ' || t.reason end,
          case when nullif(t.dose, '') is not null then 'Dose: ' || t.dose end)
    ) order by t.date + t.withdrawal_days), '[]'::jsonb)
    into keeper
    from treatments t
   where flock is not null and t.owner_id = flock
     and coalesce(t.withdrawal_days, 0) > 0
     and t.date + t.withdrawal_days >= today - 60;

  -- Apps turned off in Home → Account are left out (homestead-apps.sql).
  return (case when homestead_app_on(uid, 'todo') then todo else '[]'::jsonb end)
      || (case when homestead_app_on(uid, 'gift') then gift else '[]'::jsonb end)
      || (case when homestead_app_on(uid, 'keeper') then keeper else '[]'::jsonb end);
end;
$$;

-- The calendar function calls this with only the public key and the calendar key.
revoke all on function homestead_calendar_events(text) from public;
grant execute on function homestead_calendar_events(text) to anon, authenticated;

notify pgrst, 'reload schema';

-- ======== homestead-notifications.sql ========
-- Homestead notifications: works out what to send to whom, and runs the
-- "notify" Edge Function every 15 minutes to send it through Apple.
--
-- Run once in the Supabase SQL editor, after deploying the "notify" Edge
-- Function. Safe to run again.
--
-- What's sent (each type can be turned off in Home → Account):
--   To Do   due tomorrow (from 6pm the day before), overdue (from 9am the day
--           after), and when a deadline raises a task to priority 5
--   Gift    14, 7, 3 and 1 day before an occasion, if anyone's still to do
--   Summary one each morning (7:30 unless changed): due today, overdue, and
--           the next occasion
-- Quiet hours: nothing before 7am or after 9:30pm (UK time), apart from the
-- summary if it's set earlier.

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- Settings per person (a row is made the first time they're changed).
create table if not exists homestead_notification_settings (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  todo_due boolean not null default true,
  todo_overdue boolean not null default true,
  todo_priority boolean not null default true,
  gift boolean not null default true,
  summary boolean not null default true,
  summary_time time not null default '07:30',
  updated_at timestamptz not null default now()
);
alter table homestead_notification_settings enable row level security;
drop policy if exists "homestead_notification_settings own row" on homestead_notification_settings;
create policy "homestead_notification_settings own row" on homestead_notification_settings for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- What's been sent, so nothing goes twice. Private: no policies.
create table if not exists homestead_notification_log (
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null,
  ref text not null,
  sent_at timestamptz not null default now(),
  primary key (user_id, kind, ref)
);
alter table homestead_notification_log enable row level security;

-- Private settings for the scheduled job. No policies: only the functions
-- below can read it. The secret stops anyone else triggering sends.
create table if not exists homestead_config (
  key text primary key,
  value text not null
);
alter table homestead_config enable row level security;
insert into homestead_config (key, value)
values ('notify_secret', replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''))
on conflict (key) do nothing;

-- Open To Do tasks with the priority they show today (the one given, or
-- higher if the deadline has raised it), as in the app.
create or replace function homestead_todo_shown(p_user uuid, p_today date)
returns table (id uuid, title text, priority int, deadline date, days_left int, shown int)
language plpgsql stable security definer set search_path = public as $$
declare
  d5 int := 2; d4 int := 4; d3 int := 6; d2 int := 8; d1 int := 10;
begin
  select s.days_to_5, s.days_to_4, s.days_to_3, s.days_to_2, s.days_to_1
    into d5, d4, d3, d2, d1 from todo_settings s where s.owner_id = p_user;
  if not found then d5 := 2; d4 := 4; d3 := 6; d2 := 8; d1 := 10; end if;
  return query
    select i.id, i.title, i.priority::int, i.deadline, (i.deadline - p_today)::int,
           greatest(i.priority::int, case
             when i.deadline is null then 0
             when d5 is not null and i.deadline - p_today <= d5 then 5
             when d4 is not null and i.deadline - p_today <= d4 then 4
             when d3 is not null and i.deadline - p_today <= d3 then 3
             when d2 is not null and i.deadline - p_today <= d2 then 2
             when d1 is not null and i.deadline - p_today <= d1 then 1
             else 0 end)
      from todo_items i
     where i.owner_id = p_user and not i.done;
end;
$$;
revoke all on function homestead_todo_shown(uuid, date) from public, anon, authenticated;

-- A short list of titles: "A", "A and B", "A, B and 2 more".
create or replace function homestead_list_titles(p_titles text[])
returns text language sql immutable as $$
  select case
    when coalesce(array_length(p_titles, 1), 0) = 0 then ''
    when array_length(p_titles, 1) = 1 then p_titles[1]
    when array_length(p_titles, 1) = 2 then p_titles[1] || ' and ' || p_titles[2]
    when array_length(p_titles, 1) = 3 then p_titles[1] || ', ' || p_titles[2] || ' and ' || p_titles[3]
    else p_titles[1] || ', ' || p_titles[2] || ' and ' || (array_length(p_titles, 1) - 2) || ' more'
  end
$$;

-- Everything due to be sent now, one entry per phone, marked as sent.
-- Called by the notify Edge Function with the secret from homestead_config.
drop function if exists homestead_take_notifications(text);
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
  n_due int; n_over int; summary_bits text[];
  g record;
  my_email text;
  todo_on boolean; gift_on boolean;
begin
  if p_secret is null or p_secret is distinct from (select value from homestead_config where key = 'notify_secret') then
    raise exception 'Not allowed';
  end if;

  for u in select distinct d.user_id from homestead_devices d where d.push_token is not null loop
    select * into s from homestead_notification_settings where user_id = u.user_id;
    if not found then
      s.todo_due := true; s.todo_overdue := true; s.todo_priority := true;
      s.gift := true; s.summary := true; s.summary_time := '07:30';
    end if;
    -- Apps turned off in Home → Account send nothing (homestead-apps.sql).
    todo_on := homestead_app_on(u.user_id, 'todo');
    gift_on := homestead_app_on(u.user_id, 'gift');
    if not todo_on then s.todo_due := false; s.todo_overdue := false; s.todo_priority := false; end if;
    if not gift_on then s.gift := false; end if;
    select array_agg(distinct d.push_token) into tokens
      from homestead_devices d where d.user_id = u.user_id and d.push_token is not null;
    select lower(au.email) into my_email from auth.users au where au.id = u.user_id;
    pending := '[]'::jsonb;

    -- Morning summary (once a day, from the chosen time).
    if s.summary and t >= s.summary_time and t < s.summary_time + interval '3 hours'
       and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'summary' and l.ref = today::text) then
      select count(*) filter (where days_left = 0 and todo_on), count(*) filter (where days_left < 0 and todo_on)
        into n_due, n_over from homestead_todo_shown(u.user_id, today);
      summary_bits := array[]::text[];
      if n_due > 0 then summary_bits := summary_bits || (n_due || case when n_due = 1 then ' task due today' else ' tasks due today' end); end if;
      if n_over > 0 then summary_bits := summary_bits || (n_over || ' overdue'); end if;
      select l.name, l.occasion_date - today as days,
             (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
        into g
        from gift_lists l
       where gift_on and l.occasion_date between today and today + 14
         and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
       order by l.occasion_date limit 1;
      if g.name is not null then
        summary_bits := summary_bits || (g.name || case when g.days = 0 then ' is today' when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end
          || case when g.left_people > 0 then ' (' || g.left_people || ' still to do)' else '' end);
      end if;
      insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'summary', today::text);
      if array_length(summary_bits, 1) > 0 then
        pending := pending || jsonb_build_object('title', 'Good morning', 'body', array_to_string(summary_bits, ' · '),
          'thread', 'summary', 'path', '/index.html', 'time_sensitive', false);
      end if;
    end if;

    -- Quiet hours for everything else.
    if t >= '07:00' and t <= '21:30' then

      -- Due tomorrow, from 6pm.
      if s.todo_due and t >= '18:00' then
        select array_agg(x.title order by x.shown desc, x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.days_left = 1
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'due' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'due', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Due tomorrow' else array_length(titles, 1) || ' tasks due tomorrow' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', false);
        end if;
      end if;

      -- Overdue, from 9am the day after (only just-missed deadlines, so
      -- switching notifications on doesn't send a backlog).
      if s.todo_overdue and t >= '09:00' then
        select array_agg(x.title order by x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.days_left between -2 and -1
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'overdue' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'overdue', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Overdue' else array_length(titles, 1) || ' tasks overdue' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
        end if;
      end if;

      -- Raised to priority 5 by its deadline.
      if s.todo_priority and t >= '08:00' then
        select array_agg(x.title order by x.deadline, x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.shown = 5 and x.priority < 5 and x.days_left >= 0
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'priority5' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'priority5', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Now priority 5 (ASAP)' else array_length(titles, 1) || ' tasks now priority 5 (ASAP)' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
        end if;
      end if;

      -- Gift occasions coming up, from 9am.
      if s.gift and t >= '09:00' then
        for g in
          select l.id, l.name, l.occasion_date, l.occasion_date - today as days,
                 (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
            from gift_lists l
           where (l.occasion_date - today) in (14, 7, 3, 1)
             and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
        loop
          continue when g.left_people = 0;
          continue when exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'gift' and l.ref = g.id::text || ':' || g.occasion_date || ':' || g.days);
          insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'gift', g.id::text || ':' || g.occasion_date || ':' || g.days);
          pending := pending || jsonb_build_object(
            'title', g.name || case when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end,
            'body', g.left_people || case when g.left_people = 1 then ' person' else ' people' end || ' still to do',
            'thread', 'gift', 'path', '/gift/index.html', 'time_sensitive', false);
        end loop;
      end if;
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

-- A phone Apple says no longer exists (app deleted): stop sending to it.
create or replace function homestead_forget_push_token(p_secret text, p_token text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_secret is null or p_secret is distinct from (select value from homestead_config where key = 'notify_secret') then
    raise exception 'Not allowed';
  end if;
  update homestead_devices set push_token = null where push_token = p_token;
end;
$$;
revoke all on function homestead_forget_push_token(text, text) from public;
grant execute on function homestead_forget_push_token(text, text) to anon, authenticated;

-- Every 15 minutes: ask the notify Edge Function to send whatever's due.
select cron.unschedule('homestead-notify') where exists (select 1 from cron.job where jobname = 'homestead-notify');
select cron.schedule('homestead-notify', '*/15 * * * *', $cron$
  select net.http_post(
    url := 'https://hiaqlvjsbxhiqgxkyclt.supabase.co/functions/v1/notify',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-homestead-secret', (select value from public.homestead_config where key = 'notify_secret')),
    body := '{}'::jsonb,
    timeout_milliseconds := 30000);
$cron$);

notify pgrst, 'reload schema';

-- ======== homestead-sharing.sql ========
-- Sharing between people: which Keeper smallholding you use, and sharing Fuel
-- vehicles. Safe to run again.

-- ---------- KEEPER: the smallholding you use, saved on your account ----------
create table if not exists keeper_prefs (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  default_flock uuid,            -- the smallholding's owner: you, or someone who shared theirs
  updated_at timestamptz not null default now()
);
alter table keeper_prefs enable row level security;
drop policy if exists "keeper_prefs own row" on keeper_prefs;
create policy "keeper_prefs own row" on keeper_prefs for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------- FUEL: share a vehicle by email ----------
-- Whoever it's shared with sees its fill-ups and can log their own. Only the
-- person who added the vehicle can delete it or change who it's shared with.
create table if not exists fuel_vehicle_shares (
  id uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references fuel_vehicles(id) on delete cascade,
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  owner_email text,
  invited_email text not null check (invited_email = lower(invited_email)),
  accepted_user_id uuid references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (vehicle_id, invited_email)
);
alter table fuel_vehicle_shares enable row level security;

-- True if you added the vehicle or it's been shared with you.
create or replace function fuel_can_use(p_vehicle uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from fuel_vehicles v where v.id = p_vehicle and v.owner_id = auth.uid())
      or exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = p_vehicle and s.accepted_user_id = auth.uid());
$$;
revoke all on function fuel_can_use(uuid) from public;
grant execute on function fuel_can_use(uuid) to authenticated;

drop policy if exists "fuel_vehicles own rows" on fuel_vehicles;
drop policy if exists "fuel_vehicles read" on fuel_vehicles;
drop policy if exists "fuel_vehicles add" on fuel_vehicles;
drop policy if exists "fuel_vehicles edit" on fuel_vehicles;
drop policy if exists "fuel_vehicles delete" on fuel_vehicles;
create policy "fuel_vehicles read" on fuel_vehicles for select using (fuel_can_use(id));
create policy "fuel_vehicles add" on fuel_vehicles for insert with check (owner_id = auth.uid());
create policy "fuel_vehicles edit" on fuel_vehicles for update using (fuel_can_use(id)) with check (fuel_can_use(id));
create policy "fuel_vehicles delete" on fuel_vehicles for delete using (owner_id = auth.uid());

drop policy if exists "fuel_fillups own rows" on fuel_fillups;
drop policy if exists "fuel_fillups read" on fuel_fillups;
drop policy if exists "fuel_fillups add" on fuel_fillups;
drop policy if exists "fuel_fillups edit" on fuel_fillups;
drop policy if exists "fuel_fillups delete" on fuel_fillups;
create policy "fuel_fillups read" on fuel_fillups for select using (fuel_can_use(vehicle_id));
create policy "fuel_fillups add" on fuel_fillups for insert with check (owner_id = auth.uid() and fuel_can_use(vehicle_id));
create policy "fuel_fillups edit" on fuel_fillups for update using (fuel_can_use(vehicle_id)) with check (fuel_can_use(vehicle_id));
create policy "fuel_fillups delete" on fuel_fillups for delete using (fuel_can_use(vehicle_id));

-- Who added a vehicle or logged a fill-up never changes on an edit.
create or replace function fuel_keep_owner() returns trigger language plpgsql as $$
begin
  new.owner_id := old.owner_id;
  return new;
end;
$$;
drop trigger if exists fuel_vehicles_keep_owner on fuel_vehicles;
create trigger fuel_vehicles_keep_owner before update on fuel_vehicles for each row execute function fuel_keep_owner();
drop trigger if exists fuel_fillups_keep_owner on fuel_fillups;
create trigger fuel_fillups_keep_owner before update on fuel_fillups for each row execute function fuel_keep_owner();

drop policy if exists "fuel shares owner" on fuel_vehicle_shares;
drop policy if exists "fuel shares see mine" on fuel_vehicle_shares;
drop policy if exists "fuel shares leave" on fuel_vehicle_shares;
-- The owner sees and removes shares. Adding one (only with a friend) is in
-- homestead-share.sql, with sharing from Home → Friends.
drop policy if exists "fuel shares owner view" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner remove" on fuel_vehicle_shares;
create policy "fuel shares owner view" on fuel_vehicle_shares for select using (owner_id = auth.uid());
create policy "fuel shares owner remove" on fuel_vehicle_shares for delete using (owner_id = auth.uid());
create policy "fuel shares see mine" on fuel_vehicle_shares for select
  using (accepted_user_id = auth.uid() or invited_email = lower(auth.jwt() ->> 'email'));
create policy "fuel shares leave" on fuel_vehicle_shares for delete using (accepted_user_id = auth.uid());

-- Called when Fuel opens: vehicles shared with your email become yours to use.
create or replace function fuel_accept_shares()
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if auth.uid() is null then return 0; end if;
  update fuel_vehicle_shares set accepted_user_id = auth.uid()
   where accepted_user_id is null and invited_email = lower(auth.jwt() ->> 'email');
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function fuel_accept_shares() from public;
grant execute on function fuel_accept_shares() to authenticated;

notify pgrst, 'reload schema';

-- ======== homestead-apps.sql ========
-- Homestead: which apps you use, chosen in Home → Account.
--
-- Run once in the Supabase SQL editor. Safe to run again. Every app is in
-- use until it's turned off. An app that's turned off is hidden on Home, and
-- its data isn't used for the widgets, the calendar feed or notifications.
-- Nothing is deleted: turn it back on and everything is there as before.
--
-- This file also updates homestead_widget_data, homestead_calendar_events and
-- homestead_take_notifications (the same as in homestead-setup.sql,
-- homestead-calendar.sql and homestead-notifications.sql), so this is the
-- only file to run.

create table if not exists homestead_apps (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  keeper boolean not null default true,
  fuel boolean not null default true,
  todo boolean not null default true,
  gift boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table homestead_apps enable row level security;
drop policy if exists "homestead_apps own row" on homestead_apps;
create policy "homestead_apps own row" on homestead_apps for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Whether someone uses an app ('keeper', 'fuel', 'todo' or 'gift').
create or replace function homestead_app_on(p_user uuid, p_app text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case p_app when 'keeper' then a.keeper when 'fuel' then a.fuel
                      when 'todo' then a.todo when 'gift' then a.gift end
      from homestead_apps a where a.user_id = p_user), true)
$$;
revoke all on function homestead_app_on(uuid, text) from public, anon, authenticated;

-- The widgets (as in homestead-setup.sql).
create or replace function homestead_widget_data(p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid;
  my_email text;
  today date := (now() at time zone 'Europe/London')::date;
  d5 int := 2; d4 int := 4; d3 int := 6; d2 int := 8; d1 int := 10;
  todo jsonb; gift jsonb; fuel jsonb; keeper jsonb; week jsonb;
  flock uuid;
  veh uuid;
begin
  if p_key is null or length(p_key) < 32 then return null; end if;
  select user_id into uid from homestead_devices where widget_key = p_key;
  if uid is null then return null; end if;
  select lower(email) into my_email from auth.users where id = uid;

  -- To Do: open tasks in the same order as the app. A task shows the higher
  -- of the priority it was given and the level its deadline has reached.
  select s.days_to_5, s.days_to_4, s.days_to_3, s.days_to_2, s.days_to_1
    into d5, d4, d3, d2, d1
    from todo_settings s where s.owner_id = uid;
  if not found then d5 := 2; d4 := 4; d3 := 6; d2 := 8; d1 := 10; end if;

  with t as (
    select i.title, i.priority, i.deadline, i.created_at, c.name as category, c.colour,
           (i.deadline - today) as days_left
      from todo_items i
      left join todo_categories c on c.id = i.category_id
     where i.owner_id = uid and not i.done
  ), s as (
    select *, greatest(priority, case
        when days_left is null then 0
        when d5 is not null and days_left <= d5 then 5
        when d4 is not null and days_left <= d4 then 4
        when d3 is not null and days_left <= d3 then 3
        when d2 is not null and days_left <= d2 then 2
        when d1 is not null and days_left <= d1 then 1
        else 0 end) as shown
      from t
  )
  select jsonb_build_object(
      'open', (select count(*) from s),
      'overdue', (select count(*) from s where days_left < 0),
      'tasks', coalesce((select jsonb_agg(x) from (
          select title, shown, days_left, category, colour
            from s
           order by shown desc, days_left asc nulls last, priority desc, created_at
           limit 8) x), '[]'::jsonb))
    into todo;

  -- Gift: the next occasion on a list you made or that's shared with you.
  select jsonb_build_object(
      'name', l.name,
      'date', l.occasion_date,
      'days', l.occasion_date - today,
      'people', (select count(*) from gift_people p where p.list_id = l.id),
      'done', (select count(*) from gift_people p where p.list_id = l.id and p.done),
      'budget', (select sum(p.budget) from gift_people p where p.list_id = l.id),
      'spent', coalesce((select sum(i.price) from gift_items i where i.list_id = l.id), 0))
    into gift
    from gift_lists l
   where (l.owner_id = uid or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
     and l.occasion_date >= today
   order by l.occasion_date, l.created_at
   limit 1;

  -- Fuel: the vehicle filled up most recently. Average MPG runs from its
  -- first full-tank fill-up to its latest one (litres put in after the first),
  -- and cost per mile is what was paid for that fuel.
  select f.vehicle_id into veh from fuel_fillups f
   where exists (select 1 from fuel_vehicles v where v.id = f.vehicle_id and v.owner_id = uid)
      or exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = f.vehicle_id and s.accepted_user_id = uid)
   order by f.date desc, f.odometer desc limit 1;
  if veh is not null then
    with fills as (select * from fuel_fillups where vehicle_id = veh),
    ends as (
      select min(odometer) filter (where full_tank) as first_full,
             max(odometer) filter (where full_tank) as last_full
        from fills
    ), span as (
      select e.first_full, e.last_full, (e.last_full - e.first_full) as miles,
             (select sum(litres) from fills where odometer > e.first_full and odometer <= e.last_full) as litres,
             (select sum(total_cost) from fills where odometer >= e.first_full and odometer < e.last_full) as cost
        from ends e
    ), last as (
      select date, total_cost, litres from fills order by date desc, odometer desc limit 1
    )
    select jsonb_build_object(
        'vehicle', (select name from fuel_vehicles where id = veh),
        'mpg', case when sp.miles > 0 and sp.litres > 0 then round((sp.miles / (sp.litres / 4.54609))::numeric, 1) end,
        'ppm', case when sp.miles > 0 and sp.cost > 0 then round((sp.cost * 100 / sp.miles)::numeric, 1) end,
        'last_date', la.date,
        'last_days', today - la.date,
        'last_cost', la.total_cost,
        'last_litres', la.litres,
        'month_spend', coalesce((select sum(total_cost) from fills where date >= date_trunc('month', today)::date), 0))
      into fuel
      from span sp, last la;
  end if;

  -- Keeper: your own flock, or else one shared with you.
  if exists (select 1 from eggs where owner_id = uid) then
    flock := uid;
  else
    select owner_id into flock from collaborators
     where accepted_user_id = uid and status = 'accepted' order by created_at limit 1;
  end if;
  if flock is not null then
    select jsonb_build_object(
        'today', coalesce((select sum(total) from eggs where owner_id = flock and date = today), 0),
        'week', coalesce((select sum(total) from eggs where owner_id = flock and date > today - 7 and date <= today), 0),
        'days', (select jsonb_agg(coalesce(e.n, 0) order by g.d)
                   from generate_series(today - 6, today, interval '1 day') as g(d)
                   left join (select date, sum(total) as n from eggs where owner_id = flock group by date) e
                     on e.date = g.d::date))
      into keeper;
  end if;

  -- Next 7 days, as on Home: To Do deadlines, occasions and Keeper
  -- withdrawal end dates from today to 7 days ahead (apps that are on only).
  with ev as (
    select i.deadline as date, 'todo'::text as app, i.title,
           to_char(i.deadline_time, 'HH24:MI') as time,
           greatest(i.priority, case
             when d5 is not null and i.deadline - today <= d5 then 5
             when d4 is not null and i.deadline - today <= d4 then 4
             when d3 is not null and i.deadline - today <= d3 then 3
             when d2 is not null and i.deadline - today <= d2 then 2
             when d1 is not null and i.deadline - today <= d1 then 1
             else 0 end) as shown
      from todo_items i
     where i.owner_id = uid and not i.done
       and i.deadline between today and today + 7
       and homestead_app_on(uid, 'todo')
    union all
    select l.occasion_date, 'gift', l.name, null, null
      from gift_lists l
     where (l.owner_id = uid or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
       and l.occasion_date between today and today + 7
       and homestead_app_on(uid, 'gift')
    union all
    select t.date + t.withdrawal_days, 'keeper', 'Withdrawal ends: ' || t.product, null, null
      from treatments t
     where (t.owner_id = uid or t.owner_id = flock)
       and coalesce(t.withdrawal_days, 0) > 0
       and t.date + t.withdrawal_days between today and today + 7
       and homestead_app_on(uid, 'keeper')
  ), ordered as (
    select *, row_number() over (order by date,
             case app when 'gift' then 0 when 'keeper' then 5 else 10 - shown end, title) as n
      from ev
  )
  select jsonb_build_object(
      'count', (select count(*) from ordered),
      'items', coalesce((select jsonb_agg(jsonb_build_object(
          'date', date, 'days', date - today, 'app', app, 'title', title, 'time', time, 'shown', shown) order by n)
        from ordered where n <= 12), '[]'::jsonb))
    into week;

  -- Apps turned off in Home → Account aren't shown (homestead-apps.sql).
  return jsonb_build_object(
    'todo', case when homestead_app_on(uid, 'todo') then todo end,
    'gift', case when homestead_app_on(uid, 'gift') then gift end,
    'fuel', case when homestead_app_on(uid, 'fuel') then fuel end,
    'keeper', case when homestead_app_on(uid, 'keeper') then keeper end,
    'week', week,
    'off', (select coalesce(jsonb_agg(a), '[]'::jsonb) from unnest(array['todo', 'gift', 'fuel', 'keeper']) a
             where not homestead_app_on(uid, a)),
    'updated', now());
end;
$$;

-- The widgets call this with only the public key and their widget key.
revoke all on function homestead_widget_data(text) from public;
grant execute on function homestead_widget_data(text) to anon, authenticated;

-- The calendar feed (as in homestead-calendar.sql).
create or replace function homestead_calendar_events(p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid;
  my_email text;
  today date := (now() at time zone 'Europe/London')::date;
  d5 int := 2; d4 int := 4; d3 int := 6; d2 int := 8; d1 int := 10;
  flock uuid;
  todo jsonb; gift jsonb; keeper jsonb;
begin
  if p_key is null or length(p_key) < 32 then return null; end if;
  select user_id into uid from homestead_calendar_keys where calendar_key = p_key;
  if uid is null then return null; end if;
  select lower(email) into my_email from auth.users where id = uid;

  -- To Do: open tasks with a deadline, on their due date. The priority shown
  -- is today's, as in the app (raised as the deadline gets close).
  select s.days_to_5, s.days_to_4, s.days_to_3, s.days_to_2, s.days_to_1
    into d5, d4, d3, d2, d1
    from todo_settings s where s.owner_id = uid;
  if not found then d5 := 2; d4 := 4; d3 := 6; d2 := 8; d1 := 10; end if;

  with t as (
    select i.id, i.title, i.notes, i.priority, i.deadline, i.deadline_time, i.cal_from, i.cal_from_time,
           c.name as category, (i.deadline - today) as days_left
      from todo_items i
      left join todo_categories c on c.id = i.category_id
     where i.owner_id = uid and not i.done and i.deadline is not null
  ), s as (
    select *, greatest(priority, case
        when d5 is not null and days_left <= d5 then 5
        when d4 is not null and days_left <= d4 then 4
        when d3 is not null and days_left <= d3 then 3
        when d2 is not null and days_left <= d2 then 2
        when d1 is not null and days_left <= d1 then 1
        else 0 end) as shown
      from t
  -- Shown on the deadline, or from "Show in your calendar from" (More
  -- settings) until the deadline. With a time it's a timed event (London
  -- time, sent as UTC); without a time on either end it's all-day.
  ), w as (
    select s.*,
           least(coalesce(cal_from, deadline), deadline) as first_day,
           (deadline_time is not null or (cal_from is not null and cal_from_time is not null)) as timed,
           (deadline + coalesce(deadline_time, time '24:00')) as end_ts,
           case when cal_from is not null then cal_from + coalesce(cal_from_time, time '00:00') end as start_ts
      from s
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'uid', 'todo-' || id,
      'date', first_day,
      'until', deadline,
      'start_at', case when timed then to_char((least(coalesce(start_ts, end_ts), end_ts) at time zone 'Europe/London') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') end,
      'end_at', case when timed then to_char((end_ts at time zone 'Europe/London') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') end,
      'title', title,
      'app', 'To Do',
      'details', concat_ws(E'\n',
          case when cal_from is not null or deadline_time is not null
               then 'Due ' || to_char(deadline, 'FMDy FMDD Mon') || coalesce(' at ' || to_char(deadline_time, 'HH24:MI'), '') end,
          'Priority ' || shown || ' (' || (array['Whenever','Low','Normal','Important','Very important','ASAP'])[shown + 1] || ')',
          case when category is not null then 'Category: ' || category end,
          case when days_left < 0 then 'Overdue' end,
          nullif(notes, ''))
    ) order by deadline, deadline_time), '[]'::jsonb)
    into todo
    from w;

  -- Gift: occasions on lists you made or that are shared with you.
  select coalesce(jsonb_agg(jsonb_build_object(
      'uid', 'gift-' || l.id,
      'date', l.occasion_date,
      'title', l.name,
      'app', 'Gift',
      'details', concat_ws(E'\n',
          case when p.people > 0 then (p.people - p.done) || ' of ' || p.people || ' people still to do' end,
          case when p.budget is not null then '£' || trim(to_char(p.budget - coalesce(sp.spent, 0), 'FM999999990.00')) || ' left of £' || trim(to_char(p.budget, 'FM999999990.00')) end)
    ) order by l.occasion_date), '[]'::jsonb)
    into gift
    from gift_lists l
    left join lateral (
      select count(*) as people, count(*) filter (where done) as done, sum(budget) as budget
        from gift_people where list_id = l.id) p on true
    left join lateral (select sum(price) as spent from gift_items where list_id = l.id) sp on true
   where l.occasion_date is not null
     and l.occasion_date >= today - 60
     and (l.owner_id = uid or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email));

  -- Keeper: the day each treatment's withdrawal period ends (your own flock,
  -- or else one shared with you).
  if exists (select 1 from treatments where owner_id = uid) or exists (select 1 from eggs where owner_id = uid) then
    flock := uid;
  else
    select owner_id into flock from collaborators
     where accepted_user_id = uid and status = 'accepted' order by created_at limit 1;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
      'uid', 'keeper-withdrawal-' || t.id,
      'date', t.date + t.withdrawal_days,
      'title', 'Withdrawal ends: ' || t.product,
      'app', 'Keeper',
      'details', concat_ws(E'\n',
          'Treated ' || to_char(t.date, 'FMDD Mon YYYY') || ', ' || t.withdrawal_days || ' day withdrawal',
          case when nullif(t.reason, '') is not null then 'Reason: ' || t.reason end,
          case when nullif(t.dose, '') is not null then 'Dose: ' || t.dose end)
    ) order by t.date + t.withdrawal_days), '[]'::jsonb)
    into keeper
    from treatments t
   where flock is not null and t.owner_id = flock
     and coalesce(t.withdrawal_days, 0) > 0
     and t.date + t.withdrawal_days >= today - 60;

  -- Apps turned off in Home → Account are left out (homestead-apps.sql).
  return (case when homestead_app_on(uid, 'todo') then todo else '[]'::jsonb end)
      || (case when homestead_app_on(uid, 'gift') then gift else '[]'::jsonb end)
      || (case when homestead_app_on(uid, 'keeper') then keeper else '[]'::jsonb end);
end;
$$;

-- The calendar function calls this with only the public key and the calendar key.
revoke all on function homestead_calendar_events(text) from public;
grant execute on function homestead_calendar_events(text) to anon, authenticated;

-- Notifications (as in homestead-notifications.sql).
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
  n_due int; n_over int; summary_bits text[];
  g record;
  my_email text;
  todo_on boolean; gift_on boolean;
begin
  if p_secret is null or p_secret is distinct from (select value from homestead_config where key = 'notify_secret') then
    raise exception 'Not allowed';
  end if;

  for u in select distinct d.user_id from homestead_devices d where d.push_token is not null loop
    select * into s from homestead_notification_settings where user_id = u.user_id;
    if not found then
      s.todo_due := true; s.todo_overdue := true; s.todo_priority := true;
      s.gift := true; s.summary := true; s.summary_time := '07:30';
    end if;
    -- Apps turned off in Home → Account send nothing (homestead-apps.sql).
    todo_on := homestead_app_on(u.user_id, 'todo');
    gift_on := homestead_app_on(u.user_id, 'gift');
    if not todo_on then s.todo_due := false; s.todo_overdue := false; s.todo_priority := false; end if;
    if not gift_on then s.gift := false; end if;
    select array_agg(distinct d.push_token) into tokens
      from homestead_devices d where d.user_id = u.user_id and d.push_token is not null;
    select lower(au.email) into my_email from auth.users au where au.id = u.user_id;
    pending := '[]'::jsonb;

    -- Morning summary (once a day, from the chosen time).
    if s.summary and t >= s.summary_time and t < s.summary_time + interval '3 hours'
       and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'summary' and l.ref = today::text) then
      select count(*) filter (where days_left = 0 and todo_on), count(*) filter (where days_left < 0 and todo_on)
        into n_due, n_over from homestead_todo_shown(u.user_id, today);
      summary_bits := array[]::text[];
      if n_due > 0 then summary_bits := summary_bits || (n_due || case when n_due = 1 then ' task due today' else ' tasks due today' end); end if;
      if n_over > 0 then summary_bits := summary_bits || (n_over || ' overdue'); end if;
      select l.name, l.occasion_date - today as days,
             (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
        into g
        from gift_lists l
       where gift_on and l.occasion_date between today and today + 14
         and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
       order by l.occasion_date limit 1;
      if g.name is not null then
        summary_bits := summary_bits || (g.name || case when g.days = 0 then ' is today' when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end
          || case when g.left_people > 0 then ' (' || g.left_people || ' still to do)' else '' end);
      end if;
      insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'summary', today::text);
      if array_length(summary_bits, 1) > 0 then
        pending := pending || jsonb_build_object('title', 'Good morning', 'body', array_to_string(summary_bits, ' · '),
          'thread', 'summary', 'path', '/index.html', 'time_sensitive', false);
      end if;
    end if;

    -- Quiet hours for everything else.
    if t >= '07:00' and t <= '21:30' then

      -- Due tomorrow, from 6pm.
      if s.todo_due and t >= '18:00' then
        select array_agg(x.title order by x.shown desc, x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.days_left = 1
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'due' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'due', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Due tomorrow' else array_length(titles, 1) || ' tasks due tomorrow' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', false);
        end if;
      end if;

      -- Overdue, from 9am the day after (only just-missed deadlines, so
      -- switching notifications on doesn't send a backlog).
      if s.todo_overdue and t >= '09:00' then
        select array_agg(x.title order by x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.days_left between -2 and -1
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'overdue' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'overdue', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Overdue' else array_length(titles, 1) || ' tasks overdue' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
        end if;
      end if;

      -- Raised to priority 5 by its deadline.
      if s.todo_priority and t >= '08:00' then
        select array_agg(x.title order by x.deadline, x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.shown = 5 and x.priority < 5 and x.days_left >= 0
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'priority5' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'priority5', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Now priority 5 (ASAP)' else array_length(titles, 1) || ' tasks now priority 5 (ASAP)' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
        end if;
      end if;

      -- Gift occasions coming up, from 9am.
      if s.gift and t >= '09:00' then
        for g in
          select l.id, l.name, l.occasion_date, l.occasion_date - today as days,
                 (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
            from gift_lists l
           where (l.occasion_date - today) in (14, 7, 3, 1)
             and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
        loop
          continue when g.left_people = 0;
          continue when exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'gift' and l.ref = g.id::text || ':' || g.occasion_date || ':' || g.days);
          insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'gift', g.id::text || ':' || g.occasion_date || ':' || g.days);
          pending := pending || jsonb_build_object(
            'title', g.name || case when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end,
            'body', g.left_people || case when g.left_people = 1 then ' person' else ' people' end || ' still to do',
            'thread', 'gift', 'path', '/gift/index.html', 'time_sensitive', false);
        end loop;
      end if;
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

-- ======== homestead-friends.sql ========
-- Friends (Home → Friends). Run once in Supabase's SQL editor
-- (homestead-all.sql has this too).
--
-- Everyone can choose a username. You add a friend by typing their username
-- exactly (there's no searching or browsing), and they accept. Friends can
-- then be picked when sharing in the apps (an Occasions list, a vehicle in
-- Fuel, a smallholding in Keeper), which share by email: so a friend's email is only
-- visible to the people who've accepted them. Removing a friend stops
-- everything shared between you.

-- Usernames: 3–20 lower-case letters, numbers, dots and underscores.
create table if not exists homestead_profiles (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  username text unique check (username ~ '^[a-z0-9][a-z0-9._]{2,19}$'),
  display_name text check (char_length(display_name) <= 40),
  updated_at timestamptz not null default now()
);
alter table homestead_profiles enable row level security;
-- Only your own: other people's are only seen through the functions below.
drop policy if exists "homestead_profiles own row" on homestead_profiles;
create policy "homestead_profiles own row" on homestead_profiles for all
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- Friendships: asked by requester, accepted by addressee. One per pair.
create table if not exists homestead_friends (
  id uuid primary key default gen_random_uuid(),
  requester uuid not null references auth.users(id) on delete cascade,
  addressee uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  check (requester <> addressee)
);
create unique index if not exists homestead_friends_pair
  on homestead_friends (least(requester, addressee), greatest(requester, addressee));
alter table homestead_friends enable row level security;
-- Both people can see it, and either can decline or cancel a request.
-- Asking, accepting and removing a friend go through the functions below
-- (removing also stops everything shared between you).
drop policy if exists "homestead_friends read" on homestead_friends;
create policy "homestead_friends read" on homestead_friends for select
  using (auth.uid() in (requester, addressee));
drop policy if exists "homestead_friends end" on homestead_friends;
create policy "homestead_friends end" on homestead_friends for delete
  using (auth.uid() in (requester, addressee) and status = 'pending');

-- Ask someone to be your friend, by their exact username. If they've
-- already asked you, this accepts. Returns what happened.
create or replace function homestead_friend_request(p_username text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  f homestead_friends%rowtype;
begin
  if me is null then raise exception 'Log in first'; end if;
  if not exists (select 1 from homestead_profiles where user_id = me and username is not null) then
    raise exception 'Choose your own username first, so they know who''s asking';
  end if;
  select user_id into them from homestead_profiles
   where username = lower(trim(leading '@' from trim(p_username)));
  if them is null then raise exception 'No one has that username. Check the spelling with them'; end if;
  if them = me then raise exception 'That''s your own username'; end if;
  select * into f from homestead_friends
   where least(requester, addressee) = least(me, them) and greatest(requester, addressee) = greatest(me, them);
  if found then
    if f.status = 'accepted' then return 'already friends'; end if;
    if f.requester = me then return 'already asked'; end if;
    update homestead_friends set status = 'accepted', accepted_at = now() where id = f.id;
    return 'accepted';
  end if;
  insert into homestead_friends (requester, addressee) values (me, them);
  return 'asked';
end;
$$;
revoke all on function homestead_friend_request(text) from public, anon;
grant execute on function homestead_friend_request(text) to authenticated;

-- Accept a request someone sent you.
create or replace function homestead_friend_accept(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update homestead_friends set status = 'accepted', accepted_at = now()
   where id = p_id and addressee = auth.uid() and status = 'pending';
  if not found then raise exception 'That request has gone'; end if;
end;
$$;
revoke all on function homestead_friend_accept(uuid) from public, anon;
grant execute on function homestead_friend_accept(uuid) to authenticated;

-- Your friends and requests, with the other person's username and name.
-- Their email only once you're friends (it's what the apps share with).
create or replace function homestead_friends_list()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', f.id,
      'status', f.status,
      'direction', case when f.status = 'accepted' then null when f.requester = auth.uid() then 'out' else 'in' end,
      'username', p.username,
      'display_name', p.display_name,
      'email', case when f.status = 'accepted' then lower(u.email) end,
      'since', coalesce(f.accepted_at, f.created_at)
    ) order by f.status desc, lower(coalesce(p.display_name, p.username))), '[]'::jsonb)
    from homestead_friends f
    join auth.users u on u.id = case when f.requester = auth.uid() then f.addressee else f.requester end
    left join homestead_profiles p on p.user_id = u.id
   where auth.uid() in (f.requester, f.addressee)
$$;
revoke all on function homestead_friends_list() from public, anon;
grant execute on function homestead_friends_list() to authenticated;

-- What you and a friend share with each other, both ways: Occasions lists,
-- Fuel vehicles and Keeper smallholdings. Shown in the warning before removing them.
create or replace function homestead_friend_shared(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  my_email text;
  their_email text;
  out jsonb := '[]'::jsonb;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_id and me in (requester, addressee);
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into my_email from auth.users where id = me;
  select lower(email) into their_email from auth.users where id = them;
  -- Occasions lists
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Occasions', 'name', l.name, 'yours', l.owner_id = me) order by l.name), '[]')
    into out
    from gift_lists l
   where exists (select 1 from gift_list_members m where m.list_id = l.id
                  and ((l.owner_id = me and m.email = their_email) or (l.owner_id = them and m.email = my_email)));
  -- Fuel vehicles
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Fuel', 'name', v.name, 'yours', v.owner_id = me) order by v.name), '[]')
    into out
    from fuel_vehicles v
   where exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = v.id
                  and ((v.owner_id = me and (s.invited_email = their_email or s.accepted_user_id = them))
                    or (v.owner_id = them and (s.invited_email = my_email or s.accepted_user_id = me))));
  -- Keeper smallholdings
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Keeper', 'name', case when c.owner_id = me then 'Your smallholding' else 'Their smallholding' end, 'yours', c.owner_id = me)), '[]')
    into out
    from collaborators c
   where (c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them))
      or (c.owner_id = them and (lower(c.invited_email) = my_email or c.accepted_user_id = me));
  return out;
end;
$$;
revoke all on function homestead_friend_shared(uuid) from public, anon;
grant execute on function homestead_friend_shared(uuid) to authenticated;

-- Remove a friend, and stop everything shared between you, both ways:
-- they're taken off your Occasions lists, vehicles and smallholding, and you off
-- theirs. Nothing else is deleted: lists, vehicles, fill-ups and smallholding
-- records stay with whoever made them.
create or replace function homestead_friend_remove(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  my_email text;
  their_email text;
  stopped jsonb;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_id and me in (requester, addressee);
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  stopped := homestead_friend_shared(p_id);
  select lower(email) into my_email from auth.users where id = me;
  select lower(email) into their_email from auth.users where id = them;
  delete from gift_list_members m using gift_lists l
   where m.list_id = l.id
     and ((l.owner_id = me and m.email = their_email) or (l.owner_id = them and m.email = my_email));
  delete from fuel_vehicle_shares s using fuel_vehicles v
   where s.vehicle_id = v.id
     and ((v.owner_id = me and (s.invited_email = their_email or s.accepted_user_id = them))
       or (v.owner_id = them and (s.invited_email = my_email or s.accepted_user_id = me)));
  delete from collaborators c
   where (c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them))
      or (c.owner_id = them and (lower(c.invited_email) = my_email or c.accepted_user_id = me));
  -- Whoever was using the other's smallholding in Keeper goes back to their own.
  update keeper_prefs set default_flock = user_id, updated_at = now()
   where (user_id = them and default_flock = me) or (user_id = me and default_flock = them);
  -- Wishlists each has sent the other stop showing in their Wishlists.
  delete from wishlist_followers wf using wishlists w
   where wf.list_id = w.id
     and ((w.owner_id = me and wf.user_id = them)
       or (w.owner_id = them and wf.user_id = me));
  delete from homestead_friends where id = p_id;
  return stopped;
end;
$$;
revoke all on function homestead_friend_remove(uuid) from public, anon;
grant execute on function homestead_friend_remove(uuid) to authenticated;

-- So the apps see the new tables straight away.
notify pgrst, 'reload schema';

-- ======== homestead-friends-block.sql ========
-- Blocking (Home → Friends). Run once in Supabase's SQL editor, after
-- homestead-friends.sql (homestead-all.sql has this too).
--
-- Block someone from a friend request, or when removing a friend. They
-- can't send you requests any more, and aren't told: to them it looks as if
-- your username doesn't exist. Blocking a friend also stops everything
-- shared between you, the same as removing them. Unblock in Friends.

create table if not exists homestead_blocks (
  blocker uuid not null default auth.uid() references auth.users(id) on delete cascade,
  blocked uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
alter table homestead_blocks enable row level security;
-- Only your own blocks, and only you can unblock. Blocking goes through
-- homestead_friend_block below.
drop policy if exists "homestead_blocks read" on homestead_blocks;
create policy "homestead_blocks read" on homestead_blocks for select
  using (blocker = auth.uid());
drop policy if exists "homestead_blocks unblock" on homestead_blocks;
create policy "homestead_blocks unblock" on homestead_blocks for delete
  using (blocker = auth.uid());

-- Block the other person in a request or friendship (p_id is its id), and
-- end it. For a friend, everything shared between you stops too; returns
-- what stopped, like homestead_friend_remove.
create or replace function homestead_friend_block(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  f homestead_friends%rowtype;
  them uuid;
  stopped jsonb := '[]'::jsonb;
begin
  select * into f from homestead_friends where id = p_id and me in (requester, addressee);
  if not found then raise exception 'They''re not in your friends or requests any more'; end if;
  them := case when f.requester = me then f.addressee else f.requester end;
  if f.status = 'accepted' then
    stopped := homestead_friend_remove(p_id);
  else
    delete from homestead_friends where id = p_id;
  end if;
  insert into homestead_blocks (blocker, blocked) values (me, them) on conflict do nothing;
  return stopped;
end;
$$;
revoke all on function homestead_friend_block(uuid) from public, anon;
grant execute on function homestead_friend_block(uuid) to authenticated;

-- People you've blocked, with their username and name, for unblocking.
create or replace function homestead_blocked_list()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'user_id', b.blocked,
      'username', p.username,
      'display_name', p.display_name,
      'since', b.created_at
    ) order by b.created_at desc), '[]'::jsonb)
    from homestead_blocks b
    left join homestead_profiles p on p.user_id = b.blocked
   where b.blocker = auth.uid()
$$;
revoke all on function homestead_blocked_list() from public, anon;
grant execute on function homestead_blocked_list() to authenticated;

-- Friend requests now respect blocks: someone you've blocked is told no one
-- has your username; asking someone you've blocked says to unblock first.
create or replace function homestead_friend_request(p_username text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  f homestead_friends%rowtype;
begin
  if me is null then raise exception 'Log in first'; end if;
  if not exists (select 1 from homestead_profiles where user_id = me and username is not null) then
    raise exception 'Choose your own username first, so they know who''s asking';
  end if;
  select user_id into them from homestead_profiles
   where username = lower(trim(leading '@' from trim(p_username)));
  if them is null or exists (select 1 from homestead_blocks where blocker = them and blocked = me) then
    raise exception 'No one has that username. Check the spelling with them';
  end if;
  if them = me then raise exception 'That''s your own username'; end if;
  if exists (select 1 from homestead_blocks where blocker = me and blocked = them) then
    raise exception 'You''ve blocked them. Unblock them at the bottom of Friends first';
  end if;
  select * into f from homestead_friends
   where least(requester, addressee) = least(me, them) and greatest(requester, addressee) = greatest(me, them);
  if found then
    if f.status = 'accepted' then return 'already friends'; end if;
    if f.requester = me then return 'already asked'; end if;
    update homestead_friends set status = 'accepted', accepted_at = now() where id = f.id;
    return 'accepted';
  end if;
  insert into homestead_friends (requester, addressee) values (me, them);
  return 'asked';
end;
$$;
revoke all on function homestead_friend_request(text) from public, anon;
grant execute on function homestead_friend_request(text) to authenticated;

notify pgrst, 'reload schema';

-- ======== homestead-admin.sql ========
-- Admin tab in Home: every account, help with reported problems, roles.
--
-- Two roles, both given from the Admin tab by an admin:
--   admin  sees every account, can fix things for people, change roles and
--          delete accounts.
--   test   for Apple's and Google's reviewers: sees the Admin tab and the
--          list of accounts, but other people's email addresses and names
--          are hidden, and nothing can be changed or deleted.
--
-- Run once in Supabase's SQL editor, then make yourself the first admin:
--   insert into homestead_roles (user_id, role)
--   select id, 'admin' from auth.users where email = 'the email you log in with';

create table if not exists public.homestead_roles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('admin', 'test')),
  set_by uuid references auth.users(id) on delete set null,
  set_at timestamptz not null default now()
);
alter table public.homestead_roles enable row level security;
-- You can see your own role. Nothing can be written directly: only through
-- homestead_admin_set_role below.
drop policy if exists "See your own role" on public.homestead_roles;
create policy "See your own role" on public.homestead_roles
  for select to authenticated using (user_id = auth.uid());

-- Your role: 'admin', 'test' or null.
create or replace function public.homestead_my_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select role from homestead_roles where user_id = auth.uid();
$$;

-- For the functions below: stop unless you're an admin.
create or replace function public.homestead_admin_check()
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from homestead_roles where user_id = auth.uid() and role = 'admin') then
    if exists (select 1 from homestead_roles where user_id = auth.uid() and role = 'test') then
      raise exception 'This is a test account, so it can only look. An admin can make changes';
    end if;
    raise exception 'Only admins can do that';
  end if;
end;
$$;

-- "s•••@g•••.com", for test accounts.
create or replace function public.homestead_mask_email(e text)
returns text
language sql
immutable
as $$
  select case when e is null or position('@' in e) = 0 then '•••'
    else left(e, 1) || '•••@' || left(split_part(e, '@', 2), 1) || '•••'
      || coalesce(substring(split_part(e, '@', 2) from '(\.[^.]+)$'), '') end;
$$;

-- Every account, newest first. Admins and test accounts; test accounts get
-- other people's email addresses, usernames and names hidden.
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
        'apps', case when a.user_id is null then null else jsonb_build_object('keeper', a.keeper, 'fuel', a.fuel, 'todo', a.todo, 'gift', a.gift) end,
        'animals', (select count(*) from chickens c where c.owner_id = u.id and not coalesce(c.is_deceased, false)),
        'vehicles', (select count(*) from fuel_vehicles v where v.owner_id = u.id),
        'tasks', (select count(*) from todo_items t where t.owner_id = u.id and not coalesce(t.done, false)),
        'lists', (select count(*) from gift_lists g where g.owner_id = u.id),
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

-- Make someone an admin or a test account, or neither (p_role null).
create or replace function public.homestead_admin_set_role(p_user uuid, p_role text)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  perform homestead_admin_check();
  if p_role is not null and p_role not in ('admin', 'test') then raise exception 'Unknown role'; end if;
  if p_user = auth.uid() and p_role is distinct from 'admin' then
    raise exception 'You can''t take away your own admin. Ask another admin to';
  end if;
  if not exists (select 1 from auth.users where id = p_user) then raise exception 'That account has gone'; end if;
  if p_role is null then
    delete from homestead_roles where user_id = p_user;
  else
    insert into homestead_roles (user_id, role, set_by) values (p_user, p_role, auth.uid())
    on conflict (user_id) do update set role = excluded.role, set_by = excluded.set_by, set_at = now();
  end if;
end;
$$;

-- Fix someone's username and name (as in Friends).
create or replace function public.homestead_admin_save_profile(p_user uuid, p_username text, p_display_name text)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  name text := nullif(lower(trim(both from regexp_replace(coalesce(p_username, ''), '^@', ''))), '');
begin
  perform homestead_admin_check();
  if name is not null and name !~ '^[a-z0-9][a-z0-9._]{2,19}$' then
    raise exception 'Usernames are 3 to 20 letters, numbers, dots or underscores, starting with a letter or number';
  end if;
  if exists (select 1 from homestead_profiles where username = name and user_id <> p_user) then
    raise exception 'Someone else already has that username';
  end if;
  insert into homestead_profiles (user_id, username, display_name, updated_at)
  values (p_user, name, nullif(trim(p_display_name), ''), now())
  on conflict (user_id) do update set username = excluded.username, display_name = excluded.display_name, updated_at = now();
end;
$$;

-- Turn someone's apps on or off (as in their Account tab).
create or replace function public.homestead_admin_save_apps(p_user uuid, p_keeper boolean, p_fuel boolean, p_todo boolean, p_gift boolean)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  perform homestead_admin_check();
  insert into homestead_apps (user_id, keeper, fuel, todo, gift, updated_at)
  values (p_user, p_keeper, p_fuel, p_todo, p_gift, now())
  on conflict (user_id) do update set keeper = excluded.keeper, fuel = excluded.fuel, todo = excluded.todo, gift = excluded.gift, updated_at = now();
end;
$$;

-- For someone whose confirmation email never arrived.
create or replace function public.homestead_admin_confirm_email(p_user uuid)
returns void
language plpgsql
volatile
security definer
set search_path = public, auth
as $$
begin
  perform homestead_admin_check();
  update auth.users set email_confirmed_at = now() where id = p_user and email_confirmed_at is null;
end;
$$;

-- Delete someone's account and everything in it, as if they'd done it
-- themselves. p_confirm must be their email address: the Admin tab makes
-- you type it. Not yourself (use Delete my account) and not another admin
-- (take their admin away first).
create or replace function public.homestead_admin_delete_user(p_user uuid, p_confirm text)
returns void
language plpgsql
volatile
security definer
set search_path = public, auth
as $$
declare
  their_email text;
begin
  perform homestead_admin_check();
  if p_user = auth.uid() then raise exception 'To delete your own account, use Delete my account in Account'; end if;
  if exists (select 1 from homestead_roles where user_id = p_user and role = 'admin') then
    raise exception 'They''re an admin. Take their admin away first';
  end if;
  select lower(email) into their_email from auth.users where id = p_user;
  if their_email is null then raise exception 'That account has already gone'; end if;
  if lower(trim(coalesce(p_confirm, ''))) <> their_email then
    raise exception 'That isn''t their email address, so nothing was deleted';
  end if;
  -- Shared with them by email rather than by login.
  if to_regclass('public.gift_list_members') is not null then
    execute 'delete from public.gift_list_members where lower(email) = $1' using their_email;
  end if;
  if to_regclass('public.collaborators') is not null then
    execute 'delete from public.collaborators where lower(invited_email) = $1' using their_email;
  end if;
  if to_regclass('public.fuel_vehicle_shares') is not null then
    execute 'delete from public.fuel_vehicle_shares where lower(invited_email) = $1' using their_email;
  end if;
  delete from auth.users where id = p_user;
end;
$$;

-- Reset account: back to just after the email was confirmed (see
-- homestead-admin-reset.sql).
create or replace function public.homestead_admin_reset_user(p_user uuid, p_confirm text)
returns void
language plpgsql
volatile
security definer
set search_path = public, auth
as $$
declare
  their_email text;
  r record;
  keep text[] := array['profiles', 'homestead_roles', 'homestead_devices', 'homestead_notification_log'];
  pass int;
  left_over int;
begin
  perform homestead_admin_check();
  select lower(email) into their_email from auth.users where id = p_user;
  if their_email is null then raise exception 'That account has gone'; end if;
  if lower(trim(coalesce(p_confirm, ''))) <> their_email then
    raise exception 'That isn''t their email address, so nothing was reset';
  end if;
  -- Shared with them by email rather than by login.
  if to_regclass('public.gift_list_members') is not null then
    execute 'delete from public.gift_list_members where lower(email) = $1' using their_email;
  end if;
  if to_regclass('public.collaborators') is not null then
    execute 'delete from public.collaborators where lower(invited_email) = $1' using their_email;
  end if;
  if to_regclass('public.fuel_vehicle_shares') is not null then
    execute 'delete from public.fuel_vehicle_shares where lower(invited_email) = $1' using their_email;
  end if;
  -- Every row of theirs in a table that belongs to an account (the same rows
  -- deleting the account would remove), apart from the ones kept above.
  -- Someone else blocking them is that person's choice, so it stays.
  -- A few passes, in case one table's rows are needed by another's.
  for pass in 1..4 loop
    left_over := 0;
    for r in
      select c.conrelid::regclass::text as tbl, a.attname as col
      from pg_constraint c
      join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
      where c.contype = 'f' and c.confrelid = 'auth.users'::regclass
        and c.connamespace = 'public'::regnamespace and array_length(c.conkey, 1) = 1
        and not (c.conrelid::regclass::text = any (keep))
        and not (c.conrelid::regclass::text = 'homestead_blocks' and a.attname = 'blocked')
    loop
      begin
        execute format('delete from %s where %I = $1', r.tbl, r.col) using p_user;
      exception when foreign_key_violation then
        left_over := left_over + 1;
      end;
    end loop;
    exit when left_over = 0;
  end loop;
  if left_over > 0 then raise exception 'Some of their data couldn''t be removed, so try again'; end if;
end;
$$;

revoke all on function public.homestead_my_role() from public, anon;
revoke all on function public.homestead_admin_check() from public, anon;
revoke all on function public.homestead_admin_users() from public, anon;
revoke all on function public.homestead_admin_set_role(uuid, text) from public, anon;
revoke all on function public.homestead_admin_save_profile(uuid, text, text) from public, anon;
revoke all on function public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean) from public, anon;
revoke all on function public.homestead_admin_confirm_email(uuid) from public, anon;
revoke all on function public.homestead_admin_delete_user(uuid, text) from public, anon;
grant execute on function public.homestead_my_role() to authenticated;
grant execute on function public.homestead_admin_users() to authenticated;
grant execute on function public.homestead_admin_set_role(uuid, text) to authenticated;
grant execute on function public.homestead_admin_save_profile(uuid, text, text) to authenticated;
grant execute on function public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean) to authenticated;
grant execute on function public.homestead_admin_confirm_email(uuid) to authenticated;
grant execute on function public.homestead_admin_delete_user(uuid, text) to authenticated;
revoke all on function public.homestead_admin_reset_user(uuid, text) from public, anon;
grant execute on function public.homestead_admin_reset_user(uuid, text) to authenticated;

notify pgrst, 'reload schema';

-- ======== homestead-wishlists-evening.sql ========
-- Homestead: Wishlists in "Your apps", and an evening summary notification.
--
-- Run once in the Supabase SQL editor, after homestead-apps.sql,
-- homestead-notifications.sql and homestead-admin.sql. Safe to run again.
--
-- Wishlists: on for everyone until turned off, like the other apps.
-- Evening summary: off until turned on in Home -> Account -> Notifications,
-- at 7pm unless changed. Tasks due tomorrow, anything still overdue, an
-- occasion in the next week, and today's eggs.

alter table homestead_apps add column if not exists wishlist boolean not null default true;

alter table homestead_notification_settings add column if not exists evening boolean not null default false;
alter table homestead_notification_settings add column if not exists evening_time time not null default '19:00';

-- Whether someone uses an app ('keeper', 'fuel', 'todo', 'gift' or 'wishlist').
create or replace function homestead_app_on(p_user uuid, p_app text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case p_app when 'keeper' then a.keeper when 'fuel' then a.fuel
                      when 'todo' then a.todo when 'gift' then a.gift
                      when 'wishlist' then a.wishlist end
      from homestead_apps a where a.user_id = p_user), true)
$$;
revoke all on function homestead_app_on(uuid, text) from public, anon, authenticated;

-- What to send (as in homestead-apps.sql, plus the evening summary).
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
  n_due int; n_over int; summary_bits text[];
  g record;
  my_email text;
  todo_on boolean; gift_on boolean; keeper_on boolean;
  n_tom int; eggs_today int; flock uuid;
begin
  if p_secret is null or p_secret is distinct from (select value from homestead_config where key = 'notify_secret') then
    raise exception 'Not allowed';
  end if;

  for u in select distinct d.user_id from homestead_devices d where d.push_token is not null loop
    select * into s from homestead_notification_settings where user_id = u.user_id;
    if not found then
      s.todo_due := true; s.todo_overdue := true; s.todo_priority := true;
      s.gift := true; s.summary := true; s.summary_time := '07:30';
      s.evening := false; s.evening_time := '19:00';
    end if;
    -- Apps turned off in Home → Account send nothing (homestead-apps.sql).
    todo_on := homestead_app_on(u.user_id, 'todo');
    gift_on := homestead_app_on(u.user_id, 'gift');
    keeper_on := homestead_app_on(u.user_id, 'keeper');
    if not todo_on then s.todo_due := false; s.todo_overdue := false; s.todo_priority := false; end if;
    if not gift_on then s.gift := false; end if;
    select array_agg(distinct d.push_token) into tokens
      from homestead_devices d where d.user_id = u.user_id and d.push_token is not null;
    select lower(au.email) into my_email from auth.users au where au.id = u.user_id;
    pending := '[]'::jsonb;

    -- Morning summary (once a day, from the chosen time).
    if s.summary and t >= s.summary_time and t < s.summary_time + interval '3 hours'
       and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'summary' and l.ref = today::text) then
      select count(*) filter (where days_left = 0 and todo_on), count(*) filter (where days_left < 0 and todo_on)
        into n_due, n_over from homestead_todo_shown(u.user_id, today);
      summary_bits := array[]::text[];
      if n_due > 0 then summary_bits := summary_bits || (n_due || case when n_due = 1 then ' task due today' else ' tasks due today' end); end if;
      if n_over > 0 then summary_bits := summary_bits || (n_over || ' overdue'); end if;
      select l.name, l.occasion_date - today as days,
             (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
        into g
        from gift_lists l
       where gift_on and l.occasion_date between today and today + 14
         and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
       order by l.occasion_date limit 1;
      if g.name is not null then
        summary_bits := summary_bits || (g.name || case when g.days = 0 then ' is today' when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end
          || case when g.left_people > 0 then ' (' || g.left_people || ' still to do)' else '' end);
      end if;
      insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'summary', today::text);
      if array_length(summary_bits, 1) > 0 then
        pending := pending || jsonb_build_object('title', 'Good morning', 'body', array_to_string(summary_bits, ' · '),
          'thread', 'summary', 'path', '/index.html', 'time_sensitive', false);
      end if;
    end if;

    -- Evening summary (once a day, from the chosen time; off until turned
    -- on): what's due tomorrow, anything still overdue, an occasion in the
    -- next week, and today's eggs.
    if s.evening and t >= s.evening_time and t < s.evening_time + interval '3 hours'
       and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'evening' and l.ref = today::text) then
      select count(*) filter (where days_left = 1 and todo_on), count(*) filter (where days_left < 0 and todo_on)
        into n_tom, n_over from homestead_todo_shown(u.user_id, today);
      summary_bits := array[]::text[];
      if n_tom > 0 then summary_bits := summary_bits || (n_tom || case when n_tom = 1 then ' task due tomorrow' else ' tasks due tomorrow' end); end if;
      if n_over > 0 then summary_bits := summary_bits || (n_over || ' still overdue'); end if;
      g := null;
      select l.name, l.occasion_date - today as days,
             (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
        into g
        from gift_lists l
       where gift_on and l.occasion_date between today + 1 and today + 7
         and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
       order by l.occasion_date limit 1;
      if g.name is not null then
        summary_bits := summary_bits || (g.name || case when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end
          || case when g.left_people > 0 then ' (' || g.left_people || ' still to do)' else '' end);
      end if;
      -- Keeper: your own flock, or else one shared with you (as the widget).
      flock := null;
      if keeper_on then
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

    -- Quiet hours for everything else.
    if t >= '07:00' and t <= '21:30' then

      -- Due tomorrow, from 6pm.
      if s.todo_due and t >= '18:00' then
        select array_agg(x.title order by x.shown desc, x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.days_left = 1
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'due' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'due', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Due tomorrow' else array_length(titles, 1) || ' tasks due tomorrow' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', false);
        end if;
      end if;

      -- Overdue, from 9am the day after (only just-missed deadlines, so
      -- switching notifications on doesn't send a backlog).
      if s.todo_overdue and t >= '09:00' then
        select array_agg(x.title order by x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.days_left between -2 and -1
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'overdue' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'overdue', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Overdue' else array_length(titles, 1) || ' tasks overdue' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
        end if;
      end if;

      -- Raised to priority 5 by its deadline.
      if s.todo_priority and t >= '08:00' then
        select array_agg(x.title order by x.deadline, x.title), array_agg(x.id::text || ':' || x.deadline)
          into titles, refs
          from homestead_todo_shown(u.user_id, today) x
         where x.shown = 5 and x.priority < 5 and x.days_left >= 0
           and not exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'priority5' and l.ref = x.id::text || ':' || x.deadline);
        if titles is not null then
          insert into homestead_notification_log (user_id, kind, ref) select u.user_id, 'priority5', r from unnest(refs) r on conflict do nothing;
          pending := pending || jsonb_build_object(
            'title', case when array_length(titles, 1) = 1 then 'Now priority 5 (ASAP)' else array_length(titles, 1) || ' tasks now priority 5 (ASAP)' end,
            'body', homestead_list_titles(titles), 'thread', 'todo', 'path', '/todo/index.html', 'time_sensitive', true);
        end if;
      end if;

      -- Gift occasions coming up, from 9am.
      if s.gift and t >= '09:00' then
        for g in
          select l.id, l.name, l.occasion_date, l.occasion_date - today as days,
                 (select count(*) from gift_people p where p.list_id = l.id and not p.done) as left_people
            from gift_lists l
           where (l.occasion_date - today) in (14, 7, 3, 1)
             and (l.owner_id = u.user_id or exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = my_email))
        loop
          continue when g.left_people = 0;
          continue when exists (select 1 from homestead_notification_log l where l.user_id = u.user_id and l.kind = 'gift' and l.ref = g.id::text || ':' || g.occasion_date || ':' || g.days);
          insert into homestead_notification_log (user_id, kind, ref) values (u.user_id, 'gift', g.id::text || ':' || g.occasion_date || ':' || g.days);
          pending := pending || jsonb_build_object(
            'title', g.name || case when g.days = 1 then ' is tomorrow' else ' in ' || g.days || ' days' end,
            'body', g.left_people || case when g.left_people = 1 then ' person' else ' people' end || ' still to do',
            'thread', 'gift', 'path', '/gift/index.html', 'time_sensitive', false);
        end loop;
      end if;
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

-- Admin: the apps now include Wishlists (as in homestead-admin.sql).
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
        'apps', case when a.user_id is null then null else jsonb_build_object('keeper', a.keeper, 'fuel', a.fuel, 'todo', a.todo, 'gift', a.gift, 'wishlist', a.wishlist) end,
        'animals', (select count(*) from chickens c where c.owner_id = u.id and not coalesce(c.is_deceased, false)),
        'vehicles', (select count(*) from fuel_vehicles v where v.owner_id = u.id),
        'tasks', (select count(*) from todo_items t where t.owner_id = u.id and not coalesce(t.done, false)),
        'lists', (select count(*) from gift_lists g where g.owner_id = u.id),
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

drop function if exists public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean);
create or replace function public.homestead_admin_save_apps(p_user uuid, p_keeper boolean, p_fuel boolean, p_todo boolean, p_gift boolean, p_wishlist boolean default true)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  perform homestead_admin_check();
  insert into homestead_apps (user_id, keeper, fuel, todo, gift, wishlist, updated_at)
  values (p_user, p_keeper, p_fuel, p_todo, p_gift, coalesce(p_wishlist, true), now())
  on conflict (user_id) do update set keeper = excluded.keeper, fuel = excluded.fuel, todo = excluded.todo,
    gift = excluded.gift, wishlist = excluded.wishlist, updated_at = now();
end;
$$;
revoke all on function public.homestead_admin_users() from public, anon;
revoke all on function public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean, boolean) from public, anon;
grant execute on function public.homestead_admin_users() to authenticated;
grant execute on function public.homestead_admin_save_apps(uuid, boolean, boolean, boolean, boolean, boolean) to authenticated;

notify pgrst, 'reload schema';

-- ======== homestead-wishlists.sql ========
-- Wishlists: make a list of things you'd like, send it to anyone with a
-- link (or to Homestead friends), and let them reserve what they're buying
-- so nothing gets bought twice.
--
-- Run once in the Supabase SQL editor, after homestead-friends.sql and
-- homestead-wishlists-evening.sql. Safe to run again.
--
-- Who sees what:
--   The owner     their lists and items (the tables below). Who reserved
--                 what only when they turn "Keep it a surprise" off: on as
--                 standard, so there are no spoilers.
--   Anyone with   the list and its items, which are reserved, and the
--   the link      first name of whoever reserved them (through
--                 wishlist_view, never the tables). They can reserve as a
--                 guest by giving a name, or logged in to Homestead.
--   Reservations  only through the functions here: no one reads the table.

create table if not exists wishlists (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null check (length(btrim(title)) between 1 and 120),
  occasion_date date,
  note text check (length(note) <= 1000),
  share_code text not null unique default left(replace(gen_random_uuid()::text, '-', ''), 22),
  surprise boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists wishlists_owner on wishlists (owner_id);
alter table wishlists enable row level security;
drop policy if exists "wishlists owner" on wishlists;
create policy "wishlists owner" on wishlists for all
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

create table if not exists wishlist_items (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references wishlists(id) on delete cascade,
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null check (length(btrim(title)) between 1 and 200),
  url text check (length(url) <= 2000),
  price numeric(10, 2) check (price >= 0),
  image_url text check (length(image_url) <= 2000),
  note text check (length(note) <= 500),
  most_wanted boolean not null default false,
  sort int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists wishlist_items_list on wishlist_items (list_id);
alter table wishlist_items enable row level security;
drop policy if exists "wishlist_items owner" on wishlist_items;
create policy "wishlist_items owner" on wishlist_items for all
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid() and exists (select 1 from wishlists l where l.id = list_id and l.owner_id = auth.uid()));

-- One reservation per item. A guest keeps a random key on their phone so
-- they can undo it; someone logged in is recorded by their account.
create table if not exists wishlist_reservations (
  item_id uuid primary key references wishlist_items(id) on delete cascade,
  list_id uuid not null references wishlists(id) on delete cascade,
  user_id uuid references auth.users(id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 60),
  guest_key text check (length(guest_key) between 20 and 100),
  created_at timestamptz not null default now(),
  check (user_id is not null or guest_key is not null)
);
create index if not exists wishlist_reservations_list on wishlist_reservations (list_id);
alter table wishlist_reservations enable row level security;
-- No policies: only the functions below read or change it.

-- Lists that have been sent to you, or that you've opened while logged in.
create table if not exists wishlist_followers (
  list_id uuid not null references wishlists(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  added_at timestamptz not null default now(),
  primary key (list_id, user_id)
);
alter table wishlist_followers enable row level security;
drop policy if exists "wishlist_followers read own" on wishlist_followers;
create policy "wishlist_followers read own" on wishlist_followers for select using (user_id = auth.uid());
drop policy if exists "wishlist_followers remove own" on wishlist_followers;
create policy "wishlist_followers remove own" on wishlist_followers for delete using (user_id = auth.uid());

-- The name shown for a Homestead account: their display name or username.
create or replace function wishlist_person(p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(btrim(p.display_name), ''), nullif(btrim(p.username), ''), 'A Homestead user')
    from (select 1) x left join homestead_profiles p on p.user_id = p_user
$$;
revoke all on function wishlist_person(uuid) from public, anon, authenticated;

-- Shown to others: just the first name, so a guest's full name isn't passed around.
create or replace function wishlist_first_name(p_name text)
returns text language sql immutable as $$
  select split_part(btrim(coalesce(p_name, '')), ' ', 1)
$$;

-- A list as anyone with its link sees it. Logged in, it's also saved to
-- "Sent to you". p_guest_key marks a guest's own reservations as theirs.
create or replace function wishlist_view(p_code text, p_guest_key text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  l wishlists%rowtype;
  me uuid := auth.uid();
  owner boolean;
begin
  select * into l from wishlists where share_code = p_code;
  if not found then return null; end if;
  owner := me is not null and me = l.owner_id;
  if me is not null and not owner then
    insert into wishlist_followers (list_id, user_id) values (l.id, me) on conflict do nothing;
  end if;
  return jsonb_build_object(
    'id', l.id,
    'title', l.title,
    'occasion_date', l.occasion_date,
    'note', l.note,
    'owner_name', wishlist_person(l.owner_id),
    'is_owner', owner,
    'surprise', l.surprise,
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', i.id, 'title', i.title, 'url', i.url, 'price', i.price, 'image_url', i.image_url,
          'note', i.note, 'most_wanted', i.most_wanted,
          -- The owner, with "Keep it a surprise" on, sees nothing reserved.
          'reserved', r.item_id is not null and not (owner and l.surprise),
          'mine', coalesce(r.item_id is not null and not owner
                  and ((me is not null and r.user_id = me) or (p_guest_key is not null and r.guest_key = p_guest_key)), false),
          'by', case when r.item_id is null or (owner and l.surprise) then null else wishlist_first_name(r.name) end
        ) order by i.most_wanted desc, i.sort, i.created_at)
        from wishlist_items i
        left join wishlist_reservations r on r.item_id = i.id
       where i.list_id = l.id), '[]'::jsonb)
  );
end;
$$;

-- Reserve something. Logged in, it's recorded against your account and
-- name; as a guest, give a name and keep the key to undo it.
create or replace function wishlist_reserve(p_code text, p_item uuid, p_name text default null, p_guest_key text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  l wishlists%rowtype;
  me uuid := auth.uid();
  who text;
begin
  select * into l from wishlists where share_code = p_code;
  if not found then raise exception 'This wishlist no longer exists'; end if;
  if not exists (select 1 from wishlist_items i where i.id = p_item and i.list_id = l.id) then
    raise exception 'That item is no longer on the list';
  end if;
  if me is not null and me = l.owner_id then raise exception 'You can''t reserve things on your own list'; end if;
  if me is null then
    who := btrim(coalesce(p_name, ''));
    if who = '' then raise exception 'Enter your name'; end if;
    if length(who) > 60 then raise exception 'That name is too long'; end if;
    if p_guest_key is null or length(p_guest_key) < 20 then raise exception 'Not allowed'; end if;
  else
    who := coalesce(nullif(btrim(p_name), ''), wishlist_person(me));
  end if;
  insert into wishlist_reservations (item_id, list_id, user_id, name, guest_key)
  values (p_item, l.id, me, left(who, 60), case when me is null then p_guest_key end)
  on conflict (item_id) do nothing;
  if not found then raise exception 'Someone has just reserved that'; end if;
  if me is not null then
    insert into wishlist_followers (list_id, user_id) values (l.id, me) on conflict do nothing;
  end if;
  return jsonb_build_object('ok', true);
end;
$$;

-- Undo your own reservation (by your account, or a guest's key).
create or replace function wishlist_unreserve(p_code text, p_item uuid, p_guest_key text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
begin
  delete from wishlist_reservations r
   using wishlists l
   where r.item_id = p_item and r.list_id = l.id and l.share_code = p_code
     and ((me is not null and r.user_id = me) or (p_guest_key is not null and r.guest_key = p_guest_key));
  if not found then raise exception 'Only whoever reserved it can undo that'; end if;
  return jsonb_build_object('ok', true);
end;
$$;

-- For the owner, with "Keep it a surprise" off: who reserved what, and when.
create or replace function wishlist_owner_reservations(p_list uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  l wishlists%rowtype;
begin
  select * into l from wishlists where id = p_list and owner_id = auth.uid();
  if not found then raise exception 'Not allowed'; end if;
  if l.surprise then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('item_id', r.item_id, 'name', r.name,
             'guest', r.user_id is null, 'at', r.created_at) order by r.created_at)
      from wishlist_reservations r where r.list_id = l.id), '[]'::jsonb);
end;
$$;

-- How many things are reserved on each of your lists (a count only, so
-- it's no spoiler which).
create or replace function wishlist_reserved_counts()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_object_agg(l.id, (select count(*) from wishlist_reservations r where r.list_id = l.id)), '{}'::jsonb)
    from wishlists l where l.owner_id = auth.uid()
$$;

-- A new link for a list: the old one stops working.
create or replace function wishlist_new_link(p_list uuid)
returns text
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  code text := left(replace(gen_random_uuid()::text, '-', ''), 22);
begin
  update wishlists set share_code = code, updated_at = now() where id = p_list and owner_id = auth.uid();
  if not found then raise exception 'Not allowed'; end if;
  return code;
end;
$$;

-- Send one of your lists to a Homestead friend: it appears in their
-- Wishlists under "Sent to you". p_friend is the friendship's id, as in
-- homestead_friends_list().
create or replace function wishlist_send(p_list uuid, p_friend uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
begin
  if not exists (select 1 from wishlists where id = p_list and owner_id = me) then raise exception 'Not allowed'; end if;
  select case when f.requester = me then f.addressee else f.requester end into them
    from homestead_friends f
   where f.id = p_friend and f.status = 'accepted' and me in (f.requester, f.addressee);
  if them is null then raise exception 'You can only send it to a friend'; end if;
  insert into wishlist_followers (list_id, user_id) values (p_list, them) on conflict do nothing;
  return jsonb_build_object('ok', true, 'name', wishlist_person(them));
end;
$$;

-- Who you've sent a list to (Homestead friends and anyone who opened it
-- while logged in).
create or replace function wishlist_sent_to(p_list uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object('user_id', f.user_id, 'name', wishlist_person(f.user_id)) order by f.added_at), '[]'::jsonb)
    from wishlist_followers f
    join wishlists l on l.id = f.list_id and l.owner_id = auth.uid()
   where f.list_id = p_list
$$;

-- Lists sent to you, newest occasion first.
create or replace function wishlist_sent_to_me()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', l.id, 'title', l.title, 'occasion_date', l.occasion_date, 'share_code', l.share_code,
      'owner_name', wishlist_person(l.owner_id),
      'items', (select count(*) from wishlist_items i where i.list_id = l.id),
      'mine', (select count(*) from wishlist_reservations r where r.list_id = l.id and r.user_id = auth.uid())
    ) order by l.occasion_date nulls last, l.title), '[]'::jsonb)
    from wishlist_followers f
    join wishlists l on l.id = f.list_id
   where f.user_id = auth.uid()
$$;

revoke all on function wishlist_view(text, text) from public;
revoke all on function wishlist_reserve(text, uuid, text, text) from public;
revoke all on function wishlist_unreserve(text, uuid, text) from public;
revoke all on function wishlist_owner_reservations(uuid) from public, anon;
revoke all on function wishlist_reserved_counts() from public, anon;
revoke all on function wishlist_new_link(uuid) from public, anon;
revoke all on function wishlist_send(uuid, uuid) from public, anon;
revoke all on function wishlist_sent_to(uuid) from public, anon;
revoke all on function wishlist_sent_to_me() from public, anon;
-- Anyone with the link, logged in or not.
grant execute on function wishlist_view(text, text) to anon, authenticated;
grant execute on function wishlist_reserve(text, uuid, text, text) to anon, authenticated;
grant execute on function wishlist_unreserve(text, uuid, text) to anon, authenticated;
grant execute on function wishlist_owner_reservations(uuid) to authenticated;
grant execute on function wishlist_reserved_counts() to authenticated;
grant execute on function wishlist_new_link(uuid) to authenticated;
grant execute on function wishlist_send(uuid, uuid) to authenticated;
grant execute on function wishlist_sent_to(uuid) to authenticated;
grant execute on function wishlist_sent_to_me() to authenticated;

-- ======== homestead-notifications-urgent.sql ========
alter table homestead_notification_settings add column if not exists urgent boolean not null default false;

alter table homestead_notification_settings alter column evening set default true;

-- Everyone gets a settings row, so the defaults above are what's used.
-- Existing people without one now; new people when their phone is added.
insert into homestead_notification_settings (user_id)
  select distinct d.user_id from homestead_devices d
  on conflict (user_id) do nothing;
create or replace function homestead_default_notification_settings()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into homestead_notification_settings (user_id) values (new.user_id) on conflict (user_id) do nothing;
  return new;
end;
$$;
revoke all on function homestead_default_notification_settings() from public, anon, authenticated;
drop trigger if exists homestead_devices_default_settings on homestead_devices;
create trigger homestead_devices_default_settings after insert on homestead_devices
  for each row execute function homestead_default_notification_settings();

-- The phones whose owner turned it on. Only the notify function (which
-- holds the secret) can ask.
create or replace function homestead_urgent_tokens(p_secret text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if p_secret is null or p_secret is distinct from (select value from homestead_config where key = 'notify_secret') then
    raise exception 'Not allowed';
  end if;
  return coalesce((
    select jsonb_agg(distinct d.push_token)
      from homestead_devices d
      join homestead_notification_settings s on s.user_id = d.user_id and s.urgent
     where d.push_token is not null), '[]'::jsonb);
end;
$$;
revoke all on function homestead_urgent_tokens(text) from public;
grant execute on function homestead_urgent_tokens(text) to anon;

notify pgrst, 'reload schema';

-- ======== homestead-notifications-times.sql ========
-- Homestead notifications, reorganised. Run once in Supabase's SQL editor
-- (homestead-all.sql has this too). Safe to run again.
--
-- Only two kinds of notification now:
--  * The morning and evening summaries, at the times chosen in Home ->
--    Account -> Notifications. The ticks under each choose what they say:
--    morning: due today, overdue, tasks just raised to priority 5 (ASAP)
--    and occasions coming up; evening: due tomorrow, still overdue, an
--    occasion in the next week and today's eggs. (These used to come as
--    separate notifications at 8am, 9am and 6pm.)
--  * Time-dependent ones, on their own: a To Do task's deadline (at its
--    time, or at the "all-day" time for a deadline with no time) and when a
--    task starts (its "Show in your calendar from" date and time). Each can
--    be switched off. No quiet hours for these: they come when you set.
--
-- Also includes Time Sensitive (homestead-notifications-urgent.sql), in
-- case that hasn't been run, and checks every 5 minutes instead of 15 so
-- reminders come close to their time.

alter table homestead_notification_settings add column if not exists urgent boolean not null default false;

alter table homestead_notification_settings alter column evening set default true;

-- Everyone gets a settings row, so the defaults above are what's used.
-- Existing people without one now; new people when their phone is added.
insert into homestead_notification_settings (user_id)
  select distinct d.user_id from homestead_devices d
  on conflict (user_id) do nothing;
create or replace function homestead_default_notification_settings()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into homestead_notification_settings (user_id) values (new.user_id) on conflict (user_id) do nothing;
  return new;
end;
$$;
revoke all on function homestead_default_notification_settings() from public, anon, authenticated;
drop trigger if exists homestead_devices_default_settings on homestead_devices;
create trigger homestead_devices_default_settings after insert on homestead_devices
  for each row execute function homestead_default_notification_settings();

-- The phones whose owner turned it on. Only the notify function (which
-- holds the secret) can ask.
create or replace function homestead_urgent_tokens(p_secret text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if p_secret is null or p_secret is distinct from (select value from homestead_config where key = 'notify_secret') then
    raise exception 'Not allowed';
  end if;
  return coalesce((
    select jsonb_agg(distinct d.push_token)
      from homestead_devices d
      join homestead_notification_settings s on s.user_id = d.user_id and s.urgent
     where d.push_token is not null), '[]'::jsonb);
end;
$$;
revoke all on function homestead_urgent_tokens(text) from public;
grant execute on function homestead_urgent_tokens(text) to anon;


-- Deadline and start reminders: on unless switched off. All-day deadlines
-- and starts come at allday_time (9am unless changed).
alter table homestead_notification_settings add column if not exists todo_deadline boolean not null default true;
alter table homestead_notification_settings add column if not exists todo_start boolean not null default true;
alter table homestead_notification_settings add column if not exists allday_time time not null default '09:00';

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
        if titles is not null then summary_bits := summary_bits || ('Due today: ' || homestead_list_titles(titles)); end if;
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
        if s.todo_overdue then
          select count(*) into n_over from homestead_todo_shown(u.user_id, today) x where x.days_left < 0;
          if n_over > 0 then summary_bits := summary_bits || (n_over || ' still overdue'); end if;
        end if;
      end if;
      if gift_on and s.gift then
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
      if keeper_on then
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

-- Check every 5 minutes, so reminders come close to their time.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron')
     and exists (select 1 from cron.job where jobname = 'homestead-notify') then
    perform cron.alter_job((select jobid from cron.job where jobname = 'homestead-notify'), schedule := '*/5 * * * *');
  end if;
end $$;

notify pgrst, 'reload schema';

-- ======== homestead-notifications-parts.sql ========
-- Homestead notifications: every part of each summary has its own tick in
-- Home -> Account -> Notifications. Run once in Supabase's SQL editor, after
-- homestead-notifications-times.sql (homestead-all.sql has this too). Safe to
-- run again.
--
-- Morning summary: due today (new), overdue, priority 5, occasions.
-- Evening summary: due tomorrow, overdue (new, was shared with the
-- morning), occasions (new) and today's eggs (new). All on unless unticked.

alter table homestead_notification_settings add column if not exists summary_today boolean not null default true;
alter table homestead_notification_settings add column if not exists evening_overdue boolean not null default true;
alter table homestead_notification_settings add column if not exists evening_gift boolean not null default true;
alter table homestead_notification_settings add column if not exists evening_eggs boolean not null default true;
-- Keep what people chose: overdue and occasions used to cover both summaries.
update homestead_notification_settings set evening_overdue = todo_overdue, evening_gift = gift
 where not todo_overdue or not gift;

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


-- ======== homestead-tournaments.sql ========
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


-- ======== homestead-tournaments-sweepstake.sql ========
-- Homestead: sweepstakes in Tournaments. Run once in Supabase's SQL editor,
-- after homestead-tournaments.sql (homestead-all.sql has this too). Safe to
-- run again.
--
-- A sweepstake is for a big competition someone else runs (a World Cup, the
-- Six Nations, the Grand National): the organiser lists the teams, and the
-- draw shares them out at random between everyone playing. With more teams
-- than players, people get more than one: either all the teams are shared
-- out (some may get one more than others), or everyone gets the same number
-- and the rest aren't drawn. As teams go out, the organiser or treasurer
-- marks them out (and the winner), so everyone sees who's still in.
-- Money: per player, or per team drawn.

alter table tournaments add column if not exists format text not null default 'league';
alter table tournaments add column if not exists draw_mode text not null default 'all';
alter table tournaments add column if not exists teams_each int;
alter table tournaments add column if not exists drawn_at timestamptz;
alter table tournaments drop constraint if exists tournaments_format_check;
alter table tournaments add constraint tournaments_format_check check (format in ('league', 'sweepstake'));
alter table tournaments drop constraint if exists tournaments_draw_mode_check;
alter table tournaments add constraint tournaments_draw_mode_check check (draw_mode in ('all', 'even'));
alter table tournaments drop constraint if exists tournaments_teams_each_check;
alter table tournaments add constraint tournaments_teams_each_check check (teams_each is null or teams_each between 1 and 200);
alter table tournaments drop constraint if exists tournaments_fee_per_check;
alter table tournaments add constraint tournaments_fee_per_check check (fee_per in ('match', 'week', 'once', 'none', 'team'));

create table if not exists tournament_teams (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references tournaments(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 60),
  owner_id uuid references auth.users(id) on delete set null,
  status text not null default 'in' check (status in ('in', 'out', 'winner')),
  stage text check (char_length(stage) <= 40),
  out_at timestamptz,
  sort int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists tournament_teams_t on tournament_teams (tournament_id);
create unique index if not exists tournament_teams_name on tournament_teams (tournament_id, lower(btrim(name)));

alter table tournament_teams enable row level security;
drop policy if exists "tournament_teams read" on tournament_teams;
create policy "tournament_teams read" on tournament_teams for select using (tournament_role(tournament_id) is not null);
-- The organiser adds, renames, removes and (if they need to) moves teams.
-- Marking them out goes through tournament_team_status below.
drop policy if exists "tournament_teams add" on tournament_teams;
create policy "tournament_teams add" on tournament_teams for insert with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_teams change" on tournament_teams;
create policy "tournament_teams change" on tournament_teams for update
  using (tournament_role(tournament_id) = 'organiser') with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_teams remove" on tournament_teams;
create policy "tournament_teams remove" on tournament_teams for delete using (tournament_role(tournament_id) = 'organiser');

-- The draw: everyone playing gets teams at random. Can be done again until
-- a team is out.
create or replace function tournament_draw(p_t uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  t tournaments%rowtype;
  ps uuid[]; ts uuid[];
  np int; nt int; each int; i int; drawn int := 0;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can do the draw'; end if;
  select * into t from tournaments where id = p_t;
  if t.format <> 'sweepstake' then raise exception 'This isn''t a sweepstake'; end if;
  if exists (select 1 from tournament_teams where tournament_id = p_t and status <> 'in') then
    raise exception 'Some teams are already out, so the draw can''t be done again';
  end if;
  select array_agg(user_id order by random()) into ps from tournament_members where tournament_id = p_t and plays;
  select array_agg(id order by random()) into ts from tournament_teams where tournament_id = p_t;
  np := coalesce(array_length(ps, 1), 0);
  nt := coalesce(array_length(ts, 1), 0);
  if np < 1 then raise exception 'Nobody is in the draw yet'; end if;
  if nt < np then raise exception 'There are % teams for % players. Add more teams, so everyone gets at least one', nt, np; end if;
  each := case when t.draw_mode = 'even' then least(coalesce(t.teams_each, nt / np), nt / np) else null end;
  update tournament_teams set owner_id = null where tournament_id = p_t;
  for i in 1..nt loop
    exit when each is not null and i > each * np;
    update tournament_teams set owner_id = ps[((i - 1) % np) + 1] where id = ts[i];
    drawn := drawn + 1;
  end loop;
  update tournaments set drawn_at = now() where id = p_t;
  return drawn;
end;
$$;
revoke all on function tournament_draw(uuid) from public, anon;
grant execute on function tournament_draw(uuid) to authenticated;

-- A team is still in, out (at which stage), or the winner. The organiser
-- or the treasurer can do this. One winner at a time.
create or replace function tournament_team_status(p_team uuid, p_status text, p_stage text default null)
returns void language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  select tournament_id into tid from tournament_teams where id = p_team;
  if tid is null then raise exception 'That team has gone'; end if;
  if coalesce(tournament_role(tid), '') not in ('organiser', 'treasurer') then raise exception 'Only the organiser or treasurer can update this'; end if;
  if p_status not in ('in', 'out', 'winner') then raise exception 'Unknown status'; end if;
  if p_status = 'winner' then
    update tournament_teams set status = 'out', stage = 'Final', out_at = now() where tournament_id = tid and status = 'winner' and id <> p_team;
  end if;
  update tournament_teams set status = p_status,
         stage = case when p_status = 'out' then left(nullif(btrim(p_stage), ''), 40) end,
         out_at = case when p_status = 'in' then null else coalesce(out_at, now()) end
   where id = p_team;
end;
$$;
revoke all on function tournament_team_status(uuid, text, text) from public, anon;
grant execute on function tournament_team_status(uuid, text, text) to authenticated;

-- The invite link's preview, now with the kind of tournament.
create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit, 'format', t.format,
           'teams', (select count(*) from tournament_teams x where x.tournament_id = t.id),
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

-- Leaving: games still to play are taken off, and teams go back in the hat.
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
  update tournament_teams set owner_id = null where tournament_id = p_t and owner_id = p_user;
  delete from tournament_members where tournament_id = p_t and user_id = p_user;
end;
$$;
revoke all on function tournament_remove_member(uuid, uuid) from public, anon;
grant execute on function tournament_remove_member(uuid, uuid) to authenticated;

notify pgrst, 'reload schema';


-- ======== homestead-tournaments-guests.sql ========
-- Homestead: guests in sweepstakes. Run once in Supabase's SQL editor,
-- after homestead-tournaments-sweepstake.sql (homestead-all.sql has this
-- too). Safe to run again.
--
-- The organiser can put people in who don't use the app (a grandma, say),
-- with just a name. They're in the draw like anyone else, and the treasurer
-- ticks off what they've paid. Only people in the tournament see the names.

create table if not exists tournament_guests (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references tournaments(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 40),
  plays boolean not null default true,
  added_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists tournament_guests_t on tournament_guests (tournament_id);

alter table tournament_guests enable row level security;
drop policy if exists "tournament_guests read" on tournament_guests;
create policy "tournament_guests read" on tournament_guests for select using (tournament_role(tournament_id) is not null);
drop policy if exists "tournament_guests add" on tournament_guests;
create policy "tournament_guests add" on tournament_guests for insert with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_guests change" on tournament_guests;
create policy "tournament_guests change" on tournament_guests for update
  using (tournament_role(tournament_id) = 'organiser') with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_guests remove" on tournament_guests;
create policy "tournament_guests remove" on tournament_guests for delete using (tournament_role(tournament_id) = 'organiser');

-- A team can be a guest's.
alter table tournament_teams add column if not exists guest_id uuid references tournament_guests(id) on delete set null;
alter table tournament_teams drop constraint if exists tournament_teams_one_owner;
alter table tournament_teams add constraint tournament_teams_one_owner check (owner_id is null or guest_id is null);

-- A payment can be a guest's.
alter table tournament_payments alter column user_id drop not null;
alter table tournament_payments add column if not exists guest_id uuid references tournament_guests(id) on delete cascade;
alter table tournament_payments drop constraint if exists tournament_payments_who;
alter table tournament_payments add constraint tournament_payments_who check ((user_id is null) <> (guest_id is null));
create unique index if not exists tournament_payments_guest on tournament_payments (tournament_id, guest_id, period) where guest_id is not null;
drop policy if exists "tournament_payments mark" on tournament_payments;
create policy "tournament_payments mark" on tournament_payments for insert
  with check (tournament_role(tournament_id) in ('organiser', 'treasurer')
              and (exists (select 1 from tournament_members m where m.tournament_id = tournament_payments.tournament_id and m.user_id = tournament_payments.user_id)
                or exists (select 1 from tournament_guests g where g.tournament_id = tournament_payments.tournament_id and g.id = tournament_payments.guest_id)));

-- The draw, with guests in it too.
create or replace function tournament_draw(p_t uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  t tournaments%rowtype;
  ps uuid[]; gs boolean[]; ts uuid[];
  np int; nt int; each int; i int; k int; drawn int := 0;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can do the draw'; end if;
  select * into t from tournaments where id = p_t;
  if t.format <> 'sweepstake' then raise exception 'This isn''t a sweepstake'; end if;
  if exists (select 1 from tournament_teams where tournament_id = p_t and status <> 'in') then
    raise exception 'Some teams are already out, so the draw can''t be done again';
  end if;
  select array_agg(who order by r), array_agg(guest order by r) into ps, gs from (
    select user_id as who, false as guest, random() as r from tournament_members where tournament_id = p_t and plays
    union all
    select id, true, random() from tournament_guests where tournament_id = p_t and plays
  ) x;
  select array_agg(id order by random()) into ts from tournament_teams where tournament_id = p_t;
  np := coalesce(array_length(ps, 1), 0);
  nt := coalesce(array_length(ts, 1), 0);
  if np < 1 then raise exception 'Nobody is in the draw yet'; end if;
  if nt < np then raise exception 'There are % teams for % people. Add more teams, so everyone gets at least one', nt, np; end if;
  each := case when t.draw_mode = 'even' then least(coalesce(t.teams_each, nt / np), nt / np) else null end;
  update tournament_teams set owner_id = null, guest_id = null where tournament_id = p_t;
  for i in 1..nt loop
    exit when each is not null and i > each * np;
    k := ((i - 1) % np) + 1;
    update tournament_teams
       set owner_id = case when gs[k] then null else ps[k] end,
           guest_id = case when gs[k] then ps[k] end
     where id = ts[i];
    drawn := drawn + 1;
  end loop;
  update tournaments set drawn_at = now() where id = p_t;
  return drawn;
end;
$$;
revoke all on function tournament_draw(uuid) from public, anon;
grant execute on function tournament_draw(uuid) to authenticated;

-- The invite preview counts guests among the people in it.
create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays)
                    + (select count(*) from tournament_guests g where g.tournament_id = t.id and g.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit, 'format', t.format,
           'teams', (select count(*) from tournament_teams x where x.tournament_id = t.id),
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

notify pgrst, 'reload schema';


-- ======== homestead-apps-new-on.sql ========
-- Homestead: new apps start on for everyone. Run once in Supabase's SQL
-- editor (homestead-all.sql has this too). Safe to run again.
--
-- Tournaments started off for everyone. This turns it on for every account,
-- current and new, like the other apps. Anyone can still turn it off in
-- Account → Your apps.
--
-- For future apps: add the column with "default true", and keep
-- homestead_app_on's fallback at true, so they're on for everyone too.

alter table homestead_apps alter column tournaments set default true;
update homestead_apps set tournaments = true, updated_at = now() where not tournaments;

create or replace function homestead_app_on(p_user uuid, p_app text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case p_app when 'keeper' then a.keeper when 'fuel' then a.fuel
                      when 'todo' then a.todo when 'gift' then a.gift
                      when 'wishlist' then a.wishlist when 'tournaments' then a.tournaments end
      from homestead_apps a where a.user_id = p_user), true)
$$;
revoke all on function homestead_app_on(uuid, text) from public, anon, authenticated;

notify pgrst, 'reload schema';


-- ======== homestead-tournaments-rules.sql ========
-- Homestead: "How it's played" in Tournaments. Run once in Supabase's SQL
-- editor, after homestead-tournaments-guests.sql (homestead-all.sql has
-- this too). Safe to run again.
--
-- The organiser writes down how the games are played (for darts, say: 501,
-- double out, who throws first). Everyone in it sees it, and so does
-- anyone opening the invite link before they join.

alter table tournaments add column if not exists rules text;
alter table tournaments drop constraint if exists tournaments_rules_len;
alter table tournaments add constraint tournaments_rules_len check (rules is null or char_length(rules) <= 1000);

create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays)
                    + (select count(*) from tournament_guests g where g.tournament_id = t.id and g.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit, 'format', t.format,
           'rules', t.rules,
           'teams', (select count(*) from tournament_teams x where x.tournament_id = t.id),
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

notify pgrst, 'reload schema';


-- ======== homestead-tournaments-payout.sql ========
-- Homestead: prizes in Tournaments. Run once in Supabase's SQL editor,
-- after homestead-tournaments-guests.sql (homestead-all.sql has this too).
-- Safe to run again. It includes homestead-tournaments-rules.sql, so if
-- you haven't run that yet, this does both.
--
-- The organiser chooses who wins money (the winner, the top few, or
-- everyone by where they finish) and what each place gets: a percentage
-- of the pot, a set amount, or a share of what's left. Stored as:
--   { "places": "n" | "all",
--     "rows":   [ { "k": "pct" | "fix" | "rest", "v": number }, ... ],   -- 1st, 2nd, ...
--     "others": { "k": ..., "v": ... } }                                  -- "all": everyone after the rows

-- How it's played (same as homestead-tournaments-rules.sql)
alter table tournaments add column if not exists rules text;
alter table tournaments drop constraint if exists tournaments_rules_len;
alter table tournaments add constraint tournaments_rules_len check (rules is null or char_length(rules) <= 1000);

-- Prizes
alter table tournaments add column if not exists payout jsonb;
alter table tournaments drop constraint if exists tournaments_payout_shape;
alter table tournaments add constraint tournaments_payout_shape check (
  payout is null or (jsonb_typeof(payout) = 'object' and jsonb_typeof(payout->'rows') = 'array'
                     and jsonb_array_length(payout->'rows') <= 50 and octet_length(payout::text) <= 4000));

create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays)
                    + (select count(*) from tournament_guests g where g.tournament_id = t.id and g.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit, 'format', t.format,
           'rules', t.rules, 'payout', t.payout,
           'teams', (select count(*) from tournament_teams x where x.tournament_id = t.id),
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

notify pgrst, 'reload schema';


-- ======== homestead-tournaments-notifications.sql ========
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

-- ======== homestead-security.sql ========
-- Security fixes from the January 2027 review. Safe to run again.
-- Run after keeper/db-setup.sql and gift/db-setup.sql (homestead-all.sql has
-- it at the end).

-- ---------- 1. KEEPER SHARING (collaborators) ----------
-- An invited person could change owner_id or role on their invite and get
-- into someone else's smallholding. Now:
--  * owner_id never changes once a row exists;
--  * only the owner can change the role or the email invited;
--  * only the person invited can accept, and only for themselves: nobody
--    can put someone else's account on an invite (not even the owner), so a
--    share always means the other person really accepted it.
-- The SQL editor and server jobs (no logged-in user) aren't limited.
create or replace function public.collaborators_guard()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then
    if new.accepted_user_id is not null or new.status is distinct from 'pending' then
      raise exception 'A new invite has to be accepted by the person invited';
    end if;
    return new;
  end if;
  if new.owner_id is distinct from old.owner_id then
    raise exception 'Who a smallholding belongs to can''t be changed';
  end if;
  if auth.uid() = old.owner_id then
    if new.accepted_user_id is not null and new.accepted_user_id is distinct from old.accepted_user_id then
      raise exception 'Only the person invited can accept';
    end if;
  else
    if new.role is distinct from old.role or new.invited_email is distinct from old.invited_email then
      raise exception 'Only the owner can change this';
    end if;
    if new.accepted_user_id is not null and new.accepted_user_id is distinct from auth.uid() then
      raise exception 'You can only accept an invite for yourself';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists collaborators_guard on public.collaborators;
create trigger collaborators_guard before insert or update on public.collaborators
  for each row execute function public.collaborators_guard();

-- Invites are matched on the login email (from Supabase Auth, which the
-- person can't just type in), not profiles.email (which they can edit).
drop policy if exists "collab invitee view" on public.collaborators;
create policy "collab invitee view" on public.collaborators for select
  using (lower(invited_email) = lower(auth.jwt() ->> 'email'));
drop policy if exists "collab invitee accept" on public.collaborators;
create policy "collab invitee accept" on public.collaborators for update
  using (lower(invited_email) = lower(auth.jwt() ->> 'email'))
  with check (lower(invited_email) = lower(auth.jwt() ->> 'email'));
-- Someone who has accepted still sees their share if they change their email.
drop policy if exists "collab member view" on public.collaborators;
create policy "collab member view" on public.collaborators for select
  using (accepted_user_id = auth.uid());

-- ---------- 2. PROFILES (Keeper's copy of each login email) ----------
-- Was readable by every logged-in user. Keeper only needs your own row and
-- the owners of smallholdings shared with you (to label them), which is
-- exactly has_flock_access(id). It checks collaborators as the database
-- itself, so profiles and collaborators don't call each other's policies.
-- Because only the person invited can accept (above), nobody can see a
-- stranger's email by putting that person on one of their own invites.
drop policy if exists "profiles readable" on public.profiles;
drop policy if exists "profiles own or shared" on public.profiles;
create policy "profiles own or shared" on public.profiles for select
  using (has_flock_access(id));
-- Your row can only hold your real login email.
drop policy if exists "profiles self update" on public.profiles;
create policy "profiles self update" on public.profiles for update
  using (id = auth.uid())
  with check (id = auth.uid() and lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));
drop policy if exists "profiles self insert" on public.profiles;
create policy "profiles self insert" on public.profiles for insert
  with check (id = auth.uid() and lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));

-- ---------- 3. OCCASIONS (gift_items) ----------
-- The check compared list_id with itself (always true), so a present could
-- be filed under a person on another list. It now has to be this list's.
drop policy if exists "gift_items shared" on public.gift_items;
create policy "gift_items shared" on public.gift_items for all
  using (gift_can_access(list_id))
  with check (
    gift_can_access(list_id)
    and exists (select 1 from gift_people p where p.id = gift_items.person_id and p.list_id = gift_items.list_id)
  );

notify pgrst, 'reload schema';

-- ======== homestead-share.sql ========
-- Sharing through friends (Home → Friends). Safe to run again.
-- Run after homestead-friends.sql, homestead-sharing.sql, keeper/db-setup.sql
-- and gift/db-setup.sql (homestead-all.sql has it at the end).
--
-- You can only share a Keeper smallholding, a Fuel vehicle or an Occasions
-- list with someone who is your friend in Home. The database checks this,
-- so it holds for older versions of the apps too (which shared by typing an
-- email address): an email that isn't a friend's is refused. Shares made
-- before this keep working.

-- True if this email address belongs to one of your friends (accepted).
create or replace function homestead_is_friend_email(p_email text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from homestead_friends f
      join auth.users u on u.id = case when f.requester = auth.uid() then f.addressee else f.requester end
     where auth.uid() in (f.requester, f.addressee)
       and f.status = 'accepted'
       and lower(u.email) = lower(trim(p_email)));
$$;
revoke all on function homestead_is_friend_email(text) from public, anon;
grant execute on function homestead_is_friend_email(text) to authenticated;

-- ---------- Keeper: collaborators ----------
-- The owner still sees, changes and removes their shares; adding one now
-- needs the other person to be a friend.
drop policy if exists "collab owner manage" on collaborators;
drop policy if exists "collab owner view" on collaborators;
drop policy if exists "collab owner change" on collaborators;
drop policy if exists "collab owner remove" on collaborators;
drop policy if exists "collab owner share" on collaborators;
create policy "collab owner view" on collaborators for select using (owner_id = auth.uid());
create policy "collab owner change" on collaborators for update
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy "collab owner remove" on collaborators for delete using (owner_id = auth.uid());
create policy "collab owner share" on collaborators for insert
  with check (owner_id = auth.uid() and homestead_is_friend_email(invited_email));
-- Someone you've shared with can also leave.
drop policy if exists "collab member leave" on collaborators;
create policy "collab member leave" on collaborators for delete using (accepted_user_id = auth.uid());

-- ---------- Fuel: fuel_vehicle_shares ----------
drop policy if exists "fuel shares owner" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner view" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner remove" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner share" on fuel_vehicle_shares;
create policy "fuel shares owner view" on fuel_vehicle_shares for select using (owner_id = auth.uid());
create policy "fuel shares owner remove" on fuel_vehicle_shares for delete using (owner_id = auth.uid());
create policy "fuel shares owner share" on fuel_vehicle_shares for insert
  with check (owner_id = auth.uid()
    and exists (select 1 from fuel_vehicles v where v.id = vehicle_id and v.owner_id = auth.uid())
    and homestead_is_friend_email(invited_email));

-- ---------- Occasions: gift_list_members ----------
drop policy if exists "gift_list_members owner insert" on gift_list_members;
create policy "gift_list_members owner insert" on gift_list_members for insert
  with check (exists (select 1 from gift_lists l where l.id = list_id and l.owner_id = auth.uid())
    and homestead_is_friend_email(email));

-- ---------- What you share with a friend, both ways (now with Wishlists) ----------
-- What you and a friend share with each other, both ways: Occasions lists,
-- Fuel vehicles, Keeper smallholdings and Wishlists. Shown in the warning before
-- removing them, and in Share.
create or replace function homestead_friend_shared(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  my_email text;
  their_email text;
  out jsonb := '[]'::jsonb;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_id and me in (requester, addressee);
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into my_email from auth.users where id = me;
  select lower(email) into their_email from auth.users where id = them;
  -- Occasions lists
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Occasions', 'name', l.name, 'yours', l.owner_id = me) order by l.name), '[]')
    into out
    from gift_lists l
   where exists (select 1 from gift_list_members m where m.list_id = l.id
                  and ((l.owner_id = me and m.email = their_email) or (l.owner_id = them and m.email = my_email)));
  -- Fuel vehicles
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Fuel', 'name', v.name, 'yours', v.owner_id = me) order by v.name), '[]')
    into out
    from fuel_vehicles v
   where exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = v.id
                  and ((v.owner_id = me and (s.invited_email = their_email or s.accepted_user_id = them))
                    or (v.owner_id = them and (s.invited_email = my_email or s.accepted_user_id = me))));
  -- Keeper smallholdings
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Keeper', 'name', case when c.owner_id = me then 'Your smallholding' else 'Their smallholding' end, 'yours', c.owner_id = me)), '[]')
    into out
    from collaborators c
   where (c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them))
      or (c.owner_id = them and (lower(c.invited_email) = my_email or c.accepted_user_id = me));
  -- Wishlists sent to each other
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Wishlists', 'name', w.title, 'yours', w.owner_id = me) order by w.title), '[]')
    into out
    from wishlists w join wishlist_followers wf on wf.list_id = w.id
   where (w.owner_id = me and wf.user_id = them) or (w.owner_id = them and wf.user_id = me);
  return out;
end;
$$;
revoke all on function homestead_friend_shared(uuid) from public, anon;
grant execute on function homestead_friend_shared(uuid) to authenticated;

-- ---------- What Home → Friends shows for one friend ----------
-- Your smallholding, vehicles, lists and wishlists, and whether each is
-- shared with them; and what they share with you.
create or replace function homestead_share_options(p_friend uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  their_email text;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_friend and me in (requester, addressee) and status = 'accepted';
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into their_email from auth.users where id = them;
  return jsonb_build_object(
    'keeper', (select c.role from collaborators c
                where c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them)
                order by c.created_at limit 1),
    'fuel', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name,
               'shared', exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = v.id
                                  and (s.invited_email = their_email or s.accepted_user_id = them)))
               order by lower(v.name)), '[]'::jsonb)
               from fuel_vehicles v where v.owner_id = me),
    'occasions', (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'name', l.name,
               'shared', exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = their_email))
               order by l.occasion_date nulls last, lower(l.name)), '[]'::jsonb)
               from gift_lists l where l.owner_id = me),
    'wishlists', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'name', w.title,
               'shared', exists (select 1 from wishlist_followers wf where wf.list_id = w.id and wf.user_id = them))
               order by w.occasion_date nulls last, lower(w.title)), '[]'::jsonb)
               from wishlists w where w.owner_id = me),
    'theirs', (select coalesce(jsonb_agg(x), '[]'::jsonb)
                 from jsonb_array_elements(homestead_friend_shared(p_friend)) x
                where not (x ->> 'yours')::boolean));
end;
$$;
revoke all on function homestead_share_options(uuid) from public, anon;
grant execute on function homestead_share_options(uuid) to authenticated;

-- Share something with a friend, or stop. p_app: 'keeper' (p_item unused;
-- p_role 'viewer' or 'editor'), 'fuel' (a vehicle), 'occasions' (a list) or
-- 'wishlist' (sends a wishlist, so it shows in their Wishlists).
-- p_role null stops sharing it. Only your own things, only with friends.
create or replace function homestead_share_set(p_friend uuid, p_app text, p_item uuid, p_role text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  my_email text;
  their_email text;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_friend and me in (requester, addressee) and status = 'accepted';
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into my_email from auth.users where id = me;
  select lower(email) into their_email from auth.users where id = them;

  if p_app = 'keeper' then
    if p_role is null then
      delete from collaborators
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      -- If they were looking at your smallholding, Keeper opens theirs again.
      update keeper_prefs set default_flock = user_id, updated_at = now()
       where user_id = them and default_flock = me;
    elsif p_role in ('viewer', 'editor') then
      update collaborators set role = p_role
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      if not found then
        -- They accept it themselves when they next open Keeper.
        insert into collaborators (owner_id, invited_email, role, status)
        values (me, their_email, p_role, 'pending');
      end if;
    else
      raise exception 'Choose "Can view" or "Can edit"';
    end if;

  elsif p_app = 'fuel' then
    if not exists (select 1 from fuel_vehicles where id = p_item and owner_id = me) then
      raise exception 'Only the person who added a vehicle can share it';
    end if;
    if p_role is null then
      delete from fuel_vehicle_shares
       where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them);
    elsif not exists (select 1 from fuel_vehicle_shares
                       where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them)) then
      insert into fuel_vehicle_shares (vehicle_id, owner_id, owner_email, invited_email)
      values (p_item, me, my_email, their_email);
    end if;

  elsif p_app = 'occasions' then
    if not exists (select 1 from gift_lists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a list can share it';
    end if;
    if p_role is null then
      delete from gift_list_members where list_id = p_item and email = their_email;
    else
      insert into gift_list_members (list_id, email, added_by)
      values (p_item, their_email, me)
      on conflict (list_id, email) do nothing;
    end if;

  elsif p_app = 'wishlist' then
    if not exists (select 1 from wishlists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a wishlist can send it';
    end if;
    if p_role is null then
      delete from wishlist_followers where list_id = p_item and user_id = them;
    else
      insert into wishlist_followers (list_id, user_id) values (p_item, them) on conflict do nothing;
    end if;

  else
    raise exception 'Unknown app';
  end if;
end;
$$;
revoke all on function homestead_share_set(uuid, text, uuid, text) from public, anon;
grant execute on function homestead_share_set(uuid, text, uuid, text) to authenticated;

notify pgrst, 'reload schema';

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

-- Homestead: accept or decline. Run once in Supabase's SQL editor, after
-- homestead-share.sql and homestead-tournaments.sql (homestead-all.sql has
-- this too). Safe to run again.
--
-- Sharing something with a friend (your smallholding, a vehicle, an
-- Occasions list, a wishlist) or adding them to a tournament now sends them
-- an invite. Nothing is shared, and they're not in the tournament, until
-- they accept it (in Home, or in Tournaments). Declining just removes it.
-- What's already shared stays as it is.

create table if not exists homestead_invites (
  id uuid primary key default gen_random_uuid(),
  from_user uuid not null references auth.users(id) on delete cascade,
  to_user uuid not null references auth.users(id) on delete cascade,
  app text not null check (app in ('keeper', 'fuel', 'occasions', 'wishlist', 'tournament')),
  item_id uuid,
  role text check (role in ('viewer', 'editor')),
  created_at timestamptz not null default now(),
  check (from_user <> to_user)
);
create unique index if not exists homestead_invites_one
  on homestead_invites (from_user, to_user, app, coalesce(item_id, '00000000-0000-0000-0000-000000000000'::uuid));
create index if not exists homestead_invites_to on homestead_invites (to_user);

-- Both people can see it; it's only made, answered or taken back through
-- the functions below.
alter table homestead_invites enable row level security;
drop policy if exists "homestead_invites read" on homestead_invites;
create policy "homestead_invites read" on homestead_invites for select
  using (auth.uid() in (from_user, to_user));
revoke insert, update, delete on homestead_invites from anon, authenticated;
grant select on homestead_invites to authenticated;

-- No longer friends (removed or blocked): invites between them go too.
create or replace function homestead_invites_unfriend() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' or new.status is distinct from 'accepted' then
    delete from homestead_invites
     where (from_user = old.requester and to_user = old.addressee)
        or (from_user = old.addressee and to_user = old.requester);
  end if;
  return null;
end;
$$;
drop trigger if exists homestead_friends_invites on homestead_friends;
create trigger homestead_friends_invites after delete or update on homestead_friends
  for each row execute function homestead_invites_unfriend();

-- Is there an accepted friendship between two people?
create or replace function homestead_are_friends(p_a uuid, p_b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from homestead_friends f where f.status = 'accepted'
                  and ((f.requester = p_a and f.addressee = p_b) or (f.requester = p_b and f.addressee = p_a)))
$$;
revoke all on function homestead_are_friends(uuid, uuid) from public, anon, authenticated;

-- What an invite is for, in words ('' when it's gone).
create or replace function homestead_invite_item(p_app text, p_item uuid)
returns text language sql stable security definer set search_path = public as $$
  select case p_app
    when 'keeper' then 'smallholding'
    when 'fuel' then (select name from fuel_vehicles where id = p_item)
    when 'occasions' then (select name from gift_lists where id = p_item)
    when 'wishlist' then (select title from wishlists where id = p_item)
    when 'tournament' then (select name from tournaments where id = p_item)
  end
$$;
revoke all on function homestead_invite_item(text, uuid) from public, anon, authenticated;

-- Invites waiting for you, newest first.
create or replace function homestead_invites_mine()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', i.id, 'app', i.app, 'item_id', i.item_id, 'role', i.role,
      'item', homestead_invite_item(i.app, i.item_id),
      'from', coalesce(nullif(btrim(p.display_name), ''), p.username, 'Someone'),
      'created_at', i.created_at) order by i.created_at desc), '[]'::jsonb)
    from homestead_invites i
    left join homestead_profiles p on p.user_id = i.from_user
   where i.to_user = auth.uid() and homestead_invite_item(i.app, i.item_id) is not null
$$;
revoke all on function homestead_invites_mine() from public, anon;
grant execute on function homestead_invites_mine() to authenticated;

-- Accept (p_accept) or decline an invite sent to you. Returns the app.
create or replace function homestead_invite_answer(p_id uuid, p_accept boolean)
returns text language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  inv homestead_invites%rowtype;
  my_email text;
  owner_email text;
begin
  delete from homestead_invites where id = p_id and to_user = me returning * into inv;
  if inv.id is null then raise exception 'That invite has gone (they may have taken it back)'; end if;
  if not p_accept then return inv.app; end if;
  if homestead_invite_item(inv.app, inv.item_id) is null then raise exception 'That isn''t there any more'; end if;
  select lower(email) into my_email from auth.users where id = me;

  if inv.app = 'tournament' then
    if not exists (select 1 from tournaments where id = inv.item_id and owner_id = inv.from_user) then
      raise exception 'That tournament has gone';
    end if;
    insert into tournament_members (tournament_id, user_id) values (inv.item_id, me) on conflict do nothing;
    perform tournament_turn_on(me);
    return inv.app;
  end if;

  if not homestead_are_friends(me, inv.from_user) then raise exception 'You''re not friends any more'; end if;
  if inv.app = 'keeper' then
    if not exists (select 1 from collaborators where owner_id = inv.from_user
                    and (lower(invited_email) = my_email or accepted_user_id = me)) then
      insert into collaborators (owner_id, invited_email, role, status)
      values (inv.from_user, my_email, coalesce(inv.role, 'viewer'), 'pending');
    end if;
  elsif inv.app = 'fuel' then
    if not exists (select 1 from fuel_vehicles where id = inv.item_id and owner_id = inv.from_user) then raise exception 'That vehicle has gone'; end if;
    select lower(email) into owner_email from auth.users where id = inv.from_user;
    if not exists (select 1 from fuel_vehicle_shares where vehicle_id = inv.item_id
                    and (invited_email = my_email or accepted_user_id = me)) then
      insert into fuel_vehicle_shares (vehicle_id, owner_id, owner_email, invited_email, accepted_user_id)
      values (inv.item_id, inv.from_user, owner_email, my_email, me);
    end if;
  elsif inv.app = 'occasions' then
    if not exists (select 1 from gift_lists where id = inv.item_id and owner_id = inv.from_user) then raise exception 'That list has gone'; end if;
    insert into gift_list_members (list_id, email, added_by) values (inv.item_id, my_email, inv.from_user)
    on conflict (list_id, email) do nothing;
  elsif inv.app = 'wishlist' then
    if not exists (select 1 from wishlists where id = inv.item_id and owner_id = inv.from_user) then raise exception 'That wishlist has gone'; end if;
    insert into wishlist_followers (list_id, user_id) values (inv.item_id, me) on conflict do nothing;
  end if;
  return inv.app;
end;
$$;
revoke all on function homestead_invite_answer(uuid, boolean) from public, anon;
grant execute on function homestead_invite_answer(uuid, boolean) to authenticated;

-- Take back an invite you sent.
create or replace function homestead_invite_cancel(p_id uuid)
returns void language sql security definer set search_path = public as $$
  delete from homestead_invites where id = p_id and from_user = auth.uid()
$$;
revoke all on function homestead_invite_cancel(uuid) from public, anon;
grant execute on function homestead_invite_cancel(uuid) to authenticated;

-- ---------- Home → Friends → Share ----------
-- As before, plus 'invited' (sent, not accepted yet) on each thing, and
-- keeper_invited for the smallholding.
create or replace function homestead_share_options(p_friend uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  their_email text;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_friend and me in (requester, addressee) and status = 'accepted';
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into their_email from auth.users where id = them;
  return jsonb_build_object(
    'keeper', coalesce(
               (select c.role from collaborators c
                 where c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them)
                 order by c.created_at limit 1),
               (select i.role from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'keeper')),
    'keeper_invited', not exists (select 1 from collaborators c
                 where c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them))
               and exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'keeper'),
    'fuel', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name,
               'shared', exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = v.id
                                  and (s.invited_email = their_email or s.accepted_user_id = them)),
               'invited', exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'fuel' and i.item_id = v.id))
               order by lower(v.name)), '[]'::jsonb)
               from fuel_vehicles v where v.owner_id = me),
    'occasions', (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'name', l.name,
               'shared', exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = their_email),
               'invited', exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'occasions' and i.item_id = l.id))
               order by l.occasion_date nulls last, lower(l.name)), '[]'::jsonb)
               from gift_lists l where l.owner_id = me),
    'wishlists', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'name', w.title,
               'shared', exists (select 1 from wishlist_followers wf where wf.list_id = w.id and wf.user_id = them),
               'invited', exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'wishlist' and i.item_id = w.id))
               order by w.occasion_date nulls last, lower(w.title)), '[]'::jsonb)
               from wishlists w where w.owner_id = me),
    'theirs', (select coalesce(jsonb_agg(x), '[]'::jsonb)
                 from jsonb_array_elements(homestead_friend_shared(p_friend)) x
                where not (x ->> 'yours')::boolean));
end;
$$;
revoke all on function homestead_share_options(uuid) from public, anon;
grant execute on function homestead_share_options(uuid) to authenticated;

-- Share something with a friend (sends an invite), or stop (also takes
-- back an invite not answered yet). p_app: 'keeper' (p_role 'viewer' or
-- 'editor'), 'fuel', 'occasions' or 'wishlist' (p_item: which one).
-- p_role null stops. Returns 'invited', 'changed' or 'stopped'.
drop function if exists homestead_share_set(uuid, text, uuid, text);
create or replace function homestead_share_set(p_friend uuid, p_app text, p_item uuid, p_role text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  their_email text;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_friend and me in (requester, addressee) and status = 'accepted';
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into their_email from auth.users where id = them;

  if p_app = 'keeper' then
    if p_role is null then
      delete from collaborators
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      update keeper_prefs set default_flock = user_id, updated_at = now()
       where user_id = them and default_flock = me;
    elsif p_role in ('viewer', 'editor') then
      update collaborators set role = p_role
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      if found then return 'changed'; end if;
      insert into homestead_invites (from_user, to_user, app, role) values (me, them, 'keeper', p_role)
      on conflict (from_user, to_user, app, coalesce(item_id, '00000000-0000-0000-0000-000000000000'::uuid))
      do update set role = excluded.role;
      return 'invited';
    else
      raise exception 'Choose "Can view" or "Can edit"';
    end if;

  elsif p_app in ('fuel', 'occasions', 'wishlist') then
    if p_app = 'fuel' and not exists (select 1 from fuel_vehicles where id = p_item and owner_id = me) then
      raise exception 'Only the person who added a vehicle can share it';
    elsif p_app = 'occasions' and not exists (select 1 from gift_lists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a list can share it';
    elsif p_app = 'wishlist' and not exists (select 1 from wishlists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a wishlist can send it';
    end if;
    if p_role is null then
      if p_app = 'fuel' then
        delete from fuel_vehicle_shares where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them);
      elsif p_app = 'occasions' then
        delete from gift_list_members where list_id = p_item and email = their_email;
      else
        delete from wishlist_followers where list_id = p_item and user_id = them;
      end if;
    else
      if (p_app = 'fuel' and exists (select 1 from fuel_vehicle_shares where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them)))
         or (p_app = 'occasions' and exists (select 1 from gift_list_members where list_id = p_item and email = their_email))
         or (p_app = 'wishlist' and exists (select 1 from wishlist_followers where list_id = p_item and user_id = them)) then
        return 'changed';
      end if;
      insert into homestead_invites (from_user, to_user, app, item_id) values (me, them, p_app, p_item)
      on conflict do nothing;
      return 'invited';
    end if;

  else
    raise exception 'Unknown app';
  end if;
  delete from homestead_invites where from_user = me and to_user = them and app = p_app
     and item_id is not distinct from (case when p_app = 'keeper' then null else p_item end);
  return 'stopped';
end;
$$;
revoke all on function homestead_share_set(uuid, text, uuid, text) from public, anon;
grant execute on function homestead_share_set(uuid, text, uuid, text) to authenticated;

-- ---------- Tournaments ----------
-- Adding a friend sends them an invite; they're in once they accept.
create or replace function tournament_add_friend(p_t uuid, p_friendship uuid)
returns void language plpgsql security definer set search_path = public as $$
declare other uuid;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can add people'; end if;
  select case when f.requester = auth.uid() then f.addressee else f.requester end into other
    from homestead_friends f where f.id = p_friendship and f.status = 'accepted' and auth.uid() in (f.requester, f.addressee);
  if other is null then raise exception 'They''re not your friend in Homestead'; end if;
  if exists (select 1 from tournament_members where tournament_id = p_t and user_id = other) then return; end if;
  insert into homestead_invites (from_user, to_user, app, item_id) values (auth.uid(), other, 'tournament', p_t)
  on conflict do nothing;
end;
$$;
revoke all on function tournament_add_friend(uuid, uuid) from public, anon;
grant execute on function tournament_add_friend(uuid, uuid) to authenticated;

-- Who's been invited to a tournament and not answered yet (for the organiser).
create or replace function tournament_invited(p_t uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if tournament_role(p_t) is distinct from 'organiser' then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'user_id', i.to_user,
           'name', tournament_person(i.to_user), 'username', p.username) order by i.created_at)
      from homestead_invites i left join homestead_profiles p on p.user_id = i.to_user
     where i.app = 'tournament' and i.item_id = p_t), '[]'::jsonb);
end;
$$;
revoke all on function tournament_invited(uuid) from public, anon;
grant execute on function tournament_invited(uuid) to authenticated;

-- A tournament that's deleted takes its invites with it.
create or replace function tournament_drop_invites() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from homestead_invites where app = 'tournament' and item_id = old.id;
  return null;
end;
$$;
drop trigger if exists tournaments_drop_invites on tournaments;
create trigger tournaments_drop_invites after delete on tournaments
  for each row execute function tournament_drop_invites();

notify pgrst, 'reload schema';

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
