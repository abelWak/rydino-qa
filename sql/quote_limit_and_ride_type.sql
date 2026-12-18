-- Rydino: limit each ride to 3 driver prices, and save each driver's ride type.
-- Run once in Supabase: SQL Editor > New query > paste this file > Run. Safe to run again.

-- 1. Drivers choose a ride type at sign-up (Rydino Go, Rydino Comfort or Rydino XL).
alter table public.drivers add column if not exists ride_type text;

-- 2. At most 3 prices per ride. A driver who already sent a price can still change it.
--    This finds the table that holds driver prices (a table with "quote" in its name that points at rides)
--    and adds a check that runs before each new price is saved.
do $$
declare
  qt  text;   -- the prices table
  rc  text;   -- its column that points at the ride
  dc  text;   -- its driver column, if it has one
  sc  boolean;-- whether it has a status column
begin
  select c.conrelid::regclass::text, a.attname into qt, rc
  from pg_constraint c
  join pg_attribute a on a.attrelid=c.conrelid and a.attnum=c.conkey[1]
  where c.contype='f' and c.confrelid='public.rides'::regclass
    and c.conrelid::regclass::text ilike '%quote%'
  limit 1;
  if qt is null then raise exception 'Could not find the driver prices table. Nothing was changed.'; end if;

  select attname into dc from pg_attribute
  where attrelid=qt::regclass and attname in ('driver_id','driver') and not attisdropped limit 1;
  select exists(select 1 from pg_attribute where attrelid=qt::regclass and attname='status' and not attisdropped) into sc;

  execute format($f$
    create or replace function public.rydino_quote_limit() returns trigger
    language plpgsql security definer set search_path=public as $b$
    declare n int;
    begin
      perform pg_advisory_xact_lock(hashtext('rydino_quotes:'||NEW.%1$I::text));   -- two drivers at the same moment cannot both be number 3
      %2$s
      select count(*) into n from %3$s where %1$I=NEW.%1$I %4$s;
      if n >= 3 then
        raise exception 'This ride already has 3 prices.' using errcode='P0001';
      end if;
      return NEW;
    end $b$;$f$,
    rc,
    case when dc is null then ''
         else format('if exists(select 1 from %s where %I=NEW.%I and %I=NEW.%I %s) then return NEW; end if;',
                     qt, rc, rc, dc, dc, case when sc then $s$and coalesce(status,'') not in ('withdrawn','cancelled','expired')$s$ else '' end) end,
    qt,
    case when sc then $s$and coalesce(status,'') not in ('withdrawn','cancelled','expired')$s$ else '' end);

  execute format('drop trigger if exists rydino_quote_limit on %s', qt);
  execute format('create trigger rydino_quote_limit before insert on %s for each row execute function public.rydino_quote_limit()', qt);
  raise notice 'Price limit added to table %', qt;
end $$;
