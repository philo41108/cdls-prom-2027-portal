import { createClient } from "npm:@supabase/supabase-js@2.121.0";
import nodemailer from "npm:nodemailer@6.9.16";

// The portal's own address, the same rule the admin function uses: the secret
// wins, the live Pages host is only the fallback.
const PORTAL_ORIGIN =
  (Deno.env.get("PORTAL_ORIGIN") ?? "").trim().replace(/\/$/, "") ||
  "https://cdls-prom-2027-portal.pages.dev";
const ALLOWED_ORIGINS = new Set([
  PORTAL_ORIGIN,
  PORTAL_ORIGIN.replace(/^(https:\/\/)(?!www\.)/, "$1www."),
  "https://cdls-prom-2027-portal-live.vercel.app",
]);
const PREVIEW_HOSTS = [
  /^https:\/\/[a-z0-9-]+\.cdls-prom-2027-portal\.pages\.dev$/,
  /^https:\/\/cdls-prom-2027-portal(-[a-z0-9-]+)*\.vercel\.app$/,
];
const isAllowedOrigin = (origin: string) =>
  ALLOWED_ORIGINS.has(origin) || PREVIEW_HOSTS.some((re) => re.test(origin));

const corsHeaders = (origin: string | null) => ({
  "Access-Control-Allow-Origin": origin && isAllowedOrigin(origin) ? origin : PORTAL_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  Vary: "Origin",
});

// One sentence, always the same, whether the address is a student's or not.
const ANSWER =
  "If that email is on a student account, a reset link is on its way. Check the inbox and the spam folder.";

const json = (body: unknown, status: number, origin: string | null) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders(origin), "Content-Type": "application/json" },
  });

