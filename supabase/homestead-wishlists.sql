-- Wishlists: make a list of things you'd like, send it to anyone with a
-- link (or to Homestead friends), and let them reserve what they're buying
-- so nothing gets bought twice.
--
-- Run once in the Supabase SQL editor, after homestead-friends.sql and
-- homestead-wishlists-evening.sql. Safe to run again.
--
-- Who sees what:
--   The owner     their lists and items (the tables below). Who reserved
--                 what only when they turn "Keep it a surprise" off: on as
--                 standard, so there are no spoilers.
--   Anyone with   the list and its items, which are reserved, and the
--   the link      first name of whoever reserved them (through
--                 wishlist_view, never the tables). They can reserve as a
--                 guest by giving a name, or logged in to Homestead.
--   Reservations  only through the functions here: no one reads the table.

create table if not exists wishlists (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null check (length(btrim(title)) between 1 and 120),
  occasion_date date,
  note text check (length(note) <= 1000),
  share_code text not null unique default left(replace(gen_random_uuid()::text, '-', ''), 22),
  surprise boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists wishlists_owner on wishlists (owner_id);
alter table wishlists enable row level security;
drop policy if exists "wishlists owner" on wishlists;
create policy "wishlists owner" on wishlists for all
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

create table if not exists wishlist_items (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references wishlists(id) on delete cascade,
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null check (length(btrim(title)) between 1 and 200),
  url text check (length(url) <= 2000),
  price numeric(10, 2) check (price >= 0),
  image_url text check (length(image_url) <= 2000),
  note text check (length(note) <= 500),
  most_wanted boolean not null default false,
  sort int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists wishlist_items_list on wishlist_items (list_id);
alter table wishlist_items enable row level security;
drop policy if exists "wishlist_items owner" on wishlist_items;
create policy "wishlist_items owner" on wishlist_items for all
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid() and exists (select 1 from wishlists l where l.id = list_id and l.owner_id = auth.uid()));

-- One reservation per item. A guest keeps a random key on their phone so
-- they can undo it; someone logged in is recorded by their account.
create table if not exists wishlist_reservations (
  item_id uuid primary key references wishlist_items(id) on delete cascade,
  list_id uuid not null references wishlists(id) on delete cascade,
  user_id uuid references auth.users(id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 60),
  guest_key text check (length(guest_key) between 20 and 100),
  created_at timestamptz not null default now(),
  check (user_id is not null or guest_key is not null)
);
create index if not exists wishlist_reservations_list on wishlist_reservations (list_id);
alter table wishlist_reservations enable row level security;
-- No policies: only the functions below read or change it.

-- Lists that have been sent to you, or that you've opened while logged in.
create table if not exists wishlist_followers (
  list_id uuid not null references wishlists(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  added_at timestamptz not null default now(),
  primary key (list_id, user_id)
);
alter table wishlist_followers enable row level security;
drop policy if exists "wishlist_followers read own" on wishlist_followers;
create policy "wishlist_followers read own" on wishlist_followers for select using (user_id = auth.uid());
drop policy if exists "wishlist_followers remove own" on wishlist_followers;
create policy "wishlist_followers remove own" on wishlist_followers for delete using (user_id = auth.uid());

-- The name shown for a Homestead account: their display name or username.
create or replace function wishlist_person(p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(btrim(p.display_name), ''), nullif(btrim(p.username), ''), 'A Homestead user')
    from (select 1) x left join homestead_profiles p on p.user_id = p_user
$$;
revoke all on function wishlist_person(uuid) from public, anon, authenticated;

-- Shown to others: just the first name, so a guest's full name isn't passed around.
create or replace function wishlist_first_name(p_name text)
returns text language sql immutable as $$
  select split_part(btrim(coalesce(p_name, '')), ' ', 1)
$$;

-- A list as anyone with its link sees it. Logged in, it's also saved to
-- "Sent to you". p_guest_key marks a guest's own reservations as theirs.
create or replace function wishlist_view(p_code text, p_guest_key text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  l wishlists%rowtype;
  me uuid := auth.uid();
  owner boolean;
begin
  select * into l from wishlists where share_code = p_code;
  if not found then return null; end if;
  owner := me is not null and me = l.owner_id;
  if me is not null and not owner then
    insert into wishlist_followers (list_id, user_id) values (l.id, me) on conflict do nothing;
  end if;
  return jsonb_build_object(
    'id', l.id,
    'title', l.title,
    'occasion_date', l.occasion_date,
    'note', l.note,
    'owner_name', wishlist_person(l.owner_id),
    'is_owner', owner,
    'surprise', l.surprise,
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', i.id, 'title', i.title, 'url', i.url, 'price', i.price, 'image_url', i.image_url,
          'note', i.note, 'most_wanted', i.most_wanted,
          -- The owner, with "Keep it a surprise" on, sees nothing reserved.
          'reserved', r.item_id is not null and not (owner and l.surprise),
          'mine', coalesce(r.item_id is not null and not owner
                  and ((me is not null and r.user_id = me) or (p_guest_key is not null and r.guest_key = p_guest_key)), false),
          'by', case when r.item_id is null or (owner and l.surprise) then null else wishlist_first_name(r.name) end
        ) order by i.most_wanted desc, i.sort, i.created_at)
        from wishlist_items i
        left join wishlist_reservations r on r.item_id = i.id
       where i.list_id = l.id), '[]'::jsonb)
  );
