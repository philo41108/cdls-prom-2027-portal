// Get a Super Admin access token without pasting one in.
//
// Both admin scripts (import-students.js, send-student-welcome-mails.js) call
// edge functions that require an active Super Admin session. Instead of copying
// a token out of a browser, the scripts sign in themselves with Supabase auth's
// password grant:
//
//   POST {SUPABASE_URL}/auth/v1/token?grant_type=password
//   apikey: <anon/publishable key from src/config.js>
//   { "email": "...", "password": "..." }
//
// The password is read from a file (mode 0600), never from an argument or an
// environment value, so it cannot show up in the process list or a shell
// history. Nothing here prints the password or the token.
//
// Resolution order:
//   1. ADMIN_ACCESS_TOKEN  - a token you already hold (unchanged behaviour)
//   2. ADMIN_EMAIL + ADMIN_PASSWORD_FILE - sign in and get a fresh one
//
// Both scripts use this, so there is one place that knows how a session is
// obtained.

import fs from "node:fs";

function trimTrailingSlashes(value) {
  return String(value || "").replace(/\/+$/, "");
}

function readPasswordFile(path) {
  const raw = fs.readFileSync(path, "utf8");
  // A trailing newline is normal in a file written by a shell or an editor.
  const password = raw.replace(/\r?\n$/, "");
  if (!password) throw new Error("the password file " + path + " is empty");
  return password;
}

// Read the signed-in account's own profile row. The id filter matters: without
// it the query returns every profile the caller can see (all the students, once
// any exist) and the first row is not necessarily the caller.
async function callerProfile(url, anonKey, token, userId) {
  if (!userId) return null;
  const response = await fetch(
    url + "/rest/v1/profiles?id=eq." + encodeURIComponent(userId) + "&select=role,is_active,must_change_password,full_name,email",
    { headers: { apikey: anonKey, Authorization: "Bearer " + token, Accept: "application/json" } }
  );
  if (!response.ok) return null;
  const rows = await response.json().catch(() => null);
  return Array.isArray(rows) && rows.length === 1 ? rows[0] : null;
}

// The auth record behind a token, so the profile lookup can be scoped to it.
async function callerUserId(url, anonKey, token) {
  const response = await fetch(url + "/auth/v1/user", {
    headers: { apikey: anonKey, Authorization: "Bearer " + token, Accept: "application/json" },
  });
  if (!response.ok) return "";
  const body = await response.json().catch(() => null);
  return String(body?.id || "");
}

/**
 * Resolve a Super Admin access token.
 * Returns { token, source, email, profile }. Calls die() with a readable message
 * on any failure, so a caller never continues with an empty token.
 */
export async function resolveAdminToken({ url, anonKey, die }) {
  const base = trimTrailingSlashes(url);
  if (!base) die("SUPABASE_URL is not set");
  if (!anonKey) die("SUPABASE_ANON_KEY is not set");

  const direct = (process.env.ADMIN_ACCESS_TOKEN || "").trim();
  if (direct) {
    const profile = await callerProfile(base, anonKey, direct, await callerUserId(base, anonKey, direct));
    if (!profile) die("ADMIN_ACCESS_TOKEN was rejected by the project; nothing was done");
    if (profile.role !== "super_admin") die("ADMIN_ACCESS_TOKEN belongs to " + profile.role + ", not a Super Admin; nothing was done");
    if (!profile.is_active) die("ADMIN_ACCESS_TOKEN belongs to an inactive account; nothing was done");
    return { token: direct, source: "ADMIN_ACCESS_TOKEN", email: profile.email, profile };
  }

  const email = (process.env.ADMIN_EMAIL || "").trim();
  const passwordFile = (process.env.ADMIN_PASSWORD_FILE || "").trim();
  if (!email) die("set ADMIN_EMAIL and ADMIN_PASSWORD_FILE (or ADMIN_ACCESS_TOKEN) so the script can sign in");
  if (!passwordFile) die("set ADMIN_PASSWORD_FILE to the file holding the Super Admin password (or ADMIN_ACCESS_TOKEN)");

  let password;
  try {
    password = readPasswordFile(passwordFile);
  } catch (error) {
    die("cannot read the password file: " + error.message);
  }

  const response = await fetch(base + "/auth/v1/token?grant_type=password", {
    method: "POST",
    headers: { apikey: anonKey, "Content-Type": "application/json" },
    body: JSON.stringify({ email, password }),
  });
  const text = await response.text();
  let payload = null;
  try {
    payload = text ? JSON.parse(text) : null;
  } catch {
    payload = null;
  }
  if (!response.ok || !payload?.access_token) {
    const reason = payload?.error_description || payload?.msg || payload?.error || "HTTP " + response.status;
    die("sign-in as " + email + " failed: " + String(reason).slice(0, 200) + " (nothing was done)");
  }

  const profile = await callerProfile(base, anonKey, payload.access_token, payload.user?.id || (await callerUserId(base, anonKey, payload.access_token)));
  if (!profile) die("signed in as " + email + " but the project returned no profile for it; nothing was done");
  if (profile.role !== "super_admin") die("signed in as " + email + " but that account is " + profile.role + ", not a Super Admin; nothing was done");
  if (!profile.is_active) die("signed in as " + email + " but the account is inactive; nothing was done");
  if (profile.must_change_password) die("signed in as " + email + " but the account still has to change its password first; nothing was done");

  return { token: payload.access_token, source: "password sign-in", email, profile };
}
