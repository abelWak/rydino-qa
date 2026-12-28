-- Rydino: only people who verified their phone number by text can request rides, send prices
-- or upload driver documents. Anonymous test sign-ins can still browse, join the waitlist and
-- report safety problems.
-- Run once in Supabase: SQL Editor > New query > paste this file > Run. Safe to run again.
-- Run safety.sql and referrals.sql first.
--
-- For testing without real texts, turn off "Require a verified phone number" in admin Settings,
-- or use Supabase test phone numbers (Authentication > Sign In / Providers > Phone).

update app_config set cfg = jsonb_build_object('requirePhone', true) || cfg where id = 1;

create or replace function public.rydino_require_phone() returns trigger
 language plpgsql security definer set search_path to 'public', 'auth'
as $$
begin
  if public.rydino_trusted() then return new; end if;
  if not coalesce((select (cfg ->> 'requirePhone')::boolean from public.app_config where id = 1), true) then return new; end if;
  if not exists (select 1 from auth.users u where u.id = auth.uid()
                  and (u.phone_confirmed_at is not null or u.email_confirmed_at is not null)) then
    raise exception 'verify your phone number to continue. Sign out and sign in again with your mobile number';
  end if;
  return new;
end $$;

drop trigger if exists rydino_require_phone on public.rides;
create trigger rydino_require_phone before insert on public.rides for each row execute function public.rydino_require_phone();
drop trigger if exists rydino_require_phone on public.ride_quotes;
create trigger rydino_require_phone before insert on public.ride_quotes for each row execute function public.rydino_require_phone();
drop trigger if exists rydino_require_phone on public.driver_documents;
create trigger rydino_require_phone before insert on public.driver_documents for each row execute function public.rydino_require_phone();

-- settings: requirePhone
create or replace function public.admin_set_config(p_cfg jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public', 'auth'
as $function$
declare
  old jsonb; new jsonb; k text; v jsonb; num numeric; ch jsonb := '{}'::jsonb; ver int; em text;
  nums text[] := array['base','perMile','perMin','minTrip','airportFee','bookingFee','insuranceRate','setAside','promoAmount','quoteLow','quoteHigh',
                       'iahFee','houFee','xlMult','longMiles','longPerMile','referralBonus'];
  lo numeric[] := array[0,0,0,0,0,0,0,0,0,0.3,1, 0,0,1,0,0, 0];
  hi numeric[] := array[20,10,5,50,30,20,0.6,5,50,1,3, 30,30,3,200,10, 5];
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
    elsif k in ('promoOn', 'requireDocs', 'requirePhone') then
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

notify pgrst, 'reload schema';
