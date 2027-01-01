-- Sharing through friends (Home → Friends). Safe to run again.
-- Run after homestead-friends.sql, homestead-sharing.sql, keeper/db-setup.sql
-- and gift/db-setup.sql (homestead-all.sql has it at the end).
--
-- You can only share a Keeper smallholding, a Fuel vehicle or an Occasions
-- list with someone who is your friend in Home. The database checks this,
-- so it holds for older versions of the apps too (which shared by typing an
-- email address): an email that isn't a friend's is refused. Shares made
-- before this keep working.

-- True if this email address belongs to one of your friends (accepted).
create or replace function homestead_is_friend_email(p_email text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from homestead_friends f
      join auth.users u on u.id = case when f.requester = auth.uid() then f.addressee else f.requester end
     where auth.uid() in (f.requester, f.addressee)
       and f.status = 'accepted'
       and lower(u.email) = lower(trim(p_email)));
$$;
revoke all on function homestead_is_friend_email(text) from public, anon;
grant execute on function homestead_is_friend_email(text) to authenticated;

-- ---------- Keeper: collaborators ----------
-- The owner still sees, changes and removes their shares; adding one now
-- needs the other person to be a friend.
drop policy if exists "collab owner manage" on collaborators;
drop policy if exists "collab owner view" on collaborators;
drop policy if exists "collab owner change" on collaborators;
drop policy if exists "collab owner remove" on collaborators;
drop policy if exists "collab owner share" on collaborators;
create policy "collab owner view" on collaborators for select using (owner_id = auth.uid());
create policy "collab owner change" on collaborators for update
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy "collab owner remove" on collaborators for delete using (owner_id = auth.uid());
create policy "collab owner share" on collaborators for insert
  with check (owner_id = auth.uid() and homestead_is_friend_email(invited_email));
-- Someone you've shared with can also leave.
drop policy if exists "collab member leave" on collaborators;
create policy "collab member leave" on collaborators for delete using (accepted_user_id = auth.uid());

-- ---------- Fuel: fuel_vehicle_shares ----------
drop policy if exists "fuel shares owner" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner view" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner remove" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner share" on fuel_vehicle_shares;
create policy "fuel shares owner view" on fuel_vehicle_shares for select using (owner_id = auth.uid());
create policy "fuel shares owner remove" on fuel_vehicle_shares for delete using (owner_id = auth.uid());
create policy "fuel shares owner share" on fuel_vehicle_shares for insert
  with check (owner_id = auth.uid()
    and exists (select 1 from fuel_vehicles v where v.id = vehicle_id and v.owner_id = auth.uid())
    and homestead_is_friend_email(invited_email));

-- ---------- Occasions: gift_list_members ----------
drop policy if exists "gift_list_members owner insert" on gift_list_members;
create policy "gift_list_members owner insert" on gift_list_members for insert
  with check (exists (select 1 from gift_lists l where l.id = list_id and l.owner_id = auth.uid())
    and homestead_is_friend_email(email));

-- ---------- What you share with a friend, both ways (now with Wishlists) ----------
-- What you and a friend share with each other, both ways: Occasions lists,
-- Fuel vehicles, Keeper smallholdings and Wishlists. Shown in the warning before
-- removing them, and in Share.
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
  -- Wishlists sent to each other
  select out || coalesce(jsonb_agg(jsonb_build_object('app', 'Wishlists', 'name', w.title, 'yours', w.owner_id = me) order by w.title), '[]')
    into out
    from wishlists w join wishlist_followers wf on wf.list_id = w.id
   where (w.owner_id = me and wf.user_id = them) or (w.owner_id = them and wf.user_id = me);
  return out;
end;
$$;
revoke all on function homestead_friend_shared(uuid) from public, anon;
grant execute on function homestead_friend_shared(uuid) to authenticated;

