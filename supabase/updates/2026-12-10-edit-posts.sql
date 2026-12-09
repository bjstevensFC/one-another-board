-- Update: authors can edit their own posts.
-- An edited post goes back to a moderator for review before it shows again
-- (moderators' own edits go straight through). Declined posts can be fixed and sent again.
-- Answered / met / closed posts need to be reopened before editing.
-- Needs 2026-12-10-poster-emails.sql (for the review_note column and the "edited post" alert).
-- Run once in Supabase → SQL Editor (safe to run again).

create or replace function public.update_post(
  p_id uuid, p_title text, p_body text default '',
  p_category text default null, p_trade text default null, p_area text default null,
  p_rate text default null, p_contact text default null, p_hide_name boolean default false,
  p_website text default null, p_expires_at timestamptz default null, p_tags text[] default null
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
    expires_at = expires,
    review_note = null,
    status    = case when public.is_moderator() then p.status else 'pending'::public.post_status end
  where id = p_id;
end $$;

revoke execute on function public.update_post(uuid, text, text, text, text, text, text, text, boolean, text, timestamptz, text[]) from public, anon;
grant execute on function public.update_post(uuid, text, text, text, text, text, text, text, boolean, text, timestamptz, text[]) to authenticated;
