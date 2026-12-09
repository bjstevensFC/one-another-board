-- Update: email posters about their posts.
--   • When a moderator approves or declines their post (with an optional reason for declines)
--   • When a moderator approves or declines their testimony
--   • A reminder 3 days before an open post expires, with a link to renew it
-- Also emails moderators when someone edits a post and it needs review again.
-- Needs 2026-11-13-review-alerts.sql to be set up first (the Resend key in the Vault).
-- Run once in Supabase → SQL Editor (safe to run again).

alter table public.posts add column if not exists review_note text check (char_length(review_note) <= 300);
alter table public.posts add column if not exists reminded_for timestamptz;  -- expiry date we last sent a reminder for

-- One email to one person, in the board's style. Never raises.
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

revoke execute on function public.send_board_email(text, text, text, text, text, text) from public, anon, authenticated;

create or replace function public.post_label(k public.post_kind)
returns text language sql immutable as $$
  select case k::text when 'prayer' then 'prayer request' when 'need' then 'need'
                      when 'skill' then 'trade listing' when 'free' then 'Freecycle item' else 'post' end;
$$;

-- Moderators can now give a reason when they decline a post.
drop function if exists public.set_post_status(uuid, text);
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

revoke execute on function public.set_post_status(uuid, text, text) from public, anon;
grant execute on function public.set_post_status(uuid, text, text) to authenticated;

-- Emails when a moderator decides on a post or testimony, and when an edited post needs review.
create or replace function public.alert_post_decision()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  addr text;
  label text := public.post_label(new.kind);
  mine constant text := 'https://oneanother.follow-church.com/#mine';
begin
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

revoke execute on function public.alert_post_decision() from public, anon, authenticated;

drop trigger if exists posts_decision_alert on public.posts;
create trigger posts_decision_alert
  after update of status, testimony_status on public.posts
  for each row execute function public.alert_post_decision();

-- Daily: remind authors 3 days before an open post comes down.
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

revoke execute on function public.send_expiry_reminders() from public, anon, authenticated;

create extension if not exists pg_cron;
select cron.schedule('board-expiry-reminders', '0 15 * * *', 'select public.send_expiry_reminders()');

-- Authors and moderators can see why a post was declined.
drop view if exists public.board_posts;
create view public.board_posts as
select
  p.id, p.kind, p.title, p.body, p.category, p.trade, p.area, p.rate,
  p.status, p.created_at, p.expires_at, p.hide_name, p.website, p.tags,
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
where (p.status in ('open', 'closed') and p.expires_at > now())
   or p.author_id = auth.uid()
   or public.is_moderator();

-- The view runs with its owner's rights and applies the rules above itself.
grant select on public.board_posts to anon, authenticated;
