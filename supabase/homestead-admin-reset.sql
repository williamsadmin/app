-- Reset account, from the Admin tab: takes an account back to how it was
-- just after the email was confirmed. The login (email and password) stays,
-- and so do their role and their phone's notification registration.
-- Everything else goes: their data in every app, username, friends, shares,
-- app choice and settings. Next time they open Home it starts the welcome
-- steps again from Choose your apps.
-- p_confirm must be their email address: the Admin tab makes you type it.
-- Run once in Supabase's SQL editor.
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

revoke all on function public.homestead_admin_reset_user(uuid, text) from public, anon;
grant execute on function public.homestead_admin_reset_user(uuid, text) to authenticated;

notify pgrst, 'reload schema';
