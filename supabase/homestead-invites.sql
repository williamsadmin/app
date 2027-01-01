-- Homestead: accept or decline. Run once in Supabase's SQL editor, after
-- homestead-share.sql and homestead-tournaments.sql (homestead-all.sql has
-- this too). Safe to run again.
--
-- Sharing something with a friend (your smallholding, a vehicle, an
-- Occasions list, a wishlist) or adding them to a tournament now sends them
-- an invite. Nothing is shared, and they're not in the tournament, until
-- they accept it (in Home, or in Tournaments). Declining just removes it.
-- What's already shared stays as it is.

create table if not exists homestead_invites (
  id uuid primary key default gen_random_uuid(),
  from_user uuid not null references auth.users(id) on delete cascade,
  to_user uuid not null references auth.users(id) on delete cascade,
  app text not null check (app in ('keeper', 'fuel', 'occasions', 'wishlist', 'tournament')),
  item_id uuid,
  role text check (role in ('viewer', 'editor')),
  created_at timestamptz not null default now(),
  check (from_user <> to_user)
);
create unique index if not exists homestead_invites_one
  on homestead_invites (from_user, to_user, app, coalesce(item_id, '00000000-0000-0000-0000-000000000000'::uuid));
create index if not exists homestead_invites_to on homestead_invites (to_user);

-- Both people can see it; it's only made, answered or taken back through
-- the functions below.
alter table homestead_invites enable row level security;
drop policy if exists "homestead_invites read" on homestead_invites;
create policy "homestead_invites read" on homestead_invites for select
  using (auth.uid() in (from_user, to_user));
revoke insert, update, delete on homestead_invites from anon, authenticated;
grant select on homestead_invites to authenticated;

-- No longer friends (removed or blocked): invites between them go too.
create or replace function homestead_invites_unfriend() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' or new.status is distinct from 'accepted' then
    delete from homestead_invites
     where (from_user = old.requester and to_user = old.addressee)
        or (from_user = old.addressee and to_user = old.requester);
  end if;
  return null;
end;
$$;
drop trigger if exists homestead_friends_invites on homestead_friends;
create trigger homestead_friends_invites after delete or update on homestead_friends
  for each row execute function homestead_invites_unfriend();

-- Is there an accepted friendship between two people?
create or replace function homestead_are_friends(p_a uuid, p_b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from homestead_friends f where f.status = 'accepted'
                  and ((f.requester = p_a and f.addressee = p_b) or (f.requester = p_b and f.addressee = p_a)))
$$;
revoke all on function homestead_are_friends(uuid, uuid) from public, anon, authenticated;

-- What an invite is for, in words ('' when it's gone).
create or replace function homestead_invite_item(p_app text, p_item uuid)
returns text language sql stable security definer set search_path = public as $$
  select case p_app
    when 'keeper' then 'smallholding'
    when 'fuel' then (select name from fuel_vehicles where id = p_item)
    when 'occasions' then (select name from gift_lists where id = p_item)
    when 'wishlist' then (select title from wishlists where id = p_item)
    when 'tournament' then (select name from tournaments where id = p_item)
  end
$$;
revoke all on function homestead_invite_item(text, uuid) from public, anon, authenticated;

-- Invites waiting for you, newest first.
create or replace function homestead_invites_mine()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', i.id, 'app', i.app, 'item_id', i.item_id, 'role', i.role,
      'item', homestead_invite_item(i.app, i.item_id),
      'from', coalesce(nullif(btrim(p.display_name), ''), p.username, 'Someone'),
      'created_at', i.created_at) order by i.created_at desc), '[]'::jsonb)
    from homestead_invites i
    left join homestead_profiles p on p.user_id = i.from_user
   where i.to_user = auth.uid() and homestead_invite_item(i.app, i.item_id) is not null
$$;
revoke all on function homestead_invites_mine() from public, anon;
grant execute on function homestead_invites_mine() to authenticated;

-- Accept (p_accept) or decline an invite sent to you. Returns the app.
create or replace function homestead_invite_answer(p_id uuid, p_accept boolean)
returns text language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  inv homestead_invites%rowtype;
  my_email text;
  owner_email text;
