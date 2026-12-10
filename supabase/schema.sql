-- "One Another" Board — complete database setup for Supabase (Postgres)
--
-- This one file sets up everything the board needs on a NEW, empty Supabase project.
-- It matches the live database as of December 10, 2026. (The files in supabase/updates/
-- are the history of how the live database got here; you don't need them for a new setup.)
--
-- Run it: Dashboard → SQL Editor → New query → paste this whole file → Run. It turns on the
-- extensions it needs (pgcrypto, pg_net, pg_cron) and is safe to run again.
--
-- After running (see README.md, "Going live", for details):
--   1. Authentication → Hooks: add a "Before User Created" hook that calls the Postgres
--      function public.hook_before_user_created (this checks the church code at sign-up).
--   2. Project Settings → Vault: add a secret named resend_alerts_key holding a Resend API
--      key with sending access. Without it, the board works but sends no emails.
--   3. Sign in to the site once, then make yourself a moderator (see the end of this file).
--   4. Change the church code from the Review tab (it starts as ONEANOTHER).
--
-- Security model
--   * Browsers never touch the tables directly. All table privileges are revoked from the
--     public roles (anon, authenticated), and row level security is on with no policies.
--   * Reading goes through one view, board_posts, which applies the visibility rules itself
--     (approved, unexpired posts for everyone, members-only ones for signed-in people; your
--     own posts for you; everything for moderators) and hides names and contact details.
--   * Every write goes through a function that checks who is calling. Only the functions
--     granted at the end of this file can be called from the site.

create extension if not exists pgcrypto;
create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron;

-- =====================================================================
-- Tables
-- =====================================================================

do $$ begin
  create type public.post_kind as enum ('prayer', 'need', 'skill', 'free');
exception when duplicate_object then null; end $$;

do $$ begin
  -- pending: waiting for a moderator; open: on the board; closed: answered / met / paused;
  -- rejected: declined by a moderator (only the author and moderators see it)
  create type public.post_status as enum ('pending', 'open', 'closed', 'rejected');
exception when duplicate_object then null; end $$;

create table if not exists public.profiles (
  id           uuid primary key references auth.users (id) on delete cascade,
  display_name text not null check (char_length(btrim(display_name)) between 1 and 60),
  created_at   timestamptz not null default now(),
  digest       boolean not null default false,             -- wants the weekly prayer email
  digest_token uuid not null default gen_random_uuid()     -- for the email's unsubscribe link
);

create table if not exists public.moderators (
  user_id  uuid primary key references auth.users (id) on delete cascade,
  added_at timestamptz not null default now()
);

create table if not exists public.posts (
  id          uuid primary key default gen_random_uuid(),
  author_id   uuid not null references public.profiles (id) on delete cascade,
  kind        public.post_kind not null,
  title       text not null check (char_length(title) between 1 and 90),
  body        text not null default '' check (char_length(body) <= 1200),
  category    text check (char_length(category) <= 40),
  trade       text check (char_length(trade) <= 40),
  area        text check (char_length(area) <= 200),
  rate        text check (char_length(rate) <= 60),
  contact     text check (char_length(contact) <= 80),
  website     text check (website is null or (char_length(website) <= 200 and website ~* '^https?://[^[:space:]]+$')),
  hide_name   boolean not null default false,
  status      public.post_status not null default 'pending',
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '60 days',
  reviewed_by uuid references auth.users (id) on delete set null,
  reviewed_at timestamptz,
  -- Shared when a prayer is answered or a need is met; a moderator approves it first
  testimony        text check (char_length(testimony) <= 1200),
  testimony_status text check (testimony_status in ('pending', 'approved', 'declined')),
  testimony_at     timestamptz,
  testimony_share  boolean not null default false,  -- OK for the church to share it publicly
  tags             text[] not null default '{}',    -- prayer request topics, e.g. Urgent, Health & healing
  review_note      text check (char_length(review_note) <= 300),  -- a moderator's reason for declining
  reminded_for     timestamptz,                     -- expiry date we last sent a reminder for
  members_only     boolean not null default false   -- prayer requests hidden from people who aren't signed in
);
create index if not exists posts_status_idx on public.posts (status, expires_at);
create index if not exists posts_author_idx on public.posts (author_id);

create table if not exists public.prayers (
  post_id    uuid not null references public.posts (id) on delete cascade,
  user_id    uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);

create table if not exists public.reports (
  post_id    uuid not null references public.posts (id) on delete cascade,
  user_id    uuid not null references auth.users (id) on delete cascade,
  reason     text not null default '' check (char_length(reason) <= 300),
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);

-- The church code people need to create an account (one row).
create table if not exists public.signup_settings (
  id         int primary key default 1 check (id = 1),
  code       text not null check (char_length(btrim(code)) between 4 and 40),
  updated_at timestamptz not null default now()
);
insert into public.signup_settings (id, code) values (1, 'ONEANOTHER') on conflict (id) do nothing;

-- People invited to be moderators who don't have an account yet (expire after 14 days).
create table if not exists public.moderator_invites (
  email      text primary key check (email = lower(email)),
  invited_by uuid references auth.users (id) on delete set null,
  invited_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '14 days'
);

-- Accounts a moderator has blocked from posting.
create table if not exists public.blocked_users (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  blocked_by uuid references auth.users (id) on delete set null,
  blocked_at timestamptz not null default now(),
  reason     text check (char_length(reason) <= 300)
);

-- Lock the tables: RLS on with no policies, and no grants to the public roles.
alter table public.profiles          enable row level security;
alter table public.moderators        enable row level security;
alter table public.posts             enable row level security;
alter table public.prayers           enable row level security;
alter table public.reports           enable row level security;
alter table public.signup_settings   enable row level security;
alter table public.moderator_invites enable row level security;
alter table public.blocked_users     enable row level security;
revoke all on public.profiles, public.moderators, public.posts, public.prayers, public.reports,
  public.signup_settings, public.moderator_invites, public.blocked_users
  from anon, authenticated;

-- =====================================================================
-- Helpers
-- =====================================================================

create or replace function public.is_moderator()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.moderators where user_id = auth.uid());
$$;

create or replace function public.require_user()
returns uuid language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then
    raise exception 'Please sign in first.' using errcode = '28000';
  end if;
  return auth.uid();
end $$;

create or replace function public.clean(t text)
returns text language sql immutable as $$
  select nullif(btrim(t), '');
$$;

-- Escape text for use inside an HTML email.
create or replace function public.html_escape(t text)
returns text language sql immutable as $$
  select replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;');
$$;

