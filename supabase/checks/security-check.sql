-- Read-only: changes nothing.
with f as (select proname, prosrc from pg_proc where pronamespace = 'public'::regnamespace),
pol as (select tablename, policyname, coalesce(qual,'') || ' ' || coalesce(with_check,'') as rule from pg_policies where schemaname = 'public')
select '1 Invite guard trigger' as "check",
  case when exists (select 1 from pg_trigger where tgname = 'collaborators_guard' and not tgisinternal) then 'yes' else 'NO' end as result
union all select '2 Invites use login email',
  case when (select count(*) from pol where policyname in ('collab invitee view','collab invitee accept') and rule like '%jwt%') = 2 then 'yes' else 'NO' end
union all select '3 Anyone can read all profiles',
  case when exists (select 1 from pol where tablename = 'profiles' and policyname = 'profiles readable') then 'YES (not fixed)' else 'no' end
union all select '4 Profiles limited to you and sharers',
  case when exists (select 1 from pol where policyname = 'profiles own or shared') then 'yes' else 'NO' end
union all select '5 gift_items check fixed',
  case when exists (select 1 from pol where policyname = 'gift_items shared' and rule like '%gift_items.list_id%') then 'yes' else 'NO' end
union all select '6 Fuel owner lock triggers',
  (select count(*)::text from pg_trigger t join pg_proc p on p.oid = t.tgfoid where p.proname = 'fuel_keep_owner' and not t.tgisinternal) || ' (want 2)'
union all select '7 Secret checks fixed',
  (select count(*)::text from f where proname in ('homestead_forget_push_token','homestead_take_notifications','homestead_urgent_tokens')
     and prosrc like '%is distinct from (select%' and prosrc not like '%<> (select%') || ' of 3'
union all select '8 Tournament player checks fixed',
  (select count(*)::text from f where proname in ('tournament_submit','tournament_confirm')
     and prosrc like '%is not true%' and prosrc not like '%not in (m.home_id%') || ' of 2'
union all select '9 Unfriend clears wishlists',
  case when exists (select 1 from f where proname = 'homestead_friend_remove' and prosrc like '%wishlist_followers%') then 'yes' else 'NO' end
union all select '10 Signed in without confirming email',
  (select count(*)::text from auth.users where email_confirmed_at is null and last_sign_in_at is not null) || ' people';
