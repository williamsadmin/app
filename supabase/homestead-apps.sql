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
    select i.id, i.title, i.notes, i.priority, i.deadline, c.name as category,
           (i.deadline - today) as days_left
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
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'uid', 'todo-' || id,
      'date', deadline,
      'title', title,
      'app', 'To Do',
      'details', concat_ws(E'\n',
          'Priority ' || shown || ' (' || (array['Whenever','Low','Normal','Important','Very important','ASAP'])[shown + 1] || ')',
          case when category is not null then 'Category: ' || category end,
          case when days_left < 0 then 'Overdue' end,
          nullif(notes, ''))
    ) order by deadline), '[]'::jsonb)
    into todo
    from s;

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

notify pgrst, 'reload schema';
