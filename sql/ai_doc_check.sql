-- Rydino: AI document check (run after safety.sql and doc_quality.sql)
-- The check-document Edge Function reads each uploaded document with Claude and saves the result here.
--  * ai_status: passed, flagged (something to look at), wrong_type (not the requested document: rejected
--    automatically), skipped (file type that can't be checked, e.g. iPhone HEIC), error (the check could not run).
--  * ai: what was read (name, expiration date, plate, vehicle), the notes for admin and the message for the driver.
-- Only the Edge Function (service role) writes these columns. Drivers can read them on their own documents.

alter table public.driver_documents add column if not exists ai_status text;
alter table public.driver_documents add column if not exists ai jsonb;

-- a new upload clears the old result
create or replace function public.rydino_doc_ai_reset() returns trigger
 language plpgsql set search_path to 'public'
as $$
begin
  if new.path is distinct from old.path then new.ai_status := null; new.ai := null; end if;
  return new;
end $$;
drop trigger if exists rydino_doc_ai_reset on public.driver_documents;
create trigger rydino_doc_ai_reset before update on public.driver_documents for each row execute function public.rydino_doc_ai_reset();

notify pgrst, 'reload schema';