create or replace function public.post_label(k public.post_kind)
returns text language sql immutable as $$
  select case k::text when 'prayer' then 'prayer request' when 'need' then 'need'
                      when 'skill' then 'trade listing' when 'free' then 'Freecycle item' else 'post' end;
$$;

-- =====================================================================
-- Reading: the board
-- =====================================================================

drop view if exists public.board_posts;
create view public.board_posts as
select
  p.id, p.kind, p.title, p.body, p.category, p.trade, p.area, p.rate,
  p.status, p.created_at, p.expires_at, p.hide_name, p.website, p.tags, p.members_only,
  (p.expires_at <= now()) as expired,
  (p.author_id = auth.uid()) as is_mine,
  case
    when p.hide_name and p.author_id is distinct from auth.uid() and not public.is_moderator() then null
    else pr.display_name
  end as author_name,
  -- Contact details only for signed-in people
  case when auth.uid() is not null then p.contact end as contact,
  (select count(*) from public.prayers x where x.post_id = p.id)::int as prayer_count,
  exists (select 1 from public.prayers x where x.post_id = p.id and x.user_id = auth.uid()) as i_prayed,
  exists (select 1 from public.reports r where r.post_id = p.id and r.user_id = auth.uid()) as i_reported,
  case when public.is_moderator()
       then (select count(*) from public.reports r where r.post_id = p.id)::int end as report_count,
  -- Others see a testimony only once a moderator approves it
  case when p.testimony_status = 'approved' or p.author_id = auth.uid() or public.is_moderator()
       then p.testimony end as testimony,
  case when p.testimony_status = 'approved' or p.author_id = auth.uid() or public.is_moderator()
       then p.testimony_status end as testimony_status,
  case when p.author_id = auth.uid() or public.is_moderator() then p.testimony_share end as testimony_share,
  case when p.author_id = auth.uid() or public.is_moderator() then p.review_note end as review_note
from public.posts p
join public.profiles pr on pr.id = p.author_id
where (p.status in ('open', 'closed') and p.expires_at > now()
       and (not p.members_only or auth.uid() is not null))
   or p.author_id = auth.uid()
   or public.is_moderator();

-- The view runs with its owner's rights and applies the rules above itself.
revoke all on public.board_posts from anon, authenticated;
grant select on public.board_posts to anon, authenticated;

-- =====================================================================
-- Your account
-- =====================================================================

create or replace function public.get_me()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'signed_in', auth.uid() is not null,
    'display_name', (select display_name from public.profiles where id = auth.uid()),
    'is_moderator', public.is_moderator(),
    'digest', coalesce((select digest from public.profiles where id = auth.uid()), false),
    'blocked', exists (select 1 from public.blocked_users where user_id = auth.uid())
  );
$$;

