-- Friends (Home → Friends). Run once in Supabase's SQL editor
-- (homestead-all.sql has this too).
--
-- Everyone can choose a username. You add a friend by typing their username
-- exactly (there's no searching or browsing), and they accept. Friends can
-- then be picked when sharing in the apps (a Gift list, a vehicle in Fuel,
-- a farm in Keeper), which share by email: so a friend's email is only
-- visible to the people who've accepted them.

-- Usernames: 3–20 lower-case letters, numbers, dots and underscores.
create table if not exists homestead_profiles (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  username text unique check (username ~ '^[a-z0-9][a-z0-9._]{2,19}$'),
  display_name text check (char_length(display_name) <= 40),
  updated_at timestamptz not null default now()
);
alter table homestead_profiles enable row level security;
-- Only your own: other people's are only seen through the functions below.
drop policy if exists "homestead_profiles own row" on homestead_profiles;
create policy "homestead_profiles own row" on homestead_profiles for all
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- Friendships: asked by requester, accepted by addressee. One per pair.
create table if not exists homestead_friends (
  id uuid primary key default gen_random_uuid(),
  requester uuid not null references auth.users(id) on delete cascade,
  addressee uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  check (requester <> addressee)
);
create unique index if not exists homestead_friends_pair
  on homestead_friends (least(requester, addressee), greatest(requester, addressee));
alter table homestead_friends enable row level security;
-- Both people can see it, and either can end it (decline, cancel, remove).
-- Asking and accepting go through the functions below.
drop policy if exists "homestead_friends read" on homestead_friends;
create policy "homestead_friends read" on homestead_friends for select
  using (auth.uid() in (requester, addressee));
drop policy if exists "homestead_friends end" on homestead_friends;
create policy "homestead_friends end" on homestead_friends for delete
  using (auth.uid() in (requester, addressee));

-- Ask someone to be your friend, by their exact username. If they've
-- already asked you, this accepts. Returns what happened.
create or replace function homestead_friend_request(p_username text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  f homestead_friends%rowtype;
begin
  if me is null then raise exception 'Log in first'; end if;
  if not exists (select 1 from homestead_profiles where user_id = me and username is not null) then
    raise exception 'Choose your own username first, so they know who''s asking';
  end if;
  select user_id into them from homestead_profiles
   where username = lower(trim(leading '@' from trim(p_username)));
  if them is null then raise exception 'No one has that username. Check the spelling with them'; end if;
  if them = me then raise exception 'That''s your own username'; end if;
  select * into f from homestead_friends
   where least(requester, addressee) = least(me, them) and greatest(requester, addressee) = greatest(me, them);
  if found then
    if f.status = 'accepted' then return 'already friends'; end if;
    if f.requester = me then return 'already asked'; end if;
    update homestead_friends set status = 'accepted', accepted_at = now() where id = f.id;
    return 'accepted';
  end if;
  insert into homestead_friends (requester, addressee) values (me, them);
  return 'asked';
end;
$$;
revoke all on function homestead_friend_request(text) from public, anon;
grant execute on function homestead_friend_request(text) to authenticated;

-- Accept a request someone sent you.
create or replace function homestead_friend_accept(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update homestead_friends set status = 'accepted', accepted_at = now()
   where id = p_id and addressee = auth.uid() and status = 'pending';
  if not found then raise exception 'That request has gone'; end if;
end;
$$;
revoke all on function homestead_friend_accept(uuid) from public, anon;
grant execute on function homestead_friend_accept(uuid) to authenticated;

-- Your friends and requests, with the other person's username and name.
-- Their email only once you're friends (it's what the apps share with).
create or replace function homestead_friends_list()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', f.id,
      'status', f.status,
      'direction', case when f.status = 'accepted' then null when f.requester = auth.uid() then 'out' else 'in' end,
      'username', p.username,
      'display_name', p.display_name,
      'email', case when f.status = 'accepted' then lower(u.email) end,
      'since', coalesce(f.accepted_at, f.created_at)
    ) order by f.status desc, lower(coalesce(p.display_name, p.username))), '[]'::jsonb)
    from homestead_friends f
    join auth.users u on u.id = case when f.requester = auth.uid() then f.addressee else f.requester end
    left join homestead_profiles p on p.user_id = u.id
   where auth.uid() in (f.requester, f.addressee)
$$;
revoke all on function homestead_friends_list() from public, anon;
grant execute on function homestead_friends_list() to authenticated;

-- So the apps see the new tables straight away.
notify pgrst, 'reload schema';
