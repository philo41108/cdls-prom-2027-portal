#!/usr/bin/env node
// Import student logins one at a time through the same admin-create-account
// function the portal's "Create a student login" dialog calls.
//
// What each row does, and nothing else:
//   1. POST admin-create-account  -> creates the auth user (already confirmed,
//      so no confirmation mail), the profile, the student row and the deposit
//      obligations, writes one account_created audit row, and returns a
//      temporary password.
//   2. POST admin-account-link     -> mints a single-use set-password link and
//      returns it. It is called without send:true, so nothing is emailed; the
//      row is recorded as a generated link, which the Mail page does not count
//      as an invite.
//
// Nothing in this script sends mail. The only way mail leaves is a person
// pressing Invite or Send welcome email in the portal afterwards.
//
// Usage:
//   SUPABASE_URL=https://<project>.supabase.co \
//   SUPABASE_ANON_KEY=<publishable key> \
//   ADMIN_EMAIL=<super admin email> \
//   ADMIN_PASSWORD_FILE=<file holding the super admin password> \
//   node scripts/import-students.js students.csv out-credentials.csv
//
// The script signs in to Supabase auth itself and uses the token it gets, so no
// token has to be copied out of a browser. ADMIN_ACCESS_TOKEN still works if you
// already hold a valid one.
//
// CSV in  (header required): full_name,email,student_number,package_fee_egp
// CSV out: full_name,email,student_number,temporary_password,one_time_link,status
//
// Flags:
//   --continue   keep going after a failure (default: stop at the first one)
//   --dry-run    validate the CSV and print what would be created, touch nothing

import fs from "node:fs";
import path from "node:path";
import { resolveAdminToken } from "./lib/admin-session.js";

const args = process.argv.slice(2);
const flags = new Set(args.filter((a) => a.startsWith("--")));
const positional = args.filter((a) => !a.startsWith("--"));
const [inPath, outPath] = positional;

const SUPABASE_URL = (process.env.SUPABASE_URL || "").replace(/\/+$/, "");
const ANON_KEY = process.env.SUPABASE_ANON_KEY || "";

function die(message) {
  console.error("import-students: " + message);
  process.exit(1);
}

if (!inPath) die("give the input CSV: node scripts/import-students.js students.csv out.csv");
if (!flags.has("--dry-run")) {
  if (!SUPABASE_URL) die("SUPABASE_URL is not set");
  if (!ANON_KEY) die("SUPABASE_ANON_KEY is not set");
}

// A small, strict CSV reader: quoted fields, doubled quotes, commas and newlines
// inside quotes. Enough for a hand-made student list, and it refuses anything it
// cannot read rather than guessing.
function parseCsv(text) {
  const rows = [];
  let row = [];
  let field = "";
  let quoted = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (quoted) {
      if (ch === '"') {
        if (text[i + 1] === '"') {
          field += '"';
          i++;
        } else quoted = false;
      } else field += ch;
      continue;
    }
    if (ch === '"') {
      quoted = true;
    } else if (ch === ",") {
      row.push(field);
      field = "";
    } else if (ch === "\n") {
      row.push(field);
      rows.push(row);
      row = [];
      field = "";
    } else if (ch !== "\r") {
      field += ch;
    }
  }
  if (field.length || row.length) {
    row.push(field);
    rows.push(row);
  }
  return rows.filter((r) => r.some((c) => String(c).trim() !== ""));
}

function quote(value) {
  const s = String(value ?? "");
  return /[",\n\r]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
}

const raw = fs.readFileSync(inPath, "utf8");
const table = parseCsv(raw);
if (!table.length) die("the input CSV is empty");
const header = table[0].map((h) => h.trim().toLowerCase());
const need = ["full_name", "email", "student_number", "package_fee_egp"];
for (const column of need) {
  if (!header.includes(column)) die("the input CSV needs a " + column + " column");
}
const idx = Object.fromEntries(need.map((c) => [c, header.indexOf(c)]));

const students = table.slice(1).map((r, i) => ({
  line: i + 2,
  full_name: String(r[idx.full_name] ?? "").trim(),
  email: String(r[idx.email] ?? "").trim().toLowerCase(),
  student_number: String(r[idx.student_number] ?? "").trim(),
  fee_egp: String(r[idx.package_fee_egp] ?? "").trim(),
}));

// Refuse the whole file before touching anything if a row cannot be used: a
// half-imported list is worse than none.
const problems = [];
const seenEmail = new Set();
const seenNumber = new Set();
for (const s of students) {
  if (!s.full_name) problems.push("line " + s.line + ": no full name");
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(s.email)) problems.push("line " + s.line + ": bad email " + JSON.stringify(s.email));
  if (seenEmail.has(s.email)) problems.push("line " + s.line + ": email appears twice: " + s.email);
  seenEmail.add(s.email);
  if (!s.student_number) problems.push("line " + s.line + ": no student number");
  if (seenNumber.has(s.student_number)) problems.push("line " + s.line + ": student number appears twice: " + s.student_number);
  seenNumber.add(s.student_number);
  const fee = Number(s.fee_egp);
  if (!Number.isFinite(fee) || fee <= 0) problems.push("line " + s.line + ": package fee must be a positive number of EGP");
}
if (problems.length) {
  console.error("import-students: the file was not used. Fix these first:");
  for (const p of problems) console.error("  " + p);
  process.exit(2);
}

