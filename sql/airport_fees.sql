-- Rydino: airport fees held for the airport, not paid to drivers.
--  - IAH: $3.00 per pickup and per drop-off. Hobby: $2.75 per pickup and per drop-off (editable in Settings).
--  - The fee is no longer counted as driver income: no insurance or Rydino fees are taken from it.
--  - Each ride records which airport it picked up or dropped off at, for the monthly airport report.
--  - Settings now accept the IAH and Hobby fees, the XL multiplier and the long-trip rate.
-- Run once in Supabase AFTER xl_long_trip_pricing.sql: SQL Editor > New query > paste this file > Run. Safe to run again.

alter table public.rides add column if not exists airport_pickup text;
alter table public.rides add column if not exists airport_pickup_fee numeric not null default 0;
alter table public.rides add column if not exists airport_dropoff text;
alter table public.rides add column if not exists airport_dropoff_fee numeric not null default 0;

-- which airport a point is at (within 2.5 miles), or null
create or replace function public.airport_code(p_lat double precision, p_lng double precision)
 returns text language sql immutable set search_path to 'public' as $$
  select case when hav_miles(p_lat, p_lng, 29.9844, -95.3414) < 2.5 then 'IAH'
              when hav_miles(p_lat, p_lng, 29.6454, -95.2789) < 2.5 then 'HOU' end $$;

-- the fee for one pickup or one drop-off at an airport
create or replace function public.airport_fee_for(p_code text)
 returns numeric language sql stable security definer set search_path to 'public' as $$
  select case p_code when 'IAH' then cfg_num('iahFee', cfg_num('airportFee', 3.00))
                     when 'HOU' then cfg_num('houFee', 2.75) else 0 end $$;

-- starting values, so the Settings page shows them (existing values are kept)
update public.app_config
   set cfg = jsonb_build_object('iahFee', 3.00, 'houFee', 2.75, 'xlMult', 1.3, 'longMiles', 20, 'longPerMile', 0.90) || cfg
 where id = 1;

create or replace function public.request_ride(p_pickup_name text, p_pickup_lat double precision, p_pickup_lng double precision, p_dest_name text, p_dest_lat double precision, p_dest_lng double precision, p_miles numeric, p_ride_type text, p_promo text default null::text, p_payment text default null::text, p_airport_hint boolean default false, p_config_version integer default null::integer, p_minutes numeric default null::numeric)
 returns rides
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  me uuid := auth.uid();
  rname text; mult numeric; mi numeric; mn integer; straight float8;
  trip numeric; airport numeric := 0; ap_pick text; ap_drop text; fee_pick numeric := 0; fee_drop numeric := 0; disc numeric := 0; tot numeric; r public.rides;
begin
  if me is null then raise exception 'not signed in'; end if;
  -- the app priced the ride with older settings: ask it to refresh and show the new price
  if p_config_version is not null and p_config_version < cfg_ver() then
    raise exception 'price changed';
  end if;
  mult := ride_mult(p_ride_type);
  if mult is null then raise exception 'unknown ride type'; end if;
  if p_ride_type = 'Rydino XL' then mult := cfg_num('xlMult', 1.3); end if;   -- was 1.7
  if p_dest_name is null or length(trim(p_dest_name)) = 0 then raise exception 'missing destination'; end if;
  if p_pickup_lat not between 25 and 37 or p_pickup_lng not between -107 and -93
     or p_dest_lat not between 25 and 37 or p_dest_lng not between -107 and -93 then
    raise exception 'outside the service area';
  end if;
  straight := hav_miles(p_pickup_lat, p_pickup_lng, p_dest_lat, p_dest_lng);
  mi := round(p_miles, 1);
  if mi < greatest(0.1, straight * 0.9) or mi > greatest(2, straight * 3) or mi > 150 then
    raise exception 'distance does not match the route';
  end if;
  -- drive time: the app's road-route minutes, kept within believable speeds (8 to 85 mph);
  -- an older app that sends no minutes gets the previous estimate
  if p_minutes is null then
    mn := greatest(4, round(mi * 2.7 + 3));
  else
    mn := greatest(4, round(mi * 60 / 85), least(round(p_minutes), round(mi * 60 / 8) + 10));
  end if;
  if (select count(*) from rides where rider_id = me and created_at > now() - interval '10 minutes') >= 5 then
    raise exception 'too many requests, try again in a few minutes';
  end if;
  update rides set status = 'cancelled' where rider_id = me and status = 'requested';

  select name into rname from riders where id = me;
  trip := round(greatest(cfg_num('minTrip', 4.00),
          (cfg_num('base', 2.50)
           -- full per-mile rate for the first longMiles, a lower rate after that
           + cfg_num('perMile', 1.35) * least(mi, cfg_num('longMiles', 20))
           + cfg_num('longPerMile', 0.90) * greatest(0, mi - cfg_num('longMiles', 20))
           + cfg_num('perMin', 0.30) * mn) * mult), 2);
  -- airport fees: charged for a pickup AND for a drop-off at IAH or Hobby, held for the airport (not driver pay)
  ap_pick := airport_code(p_pickup_lat, p_pickup_lng);
  ap_drop := airport_code(p_dest_lat, p_dest_lng);
  if ap_drop is null and (coalesce(p_airport_hint, false) or p_dest_name ~* '(airport|\yiah\y|hobby|bush|terminal)') then
    ap_drop := case when p_dest_name ~* 'hobby' then 'HOU' else 'IAH' end;
  end if;
  if ap_pick is not null then fee_pick := airport_fee_for(ap_pick); end if;
  if ap_drop is not null then fee_drop := airport_fee_for(ap_drop); end if;
  airport := fee_pick + fee_drop;
  tot := trip + airport;
  if cfg_txt('promoOn', 'true') = 'true' and coalesce(p_promo, '') <> ''
     and upper(p_promo) = upper(cfg_txt('promoCode', '')) then
    disc := least(cfg_num('promoAmount', 0), tot - 1);
    if disc < 0 then disc := 0; end if;
  end if;

  insert into rides (rider_id, rider_name, pickup_name, pickup_lat, pickup_lng, dest_name, dest_lat, dest_lng,
                     miles, minutes, airport_pickup, airport_pickup_fee, airport_dropoff, airport_dropoff_fee, ride_type, trip_fare, airport_fee, toll, promo_code, discount, total, payment, status,
                     booking_fee, insurance_rate, setaside)
  values (me, coalesce(rname, 'Rider'), left(coalesce(p_pickup_name, ''), 80), p_pickup_lat, p_pickup_lng,
          left(p_dest_name, 120), p_dest_lat, p_dest_lng, mi, mn, ap_pick, fee_pick, ap_drop, fee_drop, p_ride_type, trip, airport, 0,
          case when disc > 0 then upper(p_promo) end, disc, tot - disc, left(coalesce(p_payment, ''), 40), 'requested',
          cfg_num('bookingFee', 2.00), cfg_num('insuranceRate', 0.24), cfg_num('setAside', 0.20))
  returning * into r;
  return r;
