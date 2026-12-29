import { createClient } from "npm:@supabase/supabase-js@2.121.0";

const PORTAL_ORIGIN = "https://cdls-prom-2027-portal-live.vercel.app";
const corsHeaders = {
  "Access-Control-Allow-Origin": PORTAL_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

Deno.serve(async (req: Request) => {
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

  const actorId = authData.user.id;
  const { data: actor, error: actorError } = await admin
    .from("profiles")
    .select("id,role,is_active,must_change_password")
    .eq("id", actorId)
    .maybeSingle();

  if (actorError || !actor || actor.role !== "super_admin" || !actor.is_active || actor.must_change_password) {
    return json({ error: "Only an active Super Admin can generate student password reset links" }, 403);
  }

  let body: { user_id?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const userId = typeof body.user_id === "string" ? body.user_id.trim() : "";
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(userId)) {
    return json({ error: "A valid student user_id is required" }, 400);
  }
  if (userId === actorId) return json({ error: "This action is only available for student accounts" }, 400);

  const { data: target, error: targetError } = await admin
    .from("profiles")
    .select("id,full_name,email,role,is_active,must_change_password")
    .eq("id", userId)
    .maybeSingle();
  if (targetError) {
    console.error("admin-reset-student-password target lookup failed", targetError.message);
    return json({ error: "Could not verify the target account" }, 500);
  }
  if (!target || target.role !== "student" || !target.email) {
    return json({ error: "The selected account is not a student account with an email address" }, 404);
  }

  const { data: student, error: studentError } = await admin
    .from("students")
    .select("id")
    .eq("profile_id", userId)
    .maybeSingle();
  if (studentError) {
    console.error("admin-reset-student-password student lookup failed", studentError.message);
    return json({ error: "Could not verify the student record" }, 500);
  }
  if (!student) return json({ error: "No student record is linked to this account" }, 404);

  // Supabase Auth creates the actual expiring, single-use recovery token.
  // We share its hash in the portal URL fragment and redeem it only after an
  // explicit button press. Link-preview crawlers cannot redeem URL fragments.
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

  // The existing forced-password-change gate keeps the student out of the portal
  // until they choose their own password after redeeming the recovery link.
  const { error: flagError } = await admin
    .from("profiles")
    .update({ must_change_password: true })
    .eq("id", userId);
  if (flagError) {
    console.error("admin-reset-student-password password-change flag update failed", flagError.message);
    return json({ error: "Could not require a new password; no reset link was issued" }, 500);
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
      source: "admin-reset-student-password",
      reset_method: "supabase_admin_recovery_link",
      student_name: target.full_name,
      student_email: target.email,
    },
  });
  if (auditError) {
    const { error: restoreError } = await admin
      .from("profiles")
      .update({ must_change_password: target.must_change_password })
      .eq("id", userId);
    console.error("admin-reset-student-password audit insert failed", {
      message: auditError.message,
      flagRestoreError: restoreError?.message ?? null,
    });
    return json({
      error: "The reset link was not issued because its audit event could not be recorded",
      audit_error: auditError.message,
      rollback_error: restoreError?.message ?? null,
    }, 500);
  }

  // The URL is only a portal wrapper. The bearer credential itself is the
  // Supabase-generated hashed token, which verifyOtp will enforce as expiring
  // and single-use. It is placed in the fragment so previews never redeem it.
  const resetUrl = new URL(PORTAL_ORIGIN);
  resetUrl.hash = "reset-password?" + new URLSearchParams({ token_hash: hashedToken }).toString();

  // Never log or persist the bearer token. It is returned only to the
  // authenticated Super Admin who requested it.
  return json({
    success: true,
    user_id: userId,
    email: target.email,
    reset_url: resetUrl.toString(),
    must_change_password: true,
  });
});
