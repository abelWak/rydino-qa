-- Rydino: driver and rider IDs, and driver referrals.
-- Run once in Supabase: SQL Editor > New query > paste this file > Run. Safe to run again.
-- Run safety.sql first (this file uses its rydino_trusted() helper).
--
-- What it adds
--  * Every driver gets an ID like DRI-0000001 and every rider an ID like RID-0000001, counting up.
--    Existing accounts are numbered in the order they signed up. IDs never change.
--  * A new driver can enter the ID of the driver who referred them (before their first trip).
--  * For every trip the referred driver completes, the referring driver earns a referral bonus
--    ($0.25 by default; change it in admin Settings). Bonuses are listed by month in admin
--    (Referrals tab) and marked paid there.

-- ---------- IDs ----------
create sequence if not exists public.driver_code_seq;
create sequence if not exists public.rider_code_seq;
alter table public.drivers add column if not exists code text;
alter table public.riders add column if not exists code text;
create unique index if not exists drivers_code_key on public.drivers (code);
create unique index if not exists riders_code_key on public.riders (code);

-- number existing accounts in sign-up order (oldest first), once
do $$
declare has_created boolean;
begin
  select exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'drivers' and column_name = 'created_at') into has_created;
  if has_created then
    execute $q$ with o as (select id, row_number() over (order by created_at, id) n from drivers where code is null)
             update drivers d set code = 'DRI-' || lpad((o.n + coalesce((select max(substr(code, 5)::int) from drivers where code is not null), 0))::text, 7, '0')
             from o where o.id = d.id $q$;
  else
    execute $q$ with o as (select id, row_number() over (order by id) n from drivers where code is null)
             update drivers d set code = 'DRI-' || lpad((o.n + coalesce((select max(substr(code, 5)::int) from drivers where code is not null), 0))::text, 7, '0')
             from o where o.id = d.id $q$;
  end if;
  select exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'riders' and column_name = 'created_at') into has_created;
  if has_created then
    execute $q$ with o as (select id, row_number() over (order by created_at, id) n from riders where code is null)
             update riders d set code = 'RID-' || lpad((o.n + coalesce((select max(substr(code, 5)::int) from riders where code is not null), 0))::text, 7, '0')
             from o where o.id = d.id $q$;
  else
    execute $q$ with o as (select id, row_number() over (order by id) n from riders where code is null)
             update riders d set code = 'RID-' || lpad((o.n + coalesce((select max(substr(code, 5)::int) from riders where code is not null), 0))::text, 7, '0')
             from o where o.id = d.id $q$;
  end if;
  perform setval('public.driver_code_seq', greatest(1, coalesce((select max(substr(code, 5)::int) from drivers), 0)), (select count(*) > 0 from drivers));
  perform setval('public.rider_code_seq', greatest(1, coalesce((select max(substr(code, 5)::int) from riders), 0)), (select count(*) > 0 from riders));
end $$;

-- new accounts get the next number; nobody can pick or change their own ID or referrer
alter table public.drivers add column if not exists referred_by uuid references public.drivers(id) on delete set null;
alter table public.drivers add column if not exists referred_at timestamptz;

create or replace function public.rydino_code_new() returns trigger
 language plpgsql security definer set search_path to 'public'
as $$
begin
  -- the apps re-send "create my row" on every launch; skip existing accounts so no ID number is used up
  if TG_TABLE_NAME = 'drivers' and exists (select 1 from public.drivers where id = new.id) then return new; end if;
  if TG_TABLE_NAME = 'riders' and exists (select 1 from public.riders where id = new.id) then return new; end if;
  if TG_TABLE_NAME = 'drivers' then
    new.code := 'DRI-' || lpad(nextval('public.driver_code_seq')::text, 7, '0');
    if not public.rydino_trusted() then new.referred_by := null; new.referred_at := null; end if;
  else
    new.code := 'RID-' || lpad(nextval('public.rider_code_seq')::text, 7, '0');
  end if;
  return new;
end $$;
drop trigger if exists rydino_code_new on public.drivers;
create trigger rydino_code_new before insert on public.drivers for each row execute function public.rydino_code_new();
drop trigger if exists rydino_code_new on public.riders;
create trigger rydino_code_new before insert on public.riders for each row execute function public.rydino_code_new();

