-- Homestead: prizes in Tournaments. Run once in Supabase's SQL editor,
-- after homestead-tournaments-guests.sql (homestead-all.sql has this too).
-- Safe to run again. It includes homestead-tournaments-rules.sql, so if
-- you haven't run that yet, this does both.
--
-- The organiser chooses who wins money (the winner, the top few, or
-- everyone by where they finish) and what each place gets: a percentage
-- of the pot, a set amount, or a share of what's left. Stored as:
--   { "places": "n" | "all",
--     "rows":   [ { "k": "pct" | "fix" | "rest", "v": number }, ... ],   -- 1st, 2nd, ...
--     "others": { "k": ..., "v": ... } }                                  -- "all": everyone after the rows

-- How it's played (same as homestead-tournaments-rules.sql)
alter table tournaments add column if not exists rules text;
alter table tournaments drop constraint if exists tournaments_rules_len;
alter table tournaments add constraint tournaments_rules_len check (rules is null or char_length(rules) <= 1000);

-- Prizes
alter table tournaments add column if not exists payout jsonb;
alter table tournaments drop constraint if exists tournaments_payout_shape;
alter table tournaments add constraint tournaments_payout_shape check (
  payout is null or (jsonb_typeof(payout) = 'object' and jsonb_typeof(payout->'rows') = 'array'
                     and jsonb_array_length(payout->'rows') <= 50 and octet_length(payout::text) <= 4000));

create or replace function tournament_preview(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', t.id, 'name', t.name, 'sport', t.sport, 'organiser', tournament_person(t.owner_id),
           'players', (select count(*) from tournament_members m where m.tournament_id = t.id and m.plays)
                    + (select count(*) from tournament_guests g where g.tournament_id = t.id and g.plays),
           'fee', t.fee, 'fee_per', t.fee_per, 'best_of', t.best_of, 'unit', t.unit, 'format', t.format,
           'rules', t.rules, 'payout', t.payout,
           'teams', (select count(*) from tournament_teams x where x.tournament_id = t.id),
           'joined', exists (select 1 from tournament_members m where m.tournament_id = t.id and m.user_id = auth.uid()))
    from tournaments t where t.invite_code = p_code
$$;
revoke all on function tournament_preview(text) from public, anon;
grant execute on function tournament_preview(text) to authenticated;

notify pgrst, 'reload schema';
