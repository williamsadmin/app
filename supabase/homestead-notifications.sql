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
