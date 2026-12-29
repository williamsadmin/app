-- Blocking (Home → Friends). Run once in Supabase's SQL editor, after
-- homestead-friends.sql (homestead-all.sql has this too).
--
-- Block someone from a friend request, or when removing a friend. They
-- can't send you requests any more, and aren't told: to them it looks as if
-- your username doesn't exist. Blocking a friend also stops everything
-- shared between you, the same as removing them. Unblock in Friends.

create table if not exists homestead_blocks (
  blocker uuid not null default auth.uid() references auth.users(id) on delete cascade,
  blocked uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
alter table homestead_blocks enable row level security;
-- Only your own blocks, and only you can unblock. Blocking goes through
-- homestead_friend_block below.
drop policy if exists "homestead_blocks read" on homestead_blocks;
create policy "homestead_blocks read" on homestead_blocks for select
  using (blocker = auth.uid());
drop policy if exists "homestead_blocks unblock" on homestead_blocks;
create policy "homestead_blocks unblock" on homestead_blocks for delete
  using (blocker = auth.uid());

-- Block the other person in a request or friendship (p_id is its id), and
-- end it. For a friend, everything shared between you stops too; returns
-- what stopped, like homestead_friend_remove.
create or replace function homestead_friend_block(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  f homestead_friends%rowtype;
  them uuid;
  stopped jsonb := '[]'::jsonb;
begin
  select * into f from homestead_friends where id = p_id and me in (requester, addressee);
  if not found then raise exception 'They''re not in your friends or requests any more'; end if;
  them := case when f.requester = me then f.addressee else f.requester end;
  if f.status = 'accepted' then
    stopped := homestead_friend_remove(p_id);
  else
    delete from homestead_friends where id = p_id;
  end if;
  insert into homestead_blocks (blocker, blocked) values (me, them) on conflict do nothing;
  return stopped;
end;
$$;
revoke all on function homestead_friend_block(uuid) from public, anon;
grant execute on function homestead_friend_block(uuid) to authenticated;

-- People you've blocked, with their username and name, for unblocking.
create or replace function homestead_blocked_list()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'user_id', b.blocked,
      'username', p.username,
      'display_name', p.display_name,
      'since', b.created_at
    ) order by b.created_at desc), '[]'::jsonb)
    from homestead_blocks b
    left join homestead_profiles p on p.user_id = b.blocked
   where b.blocker = auth.uid()
$$;
revoke all on function homestead_blocked_list() from public, anon;
grant execute on function homestead_blocked_list() to authenticated;

-- Friend requests now respect blocks: someone you've blocked is told no one
-- has your username; asking someone you've blocked says to unblock first.
create or replace function homestead_friend_request(p_username text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
  f homestead_friends%rowtype;
begin
  if me is null then raise exception 'Log in first'; end if;
  if not exists (select 1 from homestead_profiles where user_id = me and username is not null) then
    raise exception 'Choose your own username first, so they know who''s asking';
  end if;
  select user_id into them from homestead_profiles
   where username = lower(trim(leading '@' from trim(p_username)));
  if them is null or exists (select 1 from homestead_blocks where blocker = them and blocked = me) then
    raise exception 'No one has that username. Check the spelling with them';
  end if;
  if them = me then raise exception 'That''s your own username'; end if;
  if exists (select 1 from homestead_blocks where blocker = me and blocked = them) then
    raise exception 'You''ve blocked them. Unblock them at the bottom of Friends first';
  end if;
  select * into f from homestead_friends
   where least(requester, addressee) = least(me, them) and greatest(requester, addressee) = greatest(me, them);
  if found then
    if f.status = 'accepted' then return 'already friends'; end if;
    if f.requester = me then return 'already asked'; end if;
    update homestead_friends set status = 'accepted', accepted_at = now() where id = f.id;
    return 'accepted';
  end if;
  insert into homestead_friends (requester, addressee) values (me, them);
  return 'asked';
end;
$$;
revoke all on function homestead_friend_request(text) from public, anon;
grant execute on function homestead_friend_request(text) to authenticated;

notify pgrst, 'reload schema';
