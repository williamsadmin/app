-- Security fixes from the January 2027 review. Safe to run again.
-- Run after keeper/db-setup.sql and gift/db-setup.sql (homestead-all.sql has
-- it at the end).

-- ---------- 1. KEEPER SHARING (collaborators) ----------
-- An invited person could change owner_id or role on their invite and get
-- into someone else's smallholding. Now:
--  * owner_id never changes once a row exists;
--  * only the owner can change the role or the email invited;
--  * only the person invited can accept, and only for themselves: nobody
--    can put someone else's account on an invite (not even the owner), so a
--    share always means the other person really accepted it.
-- The SQL editor and server jobs (no logged-in user) aren't limited.
create or replace function public.collaborators_guard()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'INSERT' then
    if new.accepted_user_id is not null or new.status is distinct from 'pending' then
      raise exception 'A new invite has to be accepted by the person invited';
    end if;
    return new;
  end if;
  if new.owner_id is distinct from old.owner_id then
    raise exception 'Who a smallholding belongs to can''t be changed';
  end if;
  if auth.uid() = old.owner_id then
    if new.accepted_user_id is not null and new.accepted_user_id is distinct from old.accepted_user_id then
      raise exception 'Only the person invited can accept';
    end if;
  else
    if new.role is distinct from old.role or new.invited_email is distinct from old.invited_email then
      raise exception 'Only the owner can change this';
    end if;
    if new.accepted_user_id is not null and new.accepted_user_id is distinct from auth.uid() then
      raise exception 'You can only accept an invite for yourself';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists collaborators_guard on public.collaborators;
create trigger collaborators_guard before insert or update on public.collaborators
  for each row execute function public.collaborators_guard();

-- Invites are matched on the login email (from Supabase Auth, which the
-- person can't just type in), not profiles.email (which they can edit).
drop policy if exists "collab invitee view" on public.collaborators;
create policy "collab invitee view" on public.collaborators for select
  using (lower(invited_email) = lower(auth.jwt() ->> 'email'));
drop policy if exists "collab invitee accept" on public.collaborators;
create policy "collab invitee accept" on public.collaborators for update
  using (lower(invited_email) = lower(auth.jwt() ->> 'email'))
  with check (lower(invited_email) = lower(auth.jwt() ->> 'email'));
-- Someone who has accepted still sees their share if they change their email.
drop policy if exists "collab member view" on public.collaborators;
create policy "collab member view" on public.collaborators for select
  using (accepted_user_id = auth.uid());

-- ---------- 2. PROFILES (Keeper's copy of each login email) ----------
-- Was readable by every logged-in user. Keeper only needs your own row and
-- the owners of smallholdings shared with you (to label them), which is
-- exactly has_flock_access(id). It checks collaborators as the database
-- itself, so profiles and collaborators don't call each other's policies.
-- Because only the person invited can accept (above), nobody can see a
-- stranger's email by putting that person on one of their own invites.
drop policy if exists "profiles readable" on public.profiles;
drop policy if exists "profiles own or shared" on public.profiles;
create policy "profiles own or shared" on public.profiles for select
  using (has_flock_access(id));
-- Your row can only hold your real login email.
drop policy if exists "profiles self update" on public.profiles;
create policy "profiles self update" on public.profiles for update
  using (id = auth.uid())
  with check (id = auth.uid() and lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));
drop policy if exists "profiles self insert" on public.profiles;
create policy "profiles self insert" on public.profiles for insert
  with check (id = auth.uid() and lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));

-- ---------- 3. OCCASIONS (gift_items) ----------
-- The check compared list_id with itself (always true), so a present could
-- be filed under a person on another list. It now has to be this list's.
drop policy if exists "gift_items shared" on public.gift_items;
create policy "gift_items shared" on public.gift_items for all
  using (gift_can_access(list_id))
  with check (
    gift_can_access(list_id)
    and exists (select 1 from gift_people p where p.id = gift_items.person_id and p.list_id = gift_items.list_id)
  );

notify pgrst, 'reload schema';
