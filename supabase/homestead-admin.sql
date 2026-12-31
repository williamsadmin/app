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
