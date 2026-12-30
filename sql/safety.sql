-- Rydino: driver documents, background checks, safety reports and driver-rates-rider.
-- Run once in Supabase: SQL Editor > New query > paste this file > Run. Safe to run again.
--
-- What it adds
--  * driver_documents: driver license, vehicle registration, insurance card and a vehicle photo,
--    stored as files in a private storage bucket (driver-docs). Admin accepts or rejects each one.
--  * Background check status on each driver (recorded by the admin from the check provider).
--  * A driver can only be approved, and can only send prices, when the background check passed
--    and all four documents are accepted and not expired. Admin can turn this off in Settings
--    ("Require driver documents") for testing.
--  * Drivers can no longer change their own approval or background check fields.
--  * safety_reports: SOS (911) taps and problems reported by riders or drivers.
--  * rides.rider_rating: drivers rate riders after a trip.

-- ---------- helper: is this call trusted (admin, or the SQL editor / service role)? ----------
create or replace function public.rydino_trusted() returns boolean
 language sql stable security definer set search_path to 'public'
as $$
  select public.is_admin()
      or coalesce(current_setting('rydino.trusted', true), '') = 'on'
      or coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') not in ('authenticated', 'anon')
$$;

-- ---------- background check fields on drivers ----------
alter table public.drivers add column if not exists bg_status text not null default 'not_started';
alter table public.drivers add column if not exists bg_consent_at timestamptz;
alter table public.drivers add column if not exists bg_checked_at timestamptz;
alter table public.drivers add column if not exists bg_provider text;
alter table public.drivers add column if not exists bg_note text;
do $$ begin
  alter table public.drivers add constraint drivers_bg_status_ok
    check (bg_status in ('not_started', 'consented', 'in_progress', 'passed', 'failed'));
exception when duplicate_object then null; end $$;

-- ---------- documents ----------
create table if not exists public.driver_documents (
  id uuid primary key default gen_random_uuid(),
  driver_id uuid not null references public.drivers(id) on delete cascade,
  kind text not null check (kind in ('license', 'registration', 'insurance', 'vehicle_photo')),
  path text not null,                -- file in the driver-docs bucket: <driver id>/<kind>-<time>.<ext>
  expires_on date,
  status text not null default 'pending' check (status in ('pending', 'accepted', 'rejected')),
  note text,                         -- reason when rejected
  uploaded_at timestamptz not null default now(),
  reviewed_at timestamptz,
  unique (driver_id, kind)
);
alter table public.driver_documents enable row level security;
drop policy if exists driver_documents_read on public.driver_documents;
create policy driver_documents_read on public.driver_documents for select
  using (driver_id = auth.uid() or public.is_admin());