end $function$;


-- driver earnings: the airport fee goes to the airport, so it is not part of driver pay
create or replace function public.complete_ride(p_id uuid)
 returns rides
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare me uuid := auth.uid(); r public.rides; ins numeric; card numeric;
begin
  update rides set status = 'completed', completed_at = now()
   where id = p_id and driver_id = me and status = 'in_progress'
  returning * into r;
  if not found then raise exception 'cannot complete this ride'; end if;
  ins := round(r.trip_fare * coalesce(r.insurance_rate, 0.24), 2);          -- on the fare only
  card := round((r.trip_fare + r.airport_fee) * 0.029 + 0.30, 2);           -- the card is charged for everything
  insert into ride_earnings (ride_id, driver_id, take, kickback)
  values (r.id, me, r.trip_fare + r.toll - coalesce(r.booking_fee, 2.00) - ins - card, coalesce(r.setaside, 0.20))
  on conflict (ride_id) do nothing;
  return r;
end $function$;

-- a driver's price must also cover the airport fee, so the driver never ends up below zero
create or replace function public.submit_quote(p_ride uuid, p_amount numeric)
 returns numeric
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare me uuid := auth.uid(); r public.rides; b record; d record; amt numeric := round(p_amount, 2); floor_amt numeric;
begin
  if not is_driver() then raise exception 'not an approved driver'; end if;
  select * into r from rides where id = p_ride and status = 'requested' and created_at > now() - interval '5 minutes';
  if not found then raise exception 'this ride is no longer available'; end if;
  if not exists (select 1 from driver_locations dl where dl.driver_id = me and dl.updated_at > now() - interval '3 minutes'
                   and hav_miles(dl.lat, dl.lng, r.pickup_lat, r.pickup_lng) <= 25) then
    raise exception 'you are not close enough to this pickup';
  end if;
  if exists (select 1 from rides x where x.driver_id = me and x.status in ('accepted', 'arrived', 'in_progress')) then
    raise exception 'finish your current trip first';
  end if;
  if exists (select 1 from ride_quotes oq join rides orr on orr.id = oq.ride_id
              where oq.driver_id = me and orr.id <> r.id and orr.status = 'requested' and orr.created_at > now() - interval '5 minutes') then
    raise exception 'you already have a price out. Withdraw it or wait for the rider to choose';
  end if;
  select * into b from quote_bounds(r.trip_fare, r.airport_fee, r.booking_fee, r.insurance_rate);
  floor_amt := round(r.airport_fee + (coalesce(r.booking_fee, 2.00) + 0.30) / greatest(0.2, 1 - coalesce(r.insurance_rate, 0.24) - 0.029) + 0.10, 2);
  if amt is null or amt < greatest(b.lo, floor_amt) or amt > greatest(b.hi, floor_amt) then
    raise exception 'price must be between % and %', greatest(b.lo, floor_amt), greatest(b.hi, floor_amt);
  end if;
  select name, vehicle, plate into d from drivers where id = me;
  insert into ride_quotes (ride_id, driver_id, driver_name, vehicle, plate, amount)
  values (p_ride, me, coalesce(d.name, 'Driver'), d.vehicle, d.plate, amt)
  on conflict (ride_id, driver_id) do update set amount = excluded.amount, updated_at = now(),
         driver_name = excluded.driver_name, vehicle = excluded.vehicle, plate = excluded.plate;
  return amt;
end $function$;

-- Settings: accept the new fee and pricing settings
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
  i int; m numeric;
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
    elsif k = 'promoOn' then
      if jsonb_typeof(v) <> 'boolean' then raise exception 'promoOn must be on or off'; end if;
      new := jsonb_set(new, array[k], v);
    elsif k = 'promoCode' then
      if jsonb_typeof(v) <> 'string' or upper(v #>> '{}') !~ '^[A-Z0-9]{3,20}$' then
        raise exception 'promo code must be 3 to 20 letters or numbers';
      end if;
      new := jsonb_set(new, array[k], to_jsonb(upper(v #>> '{}')));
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

notify pgrst, 'reload schema';
