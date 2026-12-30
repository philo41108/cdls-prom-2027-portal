import { createClient } from "npm:@supabase/supabase-js@2.121.0";

// The portal's own address. Set the PORTAL_ORIGIN secret to the site's current
// address (a custom domain, for example) and this function follows it without a
// code change; the live Pages host is the fallback.
const PORTAL_ORIGIN =
  (Deno.env.get("PORTAL_ORIGIN") ?? "").trim().replace(/\/$/, "") ||
  "https://cdls-prom-2027-portal.pages.dev";
const ALLOWED_ORIGINS = new Set([
  PORTAL_ORIGIN,
  // A site answers with and without www, and a password reset that fails on one
  // of them is not worth the risk, so the www form of the configured address is
  // allowed too.
  PORTAL_ORIGIN.replace(/^(https:\/\/)(?!www\.)/, "$1www."),
  "https://cdls-prom-2027-portal-live.vercel.app",
]);
// Previews of this portal run on a deployment-specific hostname under the same
// two providers: <hash>.cdls-prom-2027-portal.pages.dev on Cloudflare Pages, and
// cdls-prom-2027-portal-<hash>-<scope>.vercel.app on Vercel. Both patterns are
// anchored to this project's own name, so no other site can match them.
const ALLOWED_ORIGIN_PATTERNS = [
  /^https:\/\/([a-z0-9-]+\.)?cdls-prom-2027-portal\.pages\.dev$/,
  /^https:\/\/cdls-prom-2027-portal(-[a-z0-9-]+)*\.vercel\.app$/,
];
const isAllowedOrigin = (origin: string) =>
  ALLOWED_ORIGINS.has(origin) || ALLOWED_ORIGIN_PATTERNS.some((pattern) => pattern.test(origin));
function corsHeadersFor(req: Request) {
  const origin = req.headers.get("Origin") ?? "";
  return {
    "Access-Control-Allow-Origin": isAllowedOrigin(origin) ? origin : PORTAL_ORIGIN,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    Vary: "Origin",
  };
}
const isUuid = (value: unknown): value is string =>
  typeof value === "string" &&
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);

