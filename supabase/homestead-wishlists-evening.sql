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
