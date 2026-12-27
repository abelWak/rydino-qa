-- Rydino: people outside the Houston area who want to know when Rydino launches near them.
-- The apps save the email, name, rider/driver role and approximate location here.
-- Run once in Supabase: SQL Editor > New query > paste this file > Run. Safe to run again.

create table if not exists public.waitlist (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  user_id uuid,
  role text not null check (role in ('rider', 'driver')),
  email text not null,
  name text,
  lat double precision,          -- rounded to about 100 m
  lng double precision,
  place text,                    -- e.g. "Main Street, Austin"
  miles_from_houston numeric
);
create unique index if not exists waitlist_email_role on public.waitlist (lower(email), role);

-- only admins can read it; everyone else adds themselves through join_waitlist
alter table public.waitlist enable row level security;
drop policy if exists waitlist_admin_read on public.waitlist;
create policy waitlist_admin_read on public.waitlist for select using (public.is_admin());

create or replace function public.join_waitlist(p_email text, p_role text, p_lat double precision, p_lng double precision,
                                                p_place text default null, p_name text default null)
 returns boolean
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare me uuid := auth.uid(); em text := lower(trim(coalesce(p_email, '')));
begin
  if me is null then raise exception 'not signed in'; end if;
  if length(em) > 254 or em !~ '^[^@\s]+@[^@\s]+\.[^@\s]{2,}$' then raise exception 'enter a valid email address'; end if;
  if p_role not in ('rider', 'driver') then raise exception 'unknown role'; end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    raise exception 'missing location';
  end if;
  if (select count(*) from waitlist where user_id = me and updated_at > now() - interval '1 hour') >= 5 then
    raise exception 'too many tries, please wait a little';
  end if;
  insert into waitlist (user_id, role, email, name, lat, lng, place, miles_from_houston)
  values (me, p_role, em, nullif(left(trim(coalesce(p_name, '')), 40), ''),
          round(p_lat::numeric, 3), round(p_lng::numeric, 3), nullif(left(trim(coalesce(p_place, '')), 120), ''),
          round(hav_miles(p_lat, p_lng, 29.7604, -95.3698)::numeric, 1))
  on conflict (lower(email), role) do update
     set user_id = excluded.user_id, name = coalesce(excluded.name, waitlist.name), lat = excluded.lat, lng = excluded.lng,
         place = coalesce(excluded.place, waitlist.place), miles_from_houston = excluded.miles_from_houston, updated_at = now();
  return true;
end $function$;

-- some projects don't let signed-in users read new tables by default; the row rule above limits reads to admins
grant select on public.waitlist to authenticated;
grant execute on function public.join_waitlist(text, text, double precision, double precision, text, text) to authenticated;

notify pgrst, 'reload schema';