Deno.serve(async (req: Request) => {
  const corsHeaders = corsHeadersFor(req);
  const json = (data: unknown, status = 200) =>
    new Response(JSON.stringify(data), {
      status,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const authorization = req.headers.get("Authorization") ?? "";
  const token = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
  if (!token) return json({ error: "Authentication required" }, 401);

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) return json({ error: "Server configuration is incomplete" }, 500);

  const admin = createClient(url, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  });

  const { data: authData, error: authError } = await admin.auth.getUser(token);
  if (authError || !authData.user) return json({ error: "Invalid session" }, 401);

  let body: { user_id?: unknown; request_id?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const requestMode = body.request_id !== undefined;
  if (requestMode === (body.user_id !== undefined)) {
    return json({ error: "Provide exactly one of request_id or user_id" }, 400);
  }

  const actorId = authData.user.id;
  const { data: actor, error: actorError } = await admin
    .from("profiles")
    .select("id,role,is_active,must_change_password")
    .eq("id", actorId)
    .maybeSingle();

  if (actorError || !actor || !actor.is_active || actor.must_change_password) {
    return json({ error: "An active committee session is required" }, 403);
  }

  let userId: string;
  let requestId: string | null = null;

  if (requestMode) {
    if (!["super_admin", "committee_member"].includes(actor.role)) {
      return json({ error: "Only an active committee member can generate an approved request link" }, 403);
    }
    const userClient = createClient(url, serviceKey, {
      global: { headers: { Authorization: `Bearer ${token}` } },
      auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
    });
    const { data: canReview, error: permissionError } = await userClient.rpc("has_permission", {
      required_permission: "view_students",
    });
    if (permissionError || canReview !== true) {
      return json({ error: "You do not have permission to review student reset requests" }, 403);
    }

    if (!isUuid(body.request_id) || !["super_admin", "committee_member"].includes(actor.role)) {
      return json({ error: "A valid approved reset request is required" }, 403);
    }
    requestId = body.request_id;

    // The review RPC is the approval gate. Any active committee member with
    // view_students permission may finish link generation, but only once.
    const { data: resetRequest, error: requestError } = await admin
      .from("student_password_reset_requests")
      .select("id,status,reviewed_by,resolved_student_id,reset_link_generated_at")
      .eq("id", requestId)
      .maybeSingle();

    if (requestError) {
      console.error("admin-reset-student-password request lookup failed", requestError.message);
      return json({ error: "Could not verify the approved reset request" }, 500);
    }
    if (!resetRequest || resetRequest.status !== "approved") {
      return json({ error: "This request has not been approved" }, 403);
    }
    if (resetRequest.reset_link_generated_at) {
      return json({ error: "A reset link was already generated for this request. It is shown only once." }, 409);
    }
    if (!resetRequest.resolved_student_id) {
      return json({ error: "The approved request has no linked student record" }, 409);
    }

    const { data: student, error: studentError } = await admin
      .from("students")
      .select("id,profile_id,is_active")
      .eq("id", resetRequest.resolved_student_id)
      .maybeSingle();

    if (studentError || !student || !student.profile_id || !student.is_active) {
      console.error("admin-reset-student-password approved student lookup failed", studentError?.message ?? "Student unavailable");
      return json({ error: "The approved student account is no longer available" }, 404);
    }
    userId = student.profile_id;
  } else {
    if (actor.role !== "super_admin") {
      return json({ error: "Only an active Super Admin can generate an administrator-initiated reset link" }, 403);
    }
    if (!isUuid(body.user_id)) return json({ error: "A valid student user_id is required" }, 400);
    userId = body.user_id;
    if (userId === actorId) return json({ error: "This action is only available for student accounts" }, 400);
  }

  const { data: target, error: targetError } = await admin
    .from("profiles")
    .select("id,full_name,email,role,is_active,must_change_password")
    .eq("id", userId)
    .maybeSingle();
  if (targetError) {
    console.error("admin-reset-student-password target lookup failed", targetError.message);
    return json({ error: "Could not verify the target account" }, 500);
  }
  if (!target || target.role !== "student" || !target.email || (requestId && !target.is_active)) {
    return json({ error: "The selected account is not an active student account with an email address" }, 404);
  }

  const { data: studentLink, error: studentLinkError } = await admin
    .from("students")
    .select("id")
    .eq("profile_id", userId)
    .maybeSingle();
  if (studentLinkError) {
    console.error("admin-reset-student-password student lookup failed", studentLinkError.message);
    return json({ error: "Could not verify the student record" }, 500);
  }
  if (!studentLink) return json({ error: "No student record is linked to this account" }, 404);

  // generateLink creates a recovery token but does not send an email.
  const { data: generated, error: generateError } = await admin.auth.admin.generateLink({
    type: "recovery",
    email: target.email,
  });
  const hashedToken = generated?.properties?.hashed_token;
  if (generateError || !hashedToken) {
    console.error("admin-reset-student-password recovery link generation failed", {
      code: generateError?.code ?? null,
      message: generateError?.message ?? "No hashed recovery token returned",
    });
    return json({ error: "Supabase could not generate a recovery link", detail: generateError?.message ?? "No hashed recovery token returned" }, 502);
  }

  const { error: flagError } = await admin
    .from("profiles")
    .update({ must_change_password: true })
    .eq("id", userId);
  if (flagError) {
    console.error("admin-reset-student-password password-change flag update failed", flagError.message);
    return json({ error: "Could not require a new password; no reset link was issued" }, 500);
  }

  const generatedAt = new Date().toISOString();
  if (requestId) {
    const { data: claimedRequest, error: claimError } = await admin
      .from("student_password_reset_requests")
      .update({ reset_link_generated_at: generatedAt })
      .eq("id", requestId)
      .eq("status", "approved")
      .is("reset_link_generated_at", null)
      .select("id")
      .maybeSingle();

    if (claimError || !claimedRequest) {
      console.error("admin-reset-student-password request claim failed", claimError?.message ?? "Request already claimed");
      return json({ error: "A reset link was already generated or this request is no longer available" }, 409);
    }
  }

  const { error: auditError } = await admin.from("audit_logs").insert({
    actor_type: "user",
    actor_user_id: actorId,
    action_key: "student_password_reset_link_generated",
    entity_type: "profile",
    entity_id: userId,
    before_data: { must_change_password: target.must_change_password },
    after_data: { must_change_password: true, reset_link_generated: true },
    metadata: {
      source: requestId ? "student-password-reset-request" : "admin-reset-student-password",
      reset_method: "supabase_admin_recovery_link",
      request_id: requestId,
      student_name: target.full_name,
      student_email: target.email,
    },
  });
  if (auditError) {
    const [restoreProfile, restoreRequest] = await Promise.all([
      admin.from("profiles").update({ must_change_password: target.must_change_password }).eq("id", userId),
      requestId
        ? admin.from("student_password_reset_requests").update({ reset_link_generated_at: null }).eq("id", requestId).eq("reset_link_generated_at", generatedAt)
        : Promise.resolve({ error: null }),
    ]);
    console.error("admin-reset-student-password audit insert failed", {
      message: auditError.message,
      profileRestoreError: restoreProfile.error?.message ?? null,
      requestRestoreError: restoreRequest.error?.message ?? null,
    });
    return json({
      error: "The reset link was not issued because its audit event could not be recorded",
      audit_error: auditError.message,
      rollback_error: restoreProfile.error?.message ?? restoreRequest.error?.message ?? null,
    }, 500);
  }

  const resetUrl = new URL(PORTAL_ORIGIN);
  resetUrl.hash = "reset-password?" + new URLSearchParams({ token_hash: hashedToken }).toString();

  // Never log or persist the bearer token. It is returned only to the
  // authenticated administrator or approving committee member, once.
  return json({
    success: true,
    user_id: userId,
    email: target.email,
    reset_url: resetUrl.toString(),
    must_change_password: true,
  });
});