create or replace function public.set_display_name(p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := public.require_user();
begin
  if public.clean(p_name) is null or char_length(btrim(p_name)) > 60 then
    raise exception 'Use a name between 1 and 60 characters.';
  end if;
  insert into public.profiles (id, display_name) values (uid, btrim(p_name))
  on conflict (id) do update set display_name = excluded.display_name;
end $$;

create or replace function public.set_digest(p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := public.require_user();
begin
  update public.profiles set digest = coalesce(p_on, false) where id = uid;
  if not found then raise exception 'Add your name before changing email settings.'; end if;
end $$;

-- The unsubscribe link in each weekly email works without signing in.
create or replace function public.unsubscribe_digest(p_token uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  update public.profiles set digest = false where digest_token = p_token and digest;
  return found;
end $$;

create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public, auth as $$
declare
  uid uuid := public.require_user();
  addr text;
begin
  if public.is_moderator() and (select count(*) from public.moderators) <= 1 then
    raise exception 'You''re the only moderator. Add another moderator before deleting your account.';
  end if;
  select email into addr from auth.users where id = uid;
  -- Removes the account and, through the database links, its profile, posts, prayers and reports.
  delete from auth.users where id = uid;
  perform public.notify_moderators(
    'Account deleted: ' || coalesce(addr, 'unknown'),
    'Someone deleted their account.',
    coalesce(addr, 'An account') || ' deleted their account, along with everything they posted.'
  );
end $$;

-- =====================================================================
-- Posts
-- =====================================================================

create or replace function public.create_post(
  p_kind text, p_title text, p_body text default '',
  p_category text default null, p_trade text default null, p_area text default null,
  p_rate text default null, p_contact text default null, p_hide_name boolean default false,
  p_website text default null, p_expires_at timestamptz default null,
  p_event_date date default null,  -- no longer used; still accepted so older copies of the site keep working
  p_tags text[] default null,      -- prayer request topics, from the fixed list below
  p_members_only boolean default false  -- prayer requests only: hide from people who aren't signed in
) returns uuid language plpgsql security definer set search_path = public as $$
declare
  uid uuid := public.require_user();
  new_id uuid;
  recent int;
  expires timestamptz := now() + interval '60 days';
  allowed text[] := array['Urgent', 'Health & healing', 'Family & relationships', 'Work & finances',
                          'Grief & loss', 'Guidance & decisions', 'Faith & spiritual growth', 'Praise & thanksgiving'];
  clean_tags text[];
begin
  if not exists (select 1 from public.profiles where id = uid) then
    raise exception 'Add your name before posting.';
  end if;
  if p_kind not in ('prayer', 'need', 'skill', 'free') then
    raise exception 'Unknown post type.';
  end if;
  select count(*) into recent from public.posts where author_id = uid and created_at > now() - interval '1 day';
  if recent >= 5 and not public.is_moderator() then
    raise exception 'You can add up to 5 posts a day. Please try again tomorrow.';
  end if;
  if p_kind = 'skill' and (public.clean(p_trade) is null or public.clean(p_contact) is null) then
    raise exception 'Trade listings need a trade and a way to reach you.';
  end if;
  if p_kind = 'free' and public.clean(p_contact) is null then
    raise exception 'Add a phone number or email so people can reach you about this item.';
  end if;
  if p_kind = 'need' and public.clean(p_contact) is null then
    raise exception 'Add a phone number or email so people can reach you about this need.';
  end if;

  if p_kind = 'skill' and public.clean(p_website) is not null
     and (char_length(btrim(p_website)) > 200 or btrim(p_website) !~* '^https?://[^[:space:]]+$') then
    raise exception 'Enter a full website address starting with https://';
  end if;

  -- Needs and Freecycle posts can come down sooner than 60 days, on a date the author picks.
  if p_kind in ('need', 'free') and p_expires_at is not null then
    if p_expires_at <= now() then
      raise exception 'Choose a removal date that hasn''t passed yet.';
    end if;
    expires := least(p_expires_at, expires);
  end if;

  -- Only prayer requests have tags; keep the ones on the list, in list order.
  select coalesce(array_agg(t order by array_position(allowed, t)), '{}') into clean_tags
    from unnest(allowed) t
   where p_kind = 'prayer' and t = any(coalesce(p_tags, '{}'));

  insert into public.posts (author_id, kind, title, body, category, trade, area, rate, contact, website, hide_name, tags, members_only, status, expires_at)
  values (
    uid, p_kind::public.post_kind, btrim(p_title), coalesce(btrim(p_body), ''),
    case when p_kind in ('need', 'free') then public.clean(p_category) end,
    case when p_kind = 'skill' then public.clean(p_trade) end,
    case when p_kind <> 'prayer' then public.clean(p_area) end,
    case when p_kind = 'skill' then public.clean(p_rate) end,
    case when p_kind <> 'prayer' then public.clean(p_contact) end,
    case when p_kind = 'skill' then public.clean(p_website) end,
    case when p_kind = 'prayer' then coalesce(p_hide_name, false) else false end,
    clean_tags,
    p_kind = 'prayer' and coalesce(p_members_only, false),
    case when public.is_moderator() then 'open'::public.post_status else 'pending'::public.post_status end,
    expires
  ) returning id into new_id;
  return new_id;
end $$;

create or replace function public.update_post(
  p_id uuid, p_title text, p_body text default '',
  p_category text default null, p_trade text default null, p_area text default null,
  p_rate text default null, p_contact text default null, p_hide_name boolean default false,
  p_website text default null, p_expires_at timestamptz default null, p_tags text[] default null,
  p_members_only boolean default false
) returns void language plpgsql security definer set search_path = public as $$
declare
  uid uuid := public.require_user();
  p public.posts;
  k text;
  expires timestamptz;
  allowed text[] := array['Urgent', 'Health & healing', 'Family & relationships', 'Work & finances',
                          'Grief & loss', 'Guidance & decisions', 'Faith & spiritual growth', 'Praise & thanksgiving'];
  clean_tags text[];
begin
  select * into p from public.posts where id = p_id;
  if not found then raise exception 'That post no longer exists.'; end if;
  if p.author_id <> uid then raise exception 'You can only edit your own posts.'; end if;
  if p.status = 'closed' then raise exception 'Reopen this post before editing it.'; end if;
  k := p.kind::text;
  expires := p.expires_at;

  if public.clean(p_title) is null then raise exception 'Add a short title.'; end if;
  if k = 'skill' and (public.clean(p_trade) is null or public.clean(p_contact) is null) then
    raise exception 'Trade listings need a trade and a way to reach you.';
  end if;
  if k = 'free' and public.clean(p_contact) is null then
    raise exception 'Add a phone number or email so people can reach you about this item.';
  end if;
  if k = 'need' and public.clean(p_contact) is null then
    raise exception 'Add a phone number or email so people can reach you about this need.';
  end if;
  if k = 'skill' and public.clean(p_website) is not null
     and (char_length(btrim(p_website)) > 200 or btrim(p_website) !~* '^https?://[^[:space:]]+$') then
    raise exception 'Enter a full website address starting with https://';
  end if;
  -- A new removal date (Needs and Freecycle only), up to 60 days from today. Blank keeps the current date.
  if k in ('need', 'free') and p_expires_at is not null then
    if p_expires_at <= now() then raise exception 'Choose a removal date that hasn''t passed yet.'; end if;
    expires := least(p_expires_at, now() + interval '60 days');
  end if;

  select coalesce(array_agg(t order by array_position(allowed, t)), '{}') into clean_tags
    from unnest(allowed) t
   where k = 'prayer' and t = any(coalesce(p_tags, '{}'));

  update public.posts set
    title     = btrim(p_title),
    body      = coalesce(btrim(p_body), ''),
    category  = case when k in ('need', 'free') then public.clean(p_category) end,
    trade     = case when k = 'skill' then public.clean(p_trade) end,
    area      = case when k <> 'prayer' then public.clean(p_area) end,
    rate      = case when k = 'skill' then public.clean(p_rate) end,
    contact   = case when k <> 'prayer' then public.clean(p_contact) end,
    website   = case when k = 'skill' then public.clean(p_website) end,
    hide_name = case when k = 'prayer' then coalesce(p_hide_name, false) else false end,
    tags      = clean_tags,
    members_only = k = 'prayer' and coalesce(p_members_only, false),
    expires_at = expires,
    review_note = null,
    status    = case when public.is_moderator() then p.status else 'pending'::public.post_status end
  where id = p_id;
end $$;

create or replace function public.set_post_status(p_id uuid, p_status text, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  uid uuid := public.require_user();
  p public.posts;
begin
  select * into p from public.posts where id = p_id;
  if not found then raise exception 'That post no longer exists.'; end if;

  if public.is_moderator() then
    if p_status not in ('open', 'closed', 'rejected') then raise exception 'Unknown status.'; end if;
    if char_length(public.clean(p_note)) > 300 then raise exception 'Please keep the reason under 300 characters.'; end if;
    update public.posts
       set status = p_status::public.post_status,
           review_note = case when p_status = 'rejected' then public.clean(p_note)
                              when p.status = 'pending' then null else review_note end,
           reviewed_by = case when p.status = 'pending' or p_status = 'rejected' then uid else reviewed_by end,
           reviewed_at = case when p.status = 'pending' or p_status = 'rejected' then now() else reviewed_at end
     where id = p_id;
    if p_status = 'open' then delete from public.reports where post_id = p_id; end if;
  elsif p.author_id = uid then
    if p.status not in ('open', 'closed') or p_status not in ('open', 'closed') then
      raise exception 'This post is waiting for review and can''t be changed yet.';
    end if;
    update public.posts set status = p_status::public.post_status where id = p_id;
  else
    raise exception 'You can only change your own posts.';
  end if;
end $$;

-- Authors add, change or remove (empty text) the testimony on their own answered prayer or met need.
create or replace function public.set_testimony(p_id uuid, p_text text, p_share boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare
  uid uuid := public.require_user();
  p public.posts;
  t text := public.clean(p_text);
begin
  select * into p from public.posts where id = p_id;
  if not found then raise exception 'That post no longer exists.'; end if;
  if p.author_id <> uid then raise exception 'You can only add a testimony to your own posts.'; end if;
  if p.kind not in ('prayer', 'need') or p.status <> 'closed' then
    raise exception 'You can share a testimony once a prayer is answered or a need is met.';
  end if;
  if char_length(t) > 1200 then raise exception 'Please keep your testimony under 1,200 characters.'; end if;
  update public.posts
     set testimony = t,
         testimony_status = case when t is null then null when public.is_moderator() then 'approved' else 'pending' end,
         testimony_at = case when t is null then null else now() end,
         testimony_share = t is not null and coalesce(p_share, false)
   where id = p_id;
end $$;

create or replace function public.review_testimony(p_id uuid, p_approve boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.require_user();
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  update public.posts
     set testimony_status = case when p_approve then 'approved' else 'declined' end
   where id = p_id and testimony is not null;
  if not found then raise exception 'That testimony no longer exists.'; end if;
end $$;

create or replace function public.renew_post(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := public.require_user();
begin
  update public.posts set expires_at = now() + interval '60 days'
   where id = p_id and (author_id = uid or public.is_moderator());
  if not found then raise exception 'You can only renew your own posts.'; end if;
end $$;

create or replace function public.delete_post(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := public.require_user();
begin
  delete from public.posts where id = p_id and (author_id = uid or public.is_moderator());
  if not found then raise exception 'You can only remove your own posts.'; end if;
end $$;

create or replace function public.toggle_prayer(p_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare uid uuid := public.require_user();
begin
  if not exists (select 1 from public.posts where id = p_id and kind = 'prayer' and status = 'open' and expires_at > now()) then
    raise exception 'This prayer request is no longer open.';
  end if;
  if exists (select 1 from public.prayers where post_id = p_id and user_id = uid) then
    delete from public.prayers where post_id = p_id and user_id = uid;
    return false;
  end if;
  insert into public.prayers (post_id, user_id) values (p_id, uid);
  return true;
end $$;

create or replace function public.report_post(p_id uuid, p_reason text default '')
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := public.require_user();
begin
  insert into public.reports (post_id, user_id, reason)
  values (p_id, uid, left(coalesce(btrim(p_reason), ''), 300))
  on conflict (post_id, user_id) do update set reason = excluded.reason, created_at = now();
end $$;

create or replace function public.list_reports(p_id uuid)
returns table (reason text, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  return query select r.reason, r.created_at from public.reports r where r.post_id = p_id order by r.created_at desc;
end $$;

-- =====================================================================
-- Church code (checked at sign-up by the "Before User Created" auth hook)
-- =====================================================================

create or replace function public.hook_before_user_created(event jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  expected text;
  given text;
begin
  select btrim(code) into expected from public.signup_settings where id = 1;
  if expected is null or expected = '' then
    return '{}'::jsonb;  -- no code set: allow sign-ups
  end if;
  given := btrim(coalesce(event -> 'user' -> 'user_metadata' ->> 'church_code', ''));
  if lower(given) = lower(expected) then
    return '{}'::jsonb;
  end if;
  return jsonb_build_object('error', jsonb_build_object(
    'http_code', 403,
    'message', case when given = ''
      then 'Enter the church code to create an account.'
      else 'That church code doesn''t match. Ask at church for the current code.' end
  ));
end $$;

grant usage on schema public to supabase_auth_admin;

-- Moderators can see and change the code from the Review tab.
create or replace function public.get_signup_code()
returns text language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  return (select code from public.signup_settings where id = 1);
end $$;

create or replace function public.set_signup_code(p_code text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  if char_length(btrim(coalesce(p_code, ''))) not between 4 and 40 then
    raise exception 'Use a code between 4 and 40 characters.';
  end if;
  insert into public.signup_settings (id, code, updated_at) values (1, btrim(p_code), now())
  on conflict (id) do update set code = excluded.code, updated_at = now();
end $$;

-- =====================================================================
-- Moderators: list, add or invite, remove
-- =====================================================================

create or replace function public.list_moderators()
returns table (email text, display_name text, added_at timestamptz, is_me boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  return query
    select u.email::text, p.display_name, m.added_at, (m.user_id = auth.uid())
      from public.moderators m
      join auth.users u on u.id = m.user_id
      left join public.profiles p on p.id = m.user_id
     order by m.added_at;
end $$;

create or replace function public.add_moderator(p_email text)
returns text language plpgsql security definer set search_path = public as $$
declare
  addr text := lower(btrim(coalesce(p_email, '')));
  target uuid;
  me text;
  expires timestamptz := now() + interval '14 days';
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  if addr !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or char_length(addr) > 200 then
    raise exception 'Enter a valid email address.';
  end if;
  select coalesce(display_name, 'A moderator') into me from public.profiles where id = auth.uid();
  me := coalesce(me, 'A moderator');

  select id into target from auth.users where lower(email) = addr limit 1;
  if target is not null then
    if exists (select 1 from public.moderators where user_id = target) then
      raise exception 'That person is already a moderator.';
    end if;
    insert into public.moderators (user_id) values (target);
    delete from public.moderator_invites where email = addr;
    begin
      perform public.notify_moderators(
        'New moderator: ' || addr,
        'Someone was made a moderator of the board.',
        addr || ' was added as a moderator by ' || me || '.' ||
        E'\n\nModerators can approve posts and get these alert emails. If you didn''t expect this, check the Moderators list on the Review tab.'
      );
    exception when others then
      raise warning 'Moderator alert failed: %', sqlerrm;
    end;
    return 'added';
  end if;

  -- No account yet: record (or renew) the invitation and email it.
  insert into public.moderator_invites (email, invited_by, invited_at, expires_at)
  values (addr, auth.uid(), now(), expires)
  on conflict (email) do update set invited_by = excluded.invited_by, invited_at = now(), expires_at = excluded.expires_at;
  perform public.send_moderator_invite(addr, me, expires);
  begin
    perform public.notify_moderators(
      'Moderator invitation sent: ' || addr,
      'Someone was invited to be a moderator of the board.',
      me || ' invited ' || addr || ' to be a moderator. They''ll become one when they create an account with that email address and confirm it. The invitation expires on ' || to_char(expires, 'FMMonth FMDD, YYYY') || '.'
    );
  exception when others then
    raise warning 'Moderator alert failed: %', sqlerrm;
  end;
  return 'invited';
end $$;

create or replace function public.remove_moderator(p_email text)
returns void language plpgsql security definer set search_path = public as $$
declare
  target uuid;
  me text;
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  select m.user_id into target
    from public.moderators m join auth.users u on u.id = m.user_id
   where lower(u.email) = lower(btrim(coalesce(p_email, ''))) limit 1;
  if target is null then raise exception 'That person isn''t a moderator.'; end if;
  if (select count(*) from public.moderators) <= 1 then
    raise exception 'The board needs at least one moderator. Add someone else before removing this one.';
  end if;

  -- Tell everyone (including the person being removed) before they lose access.
  begin
    select coalesce(display_name, 'A moderator') into me from public.profiles where id = auth.uid();
    perform public.notify_moderators(
      'Moderator removed: ' || btrim(p_email),
      'Someone is no longer a moderator of the board.',
      btrim(p_email) || ' was removed as a moderator by ' || coalesce(me, 'a moderator') || '.'
    );
  exception when others then
    raise warning 'Moderator alert failed: %', sqlerrm;
  end;

  delete from public.moderators where user_id = target;
end $$;

create or replace function public.send_moderator_invite(p_email text, p_inviter text, p_expires timestamptz)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare
  api_key text;
  code text;
  html text;
  link constant text := 'https://oneanother.follow-church.com/#signup';
begin
  begin
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'resend_alerts_key' limit 1;
  exception when others then
    api_key := null;
  end;
  if api_key is null or api_key = '' then
    raise warning 'Moderator invite not sent: no resend_alerts_key in the Vault.';
    return;
  end if;
  select btrim(s.code) into code from public.signup_settings s where id = 1;

  html := '<div style="font-family:Arial,Helvetica,sans-serif;max-width:520px;margin:0 auto;color:#0B0F1F">'
       || '<div style="background:#0A1650;color:#fff;padding:18px 22px;border-bottom:4px solid #0066FF">'
       || '<div style="font-size:12px;letter-spacing:2px;text-transform:uppercase;opacity:.75">Follow Church</div>'
       || '<div style="font-size:22px;font-weight:bold">&ldquo;One Another&rdquo; Board</div></div>'
       || '<div style="padding:22px">'
       || '<p style="font-size:17px;font-weight:bold;margin:0 0 8px">You&rsquo;re invited to help moderate the board</p>'
       || '<p style="font-size:15px;line-height:1.5;margin:0 0 14px">' || public.html_escape(p_inviter)
       || ' invited you to be a moderator of the &ldquo;One Another&rdquo; Board, where the Follow Church community shares prayer requests, needs, trades and free items. Moderators review posts before they appear.</p>'
       || '<p style="font-size:15px;line-height:1.5;margin:0 0 6px"><b>To accept:</b></p>'
       || '<ol style="font-size:15px;line-height:1.5;margin:0 0 16px;padding-left:22px">'
       || '<li>Open the board and choose <b>Create an account</b>.</li>'
       || '<li>Use this email address: <b>' || public.html_escape(p_email) || '</b></li>'
       || '<li>Enter the church code: <b style="font-family:Menlo,monospace;letter-spacing:1px">' || public.html_escape(coalesce(code, '')) || '</b></li>'
       || '<li>Confirm your email address from the message you&rsquo;ll receive.</li></ol>'
       || '<a href="' || link || '" style="display:inline-block;background:#0066FF;color:#fff;text-decoration:none;font-weight:bold;padding:10px 18px;border-radius:999px">Create my account</a>'
       || '<p style="font-size:14px;color:#555B6E;margin:18px 0 0">You&rsquo;ll be a moderator as soon as your account is confirmed. This invitation expires on '
       || to_char(p_expires, 'FMMonth FMDD, YYYY') || '.</p>'
       || '<p style="font-size:12px;color:#555B6E;margin:18px 0 0">Please don&rsquo;t forward this email; the church code is meant for the Follow Church community. If you weren&rsquo;t expecting it, you can ignore it.</p>'
       || '</div></div>';

  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'from', '“One Another” Board <alerts@board.follow-church.com>',
      'to', jsonb_build_array(p_email),
      'subject', 'You’re invited to moderate the “One Another” Board',
      'html', html
    )
  );
exception when others then
  raise warning 'Moderator invite email failed: %', sqlerrm;
end $$;

create or replace function public.list_moderator_invites()
returns table (email text, invited_at timestamptz, expires_at timestamptz)
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  delete from public.moderator_invites i where i.expires_at <= now();
  return query select i.email, i.invited_at, i.expires_at from public.moderator_invites i order by i.invited_at;
end $$;

create or replace function public.cancel_moderator_invite(p_email text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  delete from public.moderator_invites where email = lower(btrim(coalesce(p_email, '')));
end $$;

-- When an invited person confirms their new account, make them a moderator.
create or replace function public.claim_moderator_invite()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  inv public.moderator_invites;
begin
  if new.email_confirmed_at is not null
     and (tg_op = 'INSERT' or old.email_confirmed_at is null) then
    delete from public.moderator_invites
     where email = lower(new.email) and expires_at > now()
    returning * into inv;
    if found then
      insert into public.moderators (user_id) values (new.id) on conflict do nothing;
      perform public.notify_moderators(
        'New moderator: ' || lower(new.email),
        'An invited moderator just joined.',
        lower(new.email) || ' accepted their invitation and is now a moderator of the board.'
      );
    end if;
  end if;
  return new;
exception when others then
  -- Never block someone from creating an account because of this.
  raise warning 'Moderator invite claim failed: %', sqlerrm;
  return new;
end $$;

-- =====================================================================
-- Blocking accounts
-- =====================================================================

-- Blocked accounts can't add or change anything (deleting their own posts or account still works).
create or replace function public.stop_blocked_writes()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and exists (select 1 from public.blocked_users where user_id = auth.uid()) then
    raise exception 'Your account can''t post or respond on the board right now. If you think this is a mistake, please contact the church office.';
  end if;
  return new;
end $$;

create or replace function public.block_user(p_post_id uuid, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  target uuid;
  addr text;
  me text;
begin
  perform public.require_user();
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  select author_id into target from public.posts where id = p_post_id;
  if target is null then raise exception 'That post no longer exists.'; end if;
  if exists (select 1 from public.moderators where user_id = target) then
    raise exception 'Moderators can''t be blocked. Remove them as a moderator first.';
  end if;
  if char_length(public.clean(p_reason)) > 300 then raise exception 'Please keep the reason under 300 characters.'; end if;

  insert into public.blocked_users (user_id, blocked_by, reason) values (target, auth.uid(), public.clean(p_reason))
  on conflict (user_id) do update set blocked_by = excluded.blocked_by, blocked_at = now(), reason = excluded.reason;

  perform set_config('board.quiet', 'on', true);
  update public.posts set status = 'rejected', review_note = coalesce(review_note, 'Removed by a moderator.')
   where author_id = target and status in ('pending', 'open');
  perform set_config('board.quiet', 'off', true);

  select email into addr from auth.users where id = target;
  select coalesce(display_name, 'A moderator') into me from public.profiles where id = auth.uid();
  perform public.notify_moderators(
    'Account blocked: ' || coalesce(addr, 'unknown'),
    'An account was blocked.',
    coalesce(addr, 'An account') || ' was blocked by ' || coalesce(me, 'a moderator') || '.' ||
    case when public.clean(p_reason) is not null then E'\n\nReason: ' || public.clean(p_reason) else '' end ||
    E'\n\nTheir open and waiting posts were taken down. You can unblock them on the Review tab.'
  );
end $$;

create or replace function public.list_blocked()
returns table (email text, display_name text, blocked_at timestamptz, reason text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  return query
    select u.email::text, p.display_name, b.blocked_at, b.reason
      from public.blocked_users b
      join auth.users u on u.id = b.user_id
      left join public.profiles p on p.id = b.user_id
     order by b.blocked_at desc;
end $$;

create or replace function public.unblock_user(p_email text)
returns void language plpgsql security definer set search_path = public as $$
declare me text;
begin
  perform public.require_user();
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  delete from public.blocked_users b using auth.users u
   where u.id = b.user_id and lower(u.email) = lower(btrim(coalesce(p_email, '')));
  if not found then raise exception 'That account isn''t blocked.'; end if;
  select coalesce(display_name, 'A moderator') into me from public.profiles where id = auth.uid();
  perform public.notify_moderators(
    'Account unblocked: ' || lower(btrim(p_email)),
    'An account was unblocked.',
    lower(btrim(p_email)) || ' was unblocked by ' || coalesce(me, 'a moderator') || '. They can post again; their earlier posts stay down unless they edit and resend them.'
  );
end $$;

-- =====================================================================
-- Emails (sent through Resend with the resend_alerts_key secret in the Vault)
-- =====================================================================

-- One email to every moderator.
create or replace function public.notify_moderators(p_subject text, p_heading text, p_detail text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare
  api_key text;
  board_url constant text := 'https://oneanother.follow-church.com/#review';
  html text;
  m record;
begin
  begin
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'resend_alerts_key' limit 1;
  exception when others then
    api_key := null;
  end;
  if api_key is null or api_key = '' then
    return;
  end if;

  html := '<div style="font-family:Arial,Helvetica,sans-serif;max-width:520px;margin:0 auto;color:#0B0F1F">'
       || '<div style="background:#0A1650;color:#fff;padding:18px 22px;border-bottom:4px solid #0066FF">'
       || '<div style="font-size:12px;letter-spacing:2px;text-transform:uppercase;opacity:.75">Follow Church</div>'
       || '<div style="font-size:22px;font-weight:bold">&ldquo;One Another&rdquo; Board</div></div>'
       || '<div style="padding:22px">'
       || '<p style="font-size:17px;font-weight:bold;margin:0 0 8px">' || public.html_escape(p_heading) || '</p>'
       || '<p style="font-size:15px;line-height:1.5;margin:0 0 20px;white-space:pre-wrap">' || public.html_escape(p_detail) || '</p>'
       || '<a href="' || board_url || '" style="display:inline-block;background:#0066FF;color:#fff;text-decoration:none;font-weight:bold;padding:10px 18px;border-radius:999px">Open the Review tab</a>'
       || '<p style="font-size:12px;color:#555B6E;margin:24px 0 0">You get these emails because you are a moderator of the board.</p>'
       || '</div></div>';

  for m in
    select u.email from public.moderators mo join auth.users u on u.id = mo.user_id where u.email is not null
  loop
    begin
      perform net.http_post(
        url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
        body := jsonb_build_object(
          'from', '“One Another” Board <alerts@board.follow-church.com>',
          'to', jsonb_build_array(m.email),
          'subject', p_subject,
          'html', html
        )
      );
    exception when others then
      raise warning 'Review alert to a moderator failed: %', sqlerrm;
    end;
  end loop;
exception when others then
  raise warning 'Review alerts failed: %', sqlerrm;
end $$;

-- One email to one person (used for emails to posters).
create or replace function public.send_board_email(
  p_to text, p_subject text, p_heading text, p_detail text,
  p_button_text text default 'Open the board', p_button_url text default 'https://oneanother.follow-church.com/'
) returns void language plpgsql security definer set search_path = public, extensions as $$
declare
  api_key text;
  html text;
begin
  if coalesce(p_to, '') = '' then return; end if;
  begin
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'resend_alerts_key' limit 1;
  exception when others then
    api_key := null;
  end;
  if api_key is null or api_key = '' then return; end if;

  html := '<div style="font-family:Arial,Helvetica,sans-serif;max-width:520px;margin:0 auto;color:#0B0F1F">'
       || '<div style="background:#0A1650;color:#fff;padding:18px 22px;border-bottom:4px solid #0066FF">'
       || '<div style="font-size:12px;letter-spacing:2px;text-transform:uppercase;opacity:.75">Follow Church</div>'
       || '<div style="font-size:22px;font-weight:bold">&ldquo;One Another&rdquo; Board</div></div>'
       || '<div style="padding:22px">'
       || '<p style="font-size:17px;font-weight:bold;margin:0 0 8px">' || public.html_escape(p_heading) || '</p>'
       || '<p style="font-size:15px;line-height:1.5;margin:0 0 20px;white-space:pre-wrap">' || public.html_escape(p_detail) || '</p>'
       || '<a href="' || public.html_escape(p_button_url) || '" style="display:inline-block;background:#0066FF;color:#fff;text-decoration:none;font-weight:bold;padding:10px 18px;border-radius:999px">' || public.html_escape(p_button_text) || '</a>'
       || '<p style="font-size:12px;color:#555B6E;margin:24px 0 0">You get this email because you posted on the board.</p>'
       || '</div></div>';

  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'from', '“One Another” Board <alerts@board.follow-church.com>',
      'to', jsonb_build_array(p_to),
      'subject', p_subject,
      'html', html
    )
  );
exception when others then
  raise warning 'Board email failed: %', sqlerrm;
end $$;

create or replace function public.alert_new_post()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  label text := case new.kind::text
    when 'prayer' then 'prayer request'
    when 'need' then 'need'
    when 'free' then 'Freecycle item'
    else 'trade listing' end;
begin
  if new.status = 'pending' then
    perform public.notify_moderators(
      'New ' || label || ' to review: ' || left(new.title, 60),
      'A new ' || label || ' is waiting for your review.',
      new.title || case when coalesce(new.body, '') <> '' then E'\n\n' || left(new.body, 400) else '' end
    );
  end if;
  return new;
exception when undefined_function then
  return new;
end $$;

create or replace function public.alert_report()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  t text;
begin
  select title into t from public.posts where id = new.post_id;
  perform public.notify_moderators(
    'A post was reported: ' || left(coalesce(t, 'a post'), 60),
    'Someone reported a post on the board.',
    coalesce(t, '') || E'\n\nReason: ' || coalesce(nullif(new.reason, ''), 'No reason given')
  );
  return new;
end $$;

create or replace function public.alert_testimony()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.testimony_status = 'pending' and new.testimony is distinct from old.testimony then
    perform public.notify_moderators(
      'New testimony to review: ' || left(new.title, 60),
      'Someone shared a testimony that is waiting for your review.',
      new.title || E'\n\n' || left(new.testimony, 400)
    );
  end if;
  return new;
exception when undefined_function then
  return new;
end $$;

create or replace function public.alert_new_account()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.email_confirmed_at is not null
     and (tg_op = 'INSERT' or old.email_confirmed_at is null) then
    perform public.notify_moderators(
      'New account on the board: ' || coalesce(new.email, 'unknown email'),
      'Someone just created an account on the board.',
      'Email: ' || coalesce(new.email, 'unknown') ||
      E'\n\nThey''ll choose the name shown on their posts the first time they sign in.'
    );
  end if;
  return new;
exception when others then
  -- Never block someone from creating an account because an alert failed.
  raise warning 'New account alert failed: %', sqlerrm;
  return new;
end $$;

create or replace function public.alert_answered_prayer()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  who text;
begin
  if new.kind = 'prayer' and new.status = 'closed' and old.status = 'open' then
    select display_name into who from public.profiles where id = new.author_id;
    perform public.notify_moderators(
      'Prayer answered: ' || left(new.title, 60),
      'A prayer request was just marked answered.',
      new.title ||
      E'\n\nShared by ' || coalesce(who, 'a member') ||
      case when new.hide_name then ' (name hidden from others on the board)' else '' end || '.' ||
      E'\n\nIt stays on the board, shown in green as answered. If they share a testimony, it will come to the Review tab for approval.'
    );
  end if;
  return new;
exception when others then
  -- Never block marking a prayer answered because an alert failed.
  raise warning 'Answered prayer alert failed: %', sqlerrm;
  return new;
end $$;

create or replace function public.alert_post_decision()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  addr text;
  label text := public.post_label(new.kind);
  mine constant text := 'https://oneanother.follow-church.com/#mine';
begin
  -- Blocking an account takes its posts down without emailing the person.
  if current_setting('board.quiet', true) = 'on' then return new; end if;
  select email into addr from auth.users where id = new.author_id;

  if old.status = 'pending' and new.status = 'open' then
    perform public.send_board_email(addr,
      'Your ' || label || ' is on the board',
      'Your ' || label || ' was approved.',
      '“' || new.title || '” is now on the “One Another” Board for the Follow Church community to see.',
      'See your posts', mine);
  elsif new.status = 'rejected' and old.status <> 'rejected' then
    perform public.send_board_email(addr,
      'Your ' || label || ' wasn’t approved',
      'A moderator didn’t approve your ' || label || '.',
      '“' || new.title || '”' ||
      case when new.review_note is not null then E'\n\nReason: ' || new.review_note else '' end ||
      E'\n\nYou can edit it and send it again from “My posts.” If you have questions, please reach out to the church office.',
      'See your posts', mine);
  elsif new.status = 'pending' and old.status <> 'pending' then
    perform public.notify_moderators(
      'Edited ' || label || ' to review: ' || left(new.title, 60),
      'An edited ' || label || ' is waiting for your review.',
      new.title || case when coalesce(new.body, '') <> '' then E'\n\n' || left(new.body, 400) else '' end
    );
  end if;

  if old.testimony_status = 'pending' and new.testimony_status = 'approved' then
    perform public.send_board_email(addr,
      'Your testimony is on the board',
      'Thank you for sharing what God has done.',
      'Your testimony on “' || new.title || '” was approved and is now on the board for others to rejoice with you.',
      'See your posts', mine);
  elsif old.testimony_status = 'pending' and new.testimony_status = 'declined' then
    perform public.send_board_email(addr,
      'About your testimony',
      'A moderator didn’t approve your testimony.',
      'Your testimony on “' || new.title || '” wasn’t approved. You can edit it and share it again from “My posts.” If you have questions, please reach out to the church office.',
      'See your posts', mine);
  end if;
  return new;
exception when others then
  -- Never block a moderator's decision because an email failed.
  raise warning 'Post decision email failed: %', sqlerrm;
  return new;
end $$;

create or replace function public.send_expiry_reminders()
returns int language plpgsql security definer set search_path = public as $$
declare
  r record;
  sent int := 0;
begin
  for r in
    select p.id, p.kind, p.title, p.expires_at, u.email
      from public.posts p join auth.users u on u.id = p.author_id
     where p.status = 'open'
       and p.expires_at > now() and p.expires_at <= now() + interval '3 days'
       and p.reminded_for is distinct from p.expires_at
  loop
    perform public.send_board_email(r.email,
      'Your ' || public.post_label(r.kind) || ' comes down soon',
      'Your ' || public.post_label(r.kind) || ' will come down on ' || to_char(r.expires_at, 'FMMonth FMDD') || '.',
      '“' || r.title || '”' || E'\n\nIf you still need it up, open “My posts” and choose Renew to keep it on the board for another 60 days. If it''s no longer needed, you don''t need to do anything.',
      'Renew in My posts', 'https://oneanother.follow-church.com/#mine');
    update public.posts set reminded_for = r.expires_at where id = r.id;
    sent := sent + 1;
  end loop;
  return sent;
end $$;

create or replace function public.send_prayer_digest()
returns int language plpgsql security definer set search_path = public, extensions as $$
declare
  api_key text;
  items text := '';
  n int := 0;
  r record;
  s record;
  html text;
  sent int := 0;
begin
  begin
    select decrypted_secret into api_key from vault.decrypted_secrets where name = 'resend_alerts_key' limit 1;
  exception when others then api_key := null;
  end;
  if api_key is null or api_key = '' then return 0; end if;

  for r in
    select p.title, p.body, p.hide_name, pr.display_name
      from public.posts p join public.profiles pr on pr.id = p.author_id
     where p.kind = 'prayer' and p.status = 'open' and p.expires_at > now()
       and coalesce(p.reviewed_at, p.created_at) > now() - interval '7 days'
     order by p.created_at
  loop
    n := n + 1;
    items := items || '<li style="margin:0 0 14px"><b>' || public.html_escape(r.title) || '</b>'
          || case when coalesce(r.body, '') <> '' then '<br><span style="color:#333">' || public.html_escape(left(r.body, 240)) || case when char_length(r.body) > 240 then '…' else '' end || '</span>' else '' end
          || '<br><span style="font-size:13px;color:#555B6E">' || case when r.hide_name then 'A member of the Follow Church community' else public.html_escape(r.display_name) end || '</span></li>';
  end loop;
  if n = 0 then return 0; end if;

  for s in
    select u.email, p.digest_token from public.profiles p join auth.users u on u.id = p.id
     where p.digest and u.email is not null
       and not exists (select 1 from public.blocked_users b where b.user_id = p.id)
  loop
    html := '<div style="font-family:Arial,Helvetica,sans-serif;max-width:560px;margin:0 auto;color:#0B0F1F">'
         || '<div style="background:#0A1650;color:#fff;padding:18px 22px;border-bottom:4px solid #0066FF">'
         || '<div style="font-size:12px;letter-spacing:2px;text-transform:uppercase;opacity:.75">Follow Church</div>'
         || '<div style="font-size:22px;font-weight:bold">&ldquo;One Another&rdquo; Board</div></div>'
         || '<div style="padding:22px">'
         || '<p style="font-size:17px;font-weight:bold;margin:0 0 14px">New prayer requests this week</p>'
         || '<ul style="font-size:15px;line-height:1.45;margin:0 0 18px;padding-left:20px">' || items || '</ul>'
         || '<a href="https://oneanother.follow-church.com/" style="display:inline-block;background:#0066FF;color:#fff;text-decoration:none;font-weight:bold;padding:10px 18px;border-radius:999px">Pray with us</a>'
         || '<p style="font-size:12px;color:#555B6E;margin:24px 0 0">You get this weekly email because you turned it on in your board account. '
         || '<a href="https://oneanother.follow-church.com/#unsubscribe-' || s.digest_token || '" style="color:#555B6E">Stop these emails</a>.</p>'
         || '</div></div>';
    begin
      perform net.http_post(
        url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
        body := jsonb_build_object(
          'from', '“One Another” Board <alerts@board.follow-church.com>',
          'to', jsonb_build_array(s.email),
          'subject', n || ' new prayer request' || case when n = 1 then '' else 's' end || ' this week',
          'html', html
        )
      );
      sent := sent + 1;
    exception when others then
      raise warning 'Prayer digest email failed: %', sqlerrm;
    end;
  end loop;
  return sent;
end $$;

-- =====================================================================
-- Triggers
-- =====================================================================

drop trigger if exists posts_stop_blocked on public.posts;
create trigger posts_stop_blocked before insert or update on public.posts
  for each row execute function public.stop_blocked_writes();
drop trigger if exists prayers_stop_blocked on public.prayers;
create trigger prayers_stop_blocked before insert or update on public.prayers
  for each row execute function public.stop_blocked_writes();
drop trigger if exists reports_stop_blocked on public.reports;
create trigger reports_stop_blocked before insert or update on public.reports
  for each row execute function public.stop_blocked_writes();
drop trigger if exists profiles_stop_blocked on public.profiles;
create trigger profiles_stop_blocked before insert or update on public.profiles
  for each row execute function public.stop_blocked_writes();

drop trigger if exists posts_review_alert on public.posts;
create trigger posts_review_alert after insert on public.posts
  for each row execute function public.alert_new_post();
drop trigger if exists reports_review_alert on public.reports;
create trigger reports_review_alert after insert on public.reports
  for each row execute function public.alert_report();
drop trigger if exists posts_testimony_alert on public.posts;
create trigger posts_testimony_alert after update of testimony on public.posts
  for each row execute function public.alert_testimony();
drop trigger if exists posts_answered_alert on public.posts;
create trigger posts_answered_alert after update of status on public.posts
  for each row execute function public.alert_answered_prayer();
drop trigger if exists posts_decision_alert on public.posts;
create trigger posts_decision_alert after update of status, testimony_status on public.posts
  for each row execute function public.alert_post_decision();

drop trigger if exists users_new_account_alert on auth.users;
create trigger users_new_account_alert after insert or update of email_confirmed_at on auth.users
  for each row execute function public.alert_new_account();
drop trigger if exists users_claim_moderator_invite on auth.users;
create trigger users_claim_moderator_invite after insert or update of email_confirmed_at on auth.users
  for each row execute function public.claim_moderator_invite();

-- =====================================================================
-- Scheduled jobs (pg_cron, times in UTC)
-- =====================================================================

-- Daily: remind authors 3 days before an open post comes down.
select cron.schedule('board-expiry-reminders', '0 15 * * *', 'select public.send_expiry_reminders()');
-- Mondays at 13:00 UTC (about 8 a.m. Eastern): the weekly prayer email.
select cron.schedule('board-prayer-digest', '0 13 * * 1', 'select public.send_prayer_digest()');

-- =====================================================================
-- Who can call what
-- =====================================================================

-- Start from nothing (Supabase lets everyone call new functions by default), then allow
-- only what the site needs.
revoke execute on all functions in schema public from public, anon, authenticated;

-- Anyone, signed in or not.
grant execute on function
  public.get_me(), public.is_moderator(), public.post_label(public.post_kind), public.unsubscribe_digest(uuid)
to anon, authenticated;

-- Signed-in people (each function also checks who is calling, e.g. "Moderators only.").
grant execute on function
  public.set_display_name(text), public.set_digest(boolean), public.delete_my_account(),
  public.create_post(text, text, text, text, text, text, text, text, boolean, text, timestamptz, date, text[], boolean),
  public.update_post(uuid, text, text, text, text, text, text, text, boolean, text, timestamptz, text[], boolean),
  public.set_post_status(uuid, text, text), public.set_testimony(uuid, text, boolean),
  public.review_testimony(uuid, boolean), public.renew_post(uuid), public.delete_post(uuid),
  public.toggle_prayer(uuid), public.report_post(uuid, text), public.list_reports(uuid),
  public.get_signup_code(), public.set_signup_code(text),
  public.list_moderators(), public.add_moderator(text), public.remove_moderator(text),
  public.list_moderator_invites(), public.cancel_moderator_invite(text),
  public.block_user(uuid, text), public.list_blocked(), public.unblock_user(text)
to authenticated;

-- Supabase Auth calls this one at sign-up.
grant execute on function public.hook_before_user_created(jsonb) to supabase_auth_admin;

-- ---------- Make yourself a moderator ----------
-- After you sign in to the site once, run this with your sign-in email:
--   insert into public.moderators (user_id)
--   select id from auth.users where email = 'you@example.org';
-- After that, add or invite other moderators from the Review tab.