const MIN_RESPONSE_MS = 1400;
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function sha256(value: string): Promise<string> {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

const normaliseEmail = (value: unknown) => String(value ?? "").trim().toLowerCase();

function looksLikeEmail(value: string): boolean {
  return value.length >= 3 && value.length <= 254 && /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(value);
}

// The committee reads the portal's mail on a second address. Every mail is sent
// to that address again, in the clear, marked as the copy and naming the address
// the original went to. A blind copy left no trace when one went missing, so the
// copy is its own message whose delivery the mail server reports back.
const MAIL_COPY_TO = (Deno.env.get("MAIL_COPY_TO") ?? "dlsbac2027@outlook.com").trim();

type MailCopy = {
  to: string;
  ok: boolean;
  accepted: string[];
  rejected: string[];
  server_response: string;
  provider_message_id: string;
  error?: string;
};

function copySubject(subject: string, originalTo: string) {
  return `[Copy for ${originalTo}] ${subject}`;
}

function copyText(text: string, originalTo: string) {
  return `Committee copy. The original of this mail went to ${originalTo}.\n\n${text}`;
}

function copyHtml(html: string, originalTo: string) {
  const banner =
    `<div style="background:#101827;color:#ffffff;padding:12px 16px;font-family:Arial,Helvetica,sans-serif;font-size:12px;line-height:1.5">` +
    `Committee copy &middot; the original of this mail went to ${originalTo}</div>`;
  const at = html.indexOf("<body");
  if (at < 0) return banner + html;
  const close = html.indexOf(">", at);
  if (close < 0) return banner + html;
  return html.slice(0, close + 1) + banner + html.slice(close + 1);
}

// Sends the committee copy and returns what the mail server said about it: the
// recipients it accepted, the ones it refused, its own queue response, and the
// message id it minted. Nothing here is inferred from our own request.
async function sendCommitteeCopy(
  transport: any,
  args: { from: string; replyTo?: string; subject: string; text: string; html: string; originalTo: string },
): Promise<MailCopy | null> {
  if (!MAIL_COPY_TO) return null;
  try {
    const info = await transport.sendMail({
      from: args.from,
      to: MAIL_COPY_TO,
      replyTo: args.replyTo,
      subject: copySubject(args.subject, args.originalTo),
      text: copyText(args.text, args.originalTo),
      html: copyHtml(args.html, args.originalTo),
    });
    return {
      to: MAIL_COPY_TO,
      ok: true,
      accepted: (info?.accepted ?? []).map(String),
      rejected: (info?.rejected ?? []).map(String),
      server_response: String(info?.response ?? ""),
      provider_message_id: String(info?.messageId ?? ""),
    };
  } catch (error) {
    return {
      to: MAIL_COPY_TO,
      ok: false,
      accepted: [],
      rejected: [],
      server_response: "",
      provider_message_id: "",
      error: String(error).slice(0, 300),
    };
  }
}

function smtpTransport() {
  const host = (Deno.env.get("RESET_SMTP_HOST") ?? "").trim();
  const user = (Deno.env.get("RESET_SMTP_USER") ?? "").trim();
  const pass = Deno.env.get("RESET_SMTP_PASSWORD") ?? "";
  if (!host || !user || !pass) return null;
  const port = Number((Deno.env.get("RESET_SMTP_PORT") ?? "465").trim());
  const secure = (Deno.env.get("RESET_SMTP_SECURE") ?? "true").trim() !== "false";
  return nodemailer.createTransport({
    host,
    port: Number.isFinite(port) ? port : 465,
    secure,
    auth: { user, pass },
  });
}

function emailBody(name: string, link: string) {
  const greeting = name ? `Hello ${name},` : "Hello,";
  const text = [
    greeting,
    "",
    "Someone asked to reset the password for your CDLS Prom 2027 portal account.",
    "If it was you, open this link and choose a new password:",
    link,
    "",
    "The link works once and expires on its own. If it was not you, ignore this email; your password has not changed.",
    "",
    "CDLS Prom 2027",
  ].join("\n");
  const html = `<!doctype html><html><body style="margin:0;background:#f6f7fb;font-family:Arial,Helvetica,sans-serif;color:#172033">
  <div style="max-width:520px;margin:0 auto;padding:28px">
    <div style="background:#101827;border-radius:14px;padding:22px 24px;color:#fff">
      <div style="font-size:13px;letter-spacing:.16em;color:#9aabe0">CDLS PROM 2027</div>
      <div style="font-size:22px;font-weight:800;margin-top:8px">Reset your password</div>
    </div>
    <div style="background:#fff;border:1px solid #e8ebf1;border-top:0;border-radius:0 0 14px 14px;padding:24px">
      <p style="margin:0 0 14px;font-size:14px;line-height:1.6">${greeting}</p>
      <p style="margin:0 0 18px;font-size:14px;line-height:1.6">Someone asked to reset the password for your CDLS Prom 2027 portal account. If it was you, choose a new password here:</p>
      <p style="margin:0 0 18px"><a href="${link}" style="display:inline-block;background:#315be8;color:#fff;text-decoration:none;font-weight:700;font-size:14px;padding:13px 20px;border-radius:9px">Choose a new password</a></p>
      <p style="margin:0 0 10px;font-size:12px;color:#5b657a;line-height:1.6">The link works once and expires on its own. If it was not you, ignore this email; your password has not changed.</p>
      <p style="margin:0;font-size:11px;color:#8994a9;word-break:break-all">${link}</p>
    </div>
    <div style="text-align:center;color:#8994a9;font-size:11px;padding:16px 0">College de la Salle &middot; 2027</div>
  </div></body></html>`;
  return { text, html };
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders(origin) });
  if (req.method !== "POST") return json({ ok: true, message: ANSWER }, 200, origin);

  const started = Date.now();
  const answer = async () => {
    const wait = MIN_RESPONSE_MS - (Date.now() - started);
    if (wait > 0) await sleep(wait);
    return json({ ok: true, message: ANSWER }, 200, origin);
  };

  let email = "";
  try {
    const body = await req.json();
    email = normaliseEmail(body?.email);
  } catch {
    return answer();
  }
  if (!looksLikeEmail(email)) return answer();

  const admin = createClient(
    Deno.env.get("SUPABASE_URL") ?? "",
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "",
    { auth: { persistSession: false } },
  );

  const ipHashRaw =
    req.headers.get("cf-connecting-ip") ??
    (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim();
  const emailHash = await sha256(email);
  const ipHash = ipHashRaw ? await sha256(`ip:${ipHashRaw}`) : null;

  const { data: gate, error: gateError } = await admin.rpc("begin_password_reset_attempt", {
    p_email_hash: emailHash,
    p_ip_hash: ipHash,
  });
  if (gateError) {
    console.error("password reset gate failed", gateError.message);
    return answer();
  }
  if (!gate?.allowed) return answer();
  const attemptId = gate.attempt_id as number;

  // Who is this? A match is only used to decide whether to send; the response
  // never depends on it.
  const { data: match, error: matchError } = await admin
    .from("students")
    .select("id, is_active, profiles!inner(id, full_name, email, role, is_active)")
    .eq("profiles.role", "student")
    .eq("profiles.is_active", true)
    .eq("is_active", true)
    .ilike("profiles.email", email)
    .maybeSingle();

  // A committee member or administrator forgets a password just as easily as a
  // student, and they have no administrator to ask, so the same screen serves
  // them. The lookup is separate only because committee accounts have no student
  // record; the response and the mail are identical either way.
  let staffProfile: any = null;
  let staffError: { message?: string } | null = null;
  if (!matchError && !match) {
    const result = await admin
      .from("profiles")
      .select("id, full_name, email, role, is_active, must_change_password")
      .in("role", ["committee_member", "super_admin"])
      .eq("is_active", true)
      .ilike("email", email)
      .maybeSingle();
    staffProfile = result.data ?? null;
    staffError = result.error ?? null;
  }

  const profile: any = (match as any)?.profiles ?? staffProfile ?? null;
  const studentRecordId: string | null = (match as any)?.id ?? null;
  const record = async (outcome: string, sent: boolean, _studentId: string | null, tokenHash: string | null) => {
    await admin.rpc("finish_password_reset_attempt", {
      p_attempt_id: attemptId,
      p_sent: sent,
      p_outcome: outcome,
    });
    await admin.from("student_password_reset_requests").insert({
      typed_email: email,
      // A row is written even when nobody matched, so typed_name must satisfy its
      // non-empty rule. It is never shown; the page shows the typed email.
      typed_name: profile?.full_name?.trim() || "Not provided",
      status: outcome,
      outcome,
      source: "self_service",
      email_hash: emailHash,
      ip_hash: ipHash,
      resolved_student_id: studentRecordId,
      token_hash: tokenHash,
      sent_at: sent ? new Date().toISOString() : null,
      reset_link_generated_at: sent ? new Date().toISOString() : null,
    });
  };

  if (matchError || staffError) {
    console.error("password reset account lookup failed", (matchError ?? staffError)?.message ?? "unknown");
    await record("failed", false, null, null);
    return answer();
  }
  if (!profile || !profile.email) {
    await record("no_match", false, null, null);
    return answer();
  }

  const transport = smtpTransport();
  const fromAddress = (Deno.env.get("RESET_FROM_ADDRESS") ?? "").trim();
  const fromName = (Deno.env.get("RESET_FROM_NAME") ?? "CDLS Prom 2027").trim();
  const replyTo = (Deno.env.get("RESET_REPLY_TO") ?? "").trim();
  if (!transport || !fromAddress) {
    console.error("password reset mail is not configured: missing SMTP settings or sender address");
    await record("failed", false, profile.id, null);
    return answer();
  }

  const { data: generated, error: generateError } = await admin.auth.admin.generateLink({
    type: "recovery",
    email: profile.email,
  });
  const hashedToken = (generated as any)?.properties?.hashed_token ?? null;
  if (generateError || !hashedToken) {
    console.error("password reset link generation failed", generateError?.message ?? "no hashed token");
    await record("failed", false, profile.id, null);
    return answer();
  }

  // A reset link is a password change waiting to happen. Mark the account so a
  // session created by that link cannot reach the portal without a new password.
  const { error: flagError } = await admin
    .from("profiles")
    .update({ must_change_password: true })
    .eq("id", profile.id);
  if (flagError) {
    console.error("could not mark the account for a password change", flagError.message);
    await record("failed", false, profile.id, null);
    return answer();
  }

  const resetUrl = new URL(PORTAL_ORIGIN);
  resetUrl.hash = "reset-password?" + new URLSearchParams({ token_hash: hashedToken }).toString();
  const { text, html } = emailBody(profile.full_name ?? "", resetUrl.toString());
  let mailCopy: MailCopy | null = null;

  try {
    await transport.sendMail({
      from: `"${fromName}" <${fromAddress}>`,
      to: profile.email,
      replyTo: replyTo || undefined,
      subject: "Reset your CDLS Prom 2027 password",
      text,
      html,
    });
    mailCopy = await sendCommitteeCopy(transport, {
      from: `"${fromName}" <${fromAddress}>`,
      replyTo: replyTo || undefined,
      subject: "Reset your CDLS Prom 2027 password",
      text,
      html,
      originalTo: profile.email,
    });
  } catch (error) {
    console.error("password reset email failed", String(error).slice(0, 300));
    await record("failed", false, profile.id, hashedToken);
    return answer();
  }

  // The Mail page reads this to show who has been emailed a reset link and when.
  const { error: auditError } = await admin.from("audit_logs").insert({
    actor_type: "system",
    action_key: "password_reset_email_sent",
    entity_type: "profile",
    entity_id: profile.id,
    metadata: { source: "password-reset", email: profile.email, copy: mailCopy },
  });
  if (auditError) console.error("password reset audit insert failed", auditError.message);

  await record("sent", true, profile.id, hashedToken);
  return answer();
});