-- private bucket for the files (10 MB, photos or PDF)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('driver-docs', 'driver-docs', false, 10485760,
        array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif', 'application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists driver_docs_upload on storage.objects;
create policy driver_docs_upload on storage.objects for insert to authenticated
  with check (bucket_id = 'driver-docs' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists driver_docs_replace on storage.objects;
create policy driver_docs_replace on storage.objects for update to authenticated
  using (bucket_id = 'driver-docs' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists driver_docs_read on storage.objects;
create policy driver_docs_read on storage.objects for select to authenticated
  using (bucket_id = 'driver-docs' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ---------- is this driver allowed to drive? ----------
create or replace function public.require_driver_docs() returns boolean
 language sql stable security definer set search_path to 'public'
as $$ select coalesce((select (cfg ->> 'requireDocs')::boolean from app_config where id = 1), true) $$;

create or replace function public.driver_missing(p_driver uuid) returns text[]
 language sql stable security definer set search_path to 'public'
as $$
  with need(kind, label, dated) as (values ('license', 'driver license', true), ('registration', 'vehicle registration', true),
                                           ('insurance', 'insurance card', true), ('vehicle_photo', 'vehicle photo', false)),
  today as (select (now() at time zone 'America/Chicago')::date d)
  select coalesce(array_agg(x order by o), '{}') from (
    select 0 o, 'background check' x from drivers where id = p_driver and bg_status <> 'passed'
    union all
    select 1, n.label || case when dd.id is null then ' (not uploaded)'
                              when dd.status = 'rejected' then ' (rejected)'
                              when n.dated and (dd.expires_on is null or dd.expires_on < (select d from today)) then ' (expired)'
                              when dd.status = 'pending' then ' (waiting for review)' end
      from need n left join driver_documents dd on dd.driver_id = p_driver and dd.kind = n.kind
     where dd.id is null or dd.status <> 'accepted'
        or (n.dated and (dd.expires_on is null or dd.expires_on < (select d from today)))
  ) m
$$;

create or replace function public.driver_ready(p_driver uuid) returns boolean
 language sql stable security definer set search_path to 'public'
as $$ select not public.require_driver_docs() or cardinality(public.driver_missing(p_driver)) = 0 $$;

-- guard the drivers table: only admin can approve or change background check fields,
-- and approval needs every check done
create or replace function public.rydino_driver_guard() returns trigger
 language plpgsql security definer set search_path to 'public'
as $$
declare miss text[];
begin
  if (new.bg_status, new.bg_consent_at, new.bg_checked_at, new.bg_provider, new.bg_note)
     is distinct from (old.bg_status, old.bg_consent_at, old.bg_checked_at, old.bg_provider, old.bg_note)
     and not public.rydino_trusted() then
    raise exception 'only Rydino can change background check details';
  end if;
  if new.status is distinct from old.status then
    if not public.rydino_trusted() then raise exception 'only Rydino can change your approval'; end if;
    if new.status = 'approved' and public.require_driver_docs() then
      miss := public.driver_missing(new.id);
      if cardinality(miss) > 0 then raise exception 'cannot approve yet. Missing: %', array_to_string(miss, ', '); end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists rydino_driver_guard on public.drivers;
create trigger rydino_driver_guard before update on public.drivers for each row execute function public.rydino_driver_guard();

-- new driver accounts always start unapproved with no background check
create or replace function public.rydino_driver_new() returns trigger
 language plpgsql security definer set search_path to 'public'
as $$
begin
  if not public.rydino_trusted() then
    if new.status = 'approved' then new.status := 'pending'; end if;
    new.bg_status := 'not_started'; new.bg_consent_at := null; new.bg_checked_at := null; new.bg_provider := null; new.bg_note := null;
  end if;
  return new;
end $$;
drop trigger if exists rydino_driver_new on public.drivers;
create trigger rydino_driver_new before insert on public.drivers for each row execute function public.rydino_driver_new();

-- a driver can only send a price when their documents are all good (catches expired documents too)
create or replace function public.rydino_quote_docs() returns trigger
 language plpgsql security definer set search_path to 'public'
as $$
declare miss text[];
begin
  if public.require_driver_docs() then
    miss := public.driver_missing(new.driver_id);
    if cardinality(miss) > 0 then
      raise exception 'your driver documents need attention: %. Open Account to fix this', array_to_string(miss, ', ');
    end if;
  end if;
  return new;
end $$;
drop trigger if exists rydino_quote_docs on public.ride_quotes;
create trigger rydino_quote_docs before insert on public.ride_quotes for each row execute function public.rydino_quote_docs();

-- ---------- driver functions ----------
-- (doc_quality.sql replaces this with a version that also records photo check warnings)
drop function if exists public.save_driver_document(text, text, date, text);
create or replace function public.save_driver_document(p_kind text, p_path text, p_expires date default null)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
declare me uuid := auth.uid();
begin
  if me is null or not exists (select 1 from drivers where id = me) then raise exception 'sign in as a driver first'; end if;
  if p_kind not in ('license', 'registration', 'insurance', 'vehicle_photo') then raise exception 'unknown document'; end if;
  if p_path is null or p_path not like me::text || '/' || p_kind || '-%' then raise exception 'wrong file'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'driver-docs' and name = p_path) then
    raise exception 'the file did not upload. Please try again';
  end if;
  if p_kind <> 'vehicle_photo' then
    if p_expires is null then raise exception 'enter the expiration date'; end if;
    if p_expires < (now() at time zone 'America/Chicago')::date then raise exception 'this document has expired'; end if;
    if p_expires > (now() at time zone 'America/Chicago')::date + interval '12 years' then raise exception 'check the expiration date'; end if;
  end if;
  if (select count(*) from driver_documents where driver_id = me and uploaded_at > now() - interval '1 hour') >= 20 then
    raise exception 'too many uploads, please wait a little';
  end if;
  insert into driver_documents (driver_id, kind, path, expires_on)
  values (me, p_kind, p_path, case when p_kind = 'vehicle_photo' then null else p_expires end)
  on conflict (driver_id, kind) do update
     set path = excluded.path, expires_on = excluded.expires_on, status = 'pending', note = null,
         uploaded_at = now(), reviewed_at = null;
  return true;
end $$;

create or replace function public.consent_background_check()
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
begin
  perform set_config('rydino.trusted', 'on', true);
  update drivers set bg_status = 'consented', bg_consent_at = now()
   where id = auth.uid() and bg_status = 'not_started';
  perform set_config('rydino.trusted', '', true);
  return true;
end $$;

-- everything the driver app shows on the Documents screen
create or replace function public.my_driver_checks()
 returns jsonb language sql stable security definer set search_path to 'public'
as $$
  select jsonb_build_object(
    'status', d.status, 'bg_status', d.bg_status, 'bg_consent_at', d.bg_consent_at, 'vehicle', d.vehicle, 'plate', d.plate,
    'required', public.require_driver_docs(), 'ready', public.driver_ready(d.id),
    'missing', to_jsonb(public.driver_missing(d.id)),
    'rating', (select round(avg(rating)::numeric, 2) from rides where driver_id = d.id and rating between 1 and 5),
    'ratings', (select count(*) from rides where driver_id = d.id and rating between 1 and 5),
    'docs', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'status', status, 'expires_on', expires_on, 'note', note, 'uploaded_at', uploaded_at))
                        from driver_documents where driver_id = d.id), '[]'::jsonb))
  from drivers d where d.id = auth.uid()
