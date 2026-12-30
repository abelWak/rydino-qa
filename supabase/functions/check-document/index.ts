// Rydino: check an uploaded driver document with Claude.
// Called by the driver app right after an upload ({ kind }), or by admin to re-check one ({ doc_id }).
// It reads the photo, checks it is the right kind of document, reads the name, expiration date and plate,
// compares them with the driver's account, and saves the result on the document (ai_status, ai).
// A photo of the wrong thing (a selfie, a random picture, a different document) is rejected straight away
// with a message the driver sees. Everything else still waits for an admin to accept it.
//
// Secrets (Supabase dashboard -> Edge Functions -> Secrets): ANTHROPIC_API_KEY.
// SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.
import Anthropic from "npm:@anthropic-ai/sdk@1.25.0";
import { createClient } from "npm:@supabase/supabase-js@2.121.0";

const MODEL = "claude-opus-5-6";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const KINDS: Record<string, { type: string; label: string; ask: string }> = {
  license: { type: "driver_license", label: "driver license", ask: "Upload a photo of the front of your driver license." },
  registration: { type: "vehicle_registration", label: "vehicle registration", ask: "Upload a photo of your vehicle registration card or windshield sticker." },
  insurance: { type: "insurance_card", label: "insurance card", ask: "Upload a photo or screenshot of your insurance card." },
  vehicle_photo: { type: "vehicle_photo", label: "vehicle photo", ask: "Upload a photo of the front of your car with the license plate visible." },
};
const TYPE_NAMES: Record<string, string> = {
  driver_license: "a driver license", vehicle_registration: "a vehicle registration", insurance_card: "an insurance card",
  vehicle_photo: "a photo of a car", other: "something else",
};
const SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["document_type", "readable", "full_name", "expiration_date", "license_plate", "vehicle", "issues"],
  properties: {
    document_type: { type: "string", enum: ["driver_license", "vehicle_registration", "insurance_card", "vehicle_photo", "other"] },
    readable: { type: "boolean" },
    full_name: { type: "string" },
    expiration_date: { type: "string" },
    license_plate: { type: "string" },
    vehicle: { type: "string" },
    issues: { type: "array", items: { type: "string" } },
  },
};
const SYSTEM = `You check documents that rideshare drivers upload in Houston, Texas. You get one photo or PDF and the kind of document the driver was asked for.
Report only what you can see. Fill the fields like this:
- document_type: what the picture actually shows. driver_license = the front of a driver license or state ID card from any US state. vehicle_registration = a vehicle registration card, renewal receipt or registration windshield sticker. insurance_card = an auto insurance ID card, declarations page or a screenshot of one from an insurance app. vehicle_photo = a photo of a car or other passenger vehicle. other = anything else (a person, a selfie, a screen with something unrelated, the back of a card, a blank page, a different kind of document).
- readable: false if the text you need is too blurry, cut off, covered by glare or too small to read.
- full_name: the person's name printed on the document, as printed. Empty string if there is none or you can't read it. For insurance, the named insured or listed driver.
- expiration_date: the expiration date in YYYY-MM-DD. For insurance, the policy end date. Empty string if none is shown or you can't read it.
- license_plate: the plate number, letters and digits only, no spaces. Empty string if none is shown or readable.
- vehicle: year, make, model and color if shown or visible, for example "2019 Toyota Camry, silver". Empty string if not shown.
- issues: short problems a driver could fix, written to the driver in plain words, for example "The bottom of the card is cut off." or "The plate is not visible." Empty list if there are none. Don't repeat the fields above.`;

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });
const norm = (s: string) => s.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toUpperCase();
const plateOf = (s: string) => norm(s || "").replace(/[^A-Z0-9]/g, "");
const today = () => new Date().toLocaleDateString("en-CA", { timeZone: "America/Chicago" });

// Compare what Claude read with the driver's account. Returns notes for admin and, when the driver can fix
// something, a message for the driver.
export function compare(kind: string, read: Record<string, any>, doc: Record<string, any>, drv: Record<string, any>) {
  const want = KINDS[kind];
  if (read.document_type !== want.type) {
    const saw = TYPE_NAMES[read.document_type] || "something else";
    return { status: "wrong_type", flags: [`Looks like ${saw}, not a ${want.label}`],
      driver: `This doesn't look like a ${want.label}${read.document_type !== "other" ? ` (it looks like ${saw})` : ""}. ${want.ask}` };
  }
  const flags: string[] = [], fix: string[] = [];
  if (!read.readable) { flags.push("Hard to read"); fix.push("Parts of the document are hard to read."); }
  const name = String(read.full_name || "").trim(), acct = String(drv.name || "").trim();
  if (kind === "license" || kind === "insurance") {
    if (!name) flags.push("No name found on the document");
    else if (acct) {
      const words = norm(name).split(/[^A-Z]+/).filter(Boolean);
      const missing = norm(acct).split(/[^A-Z]+/).filter((w) => w.length > 1 && !words.includes(w));
      if (missing.length) flags.push(`Name on document "${name}" does not match account name "${acct}"`);
    }
  }
  const exp = String(read.expiration_date || "");
  if (kind !== "vehicle_photo" && /^\d{4}-\d{2}-\d{2}$/.test(exp)) {
    if (exp < today()) { flags.push(`Document shows it expired on ${exp}`); fix.push(`The document shows it expired on ${exp}. Upload a current one.`); }
    else if (doc.expires_on && exp !== doc.expires_on) {
      flags.push(`Driver entered ${doc.expires_on}, document shows ${exp}`);
      fix.push(`The expiration date you entered (${doc.expires_on}) doesn't match the document (${exp}). Fix the date and upload again.`);
    }
  } else if (kind !== "vehicle_photo") flags.push("Expiration date not found on the document");
  const plate = plateOf(read.license_plate), acctPlate = plateOf(drv.plate || "");
  if (kind === "vehicle_photo" && !plate) { flags.push("Plate not visible"); fix.push("The license plate isn't visible. Take the photo from the front of the car."); }
  if (plate && acctPlate && plate !== acctPlate && (kind === "registration" || kind === "vehicle_photo" || kind === "insurance"))
    flags.push(`Plate on document ${plate} does not match account plate ${acctPlate}`);
  for (const i of (read.issues || []).slice(0, 3)) if (typeof i === "string" && i.trim()) flags.push(i.trim().slice(0, 140));
  return { status: flags.length ? "flagged" : "passed", flags, driver: fix.join(" ") };
}

