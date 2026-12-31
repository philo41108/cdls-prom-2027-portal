import { createClient } from "npm:@supabase/supabase-js@2.121.0";
import nodemailer from "npm:nodemailer@6.9.16";

// The first message a newly imported student gets. It is not a reset: the
// student never had a password, so it reads as a welcome and the one action is
// "set your password". Same sender, same single-use link, same expiry as the
// reset mail, because it is the same kind of link.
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

const isUuid = (value: unknown): value is string =>
  typeof value === "string" &&
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);

const portalAddress = (() => {
  try {
    return new URL(PORTAL_ORIGIN).host.replace(/^www\./, "");
  } catch {
    return "cdls2027.com";
  }
})();

function firstName(fullName: string): string {
  const trimmed = fullName.trim();
  if (!trimmed) return "";
  return trimmed.split(/\s+/)[0];
}

function welcomeBody(name: string, email: string, link: string) {
  const greeting = name ? `Hello ${name},` : "Hello,";
  const text = [
    greeting,
    "",
    `Your student account for the CDLS Prom 2027 payment portal is ready. You sign in with this address: ${email}.`,
    "",
    "The portal is where you see what you owe for prom, when each payment is due, what you have already paid, and where you send your payment proof.",
    "",
    "To start, set your password here:",
    link,
    "",
    `The link works once and expires on its own, so set your password when you get this. After that you sign in at ${portalAddress} with the address above.`,
    "",
    "If you were not expecting this email, you can ignore it. Nothing happens until you set a password. If you think it reached you by mistake, tell the prom committee.",
    "",
    "CDLS Prom 2027",
  ].join("\n");

  const html = `<!doctype html><html><body style="margin:0;background:#f6f7fb;font-family:Arial,Helvetica,sans-serif;color:#172033">
  <div style="max-width:520px;margin:0 auto;padding:28px">
    <div style="background:#101827;border-radius:14px;padding:22px 24px;color:#fff">
      <div style="font-size:13px;letter-spacing:.16em;color:#9aabe0">CDLS PROM 2027</div>
      <div style="font-size:22px;font-weight:800;margin-top:8px">Your student account is ready</div>
    </div>
    <div style="background:#fff;border:1px solid #e8ebf1;border-top:0;border-radius:0 0 14px 14px;padding:24px">
      <p style="margin:0 0 14px;font-size:14px;line-height:1.6">${greeting}</p>
      <p style="margin:0 0 14px;font-size:14px;line-height:1.6">Your student account for the CDLS Prom 2027 payment portal is ready. You sign in with this address: <strong>${email}</strong>.</p>
      <p style="margin:0 0 18px;font-size:14px;line-height:1.6">The portal is where you see what you owe for prom, when each payment is due, what you have already paid, and where you send your payment proof.</p>
      <p style="margin:0 0 18px"><a href="${link}" style="display:inline-block;background:#315be8;color:#fff;text-decoration:none;font-weight:700;font-size:14px;padding:13px 20px;border-radius:9px">Set your password</a></p>
      <p style="margin:0 0 10px;font-size:12px;color:#5b657a;line-height:1.6">The link works once and expires on its own, so set your password when you get this. After that you sign in at ${portalAddress} with the address above.</p>
      <p style="margin:0 0 10px;font-size:12px;color:#5b657a;line-height:1.6">If you were not expecting this email, you can ignore it. Nothing happens until you set a password. If you think it reached you by mistake, tell the prom committee.</p>
      <p style="margin:0;font-size:11px;color:#8994a9;word-break:break-all">${link}</p>
    </div>
    <div style="text-align:center;color:#8994a9;font-size:11px;padding:16px 0">College de la Salle &middot; 2027</div>
  </div></body></html>`;
  return { text, html };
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

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  const json = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), {
      status,
      headers: { ...corsHeaders(origin), "Content-Type": "application/json" },
    });

  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders(origin) });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const authorization = req.headers.get("Authorization") ?? "";
  const token = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
  if (!token) return json({ error: "Authentication required" }, 401);

  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!url || !serviceKey) return json({ error: "Server configuration is incomplete" }, 500);

  const admin = createClient(url, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  });

  const { data: authData, error: authError } = await admin.auth.getUser(token);
  if (authError || !authData.user) return json({ error: "Invalid session" }, 401);

  const { data: actor, error: actorError } = await admin
    .from("profiles")
    .select("id,role,is_active,must_change_password")
    .eq("id", authData.user.id)
    .maybeSingle();
  if (actorError || !actor || !actor.is_active || actor.must_change_password) {
    return json({ error: "An active committee session is required" }, 403);
  }
  if (!["super_admin", "committee_member"].includes(actor.role)) {
    return json({ error: "Only an active committee member can send a welcome email" }, 403);
  }

  let body: { user_id?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }
  if (!isUuid(body.user_id)) return json({ error: "A valid student user_id is required" }, 400);

  const { data: student, error: studentError } = await admin
    .from("students")
    .select("id, is_active, profiles!inner(id, full_name, email, role, is_active)")
    .eq("profile_id", body.user_id)
    .eq("profiles.role", "student")
    .eq("profiles.is_active", true)
    .eq("is_active", true)
    .maybeSingle();
  if (studentError || !student) {
    return json({ error: "That student account is not available" }, 404);
  }
  const profile = (student as any).profiles;
  if (!profile?.email) return json({ error: "That student has no email address on file" }, 409);

  const transport = smtpTransport();
  const fromAddress = (Deno.env.get("RESET_FROM_ADDRESS") ?? "").trim();
  const fromName = (Deno.env.get("RESET_FROM_NAME") ?? "CDLS Prom 2027").trim();
  const replyTo = (Deno.env.get("RESET_REPLY_TO") ?? "").trim();
  if (!transport || !fromAddress) {
    console.error("welcome mail is not configured: missing SMTP settings or sender address");
    return json({ error: "Mail is not configured on the server" }, 500);
  }

  const { data: generated, error: generateError } = await admin.auth.admin.generateLink({
    type: "recovery",
    email: profile.email,
  });
  const hashedToken = (generated as any)?.properties?.hashed_token ?? null;
  if (generateError || !hashedToken) {
    console.error("welcome link generation failed", generateError?.message ?? "no hashed token");
    return json({ error: "Could not create the set-password link" }, 500);
  }

  // The link signs the student in, so mark the account as needing a new
  // password before it goes out: the session it creates must not reach the
  // portal without one.
  const { error: flagError } = await admin
    .from("profiles")
    .update({ must_change_password: true })
    .eq("id", profile.id);
  if (flagError) {
    console.error("could not mark the account for a password change", flagError.message);
    return json({ error: "Could not prepare the account; no email was sent" }, 500);
  }

  const linkUrl = new URL(PORTAL_ORIGIN);
  linkUrl.hash = "reset-password?" + new URLSearchParams({ token_hash: hashedToken }).toString();
  const { text, html } = welcomeBody(firstName(profile.full_name ?? ""), profile.email, linkUrl.toString());
  const subject = "Your CDLS Prom 2027 student account is ready";
  let mailCopy: MailCopy | null = null;

  try {
    await transport.sendMail({
      from: `"${fromName}" <${fromAddress}>`,
      to: profile.email,
      replyTo: replyTo || undefined,
      subject,
      text,
      html,
    });
    mailCopy = await sendCommitteeCopy(transport, {
      from: `"${fromName}" <${fromAddress}>`,
      replyTo: replyTo || undefined,
      subject,
      text,
      html,
      originalTo: profile.email,
    });
  } catch (error) {
    console.error("welcome email failed", String(error).slice(0, 300));
    return json({ error: "The email did not send" }, 502);
  }

  // The Mail page reads this row to show who has been invited and when, so every
  // send (including a resend) is recorded. A failed audit write must not hide a
  // mail that already went out, so it is logged rather than thrown.
  const { error: auditError } = await admin.from("audit_logs").insert({
    actor_type: "user",
    actor_user_id: actor.id,
    action_key: "student_welcome_email_sent",
    entity_type: "profile",
    entity_id: profile.id,
    metadata: { source: "student-welcome-email", email: profile.email, subject, copy: mailCopy },
  });
  if (auditError) console.error("welcome email audit insert failed", auditError.message);

  return json({
    ok: true,
    sent_to: profile.email,
    subject,
    body: text,
    link_expires: "single use, expires on its own",
    copy: mailCopy,
  });
});