console.log(students.length + " students read from " + inPath + ". Nothing has been created yet.");

if (flags.has("--dry-run")) {
  for (const s of students) console.log("  would create " + s.full_name + " <" + s.email + "> " + s.student_number + " fee " + s.fee_egp + " EGP");
  console.log("Dry run: no request was made, nothing was created, no file was written.");
  process.exit(0);
}

const session = await resolveAdminToken({ url: SUPABASE_URL, anonKey: ANON_KEY, die });
const TOKEN = session.token;
console.log("Signed in as " + session.email + " (" + session.profile.role + ", " + session.source + ").");

async function callFunction(name, body) {
  const response = await fetch(SUPABASE_URL + "/functions/v1/" + name, {
    method: "POST",
    headers: {
      apikey: ANON_KEY,
      Authorization: "Bearer " + TOKEN,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(body),
  });
  let payload = null;
  const text = await response.text();
  try {
    payload = text ? JSON.parse(text) : null;
  } catch {
    payload = { error: text.slice(0, 300) };
  }
  return { status: response.status, ok: response.ok, payload };
}

const out = outPath || path.join(path.dirname(inPath), "imported-student-credentials.csv");
fs.writeFileSync(out, "full_name,email,student_number,temporary_password,one_time_link,status\n", { mode: 0o600 });
fs.chmodSync(out, 0o600);

function append(row) {
  fs.appendFileSync(out, [row.full_name, row.email, row.student_number, row.temporary_password, row.one_time_link, row.status].map(quote).join(",") + "\n");
}

let created = 0;
let skipped = 0;
let failed = 0;

for (const s of students) {
  const label = s.full_name + " <" + s.email + ">";
  const result = await callFunction("admin-create-account", {
    full_name: s.full_name,
    email: s.email,
    role: "student",
    student_number: s.student_number,
    package_fee_minor: Math.round(Number(s.fee_egp) * 100),
  });

  if (!result.ok || !result.payload?.success || !result.payload?.temporary_password) {
    const message = result.payload?.error || "HTTP " + result.status;
    if (result.status === 409) {
      skipped++;
      console.log("SKIPPED  " + label + ": " + message);
      append({ ...s, temporary_password: "", one_time_link: "", status: "skipped: already exists" });
      continue;
    }
    failed++;
    console.error("FAILED   " + label + ": " + message + (result.payload?.stage ? " [" + result.payload.stage + "]" : ""));
    append({ ...s, temporary_password: "", one_time_link: "", status: "failed: " + message });
    if (!flags.has("--continue")) {
      console.error("Stopped at the first failure. Everything created before this row is listed in " + out + ".");
      console.error("Created " + created + ", skipped " + skipped + ", failed " + failed + ".");
      process.exit(3);
    }
    continue;
  }

  const userId = result.payload.user_id;
  const password = result.payload.temporary_password;

  // The link is generated, never sent: no send:true, so no mail leaves.
  let link = "";
  const linkResult = await callFunction("admin-account-link", { user_id: userId });
  if (linkResult.ok && linkResult.payload?.reset_url) link = linkResult.payload.reset_url;
  else console.error("WARNING  " + label + ": account created but no one-time link was returned (" + (linkResult.payload?.error || "HTTP " + linkResult.status) + "). The password still works.");

  created++;
  append({ ...s, temporary_password: password, one_time_link: link, status: "created" });
  console.log("CREATED  " + label + " (" + s.student_number + ")");
}

console.log("");
console.log("Created " + created + ", skipped " + skipped + ", failed " + failed + " of " + students.length + ".");
console.log("Temporary passwords and one-time links are in " + out + " (readable only by you).");
console.log("Nothing was emailed. Mail leaves only when you press Invite or Send welcome email in the portal.");
process.exit(failed ? 4 : 0);