begin
  delete from homestead_invites where id = p_id and to_user = me returning * into inv;
  if inv.id is null then raise exception 'That invite has gone (they may have taken it back)'; end if;
  if not p_accept then return inv.app; end if;
  if homestead_invite_item(inv.app, inv.item_id) is null then raise exception 'That isn''t there any more'; end if;
  select lower(email) into my_email from auth.users where id = me;

  if inv.app = 'tournament' then
    if not exists (select 1 from tournaments where id = inv.item_id and owner_id = inv.from_user) then
      raise exception 'That tournament has gone';
    end if;
    insert into tournament_members (tournament_id, user_id) values (inv.item_id, me) on conflict do nothing;
    perform tournament_turn_on(me);
    return inv.app;
  end if;

  if not homestead_are_friends(me, inv.from_user) then raise exception 'You''re not friends any more'; end if;
  if inv.app = 'keeper' then
    if not exists (select 1 from collaborators where owner_id = inv.from_user
                    and (lower(invited_email) = my_email or accepted_user_id = me)) then
      insert into collaborators (owner_id, invited_email, role, status)
      values (inv.from_user, my_email, coalesce(inv.role, 'viewer'), 'pending');
    end if;
  elsif inv.app = 'fuel' then
    if not exists (select 1 from fuel_vehicles where id = inv.item_id and owner_id = inv.from_user) then raise exception 'That vehicle has gone'; end if;
    select lower(email) into owner_email from auth.users where id = inv.from_user;
    if not exists (select 1 from fuel_vehicle_shares where vehicle_id = inv.item_id
                    and (invited_email = my_email or accepted_user_id = me)) then
      insert into fuel_vehicle_shares (vehicle_id, owner_id, owner_email, invited_email, accepted_user_id)
      values (inv.item_id, inv.from_user, owner_email, my_email, me);
    end if;
  elsif inv.app = 'occasions' then
    if not exists (select 1 from gift_lists where id = inv.item_id and owner_id = inv.from_user) then raise exception 'That list has gone'; end if;
    insert into gift_list_members (list_id, email, added_by) values (inv.item_id, my_email, inv.from_user)
    on conflict (list_id, email) do nothing;
  elsif inv.app = 'wishlist' then
    if not exists (select 1 from wishlists where id = inv.item_id and owner_id = inv.from_user) then raise exception 'That wishlist has gone'; end if;
    insert into wishlist_followers (list_id, user_id) values (inv.item_id, me) on conflict do nothing;
  end if;
  return inv.app;
end;
$$;
revoke all on function homestead_invite_answer(uuid, boolean) from public, anon;
grant execute on function homestead_invite_answer(uuid, boolean) to authenticated;

-- Take back an invite you sent.
create or replace function homestead_invite_cancel(p_id uuid)
returns void language sql security definer set search_path = public as $$
  delete from homestead_invites where id = p_id and from_user = auth.uid()
$$;
revoke all on function homestead_invite_cancel(uuid) from public, anon;
grant execute on function homestead_invite_cancel(uuid) to authenticated;

-- ---------- Home → Friends → Share ----------
-- As before, plus 'invited' (sent, not accepted yet) on each thing, and
-- keeper_invited for the smallholding.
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
    'keeper', coalesce(
               (select c.role from collaborators c
                 where c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them)
                 order by c.created_at limit 1),
               (select i.role from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'keeper')),
    'keeper_invited', not exists (select 1 from collaborators c
                 where c.owner_id = me and (lower(c.invited_email) = their_email or c.accepted_user_id = them))
               and exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'keeper'),
    'fuel', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name,
               'shared', exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = v.id
                                  and (s.invited_email = their_email or s.accepted_user_id = them)),
               'invited', exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'fuel' and i.item_id = v.id))
               order by lower(v.name)), '[]'::jsonb)
               from fuel_vehicles v where v.owner_id = me),
    'occasions', (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'name', l.name,
               'shared', exists (select 1 from gift_list_members m where m.list_id = l.id and m.email = their_email),
               'invited', exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'occasions' and i.item_id = l.id))
               order by l.occasion_date nulls last, lower(l.name)), '[]'::jsonb)
               from gift_lists l where l.owner_id = me),
    'wishlists', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'name', w.title,
               'shared', exists (select 1 from wishlist_followers wf where wf.list_id = w.id and wf.user_id = them),
               'invited', exists (select 1 from homestead_invites i where i.from_user = me and i.to_user = them and i.app = 'wishlist' and i.item_id = w.id))
               order by w.occasion_date nulls last, lower(w.title)), '[]'::jsonb)
               from wishlists w where w.owner_id = me),
    'theirs', (select coalesce(jsonb_agg(x), '[]'::jsonb)
                 from jsonb_array_elements(homestead_friend_shared(p_friend)) x
                where not (x ->> 'yours')::boolean));
end;
$$;
revoke all on function homestead_share_options(uuid) from public, anon;
grant execute on function homestead_share_options(uuid) to authenticated;

