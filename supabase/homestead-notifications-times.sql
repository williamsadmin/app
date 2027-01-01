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
