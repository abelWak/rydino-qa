-- Rydino: price rides with the real driving time, not a guess from the miles.
-- The app now looks up the road route and sends its miles (p_miles) and drive minutes (p_minutes).
-- Run once in Supabase: SQL Editor > New query > paste this file > Run. Safe to run again.

-- Rides keep the minutes they were priced with, so drivers see the same numbers.
alter table public.rides add column if not exists minutes integer;

-- Replace the old version (a second version alongside it would confuse the API).
drop function if exists public.request_ride(text, double precision, double precision, text, double precision, double precision, numeric, text, text, text, boolean, integer);

create or replace function public.request_ride(p_pickup_name text, p_pickup_lat double precision, p_pickup_lng double precision, p_dest_name text, p_dest_lat double precision, p_dest_lng double precision, p_miles numeric, p_ride_type text, p_promo text default null::text, p_payment text default null::text, p_airport_hint boolean default false, p_config_version integer default null::integer, p_minutes numeric default null::numeric)
 returns rides
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  me uuid := auth.uid();
  rname text; mult numeric; mi numeric; mn integer; straight float8;
  trip numeric; airport numeric := 0; disc numeric := 0; tot numeric; r public.rides;
begin
  if me is null then raise exception 'not signed in'; end if;
  -- the app priced the ride with older settings: ask it to refresh and show the new price
  if p_config_version is not null and p_config_version < cfg_ver() then
    raise exception 'price changed';
  end if;
  mult := ride_mult(p_ride_type);
  if mult is null then raise exception 'unknown ride type'; end if;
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
          (cfg_num('base', 2.50) + cfg_num('perMile', 1.35) * mi
           + cfg_num('perMin', 0.30) * mn) * mult), 2);
  if coalesce(p_airport_hint, false)
     or p_dest_name ~* '(airport|\yiah\y|hobby|bush|terminal)'
     or hav_miles(p_dest_lat, p_dest_lng, 29.6454, -95.2789) < 2.5
     or hav_miles(p_dest_lat, p_dest_lng, 29.9844, -95.3414) < 2.5 then
    airport := cfg_num('airportFee', 3.00);
  end if;
  tot := trip + airport;
  if cfg_txt('promoOn', 'true') = 'true' and coalesce(p_promo, '') <> ''
     and upper(p_promo) = upper(cfg_txt('promoCode', '')) then
    disc := least(cfg_num('promoAmount', 0), tot - 1);
    if disc < 0 then disc := 0; end if;
  end if;

  insert into rides (rider_id, rider_name, pickup_name, pickup_lat, pickup_lng, dest_name, dest_lat, dest_lng,
                     miles, minutes, ride_type, trip_fare, airport_fee, toll, promo_code, discount, total, payment, status,
                     booking_fee, insurance_rate, setaside)
  values (me, coalesce(rname, 'Rider'), left(coalesce(p_pickup_name, ''), 80), p_pickup_lat, p_pickup_lng,
          left(p_dest_name, 120), p_dest_lat, p_dest_lng, mi, mn, p_ride_type, trip, airport, 0,
          case when disc > 0 then upper(p_promo) end, disc, tot - disc, left(coalesce(p_payment, ''), 40), 'requested',
          cfg_num('bookingFee', 2.00), cfg_num('insuranceRate', 0.24), cfg_num('setAside', 0.20))
  returning * into r;
  return r;
end $function$;

grant execute on function public.request_ride(text, double precision, double precision, text, double precision, double precision, numeric, text, text, text, boolean, integer, numeric) to authenticated;

-- tell the API about the new version right away
notify pgrst, 'reload schema';
