#!/usr/bin/env node
// Send the portal's own student welcome mail to every student in an import CSV,
// in one run, one student at a time.
//
// For each row it calls the deployed student-welcome-email function - the same
// function the portal's "Send welcome email" button calls - so the mail is the
// portal's existing welcome mail, not a copy:
//   * a fresh single-use set-password link is minted for that student,
//   * the account is flagged must_change_password before the mail goes out,
//   * the mail goes from the portal's own sender,
//   * the committee copy rides along as a bcc (MAIL_BCC_ADDRESS,
//     dlsbac2027@outlook.com) - it never appears in To or Cc,
//   * the student_welcome_email_sent audit row the Mail page reads is written.
// This script adds no wording of its own and no new template.
//
// Default is a dry run: nothing is sent unless --send is given.
//
// Usage:
//   SUPABASE_URL=https://<project>.supabase.co \
//   SUPABASE_ANON_KEY=<publishable key> \
//   ADMIN_EMAIL=<super admin email> \
//   ADMIN_PASSWORD_FILE=/path/to/password-file \
//   node scripts/send-student-welcome-mails.js students.csv            # dry run
//   node scripts/send-student-welcome-mails.js students.csv --send     # really send
//
// The same CSV the importer takes: full_name,email,student_number,package_fee_egp
//
// Flags:
//   --send       actually call the function and send the mail
//   --dry-run    explicit dry run (this is the default)
//   --continue   keep going after a failure (default: stop at the first one)
//
// Before any mail, every row is checked against the portal's own records
// (admin_mail_dashboard): it must match exactly one active student account with
// the same name, email and student number, and that account must not have been
// invited or signed in before. If any row fails, nothing is sent - replacing an
// old one-time link silently is worse than stopping.

import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { resolveAdminToken } from "./lib/admin-session.js";

const args = process.argv.slice(2);
const flags = new Set(args.filter((a) => a.startsWith("--")));
const positional = args.filter((a) => !a.startsWith("--"));
const [inPath] = positional;

const SUPABASE_URL = (process.env.SUPABASE_URL || "").replace(/\/+$/, "");
const ANON_KEY = process.env.SUPABASE_ANON_KEY || "";
const SEND = flags.has("--send");

function die(message) {
  console.error("send-student-welcome-mails: " + message);
  process.exit(1);
}

if (!inPath) die("give the student list: node scripts/send-student-welcome-mails.js students.csv [--send]");
if (SEND && flags.has("--dry-run")) die("--send and --dry-run together make no sense; pick one");

// Same strict little CSV reader as the importer: quoted fields, doubled quotes,
// commas and newlines inside quotes, and it refuses what it cannot read.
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
    if (ch === '"') quoted = true;
    else if (ch === ",") {
      row.push(field);
      field = "";
    } else if (ch === "\n") {
      row.push(field);
      rows.push(row);
      row = [];
      field = "";
    } else if (ch !== "\r") field += ch;
  }
  if (field.length || row.length) {
    row.push(field);
    rows.push(row);
  }
  return rows.filter((r) => r.some((c) => String(c).trim() !== ""));
}

const raw = fs.readFileSync(inPath, "utf8");
const table = parseCsv(raw);
if (!table.length) die("the input CSV is empty");
const header = table[0].map((h) => h.trim().toLowerCase());
const need = ["full_name", "email", "student_number"];
for (const column of need) {
  if (!header.includes(column)) die("the input CSV needs a " + column + " column");
}
const idx = Object.fromEntries(need.map((c) => [c, header.indexOf(c)]));

const students = table.slice(1).map((r, i) => ({
  line: i + 2,
  full_name: String(r[idx.full_name] ?? "").trim(),
  email: String(r[idx.email] ?? "").trim().toLowerCase(),
  student_number: String(r[idx.student_number] ?? "").trim(),
}));

const problems = [];
const seen = new Set();
for (const s of students) {
  if (!s.full_name) problems.push("line " + s.line + ": no full name");
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(s.email)) problems.push("line " + s.line + ": bad email " + JSON.stringify(s.email));
  if (seen.has(s.email)) problems.push("line " + s.line + ": email appears twice: " + s.email);
  seen.add(s.email);
  if (!s.student_number) problems.push("line " + s.line + ": no student number");
}
if (problems.length) {
  console.error("send-student-welcome-mails: the file was not used. Fix these first:");
  for (const p of problems) console.error("  " + p);
  process.exit(2);
}