create or replace function public.rydino_code_keep() returns trigger
 language plpgsql security definer set search_path to 'public'
as $$
begin
  if new.code is distinct from old.code and old.code is not null then raise exception 'IDs cannot be changed'; end if;
  if TG_TABLE_NAME = 'drivers' and (new.referred_by, new.referred_at) is distinct from (old.referred_by, old.referred_at)
     and not public.rydino_trusted() then
    raise exception 'use the referral code screen to add who referred you';
  end if;
  return new;
end $$;
drop trigger if exists rydino_code_keep on public.drivers;
create trigger rydino_code_keep before update on public.drivers for each row execute function public.rydino_code_keep();
drop trigger if exists rydino_code_keep on public.riders;
create trigger rydino_code_keep before update on public.riders for each row execute function public.rydino_code_keep();

-- ---------- referral codes ----------
-- accepts DRI-0000012, dri 12, 12 ...
create or replace function public.norm_driver_code(p_code text) returns text
 language sql immutable
as $$
  select case when m is null then null else 'DRI-' || lpad(ltrim(m[1], '0'), 7, '0') end
  from (select regexp_match(upper(regexp_replace(coalesce(p_code, ''), '\s', '', 'g')), '^(?:DRI-?)?([0-9]{1,7})$') m) x
$$;

-- who does this code belong to? (first name only)
create or replace function public.check_referral_code(p_code text)
 returns text language sql stable security definer set search_path to 'public'
as $$
  select split_part(coalesce(nullif(trim(name), ''), 'A Rydino driver'), ' ', 1)
  from drivers where code = public.norm_driver_code(p_code) and id <> coalesce(auth.uid(), '00000000-0000-0000-0000-000000000000')
$$;

create or replace function public.set_referral_code(p_code text)
 returns text language plpgsql security definer set search_path to 'public'
as $$
declare me uuid := auth.uid(); c text := public.norm_driver_code(p_code); ref record; mine record;
begin
  select * into mine from drivers where id = me;
  if not found then raise exception 'sign in as a driver first'; end if;
  if c is null then raise exception 'enter a driver ID like DRI-0000012'; end if;
  if mine.referred_by is not null then raise exception 'you already added a referral'; end if;
  if exists (select 1 from ride_earnings where driver_id = me) then
    raise exception 'referral codes can only be added before your first trip';
  end if;
  select id, name, referred_by into ref from drivers where code = c;
  if not found then raise exception 'we could not find driver %', c; end if;
  if ref.id = me then raise exception 'you cannot refer yourself'; end if;
  if ref.referred_by = me then raise exception 'that driver was referred by you'; end if;
  perform set_config('rydino.trusted', 'on', true);
  update drivers set referred_by = ref.id, referred_at = now() where id = me;
  perform set_config('rydino.trusted', '', true);
  return split_part(coalesce(nullif(trim(ref.name), ''), 'your referrer'), ' ', 1);
end $$;

-- ---------- referral bonus per completed trip ----------
create table if not exists public.referral_earnings (
  ride_id uuid primary key references public.rides(id) on delete cascade,
  referrer_id uuid not null references public.drivers(id) on delete cascade,
  referred_id uuid not null references public.drivers(id) on delete cascade,
  month date not null,
  amount numeric(8,2) not null,
  created_at timestamptz not null default now()
);
create index if not exists referral_earnings_referrer on public.referral_earnings (referrer_id, month);
alter table public.referral_earnings enable row level security;
drop policy if exists referral_earnings_read on public.referral_earnings;
create policy referral_earnings_read on public.referral_earnings for select using (referrer_id = auth.uid() or public.is_admin());

create table if not exists public.referral_payouts (
  referrer_id uuid not null references public.drivers(id) on delete cascade,
  month date not null,
  amount numeric(10,2) not null,
  status text not null default 'paid' check (status in ('paid')),
  paid_at timestamptz not null default now(),
  primary key (referrer_id, month)
);
alter table public.referral_payouts enable row level security;
drop policy if exists referral_payouts_read on public.referral_payouts;
create policy referral_payouts_read on public.referral_payouts for select using (referrer_id = auth.uid() or public.is_admin());

update app_config set cfg = jsonb_build_object('referralBonus', 0.25) || cfg where id = 1;

-- runs when a trip is completed (complete_ride writes ride_earnings)
create or replace function public.rydino_referral_credit() returns trigger
 language plpgsql security definer set search_path to 'public'