$$;

-- ---------- admin functions ----------
create or replace function public.admin_review_document(p_id uuid, p_status text, p_note text default null)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if p_status not in ('accepted', 'rejected') then raise exception 'unknown status'; end if;
  if p_status = 'rejected' and coalesce(trim(p_note), '') = '' then raise exception 'say why it was rejected so the driver can fix it'; end if;
  update driver_documents set status = p_status, note = case when p_status = 'rejected' then left(trim(p_note), 200) end, reviewed_at = now()
   where id = p_id;
  if not found then raise exception 'document not found'; end if;
  return true;
end $$;

create or replace function public.admin_set_background(p_driver uuid, p_status text, p_provider text default null, p_note text default null)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if p_status not in ('not_started', 'consented', 'in_progress', 'passed', 'failed') then raise exception 'unknown status'; end if;
  update drivers set bg_status = p_status,
         bg_provider = coalesce(nullif(left(trim(p_provider), 60), ''), bg_provider),
         bg_note = nullif(left(trim(coalesce(p_note, '')), 300), ''),
         bg_checked_at = case when p_status in ('passed', 'failed') then now() else bg_checked_at end,
         status = case when p_status = 'failed' and status = 'approved' then 'suspended' else status end
   where id = p_driver;
  if not found then raise exception 'driver not found'; end if;
  return true;
end $$;

-- ---------- safety reports ----------
create table if not exists public.safety_reports (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  ride_id uuid references public.rides(id) on delete set null,
  reporter_id uuid,
  reporter_role text check (reporter_role in ('rider', 'driver')),
  category text not null check (category in ('sos', 'unsafe_driving', 'harassment', 'wrong_person', 'accident', 'lost_item', 'other')),
  details text,
  lat double precision,
  lng double precision,
  status text not null default 'open' check (status in ('open', 'resolved')),
  resolved_at timestamptz,
  admin_note text
);
alter table public.safety_reports enable row level security;
drop policy if exists safety_reports_admin_read on public.safety_reports;
create policy safety_reports_admin_read on public.safety_reports for select using (public.is_admin());

create or replace function public.report_safety(p_role text, p_category text, p_details text default null, p_ride uuid default null,
                                                p_lat double precision default null, p_lng double precision default null)
 returns uuid language plpgsql security definer set search_path to 'public'