console.log(students.length + " students read from " + inPath + ".");

if (!SEND) {
  // A dry run makes no request at all: it cannot see the database, so it says
  // what it would do rather than pretending to know the account state.
  console.log("Dry run: nothing is sent and no request is made.");
  console.log("  committee copy (bcc) on every mail: " + (process.env.MAIL_BCC_ADDRESS || "dlsbac2027@outlook.com"));
  for (const s of students) {
    console.log("  would send to " + s.full_name + " <" + s.email + "> " + s.student_number + ": the portal's existing welcome mail, with a fresh one-time set-password link for that student");
  }
  console.log("Add --send to really send.");
  process.exit(0);
}

const session = await resolveAdminToken({ url: SUPABASE_URL, anonKey: ANON_KEY, die });
console.log("Signed in as " + session.email + " (" + session.profile.role + ", " + session.source + ").");

async function callFunction(name, body) {
  const response = await fetch(SUPABASE_URL + "/functions/v1/" + name, {
    method: "POST",
    headers: { apikey: ANON_KEY, Authorization: "Bearer " + session.token, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const text = await response.text();
  let payload = null;
  try {
    payload = text ? JSON.parse(text) : null;
  } catch {
    payload = { error: text.slice(0, 300) };
  }
  return { status: response.status, ok: response.ok, payload };
}

async function mailDashboard() {
  const response = await fetch(SUPABASE_URL + "/rest/v1/rpc/admin_mail_dashboard", {
    method: "POST",
    headers: { apikey: ANON_KEY, Authorization: "Bearer " + session.token, "Content-Type": "application/json" },
    body: "{}",
  });
  const text = await response.text();
  let payload = null;
  try {
    payload = text ? JSON.parse(text) : null;
  } catch {
    payload = null;
  }
  if (!response.ok || !Array.isArray(payload)) {
    die("could not read the portal's account records (HTTP " + response.status + ": " + String(payload?.message || payload?.error || text).slice(0, 200) + "); nothing was sent");
  }
  return payload;
}

// Preflight the whole list before the first mail.
const dashboard = await mailDashboard();
const byEmail = new Map();
for (const row of dashboard) byEmail.set(String(row.email || "").toLowerCase(), row);

const plan = [];
const refusals = [];
for (const s of students) {
  const matches = dashboard.filter((row) => String(row.email || "").toLowerCase() === s.email);
  if (matches.length !== 1) {
    refusals.push(s.full_name + " <" + s.email + ">: " + (matches.length ? "matches " + matches.length + " accounts" : "no account with that email in the portal"));
    continue;
  }
  const account = matches[0];
  if (account.role !== "student") refusals.push(s.full_name + " <" + s.email + ">: account is " + account.role + ", not a student");
  if (!account.is_active) refusals.push(s.full_name + " <" + s.email + ">: account is inactive");
  if (String(account.full_name || "").trim().toLowerCase() !== s.full_name.toLowerCase()) {
    refusals.push(s.full_name + " <" + s.email + ">: portal name is " + JSON.stringify(account.full_name));
  }
  if (String(account.student_number || "").trim() !== s.student_number) {
    refusals.push(s.full_name + " <" + s.email + ">: portal student number is " + JSON.stringify(account.student_number) + ", list says " + JSON.stringify(s.student_number));
  }
  if (Number(account.invite_send_count || 0) > 0) {
    refusals.push(s.full_name + " <" + s.email + ">: already sent a welcome mail " + account.invite_send_count + " time(s) on " + account.invite_sent_at + " - a new send would replace that link");
  }
  if (account.last_sign_in_at) {
    refusals.push(s.full_name + " <" + s.email + ">: the account has already been signed in to (" + account.last_sign_in_at + ") - a welcome mail would force a password change on a live account");
  }
  plan.push({ student: s, profileId: account.profile_id });
}

if (refusals.length) {
  console.error("Nothing was sent. These rows were refused:");
  for (const r of refusals) console.error("  " + r);
  process.exit(2);
}

console.log("Preflight passed for all " + plan.length + " students. Sending now, one at a time.");

const logPath = path.join(path.dirname(inPath), "sent-welcome-log.csv");
fs.writeFileSync(logPath, "sent_at,email,student_number,status,subject,link_host,link_fingerprint\n", { mode: 0o600 });
fs.chmodSync(logPath, 0o600);

function quote(value) {
  const s = String(value ?? "");
  return /[",\n\r]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
}

function record(row) {
  fs.appendFileSync(logPath, [row.sent_at, row.email, row.student_number, row.status, row.subject, row.link_host, row.link_fingerprint].map(quote).join(",") + "\n");
}

const bccTarget = (process.env.MAIL_BCC_ADDRESS || "dlsbac2027@outlook.com").trim();
let sent = 0;
let failed = 0;

for (const item of plan) {
  const s = item.student;
  const label = s.full_name + " <" + s.email + ">";
  const result = await callFunction("student-welcome-email", { user_id: item.profileId });

  if (!result.ok || result.payload?.ok !== true) {
    const message = result.payload?.error || "HTTP " + result.status;
    failed++;
    console.error("FAILED   " + label + ": " + message);
    record({ sent_at: new Date().toISOString(), email: s.email, student_number: s.student_number, status: "failed: " + message, subject: "", link_host: "", link_fingerprint: "" });
    if (!flags.has("--continue")) {
      console.error("Stopped at the first failure. Sent " + sent + ", failed " + failed + " of " + plan.length + ". Log: " + logPath);
      process.exit(3);
    }
    continue;
  }

  const body = String(result.payload.body || "");
  const links = body.match(/https?:\/\/\S+/g) || [];
  const link = links.find((u) => u.includes("token_hash=")) || "";
  const host = link ? new URL(link).host : "";
  const fingerprint = link ? crypto.createHash("sha256").update(link).digest("hex").slice(0, 10) : "";
  const subject = String(result.payload.subject || "");
  const sentTo = String(result.payload.sent_to || "").toLowerCase();
  const greetingOk = body.startsWith("Hello " + s.full_name.split(/\s+/)[0] + ",");
  const addressOk = body.includes(s.email);

  if (sentTo !== s.email) {
    failed++;
    console.error("FAILED   " + label + ": the function says it sent to " + sentTo);
    record({ sent_at: new Date().toISOString(), email: s.email, student_number: s.student_number, status: "failed: sent_to " + sentTo, subject, link_host: host, link_fingerprint: fingerprint });
    if (!flags.has("--continue")) {
      console.error("Stopped. Sent " + sent + ", failed " + failed + " of " + plan.length + ". Log: " + logPath);
      process.exit(3);
    }
    continue;
  }
  if (!link) {
    failed++;
    console.error("FAILED   " + label + ": the mail carries no set-password link");
    record({ sent_at: new Date().toISOString(), email: s.email, student_number: s.student_number, status: "failed: no link in body", subject, link_host: "", link_fingerprint: "" });
    if (!flags.has("--continue")) {
      console.error("Stopped. Sent " + sent + ", failed " + failed + " of " + plan.length + ". Log: " + logPath);
      process.exit(3);
    }
    continue;
  }

  sent++;
  record({ sent_at: new Date().toISOString(), email: s.email, student_number: s.student_number, status: "sent", subject, link_host: host, link_fingerprint: fingerprint });
  // Flushed before the next student starts: a crash leaves an exact record of
  // who has been mailed.
  console.log(
    "SENT     " + label + "  subject=" + JSON.stringify(subject) +
    "  link=" + host + " fp=" + fingerprint +
    "  greeting=" + (greetingOk ? "ok" : "MISMATCH") + " address=" + (addressOk ? "ok" : "MISMATCH") +
    "  bcc=" + bccTarget
  );
}

console.log("");
console.log("Sent " + sent + ", failed " + failed + " of " + plan.length + ".");
console.log("Each mail went through the portal's own welcome function with its own one-time link; the committee copy was passed as a bcc, so it does not appear in To or Cc.");
console.log("Log (no links stored): " + logPath);
process.exit(failed ? 4 : 0);