as $$
declare ref uuid; amt numeric; done_at timestamptz;
begin
  select referred_by into ref from drivers where id = new.driver_id;
  if ref is null or ref = new.driver_id then return new; end if;
  amt := round(coalesce((select (cfg ->> 'referralBonus')::numeric from app_config where id = 1), 0.25), 2);
  if amt <= 0 then return new; end if;
  select coalesce(completed_at, now()) into done_at from rides where id = new.ride_id;
  insert into referral_earnings (ride_id, referrer_id, referred_id, month, amount)
  values (new.ride_id, ref, new.driver_id, date_trunc('month', coalesce(done_at, now()) at time zone 'America/Chicago')::date, amt)
  on conflict (ride_id) do nothing;
  return new;
end $$;
drop trigger if exists rydino_referral_credit on public.ride_earnings;
create trigger rydino_referral_credit after insert on public.ride_earnings for each row execute function public.rydino_referral_credit();

-- what the apps show in Account
create or replace function public.my_codes()
 returns jsonb language sql stable security definer set search_path to 'public'
as $$
  select jsonb_build_object(
    'rider_code', (select code from riders where id = auth.uid()),
    'driver_code', d.code,
    'referred_by', (select split_part(coalesce(nullif(trim(r.name), ''), 'A Rydino driver'), ' ', 1) || ' (' || r.code || ')' from drivers r where r.id = d.referred_by),
    'can_add_referral', d.id is not null and d.referred_by is null and not exists (select 1 from ride_earnings where driver_id = d.id),
    'bonus', (select round(cfg_num('referralBonus', 0.25), 2)),
    'referred', (select count(*) from drivers x where x.referred_by = d.id),
    'month', (select coalesce(sum(amount), 0) from referral_earnings
               where referrer_id = d.id and month = date_trunc('month', now() at time zone 'America/Chicago')::date),
    'total', (select coalesce(sum(amount), 0) from referral_earnings where referrer_id = d.id),
    'paid', (select coalesce(sum(amount), 0) from referral_payouts where referrer_id = d.id))
  from (select 1) one left join drivers d on d.id = auth.uid()
$$;

-- ---------- admin ----------
drop function if exists public.admin_referral_balances();
create or replace function public.admin_referral_balances()
 returns table(referrer_id uuid, referrer_name text, referrer_code text, month date, drivers integer, trips integer, amount numeric, paid numeric, status text, paid_at timestamptz)
 language plpgsql stable security definer set search_path to 'public'
as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  return query
  select e.referrer_id, coalesce(d.name, 'Driver'), d.code, e.month, count(distinct e.referred_id)::int, count(*)::int,
         round(sum(e.amount), 2), coalesce(p.amount, 0),
         case when p.amount >= round(sum(e.amount), 2) then 'paid'
              when p.referrer_id is not null then 'more owed' else 'pending' end, p.paid_at
  from referral_earnings e left join drivers d on d.id = e.referrer_id
       left join referral_payouts p on p.referrer_id = e.referrer_id and p.month = e.month
  group by e.referrer_id, d.name, d.code, e.month, p.referrer_id, p.amount, p.paid_at
  order by e.month desc, d.name;
end $$;

create or replace function public.admin_mark_referral_paid(p_referrer uuid, p_month date, p_paid boolean)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
declare amt numeric;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if p_paid then
    select round(sum(amount), 2) into amt from referral_earnings where referrer_id = p_referrer and month = p_month;
    if amt is null then raise exception 'nothing owed for that month'; end if;
    insert into referral_payouts (referrer_id, month, amount) values (p_referrer, p_month, amt)
    on conflict (referrer_id, month) do update set amount = excluded.amount, paid_at = now();
  else
    delete from referral_payouts where referrer_id = p_referrer and month = p_month;
  end if;
  return true;
end $$;

-- ---------- settings: referralBonus ----------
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
grant select on public.referral_earnings, public.referral_payouts to authenticated;
grant execute on function public.check_referral_code(text) to authenticated;
grant execute on function public.set_referral_code(text) to authenticated;
grant execute on function public.my_codes() to authenticated;
grant execute on function public.admin_referral_balances() to authenticated;
grant execute on function public.admin_mark_referral_paid(uuid, date, boolean) to authenticated;

notify pgrst, 'reload schema';
