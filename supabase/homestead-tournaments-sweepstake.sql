-- Homestead: sweepstakes in Tournaments. Run once in Supabase's SQL editor,
-- after homestead-tournaments.sql (homestead-all.sql has this too). Safe to
-- run again.
--
-- A sweepstake is for a big competition someone else runs (a World Cup, the
-- Six Nations, the Grand National): the organiser lists the teams, and the
-- draw shares them out at random between everyone playing. With more teams
-- than players, people get more than one: either all the teams are shared
-- out (some may get one more than others), or everyone gets the same number
-- and the rest aren't drawn. As teams go out, the organiser or treasurer
-- marks them out (and the winner), so everyone sees who's still in.
-- Money: per player, or per team drawn.

alter table tournaments add column if not exists format text not null default 'league';
alter table tournaments add column if not exists draw_mode text not null default 'all';
alter table tournaments add column if not exists teams_each int;
alter table tournaments add column if not exists drawn_at timestamptz;
alter table tournaments drop constraint if exists tournaments_format_check;
alter table tournaments add constraint tournaments_format_check check (format in ('league', 'sweepstake'));
alter table tournaments drop constraint if exists tournaments_draw_mode_check;
alter table tournaments add constraint tournaments_draw_mode_check check (draw_mode in ('all', 'even'));
alter table tournaments drop constraint if exists tournaments_teams_each_check;
alter table tournaments add constraint tournaments_teams_each_check check (teams_each is null or teams_each between 1 and 200);
alter table tournaments drop constraint if exists tournaments_fee_per_check;
alter table tournaments add constraint tournaments_fee_per_check check (fee_per in ('match', 'week', 'once', 'none', 'team'));

create table if not exists tournament_teams (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references tournaments(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 60),
  owner_id uuid references auth.users(id) on delete set null,
  status text not null default 'in' check (status in ('in', 'out', 'winner')),
  stage text check (char_length(stage) <= 40),
  out_at timestamptz,
  sort int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists tournament_teams_t on tournament_teams (tournament_id);
create unique index if not exists tournament_teams_name on tournament_teams (tournament_id, lower(btrim(name)));

alter table tournament_teams enable row level security;
drop policy if exists "tournament_teams read" on tournament_teams;
create policy "tournament_teams read" on tournament_teams for select using (tournament_role(tournament_id) is not null);
-- The organiser adds, renames, removes and (if they need to) moves teams.
-- Marking them out goes through tournament_team_status below.
drop policy if exists "tournament_teams add" on tournament_teams;
create policy "tournament_teams add" on tournament_teams for insert with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_teams change" on tournament_teams;
create policy "tournament_teams change" on tournament_teams for update
  using (tournament_role(tournament_id) = 'organiser') with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_teams remove" on tournament_teams;
create policy "tournament_teams remove" on tournament_teams for delete using (tournament_role(tournament_id) = 'organiser');

-- The draw: everyone playing gets teams at random. Can be done again until
-- a team is out.
create or replace function tournament_draw(p_t uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  t tournaments%rowtype;
  ps uuid[]; ts uuid[];
  np int; nt int; each int; i int; drawn int := 0;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can do the draw'; end if;
  select * into t from tournaments where id = p_t;
  if t.format <> 'sweepstake' then raise exception 'This isn''t a sweepstake'; end if;
  if exists (select 1 from tournament_teams where tournament_id = p_t and status <> 'in') then
    raise exception 'Some teams are already out, so the draw can''t be done again';
  end if;
  select array_agg(user_id order by random()) into ps from tournament_members where tournament_id = p_t and plays;
  select array_agg(id order by random()) into ts from tournament_teams where tournament_id = p_t;
  np := coalesce(array_length(ps, 1), 0);
  nt := coalesce(array_length(ts, 1), 0);
  if np < 1 then raise exception 'Nobody is in the draw yet'; end if;
  if nt < np then raise exception 'There are % teams for % players. Add more teams, so everyone gets at least one', nt, np; end if;
  each := case when t.draw_mode = 'even' then least(coalesce(t.teams_each, nt / np), nt / np) else null end;
  update tournament_teams set owner_id = null where tournament_id = p_t;
  for i in 1..nt loop
    exit when each is not null and i > each * np;
    update tournament_teams set owner_id = ps[((i - 1) % np) + 1] where id = ts[i];
    drawn := drawn + 1;
  end loop;
  update tournaments set drawn_at = now() where id = p_t;
  return drawn;
end;
$$;
revoke all on function tournament_draw(uuid) from public, anon;
grant execute on function tournament_draw(uuid) to authenticated;

-- A team is still in, out (at which stage), or the winner. The organiser
-- or the treasurer can do this. One winner at a time.
create or replace function tournament_team_status(p_team uuid, p_status text, p_stage text default null)
returns void language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  select tournament_id into tid from tournament_teams where id = p_team;
  if tid is null then raise exception 'That team has gone'; end if;
  if coalesce(tournament_role(tid), '') not in ('organiser', 'treasurer') then raise exception 'Only the organiser or treasurer can update this'; end if;
  if p_status not in ('in', 'out', 'winner') then raise exception 'Unknown status'; end if;
  if p_status = 'winner' then
    update tournament_teams set status = 'out', stage = 'Final', out_at = now() where tournament_id = tid and status = 'winner' and id <> p_team;
  end if;
  update tournament_teams set status = p_status,
         stage = case when p_status = 'out' then left(nullif(btrim(p_stage), ''), 40) end,
         out_at = case when p_status = 'in' then null else coalesce(out_at, now()) end
   where id = p_team;
end;
$$;
revoke all on function tournament_team_status(uuid, text, text) from public, anon;
grant execute on function tournament_team_status(uuid, text, text) to authenticated;

-- The invite link's preview, now with the kind of tournament.
create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit, 'format', t.format,
           'teams', (select count(*) from tournament_teams x where x.tournament_id = t.id),
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

-- Leaving: games still to play are taken off, and teams go back in the hat.
create or replace function tournament_remove_member(p_t uuid, p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_user <> auth.uid() and tournament_role(p_t) is distinct from 'organiser' then
    raise exception 'Only the organiser can remove people';
  end if;
  if exists (select 1 from tournaments where id = p_t and owner_id = p_user) then
    raise exception 'The organiser can''t leave. Delete the tournament instead';
  end if;
  delete from tournament_matches where tournament_id = p_t and status in ('to_play', 'submitted', 'disputed') and p_user in (home_id, away_id);
  update tournament_teams set owner_id = null where tournament_id = p_t and owner_id = p_user;
  delete from tournament_members where tournament_id = p_t and user_id = p_user;
end;
$$;
revoke all on function tournament_remove_member(uuid, uuid) from public, anon;
grant execute on function tournament_remove_member(uuid, uuid) to authenticated;

notify pgrst, 'reload schema';
