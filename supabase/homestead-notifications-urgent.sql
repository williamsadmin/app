-- Homestead: "Time Sensitive" notifications, a switch in
-- Home -> Account -> Notifications.
--
-- Run once in the Supabase SQL editor, after homestead-notifications.sql.
-- Safe to run again.
--
-- On: every Homestead notification is sent as Time Sensitive on iPhone (it
-- comes through Focus and stays at the top of the Lock Screen for a while),
-- and as the highest priority on Android. Off (the default): sent normally.
--
-- Also: every morning and evening notification is on by default, the
-- evening summary included (it used to start off). Choices people have
-- already saved are kept.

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