async function readDocument(bytes: Uint8Array, mime: string, kind: string) {
  const client = new Anthropic(); // reads ANTHROPIC_API_KEY
  let b64 = "";
  for (let i = 0; i < bytes.length; i += 0x8000) b64 += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  b64 = btoa(b64);
  const file = mime === "application/pdf"
    ? { type: "document" as const, source: { type: "base64" as const, media_type: "application/pdf" as const, data: b64 } }
    : { type: "image" as const, source: { type: "base64" as const, media_type: mime as "image/jpeg" | "image/png" | "image/webp", data: b64 } };
  const res = await client.beta.messages.create({
    model: MODEL,
    max_tokens: 16000,
    betas: ["server-side-fallback-2026-07-01"],
    fallbacks: "default",
    system: SYSTEM,
    output_config: { effort: "low", format: { type: "json_schema", schema: SCHEMA } },
    messages: [{ role: "user", content: [file, { type: "text", text: `The driver was asked for: ${KINDS[kind].label}.` }] }],
  });
  if (res.stop_reason !== "end_turn") throw new Error(`no usable answer (${res.stop_reason})`);
  const text = res.content.filter((b) => b.type === "text").map((b) => (b as { text: string }).text).join("");
  try { return { read: JSON.parse(text), model: res.model }; } catch { throw new Error("could not read the answer"); }
}

export async function handle(req: Request): Promise<Response> {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "use POST" }, 405);
  const url = Deno.env.get("SUPABASE_URL")!, auth = req.headers.get("Authorization") || "";
  const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
  const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: u } = await asUser.auth.getUser(auth.replace(/^Bearer\s+/i, ""));
  if (!u?.user) return json({ error: "sign in first" }, 401);
  const body = await req.json().catch(() => ({}));

  // which document: the caller's own (driver) or any one by id (admin re-check)
  let q = admin.from("driver_documents").select("*");
  let force = false;
  if (body.doc_id) {
    const { data: isAdmin } = await asUser.rpc("is_admin");
    if (isAdmin !== true) return json({ error: "not allowed" }, 403);
    q = q.eq("id", body.doc_id); force = true;
  } else if (KINDS[body.kind]) q = q.eq("driver_id", u.user.id).eq("kind", body.kind);
  else return json({ error: "unknown document" }, 400);
  const { data: doc } = await q.maybeSingle();
  if (!doc) return json({ error: "document not found" }, 404);
  if (!force && doc.ai?.path === doc.path) return json({ status: doc.ai_status, message: doc.ai?.driver || "" }); // already checked this file

  const save = async (status: string, ai: Record<string, unknown>, reject?: string) => {
    const upd: Record<string, unknown> = { ai_status: status, ai: { ...ai, path: doc.path, checked_at: new Date().toISOString() } };
    if (reject) Object.assign(upd, { status: "rejected", note: reject.slice(0, 200), reviewed_at: new Date().toISOString() });
    await admin.from("driver_documents").update(upd).eq("id", doc.id).eq("path", doc.path); // skip if a newer file replaced it
  };
  const { data: drv } = await admin.from("drivers").select("name, plate, vehicle").eq("id", doc.driver_id).maybeSingle();
  const { data: blob, error: dlErr } = await admin.storage.from("driver-docs").download(doc.path);
  if (dlErr || !blob) { await save("error", { error: "file not found" }); return json({ status: "error" }); }
  const mime = blob.type || "";
  if (!/^(image\/(jpeg|png|webp)|application\/pdf)$/.test(mime)) {
    await save("skipped", { error: `can't check ${mime || "this file type"}` });
    return json({ status: "skipped" });
  }
  try {
    const { read, model } = await readDocument(new Uint8Array(await blob.arrayBuffer()), mime, doc.kind);
    const r = compare(doc.kind, read, doc, drv || {});
    await save(r.status, { model, read, flags: r.flags, driver: r.driver }, r.status === "wrong_type" ? r.driver : undefined);
    return json({ status: r.status, message: r.driver });
  } catch (e) {
    console.error("check-document", e instanceof Anthropic.APIError ? `${e.status} ${e.message}` : String(e));
    await save("error", { error: e instanceof Anthropic.APIError ? `Claude API error ${e.status}` : String((e as Error).message || e).slice(0, 120) });
    return json({ status: "error" });
  }
}

if (import.meta.main) Deno.serve(handle);
