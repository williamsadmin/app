-- Homestead: "Time Sensitive" notifications, a switch in
-- Home -> Account -> Notifications.
--
-- Run once in the Supabase SQL editor, after homestead-notifications.sql.
-- Safe to run again.
--
-- On: every Homestead notification is sent as Time Sensitive on iPhone (it
-- comes through Focus and stays at the top of the Lock Screen for a while),
-- and as the highest priority on Android. Off (the default): sent normally.

alter table homestead_notification_settings add column if not exists urgent boolean not null default false;

-- The phones whose owner turned it on. Only the notify function (which
-- holds the secret) can ask.
create or replace function homestead_urgent_tokens(p_secret text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if p_secret is null or p_secret <> (select value from homestead_config where key = 'notify_secret') then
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