-- ---------- What Home → Friends shows for one friend ----------
-- Your smallholding, vehicles, lists and wishlists, and whether each is
-- shared with them; and what they share with you.
create or replace function homestead_share_options(p_friend uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  their_email text;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_friend and me in (requester, addressee) and status = 'accepted';
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into their_email from auth.users where id = them;
  return jsonb_build_object(
    'keeper', (select c.role from collaborators c
                where c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them)
                order by c.created_at limit 1),
    'fuel', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name,
               'shared', exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = v.id
                                  and (s.invited_email = their_email or s.accepted_user_id = them)))
               order by lower(v.name)), '[]'::jsonb)
               from fuel_vehicles v where v.owner_id = me),
    'occasions', (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'name', l.name,
               'shared', exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = their_email))
               order by l.occasion_date nulls last, lower(l.name)), '[]'::jsonb)
               from gift_lists l where l.owner_id = me),
    'wishlists', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'name', w.title,
               'shared', exists (select 1 from wishlist_followers wf where wf.list_id = w.id and wf.user_id = them))
               order by w.occasion_date nulls last, lower(w.title)), '[]'::jsonb)
               from wishlists w where w.owner_id = me),
    'theirs', (select coalesce(jsonb_agg(x), '[]'::jsonb)
                 from jsonb_array_elements(homestead_friend_shared(p_friend)) x
                where not (x ->> 'yours')::boolean));
end;
$$;
revoke all on function homestead_share_options(uuid) from public, anon;
grant execute on function homestead_share_options(uuid) to authenticated;

-- Share something with a friend, or stop. p_app: 'keeper' (p_item unused;
-- p_role 'viewer' or 'editor'), 'fuel' (a vehicle), 'occasions' (a list) or
-- 'wishlist' (sends a wishlist, so it shows in their Wishlists).
-- p_role null stops sharing it. Only your own things, only with friends.
create or replace function homestead_share_set(p_friend uuid, p_app text, p_item uuid, p_role text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  my_email text;
  their_email text;
begin
  select case when requester = me then addressee else requester end into them
    from homestead_friends where id = p_friend and me in (requester, addressee) and status = 'accepted';
  if them is null then raise exception 'They''re not in your friends any more'; end if;
  select lower(email) into my_email from auth.users where id = me;
  select lower(email) into their_email from auth.users where id = them;

  if p_app = 'keeper' then
    if p_role is null then
      delete from collaborators
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      -- If they were looking at your smallholding, Keeper opens theirs again.
      update keeper_prefs set default_flock = user_id, updated_at = now()
       where user_id = them and default_flock = me;
    elsif p_role in ('viewer', 'editor') then
      update collaborators set role = p_role
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      if not found then
        -- They accept it themselves when they next open Keeper.
        insert into collaborators (owner_id, invited_email, role, status)
        values (me, their_email, p_role, 'pending');
      end if;
    else
      raise exception 'Choose "Can view" or "Can edit"';
    end if;

  elsif p_app = 'fuel' then
    if not exists (select 1 from fuel_vehicles where id = p_item and owner_id = me) then
      raise exception 'Only the person who added a vehicle can share it';
    end if;
    if p_role is null then
      delete from fuel_vehicle_shares
       where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them);
    elsif not exists (select 1 from fuel_vehicle_shares
                       where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them)) then
      insert into fuel_vehicle_shares (vehicle_id, owner_id, owner_email, invited_email)
      values (p_item, me, my_email, their_email);
    end if;

  elsif p_app = 'occasions' then
    if not exists (select 1 from gift_lists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a list can share it';
    end if;
    if p_role is null then
      delete from gift_list_members where list_id = p_item and email = their_email;
    else
      insert into gift_list_members (list_id, email, added_by)
      values (p_item, their_email, me)
      on conflict (list_id, email) do nothing;
    end if;

  elsif p_app = 'wishlist' then
    if not exists (select 1 from wishlists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a wishlist can send it';
    end if;
    if p_role is null then
      delete from wishlist_followers where list_id = p_item and user_id = them;
    else
      insert into wishlist_followers (list_id, user_id) values (p_item, them) on conflict do nothing;
    end if;

  else
    raise exception 'Unknown app';
  end if;
end;
$$;
revoke all on function homestead_share_set(uuid, text, uuid, text) from public, anon;
grant execute on function homestead_share_set(uuid, text, uuid, text) to authenticated;

notify pgrst, 'reload schema';