as $$
declare me uuid := auth.uid(); rid uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_role not in ('rider', 'driver') then raise exception 'unknown role'; end if;
  if p_ride is not null and not exists (select 1 from rides where id = p_ride and (rider_id = me or driver_id = me)) then
    raise exception 'this is not your trip';
  end if;
  if p_category <> 'sos' and (select count(*) from safety_reports where reporter_id = me and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'too many reports, please wait a little or call us';
  end if;
  insert into safety_reports (ride_id, reporter_id, reporter_role, category, details, lat, lng)
  values (p_ride, me, p_role, p_category, nullif(left(trim(coalesce(p_details, '')), 1000), ''),
          case when p_lat between -90 and 90 then p_lat end, case when p_lng between -180 and 180 then p_lng end)
  returning id into rid;
  return rid;
end $$;

create or replace function public.admin_resolve_report(p_id uuid, p_note text default null)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  update safety_reports set status = 'resolved', resolved_at = now(), admin_note = nullif(left(trim(coalesce(p_note, '')), 500), '')
   where id = p_id;
  return found;
end $$;

-- ---------- drivers rate riders ----------
alter table public.rides add column if not exists rider_rating smallint;
do $$ begin
  alter table public.rides add constraint rides_rider_rating_ok check (rider_rating between 1 and 5);
exception when duplicate_object then null; end $$;

create or replace function public.rate_rider(p_id uuid, p_rating int)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
begin
  if p_rating not between 1 and 5 then raise exception 'rating must be 1 to 5'; end if;
  update rides set rider_rating = p_rating where id = p_id and driver_id = auth.uid() and status = 'completed';
  if not found then raise exception 'you can only rate riders on your completed trips'; end if;
  return true;
end $$;

-- ---------- settings: requireDocs, supportEmail, supportPhone ----------
update app_config set cfg = jsonb_build_object('requireDocs', true) || cfg where id = 1;

create or replace function public.admin_set_config(p_cfg jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public', 'auth'
as $function$
declare
  old jsonb; new jsonb; k text; v jsonb; num numeric; ch jsonb := '{}'::jsonb; ver int; em text;
  nums text[] := array['base','perMile','perMin','minTrip','airportFee','bookingFee','insuranceRate','setAside','promoAmount','quoteLow','quoteHigh',
                       'iahFee','houFee','xlMult','longMiles','longPerMile'];
  lo numeric[] := array[0,0,0,0,0,0,0,0,0,0.3,1, 0,0,1,0,0];
  hi numeric[] := array[20,10,5,50,30,20,0.6,5,50,1,3, 30,30,3,200,10];
  i int; m numeric; s text;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  select cfg, version into old, ver from app_config where id = 1 for update;
  new := old;
  for k, v in select * from jsonb_each(p_cfg) loop
    if k = any(nums) then
      if jsonb_typeof(v) <> 'number' then raise exception '% must be a number', k; end if;
      num := (v #>> '{}')::numeric;
      i := array_position(nums, k);
      if num < lo[i] or num > hi[i] then raise exception '% must be between % and %', k, lo[i], hi[i]; end if;
      new := jsonb_set(new, array[k], to_jsonb(case when k = 'insuranceRate' then round(num, 3) else round(num, 2) end));
    elsif k in ('promoOn', 'requireDocs') then
      if jsonb_typeof(v) <> 'boolean' then raise exception '% must be on or off', k; end if;
      new := jsonb_set(new, array[k], v);
    elsif k = 'promoCode' then
      if jsonb_typeof(v) <> 'string' or upper(v #>> '{}') !~ '^[A-Z0-9]{3,20}$' then
        raise exception 'promo code must be 3 to 20 letters or numbers';
      end if;
      new := jsonb_set(new, array[k], to_jsonb(upper(v #>> '{}')));
    elsif k = 'supportEmail' then
      s := lower(trim(coalesce(v #>> '{}', '')));
      if jsonb_typeof(v) <> 'string' or (s <> '' and s !~ '^[^@\s]+@[^@\s]+\.[^@\s]{2,}$') then raise exception 'support email is not valid'; end if;
      new := jsonb_set(new, array[k], to_jsonb(s));
    elsif k = 'supportPhone' then
      s := trim(coalesce(v #>> '{}', ''));
      if jsonb_typeof(v) <> 'string' or (s <> '' and s !~ '^\+?[0-9 ()\-]{7,20}$') then raise exception 'support phone is not valid'; end if;
      new := jsonb_set(new, array[k], to_jsonb(s));
    else
      raise exception 'unknown setting %', k;
    end if;
  end loop;
  m := (new ->> 'minTrip')::numeric;
  if m - (new ->> 'bookingFee')::numeric - round(m * (new ->> 'insuranceRate')::numeric, 2) - round(m * 0.029 + 0.30, 2) < 0 then
    raise exception 'the minimum trip price is too low to cover the fees';
  end if;
  for k in select jsonb_object_keys(new) loop
    if new -> k is distinct from old -> k then
      ch := ch || jsonb_build_object(k, jsonb_build_object('from', old -> k, 'to', new -> k));
    end if;
  end loop;
  if ch = '{}'::jsonb then return jsonb_build_object('version', ver, 'changed', false); end if;
  ver := ver + 1;
  update app_config set cfg = new, version = ver, updated_at = now() where id = 1;
  select email into em from auth.users where id = auth.uid();
  insert into config_history (by_email, version, changes) values (em, ver, ch);
  return jsonb_build_object('version', ver, 'changed', true);
end $function$;

-- some projects don't let signed-in users read new tables by default; row rules above still decide who sees what
grant select on public.driver_documents, public.safety_reports to authenticated;
grant execute on function public.save_driver_document(text, text, date) to authenticated;
grant execute on function public.consent_background_check() to authenticated;
grant execute on function public.my_driver_checks() to authenticated;
grant execute on function public.admin_review_document(uuid, text, text) to authenticated;
grant execute on function public.admin_set_background(uuid, text, text, text) to authenticated;
grant execute on function public.report_safety(text, text, text, uuid, double precision, double precision) to authenticated;
grant execute on function public.admin_resolve_report(uuid, text) to authenticated;
grant execute on function public.rate_rider(uuid, int) to authenticated;
revoke execute on function public.driver_missing(uuid) from anon, authenticated, public;
revoke execute on function public.driver_ready(uuid) from anon, authenticated, public;

notify pgrst, 'reload schema';