end;
$$;

-- Reserve something. Logged in, it's recorded against your account and
-- name; as a guest, give a name and keep the key to undo it.
create or replace function wishlist_reserve(p_code text, p_item uuid, p_name text default null, p_guest_key text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  l wishlists%rowtype;
  me uuid := auth.uid();
  who text;
begin
  select * into l from wishlists where share_code = p_code;
  if not found then raise exception 'This wishlist no longer exists'; end if;
  if not exists (select 1 from wishlist_items i where i.id = p_item and i.list_id = l.id) then
    raise exception 'That item is no longer on the list';
  end if;
  if me is not null and me = l.owner_id then raise exception 'You can''t reserve things on your own list'; end if;
  if me is null then
    who := btrim(coalesce(p_name, ''));
    if who = '' then raise exception 'Enter your name'; end if;
    if length(who) > 60 then raise exception 'That name is too long'; end if;
    if p_guest_key is null or length(p_guest_key) < 20 then raise exception 'Not allowed'; end if;
  else
    who := coalesce(nullif(btrim(p_name), ''), wishlist_person(me));
  end if;
  insert into wishlist_reservations (item_id, list_id, user_id, name, guest_key)
  values (p_item, l.id, me, left(who, 60), case when me is null then p_guest_key end)
  on conflict (item_id) do nothing;
  if not found then raise exception 'Someone has just reserved that'; end if;
  if me is not null then
    insert into wishlist_followers (list_id, user_id) values (l.id, me) on conflict do nothing;
  end if;
  return jsonb_build_object('ok', true);
end;
$$;

-- Undo your own reservation (by your account, or a guest's key).
create or replace function wishlist_unreserve(p_code text, p_item uuid, p_guest_key text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
begin
  delete from wishlist_reservations r
   using wishlists l
   where r.item_id = p_item and r.list_id = l.id and l.share_code = p_code
     and ((me is not null and r.user_id = me) or (p_guest_key is not null and r.guest_key = p_guest_key));
  if not found then raise exception 'Only whoever reserved it can undo that'; end if;
  return jsonb_build_object('ok', true);
end;
$$;

-- For the owner, with "Keep it a surprise" off: who reserved what, and when.
create or replace function wishlist_owner_reservations(p_list uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  l wishlists%rowtype;
begin
  select * into l from wishlists where id = p_list and owner_id = auth.uid();
  if not found then raise exception 'Not allowed'; end if;
  if l.surprise then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('item_id', r.item_id, 'name', r.name,
             'guest', r.user_id is null, 'at', r.created_at) order by r.created_at)
      from wishlist_reservations r where r.list_id = l.id), '[]'::jsonb);
end;
$$;

-- How many things are reserved on each of your lists (a count only, so
-- it's no spoiler which).
create or replace function wishlist_reserved_counts()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_object_agg(l.id, (select count(*) from wishlist_reservations r where r.list_id = l.id)), '{}'::jsonb)
    from wishlists l where l.owner_id = auth.uid()
$$;

-- A new link for a list: the old one stops working.
create or replace function wishlist_new_link(p_list uuid)
returns text
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  code text := left(replace(gen_random_uuid()::text, '-', ''), 22);
begin
  update wishlists set share_code = code, updated_at = now() where id = p_list and owner_id = auth.uid();
  if not found then raise exception 'Not allowed'; end if;
  return code;
end;
$$;

-- Send one of your lists to a Homestead friend: it appears in their
-- Wishlists under "Sent to you". p_friend is the friendship's id, as in
-- homestead_friends_list().
create or replace function wishlist_send(p_list uuid, p_friend uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  them uuid;
begin
  if not exists (select 1 from wishlists where id = p_list and owner_id = me) then raise exception 'Not allowed'; end if;
  select case when f.requester = me then f.addressee else f.requester end into them
    from homestead_friends f
   where f.id = p_friend and f.status = 'accepted' and me in (f.requester, f.addressee);
  if them is null then raise exception 'You can only send it to a friend'; end if;
  insert into wishlist_followers (list_id, user_id) values (p_list, them) on conflict do nothing;
  return jsonb_build_object('ok', true, 'name', wishlist_person(them));
end;
$$;

-- Who you've sent a list to (Homestead friends and anyone who opened it
-- while logged in).
create or replace function wishlist_sent_to(p_list uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object('user_id', f.user_id, 'name', wishlist_person(f.user_id)) order by f.added_at), '[]'::jsonb)
    from wishlist_followers f
    join wishlists l on l.id = f.list_id and l.owner_id = auth.uid()
   where f.list_id = p_list
