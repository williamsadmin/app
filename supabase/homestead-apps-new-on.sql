-- Homestead: new apps start on for everyone. Run once in Supabase's SQL
-- editor (homestead-all.sql has this too). Safe to run again.
--
-- Tournaments started off for everyone. This turns it on for every account,
-- current and new, like the other apps. Anyone can still turn it off in
-- Account → Your apps.
--
-- For future apps: add the column with "default true", and keep
-- homestead_app_on's fallback at true, so they're on for everyone too.

alter table homestead_apps alter column tournaments set default true;
update homestead_apps set tournaments = true, updated_at = now() where not tournaments;

create or replace function homestead_app_on(p_user uuid, p_app text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case p_app when 'keeper' then a.keeper when 'fuel' then a.fuel
                      when 'todo' then a.todo when 'gift' then a.gift
                      when 'wishlist' then a.wishlist when 'tournaments' then a.tournaments end
      from homestead_apps a where a.user_id = p_user), true)
$$;
revoke all on function homestead_app_on(uuid, text) from public, anon, authenticated;

notify pgrst, 'reload schema';
