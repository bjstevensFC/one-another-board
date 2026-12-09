-- Update: "Add moderator" invites people who don't have an account yet.
-- They get an email with a link to the board and the church code. When they create an
-- account with that email address and confirm it, they become a moderator automatically.
-- Invitations expire after 14 days.
-- Needs 2026-11-13-review-alerts.sql, 2026-11-13-church-code.sql and
-- 2026-12-09-manage-moderators.sql to be set up first.
-- Run once in Supabase → SQL Editor (safe to run again).

create table if not exists public.moderator_invites (
  email      text primary key check (email = lower(email)),
  invited_by uuid references auth.users (id) on delete set null,
  invited_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '14 days'
);
alter table public.moderator_invites enable row level security;
revoke all on public.moderator_invites from anon, authenticated;

-- Email the invitation (through Resend, like the moderator alerts). Never raises.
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

revoke execute on function public.send_moderator_invite(text, text, timestamptz) from public, anon, authenticated;

-- Add a moderator now if they have an account; otherwise invite them.
-- Returns 'added' or 'invited'.
drop function if exists public.add_moderator(text);
create function public.add_moderator(p_email text)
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

-- Invitations still waiting (expired ones are cleared out here).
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

revoke execute on function public.add_moderator(text), public.list_moderator_invites(), public.cancel_moderator_invite(text) from public, anon;
grant execute on function public.add_moderator(text), public.list_moderator_invites(), public.cancel_moderator_invite(text) to authenticated;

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

revoke execute on function public.claim_moderator_invite() from public, anon, authenticated;

drop trigger if exists users_claim_moderator_invite on auth.users;
create trigger users_claim_moderator_invite
  after insert or update of email_confirmed_at on auth.users
  for each row execute function public.claim_moderator_invite();
