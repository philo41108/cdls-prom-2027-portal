import { createClient } from "npm:@supabase/supabase-js@2.121.0";
import nodemailer from "npm:nodemailer@6.9.16";

// One place that mints a single-use "set your password" link for any account a
// Super Admin controls, and optionally emails it.
//
// Two jobs use it:
//   * the admin reset for a committee login, so the administrator can hand over
//     a one-time link as well as the temporary password;
//   * the setup email for a newly created committee account, which has never had
//     a password of its own.
//
// The link is a Supabase recovery link. It is single-use and expires on its own,
// and the account is flagged must_change_password so a session created by the
// link cannot reach the portal without choosing a new password first.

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
  return trimmed ? trimmed.split(/\s+/)[0] : "";
}

function committeeBody(name: string, email: string, link: string, kind: "setup" | "reset" = "setup") {
  const greeting = name ? `Hello ${name},` : "Hello,";
  const lead = kind === "reset"
    ? `A new password is needed for your committee account on the CDLS Prom 2027 payment portal. You sign in with this address: ${email}.`
    : `Your committee account for the CDLS Prom 2027 payment portal is ready. You sign in with this address: ${email}.`;
  const headline = kind === "reset" ? "Set a new password" : "Your committee account is ready";
  const text = [
    greeting,
    "",
    lead,
    "",
    "This is a committee account, so it sees every student's record rather than one student's own page. The portal is where the committee records payments, reviews payment proofs, manages deposit rounds and keeps the student accounts up to date.",
    "",
    "To start, set your password here:",
    link,
    "",
    `The link works once and expires on its own, so set your password when you get this. After that you sign in at ${portalAddress} with the address above.`,
    "",
    "If you were not expecting this email, you can ignore it. Nothing happens until you set a password. If you think it reached you by mistake, tell the portal administrator.",
    "",
    "CDLS Prom 2027",
  ].join("\n");

  const html = `<!doctype html><html><body style="margin:0;background:#f6f7fb;font-family:Arial,Helvetica,sans-serif;color:#172033">
  <div style="max-width:520px;margin:0 auto;padding:28px">
    <div style="background:#101827;border-radius:14px;padding:22px 24px;color:#fff">
      <div style="font-size:13px;letter-spacing:.16em;color:#9aabe0">CDLS PROM 2027</div>
      <div style="font-size:22px;font-weight:800;margin-top:8px">${headline}</div>
    </div>
    <div style="background:#fff;border:1px solid #e8ebf1;border-top:0;border-radius:0 0 14px 14px;padding:24px">
      <p style="margin:0 0 14px;font-size:14px;line-height:1.6">${greeting}</p>
      <p style="margin:0 0 14px;font-size:14px;line-height:1.6">${lead.replace(String(email), `<strong>${email}</strong>`)}</p>
      <p style="margin:0 0 18px;font-size:14px;line-height:1.6">This is a committee account, so it sees every student's record rather than one student's own page. The portal is where the committee records payments, reviews payment proofs, manages deposit rounds and keeps the student accounts up to date.</p>
      <p style="margin:0 0 18px"><a href="${link}" style="display:inline-block;background:#315be8;color:#fff;text-decoration:none;font-weight:700;font-size:14px;padding:13px 20px;border-radius:9px">Set your password</a></p>
      <p style="margin:0 0 10px;font-size:12px;color:#5b657a;line-height:1.6">The link works once and expires on its own, so set your password when you get this. After that you sign in at ${portalAddress} with the address above.</p>
      <p style="margin:0 0 10px;font-size:12px;color:#5b657a;line-height:1.6">If you were not expecting this email, you can ignore it. Nothing happens until you set a password. If you think it reached you by mistake, tell the portal administrator.</p>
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
  if (actorError || !actor || !actor.is_active || actor.must_change_password || actor.role !== "super_admin") {
    return json({ error: "Only an active Super Admin can issue an account link" }, 403);
  }

  let body: { user_id?: unknown; send?: unknown; reset?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }
  if (!isUuid(body.user_id)) return json({ error: "A valid user_id is required" }, 400);
  const shouldSend = body.send === true;
  const isReset = body.reset === true;

  const { data: target, error: targetError } = await admin
    .from("profiles")
    .select("id,full_name,email,role,is_active,must_change_password")
    .eq("id", body.user_id)
    .maybeSingle();
  if (targetError) {
    console.error("account link target lookup failed", targetError.message);
    return json({ error: "Could not verify the account" }, 500);
  }
  if (!target || !target.is_active || !target.email) {
    return json({ error: "That account is not active or has no email address" }, 404);
  }
  if (!["student", "committee_member", "super_admin"].includes(target.role)) {
    return json({ error: "That account type cannot be issued a link" }, 400);
  }

  const { data: generated, error: generateError } = await admin.auth.admin.generateLink({
    type: "recovery",
    email: target.email,
  });
  const hashedToken = (generated as any)?.properties?.hashed_token ?? null;
  if (generateError || !hashedToken) {
    console.error("account link generation failed", generateError?.message ?? "no hashed token");
    return json({ error: "Could not create the set-password link" }, 500);
  }

  const { error: flagError } = await admin
    .from("profiles")
    .update({ must_change_password: true })
    .eq("id", target.id);
  if (flagError) {
    console.error("could not mark the account for a password change", flagError.message);
    return json({ error: "Could not prepare the account; no link was issued" }, 500);
  }

  const linkUrl = new URL(PORTAL_ORIGIN);
  linkUrl.hash = "reset-password?" + new URLSearchParams({ token_hash: hashedToken }).toString();
  const resetUrl = linkUrl.toString();

  let emailed = false;
  let emailError: string | null = null;
  let mailCopy: MailCopy | null = null;
  if (shouldSend) {
    const transport = smtpTransport();
    const fromAddress = (Deno.env.get("RESET_FROM_ADDRESS") ?? "").trim();
    const fromName = (Deno.env.get("RESET_FROM_NAME") ?? "CDLS Prom 2027").trim();
    const replyTo = (Deno.env.get("RESET_REPLY_TO") ?? "").trim();
    if (!transport || !fromAddress) {
      emailError = "Mail is not configured on the server";
      console.error("account setup mail is not configured: missing SMTP settings or sender address");
    } else if (target.role === "student") {
      // Students have their own welcome mail; this endpoint is for committee
      // accounts. Refuse rather than send the wrong wording.
      emailError = "Use the student welcome email for student accounts";
    } else {
      const { text, html } = committeeBody(firstName(target.full_name ?? ""), target.email, resetUrl, isReset ? "reset" : "setup");
      try {
        const subject = isReset ? "Reset your CDLS Prom 2027 password" : "Your CDLS Prom 2027 committee account is ready";
        await transport.sendMail({
          from: `"${fromName}" <${fromAddress}>`,
          to: target.email,
          replyTo: replyTo || undefined,
          subject,
          text,
          html,
        });
        emailed = true;
        mailCopy = await sendCommitteeCopy(transport, {
          from: `"${fromName}" <${fromAddress}>`,
          replyTo: replyTo || undefined,
          subject,
          text,
          html,
          originalTo: target.email,
        });
      } catch (error) {
        emailError = String(error).slice(0, 300);
        console.error("committee setup email failed", emailError);
      }
    }
  }

  const { error: auditError } = await admin.from("audit_logs").insert({
    actor_type: "user",
    actor_user_id: actor.id,
    // Only an actual send counts as an invite on the Mail page. Generating a link
    // without emailing it is recorded under its own key so the row stays "Not sent".
    action_key: isReset ? "password_reset_email_sent" : emailed ? "account_setup_link_generated" : "account_setup_link_created",
    entity_type: "profile",
    entity_id: target.id,
    before_data: { must_change_password: target.must_change_password },
    after_data: { must_change_password: true, link_generated: true, emailed },
    metadata: { source: "admin-account-link", role: target.role, email: target.email, kind: isReset ? "reset" : "setup", copy: mailCopy },
  });
  if (auditError) {
    console.error("account link audit insert failed", auditError.message);
    return json({ error: "The link was not issued because its audit event could not be recorded" }, 500);
  }

  if (shouldSend && !emailed) {
    return json({ ok: false, reset_url: resetUrl, emailed: false, error: emailError ?? "The email was not sent", copy: mailCopy }, 502);
  }

  return json({ ok: true, user_id: target.id, email: target.email, role: target.role, reset_url: resetUrl, emailed, copy: mailCopy });
});