$$;

-- Lists sent to you, newest occasion first.
create or replace function wishlist_sent_to_me()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', l.id, 'title', l.title, 'occasion_date', l.occasion_date, 'share_code', l.share_code,
      'owner_name', wishlist_person(l.owner_id),
      'items', (select count(*) from wishlist_items i where i.list_id = l.id),
      'mine', (select count(*) from wishlist_reservations r where r.list_id = l.id and r.user_id = auth.uid())
    ) order by l.occasion_date nulls last, l.title), '[]'::jsonb)
    from wishlist_followers f
    join wishlists l on l.id = f.list_id
   where f.user_id = auth.uid()
$$;

revoke all on function wishlist_view(text, text) from public;
revoke all on function wishlist_reserve(text, uuid, text, text) from public;
revoke all on function wishlist_unreserve(text, uuid, text) from public;
revoke all on function wishlist_owner_reservations(uuid) from public, anon;
revoke all on function wishlist_reserved_counts() from public, anon;
revoke all on function wishlist_new_link(uuid) from public, anon;
revoke all on function wishlist_send(uuid, uuid) from public, anon;
revoke all on function wishlist_sent_to(uuid) from public, anon;
revoke all on function wishlist_sent_to_me() from public, anon;
-- Anyone with the link, logged in or not.
grant execute on function wishlist_view(text, text) to anon, authenticated;
grant execute on function wishlist_reserve(text, uuid, text, text) to anon, authenticated;
grant execute on function wishlist_unreserve(text, uuid, text) to anon, authenticated;
grant execute on function wishlist_owner_reservations(uuid) to authenticated;
grant execute on function wishlist_reserved_counts() to authenticated;
grant execute on function wishlist_new_link(uuid) to authenticated;
grant execute on function wishlist_send(uuid, uuid) to authenticated;
grant execute on function wishlist_sent_to(uuid) to authenticated;
grant execute on function wishlist_sent_to_me() to authenticated;

notify pgrst, 'reload schema';
