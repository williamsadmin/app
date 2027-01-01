-- Friends (Home → Friends). Run once in Supabase's SQL editor
-- (homestead-all.sql has this too).
--
-- Everyone can choose a username. You add a friend by typing their username
-- exactly (there's no searching or browsing), and they accept. Friends can
-- then be picked when sharing in the apps (an Occasions list, a vehicle in
-- Fuel, a smallholding in Keeper), which share by email: so a friend's email is only
-- visible to the people who've accepted them. Removing a friend stops
-- everything shared between you.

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
-- Both people can see it, and either can decline or cancel a request.
-- Asking, accepting and removing a friend go through the functions below
-- (removing also stops everything shared between you).
drop policy if exists "homestead_friends read" on homestead_friends;
create policy "homestead_friends read" on homestead_friends for select
  using (auth.uid() in (requester, addressee));
drop policy if exists "homestead_friends end" on homestead_friends;
create policy "homestead_friends end" on homestead_friends for delete
  using (auth.uid() in (requester, addressee) and status = 'pending');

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

-- What you and a friend share with each other, both ways: Occasions lists,
-- Fuel vehicles and Keeper smallholdings. Shown in the warning before removing them.
create or replace function homestead_friend_shared(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  my_email text;
  their_email text;
  out jsonb := '[]'::jsonb;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_id and me in (requester, addressee);
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into my_email from auth.users where id = me;
  select lower(email) into their_email from auth.users where id = them;
  -- Occasions lists
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Occasions', 'name', l.name, 'yours', l.owner_id = me) order by l.name), '[]')
    into out
    from gift_lists l
   where exists (select 1 from gift_list_members m where m.list_id = l.id
                  and ((l.owner_id = me and m.email = their_email) or (l.owner_id = them and m.email = my_email)));
  -- Fuel vehicles
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Fuel', 'name', v.name, 'yours', v.owner_id = me) order by v.name), '[]')
    into out
    from fuel_vehicles v
   where exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = v.id
                  and ((v.owner_id = me and (s.invited_email = their_email or s.accepted_user_id = them))
                    or (v.owner_id = them and (s.invited_email = my_email or s.accepted_user_id = me))));
  -- Keeper smallholdings
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Keeper', 'name', case when c.owner_id = me then 'Your smallholding' else 'Their smallholding' end, 'yours', c.owner_id = me)), '[]')
    into out
    from collaborators c
   where (c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them))
      or (c.owner_id = them and (lower(c.invited_email) = my_email or c.accepted_user_id = me));
  return out;
end;
$$;
revoke all on function homestead_friend_shared(uuid) from public, anon;
grant execute on function homestead_friend_shared(uuid) to authenticated;

-- Remove a friend, and stop everything shared between you, both ways:
-- they're taken off your Occasions lists, vehicles and smallholding, and you off
-- theirs. Nothing else is deleted: lists, vehicles, fill-ups and smallholding
-- records stay with whoever made them.
create or replace function homestead_friend_remove(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  my_email text;
  their_email text;
  stopped jsonb;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_id and me in (requester, addressee);
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  stopped := homestead_friend_shared(p_id);
  select lower(email) into my_email from auth.users where id = me;
  select lower(email) into their_email from auth.users where id = them;
  delete from gift_list_members m using gift_lists l
   where m.list_id = l.id
     and ((l.owner_id = me and m.email = their_email) or (l.owner_id = them and m.email = my_email));
  delete from fuel_vehicle_shares s using fuel_vehicles v
   where s.vehicle_id = v.id
     and ((v.owner_id = me and (s.invited_email = their_email or s.accepted_user_id = them))
       or (v.owner_id = them and (s.invited_email = my_email or s.accepted_user_id = me)));
  delete from collaborators c
   where (c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them))
      or (c.owner_id = them and (lower(c.invited_email) = my_email or c.accepted_user_id = me));
  -- Whoever was using the other's smallholding in Keeper goes back to their own.
  update keeper_prefs set default_flock = user_id, updated_at = now()
   where (user_id = them and default_flock = me) or (user_id = me and default_flock = them);
  -- Wishlists each has sent the other stop showing in their Wishlists.
  delete from wishlist_followers wf using wishlists w
   where wf.list_id = w.id
     and ((w.owner_id = me and wf.user_id = them)
       or (w.owner_id = them and wf.user_id = me));
  delete from homestead_friends where id = p_id;
  return stopped;
end;
$$;
revoke all on function homestead_friend_remove(uuid) from public, anon;
grant execute on function homestead_friend_remove(uuid) to authenticated;

-- So the apps see the new tables straight away.
notify pgrst, 'reload schema';
