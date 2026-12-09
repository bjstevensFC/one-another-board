-- Update: account and privacy features.
--   • Moderators can block an account (it can still read the board, but can't post, pray along,
--     report or change its name), and unblock it from the Review tab.
--   • People can delete their own account and everything they posted.
--   • Prayer requests can be "members only" (hidden from people who aren't signed in).
--   • A weekly email of new prayer requests for people who turn it on (with one-click unsubscribe).
-- Needs 2026-12-10-poster-emails.sql and 2026-12-10-edit-posts.sql first.
-- Run once in Supabase → SQL Editor (safe to run again).

-- ===== Blocking accounts =====
create table if not exists public.blocked_users (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  blocked_by uuid references auth.users (id) on delete set null,
  blocked_at timestamptz not null default now(),
  reason     text check (char_length(reason) <= 300)
);
alter table public.blocked_users enable row level security;
revoke all on public.blocked_users from anon, authenticated;

-- Blocked accounts can't add or change anything (deleting their own posts or account still works).
create or replace function public.stop_blocked_writes()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and exists (select 1 from public.blocked_users where user_id = auth.uid()) then
    raise exception 'Your account can''t post or respond on the board right now. If you think this is a mistake, please contact the church office.';
  end if;
  return new;
end $$;
revoke execute on function public.stop_blocked_writes() from public, anon, authenticated;

drop trigger if exists posts_stop_blocked on public.posts;
create trigger posts_stop_blocked before insert or update on public.posts for each row execute function public.stop_blocked_writes();
drop trigger if exists prayers_stop_blocked on public.prayers;
create trigger prayers_stop_blocked before insert or update on public.prayers for each row execute function public.stop_blocked_writes();
drop trigger if exists reports_stop_blocked on public.reports;
create trigger reports_stop_blocked before insert or update on public.reports for each row execute function public.stop_blocked_writes();
drop trigger if exists profiles_stop_blocked on public.profiles;
create trigger profiles_stop_blocked before insert or update on public.profiles for each row execute function public.stop_blocked_writes();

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

-- Block the person who wrote a post. Their open and waiting posts come down quietly.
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

revoke execute on function public.block_user(uuid, text), public.list_blocked(), public.unblock_user(text) from public, anon;
grant execute on function public.block_user(uuid, text), public.list_blocked(), public.unblock_user(text) to authenticated;

-- ===== Deleting your own account =====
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
revoke execute on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

-- ===== Members-only prayer requests =====
alter table public.posts add column if not exists members_only boolean not null default false;

drop function if exists public.create_post(text, text, text, text, text, text, text, text, boolean, text, timestamptz, date, text[]);
drop function if exists public.create_post(text, text, text, text, text, text, text, text, boolean, text, timestamptz, date, text[], boolean);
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

revoke execute on function public.create_post(text, text, text, text, text, text, text, text, boolean, text, timestamptz, date, text[], boolean) from public, anon;
grant execute on function public.create_post(text, text, text, text, text, text, text, text, boolean, text, timestamptz, date, text[], boolean) to authenticated;

drop function if exists public.update_post(uuid, text, text, text, text, text, text, text, boolean, text, timestamptz, text[]);
drop function if exists public.update_post(uuid, text, text, text, text, text, text, text, boolean, text, timestamptz, text[], boolean);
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

revoke execute on function public.update_post(uuid, text, text, text, text, text, text, text, boolean, text, timestamptz, text[], boolean) from public, anon;
grant execute on function public.update_post(uuid, text, text, text, text, text, text, text, boolean, text, timestamptz, text[], boolean) to authenticated;

-- Members-only requests are hidden from people who aren't signed in.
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
grant select on public.board_posts to anon, authenticated;

-- ===== Weekly email of new prayer requests =====
alter table public.profiles add column if not exists digest boolean not null default false;
alter table public.profiles add column if not exists digest_token uuid not null default gen_random_uuid();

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
grant execute on function public.get_me() to anon, authenticated;

create or replace function public.set_digest(p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := public.require_user();
begin
  update public.profiles set digest = coalesce(p_on, false) where id = uid;
  if not found then raise exception 'Add your name before changing email settings.'; end if;
end $$;
revoke execute on function public.set_digest(boolean) from public, anon;
grant execute on function public.set_digest(boolean) to authenticated;

-- The unsubscribe link in each weekly email works without signing in.
create or replace function public.unsubscribe_digest(p_token uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  update public.profiles set digest = false where digest_token = p_token and digest;
  return found;
end $$;
revoke execute on function public.unsubscribe_digest(uuid) from public;
grant execute on function public.unsubscribe_digest(uuid) to anon, authenticated;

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
revoke execute on function public.send_prayer_digest() from public, anon, authenticated;

-- Mondays at 13:00 UTC (about 8 a.m. Eastern).
select cron.schedule('board-prayer-digest', '0 13 * * 1', 'select public.send_prayer_digest()');
