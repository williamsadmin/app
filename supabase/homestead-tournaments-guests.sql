-- Homestead: guests in sweepstakes. Run once in Supabase's SQL editor,
-- after homestead-tournaments-sweepstake.sql (homestead-all.sql has this
-- too). Safe to run again.
--
-- The organiser can put people in who don't use the app (a grandma, say),
-- with just a name. They're in the draw like anyone else, and the treasurer
-- ticks off what they've paid. Only people in the tournament see the names.

create table if not exists tournament_guests (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references tournaments(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 40),
  plays boolean not null default true,
  added_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists tournament_guests_t on tournament_guests (tournament_id);

alter table tournament_guests enable row level security;
drop policy if exists "tournament_guests read" on tournament_guests;
create policy "tournament_guests read" on tournament_guests for select using (tournament_role(tournament_id) is not null);
drop policy if exists "tournament_guests add" on tournament_guests;
create policy "tournament_guests add" on tournament_guests for insert with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_guests change" on tournament_guests;
create policy "tournament_guests change" on tournament_guests for update
  using (tournament_role(tournament_id) = 'organiser') with check (tournament_role(tournament_id) = 'organiser');
drop policy if exists "tournament_guests remove" on tournament_guests;
create policy "tournament_guests remove" on tournament_guests for delete using (tournament_role(tournament_id) = 'organiser');

-- A team can be a guest's.
alter table tournament_teams add column if not exists guest_id uuid references tournament_guests(id) on delete set null;
alter table tournament_teams drop constraint if exists tournament_teams_one_owner;
alter table tournament_teams add constraint tournament_teams_one_owner check (owner_id is null or guest_id is null);

-- A payment can be a guest's.
alter table tournament_payments alter column user_id drop not null;
alter table tournament_payments add column if not exists guest_id uuid references tournament_guests(id) on delete cascade;
alter table tournament_payments drop constraint if exists tournament_payments_who;
alter table tournament_payments add constraint tournament_payments_who check ((user_id is null) <> (guest_id is null));
create unique index if not exists tournament_payments_guest on tournament_payments (tournament_id, guest_id, period) where guest_id is not null;
drop policy if exists "tournament_payments mark" on tournament_payments;
create policy "tournament_payments mark" on tournament_payments for insert
  with check (tournament_role(tournament_id) in ('organiser', 'treasurer')
              and (exists (select 1 from tournament_members m where m.tournament_id = tournament_payments.tournament_id and m.user_id = tournament_payments.user_id)
                or exists (select 1 from tournament_guests g where g.tournament_id = tournament_payments.tournament_id and g.id = tournament_payments.guest_id)));

-- The draw, with guests in it too.
create or replace function tournament_draw(p_t uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  t tournaments%rowtype;
  ps uuid[]; gs boolean[]; ts uuid[];
  np int; nt int; each int; i int; k int; drawn int := 0;
begin
  if tournament_role(p_t) is distinct from 'organiser' then raise exception 'Only the organiser can do the draw'; end if;
  select * into t from tournaments where id = p_t;
  if t.format <> 'sweepstake' then raise exception 'This isn''t a sweepstake'; end if;
  if exists (select 1 from tournament_teams where tournament_id = p_t and status <> 'in') then
    raise exception 'Some teams are already out, so the draw can''t be done again';
  end if;
  select array_agg(who order by r), array_agg(guest order by r) into ps, gs from (
    select user_id as who, false as guest, random() as r from tournament_members where tournament_id = p_t and plays
    union all
    select id, true, random() from tournament_guests where tournament_id = p_t and plays
  ) x;
  select array_agg(id order by random()) into ts from tournament_teams where tournament_id = p_t;
  np := coalesce(array_length(ps, 1), 0);
  nt := coalesce(array_length(ts, 1), 0);
  if np < 1 then raise exception 'Nobody is in the draw yet'; end if;
  if nt < np then raise exception 'There are % teams for % people. Add more teams, so everyone gets at least one', nt, np; end if;
  each := case when t.draw_mode = 'even' then least(coalesce(t.teams_each, nt / np), nt / np) else null end;
  update tournament_teams set owner_id = null, guest_id = null where tournament_id = p_t;
  for i in 1..nt loop
    exit when each is not null and i > each * np;
    k := ((i - 1) % np) + 1;
    update tournament_teams
       set owner_id = case when gs[k] then null else ps[k] end,
           guest_id = case when gs[k] then ps[k] end
     where id = ts[i];
    drawn := drawn + 1;
  end loop;
  update tournaments set drawn_at = now() where id = p_t;
  return drawn;
end;
$$;
revoke all on function tournament_draw(uuid) from public, anon;
grant execute on function tournament_draw(uuid) to authenticated;

-- The invite preview counts guests among the people in it.
create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays)
                    + (select count(*) from tournament_guests g where g.tournament_id = t.id and g.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit, 'format', t.format,
           'teams', (select count(*) from tournament_teams x where x.tournament_id = t.id),
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

notify pgrst, 'reload schema';
