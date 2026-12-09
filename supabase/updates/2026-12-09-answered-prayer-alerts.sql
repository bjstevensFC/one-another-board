-- Update: email moderators when someone marks their prayer request answered.
-- Needs the review alerts update (2026-11-13-review-alerts.sql) to be set up first.
-- Run once in Supabase → SQL Editor (safe to run again).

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

revoke execute on function public.alert_answered_prayer() from public, anon, authenticated;

drop trigger if exists posts_answered_alert on public.posts;
create trigger posts_answered_alert
  after update of status on public.posts
  for each row execute function public.alert_answered_prayer();
