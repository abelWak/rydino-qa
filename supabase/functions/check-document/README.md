# check-document (AI document check)

Reads each driver document right after it is uploaded, using Claude (`claude-opus-5-6`):

- **Wrong document** (a selfie, a random photo, a different document): rejected straight away. The driver sees why and can upload the right one.
- **Problems** (name doesn't match the account, the expiration date entered doesn't match the document, plate not visible or different, hard to read): shown to admin in the Review tab. Problems the driver can fix are also shown to the driver.
- **Passed**: still waits for admin to accept it.

iPhone HEIC photos can't be checked and are marked "skipped". If the function is missing or fails, uploads work as before.

## Set up (once)

1. Run `sql/ai_doc_check.sql` in the Supabase SQL Editor.
2. Create an API key in the Claude Console (platform.claude.com, API keys) and add some credit.
3. Supabase dashboard: **Edge Functions → Secrets** → add `ANTHROPIC_API_KEY` with that key. Never put the key in the app files or in chat.
4. Supabase dashboard: **Edge Functions → Deploy a new function → Via editor**. Name it exactly `check-document`, paste all of `index.ts`, and deploy. Keep "Verify JWT" on.
   (With the Supabase CLI instead: `supabase functions deploy check-document`.)

## Cost and data

About 2–3 US cents per document. Uploaded documents are sent to Anthropic to be read. This model requires
Anthropic's standard 30-day data retention, so say in the driver terms that documents are checked automatically
by an AI service.
