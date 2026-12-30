-- Rydino: document photo checks (run after safety.sql)
--  * driver_documents.quality: set when the driver app's photo check warned the driver
--    (for example "blurry" or "dark") and the driver chose "Upload anyway". Empty when the photo passed.
--  * save_driver_document gains an optional p_quality argument. Older app versions keep working.

alter table public.driver_documents add column if not exists quality text;

drop function if exists public.save_driver_document(text, text, date);
create or replace function public.save_driver_document(p_kind text, p_path text, p_expires date default null, p_quality text default null)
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
  insert into driver_documents (driver_id, kind, path, expires_on, quality)
  values (me, p_kind, p_path, case when p_kind = 'vehicle_photo' then null else p_expires end, nullif(left(trim(coalesce(p_quality, '')), 80), ''))
  on conflict (driver_id, kind) do update
     set path = excluded.path, expires_on = excluded.expires_on, quality = excluded.quality, status = 'pending', note = null,
         uploaded_at = now(), reviewed_at = null;
  return true;
end $$;

revoke execute on function public.save_driver_document(text, text, date, text) from anon, public;
grant execute on function public.save_driver_document(text, text, date, text) to authenticated;

notify pgrst, 'reload schema';