-- Share something with a friend (sends an invite), or stop (also takes
-- back an invite not answered yet). p_app: 'keeper' (p_role 'viewer' or
-- 'editor'), 'fuel', 'occasions' or 'wishlist' (p_item: which one).
-- p_role null stops. Returns 'invited', 'changed' or 'stopped'.
drop function if exists homestead_share_set(uuid, text, uuid, text);
create or replace function homestead_share_set(p_friend uuid, p_app text, p_item uuid, p_role text)
returns text
language plpgsql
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

  if p_app = 'keeper' then
    if p_role is null then
      delete from collaborators
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      update keeper_prefs set default_flock = user_id, updated_at = now()
       where user_id = them and default_flock = me;
    elsif p_role in ('viewer', 'editor') then
      update collaborators set role = p_role
       where owner_id = me and (lower(invited_email) = their_email or accepted_user_id = them);
      if found then return 'changed'; end if;
      insert into homestead_invites (from_user, to_user, app, role) values (me, them, 'keeper', p_role)
      on conflict (from_user, to_user, app, coalesce(item_id, '00000000-0000-0000-0000-000000000000'::uuid))
      do update set role = excluded.role;
      return 'invited';
    else
      raise exception 'Choose "Can view" or "Can edit"';
    end if;

  elsif p_app in ('fuel', 'occasions', 'wishlist') then
    if p_app = 'fuel' and not exists (select 1 from fuel_vehicles where id = p_item and owner_id = me) then
      raise exception 'Only the person who added a vehicle can share it';
    elsif p_app = 'occasions' and not exists (select 1 from gift_lists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a list can share it';
    elsif p_app = 'wishlist' and not exists (select 1 from wishlists where id = p_item and owner_id = me) then
      raise exception 'Only the person who made a wishlist can send it';
    end if;
    if p_role is null then
      if p_app = 'fuel' then
        delete from fuel_vehicle_shares where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them);
      elsif p_app = 'occasions' then
        delete from gift_list_members where list_id = p_item and email = their_email;
      else
        delete from wishlist_followers where list_id = p_item and user_id = them;
      end if;
    else
      if (p_app = 'fuel' and exists (select 1 from fuel_vehicle_shares where vehicle_id = p_item and (invited_email = their_email or accepted_user_id = them)))
         or (p_app = 'occasions' and exists (select 1 from gift_list_members where list_id = p_item and email = their_email))
         or (p_app = 'wishlist' and exists (select 1 from wishlist_followers where list_id = p_item and user_id = them)) then
        return 'changed';
      end if;
      insert into homestead_invites (from_user, to_user, app, item_id) values (me, them, p_app, p_item)
      on conflict do nothing;
      return 'invited';
    end if;

  else
    raise exception 'Unknown app';
  end if;
  delete from homestead_invites where from_user = me and to_user = them and app = p_app
     and item_id is not distinct from (case when p_app = 'keeper' then null else p_item end);
  return 'stopped';
end;
$$;
revoke all on function homestead_share_set(uuid, text, uuid, text) from public, anon;
grant execute on function homestead_share_set(uuid, text, uuid, text) to authenticated;

-- ---------- Tournaments ----------
-- Adding a friend sends them an invite; they're in once they accept.
create or replace function tournament_add_friend(p_t uuid, p_friendship uuid)
returns void language plpgsql security definer set search_path = public as $$
declare other uuid;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can add people'; end if;
  select case when f.requester = auth.uid() then f.addressee else f.requester end into other
    from homestead_friends f where f.id = p_friendship and f.status = 'accepted' and auth.uid() in (f.requester, f.addressee);
  if other is null then raise exception 'They''re not your friend in Homestead'; end if;
  if exists (select 1 from tournament_members where tournament_id = p_t and user_id = other) then return; end if;
  insert into homestead_invites (from_user, to_user, app, item_id) values (auth.uid(), other, 'tournament', p_t)
  on conflict do nothing;
end;
$$;
revoke all on function tournament_add_friend(uuid, uuid) from public, anon;
grant execute on function tournament_add_friend(uuid, uuid) to authenticated;

-- Who's been invited to a tournament and not answered yet (for the organiser).
create or replace function tournament_invited(p_t uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if tournament_role(p_t) is distinct from 'organiser' then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'user_id', i.to_user,
           'name', tournament_person(i.to_user), 'username', p.username) order by i.created_at)
      from homestead_invites i left join homestead_profiles p on p.user_id = i.to_user
     where i.app = 'tournament' and i.item_id = p_t), '[]'::jsonb);
end;
$$;
revoke all on function tournament_invited(uuid) from public, anon;
grant execute on function tournament_invited(uuid) to authenticated;

-- A tournament that's deleted takes its invites with it.
create or replace function tournament_drop_invites() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from homestead_invites where app = 'tournament' and item_id = old.id;
  return null;
end;
$$;
drop trigger if exists tournaments_drop_invites on tournaments;
create trigger tournaments_drop_invites after delete on tournaments
  for each row execute function tournament_drop_invites();

notify pgrst, 'reload schema';
