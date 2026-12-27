-- To Do times and calendar range. Run once in Supabase's SQL editor
-- (homestead-all.sql has this too).
--
-- Adds an optional time to a task's deadline, and "Show in your calendar
-- from" (More settings when adding a task): the calendar feed then shows the
-- task from that point until the deadline.

-- To Do: an optional time on the deadline, and when the calendar starts
-- showing a task (it shows from then until the deadline).
alter table todo_items add column if not exists deadline_time time;
alter table todo_items add column if not exists cal_from date;
alter table todo_items add column if not exists cal_from_time time;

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

-- So the apps see the new columns straight away.
notify pgrst, 'reload schema';
