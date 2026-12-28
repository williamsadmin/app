-- The "Next 7 days" widget (iPhone and Android): adds what's coming up in
-- the next 7 days to the widgets' data, the same as Home's list. Run once in
-- Supabase's SQL editor (homestead-all.sql has this too). Safe to run again.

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

notify pgrst, 'reload schema';
