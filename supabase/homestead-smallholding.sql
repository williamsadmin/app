-- Says "smallholding" rather than "farm" in the warning before removing a
-- friend. Run once in Supabase's SQL editor (homestead-friends.sql and
-- homestead-all.sql have it too).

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
