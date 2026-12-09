-- Update: moderators can see, add and remove moderators from the Review tab.
-- Moderators are emailed whenever someone is added or removed.
-- Run once in Supabase → SQL Editor (safe to run again).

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
returns void language plpgsql security definer set search_path = public as $$
declare
  target uuid;
  me text;
begin
  if not public.is_moderator() then raise exception 'Moderators only.'; end if;
  select id into target from auth.users where lower(email) = lower(btrim(coalesce(p_email, ''))) limit 1;
  if target is null then
    raise exception 'No account uses that email. Ask them to create an account on the board first, then try again.';
  end if;
  if exists (select 1 from public.moderators where user_id = target) then
    raise exception 'That person is already a moderator.';
  end if;
  insert into public.moderators (user_id) values (target);

  begin
    select coalesce(display_name, 'A moderator') into me from public.profiles where id = auth.uid();
    perform public.notify_moderators(
      'New moderator: ' || btrim(p_email),
      'Someone was made a moderator of the board.',
      btrim(p_email) || ' was added as a moderator by ' || coalesce(me, 'a moderator') || '.' ||
      E'\n\nModerators can approve posts and get these alert emails. If you didn''t expect this, check the Moderators list on the Review tab.'
    );
  exception when others then
    raise warning 'Moderator alert failed: %', sqlerrm;
  end;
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

revoke execute on function public.list_moderators(), public.add_moderator(text), public.remove_moderator(text) from public, anon;
grant execute on function public.list_moderators(), public.add_moderator(text), public.remove_moderator(text) to authenticated;
