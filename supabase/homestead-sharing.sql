-- Sharing between people: which Keeper smallholding you use, and sharing Fuel
-- vehicles. Safe to run again.

-- ---------- KEEPER: the smallholding you use, saved on your account ----------
create table if not exists keeper_prefs (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  default_flock uuid,            -- the smallholding's owner: you, or someone who shared theirs
  updated_at timestamptz not null default now()
);
alter table keeper_prefs enable row level security;
drop policy if exists "keeper_prefs own row" on keeper_prefs;
create policy "keeper_prefs own row" on keeper_prefs for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------- FUEL: share a vehicle by email ----------
-- Whoever it's shared with sees its fill-ups and can log their own. Only the
-- person who added the vehicle can delete it or change who it's shared with.
create table if not exists fuel_vehicle_shares (
  id uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references fuel_vehicles(id) on delete cascade,
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  owner_email text,
  invited_email text not null check (invited_email = lower(invited_email)),
  accepted_user_id uuid references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (vehicle_id, invited_email)
);
alter table fuel_vehicle_shares enable row level security;

-- True if you added the vehicle or it's been shared with you.
create or replace function fuel_can_use(p_vehicle uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from fuel_vehicles v where v.id = p_vehicle and v.owner_id = auth.uid())
      or exists (select 1 from fuel_vehicle_shares s where s.vehicle_id = p_vehicle and s.accepted_user_id = auth.uid());
$$;
revoke all on function fuel_can_use(uuid) from public;
grant execute on function fuel_can_use(uuid) to authenticated;

drop policy if exists "fuel_vehicles own rows" on fuel_vehicles;
drop policy if exists "fuel_vehicles read" on fuel_vehicles;
drop policy if exists "fuel_vehicles add" on fuel_vehicles;
drop policy if exists "fuel_vehicles edit" on fuel_vehicles;
drop policy if exists "fuel_vehicles delete" on fuel_vehicles;
create policy "fuel_vehicles read" on fuel_vehicles for select using (fuel_can_use(id));
create policy "fuel_vehicles add" on fuel_vehicles for insert with check (owner_id = auth.uid());
create policy "fuel_vehicles edit" on fuel_vehicles for update using (fuel_can_use(id)) with check (fuel_can_use(id));
create policy "fuel_vehicles delete" on fuel_vehicles for delete using (owner_id = auth.uid());

drop policy if exists "fuel_fillups own rows" on fuel_fillups;
drop policy if exists "fuel_fillups read" on fuel_fillups;
drop policy if exists "fuel_fillups add" on fuel_fillups;
drop policy if exists "fuel_fillups edit" on fuel_fillups;
drop policy if exists "fuel_fillups delete" on fuel_fillups;
create policy "fuel_fillups read" on fuel_fillups for select using (fuel_can_use(vehicle_id));
create policy "fuel_fillups add" on fuel_fillups for insert with check (owner_id = auth.uid() and fuel_can_use(vehicle_id));
create policy "fuel_fillups edit" on fuel_fillups for update using (fuel_can_use(vehicle_id)) with check (fuel_can_use(vehicle_id));
create policy "fuel_fillups delete" on fuel_fillups for delete using (fuel_can_use(vehicle_id));

-- Who added a vehicle or logged a fill-up never changes on an edit.
create or replace function fuel_keep_owner() returns trigger language plpgsql as $$
begin
  new.owner_id := old.owner_id;
  return new;
end;
$$;
drop trigger if exists fuel_vehicles_keep_owner on fuel_vehicles;
create trigger fuel_vehicles_keep_owner before update on fuel_vehicles for each row execute function fuel_keep_owner();
drop trigger if exists fuel_fillups_keep_owner on fuel_fillups;
create trigger fuel_fillups_keep_owner before update on fuel_fillups for each row execute function fuel_keep_owner();

drop policy if exists "fuel shares owner" on fuel_vehicle_shares;
drop policy if exists "fuel shares see mine" on fuel_vehicle_shares;
drop policy if exists "fuel shares leave" on fuel_vehicle_shares;
-- The owner sees and removes shares. Adding one (only with a friend) is in
-- homestead-share.sql, with sharing from Home → Friends.
drop policy if exists "fuel shares owner view" on fuel_vehicle_shares;
drop policy if exists "fuel shares owner remove" on fuel_vehicle_shares;
create policy "fuel shares owner view" on fuel_vehicle_shares for select using (owner_id = auth.uid());
create policy "fuel shares owner remove" on fuel_vehicle_shares for delete using (owner_id = auth.uid());
create policy "fuel shares see mine" on fuel_vehicle_shares for select
  using (accepted_user_id = auth.uid() or invited_email = lower(auth.jwt() ->> 'email'));
create policy "fuel shares leave" on fuel_vehicle_shares for delete using (accepted_user_id = auth.uid());

-- Called when Fuel opens: vehicles shared with your email become yours to use.
create or replace function fuel_accept_shares()
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if auth.uid() is null then return 0; end if;
  update fuel_vehicle_shares set accepted_user_id = auth.uid()
   where accepted_user_id is null and invited_email = lower(auth.jwt() ->> 'email');
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function fuel_accept_shares() from public;
grant execute on function fuel_accept_shares() to authenticated;

notify pgrst, 'reload schema';
