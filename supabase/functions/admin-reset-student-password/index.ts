import { createClient } from "npm:@supabase/supabase-js@2.121.0";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

function temporaryPassword() {
  const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%";
  const bytes = new Uint8Array(24);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (byte) => alphabet[byte % alphabet.length]).join("");
}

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
    return json({ error: "Only an active Super Admin can reset student passwords" }, 403);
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
  if (userId === actorId) return json({ error: "You cannot use this action to reset your own password" }, 400);

  const { data: target, error: targetError } = await admin
    .from("profiles")
    .select("id,full_name,email,role,is_active,must_change_password")
    .eq("id", userId)
    .maybeSingle();
  if (targetError) {
    console.error("admin-reset-student-password target lookup failed", targetError.message);
    return json({ error: "Could not verify the target account", detail: targetError.message, stage: "target_lookup" }, 500);
  }
  if (!target || target.role !== "student") return json({ error: "The selected account is not a student account" }, 404);

  const { data: student, error: studentError } = await admin
    .from("students")
    .select("id")
    .eq("profile_id", userId)
    .maybeSingle();
  if (studentError) {
    console.error("admin-reset-student-password student lookup failed", studentError.message);
    return json({ error: "Could not verify the student record", detail: studentError.message, stage: "student_lookup" }, 500);
  }
  if (!student) return json({ error: "No student record is linked to this account" }, 404);

  const password = temporaryPassword();
  const { error: flagError } = await admin
    .from("profiles")
    .update({ must_change_password: true })
    .eq("id", userId);
  if (flagError) {
    console.error("admin-reset-student-password flag update failed before password reset", { userId, message: flagError.message });
    return json({ error: "Could not set the required password-change flag", detail: flagError.message, stage: "profile_flag_update" }, 500);
  }

  const { error: passwordError } = await admin.auth.admin.updateUserById(userId, { password });
  if (passwordError) {
    const { error: restoreError } = await admin
      .from("profiles")
      .update({ must_change_password: target.must_change_password })
      .eq("id", userId);
    console.error("admin-reset-student-password Auth update failed", {
      userId,
      message: passwordError.message,
      flagRestoreError: restoreError?.message ?? null,
    });
    return json({
      error: "Could not reset the student's password",
      detail: passwordError.message,
      stage: "auth_password_update",
      flag_restored: !restoreError,
      rollback_error: restoreError?.message,
    }, 500);
  }

  const { error: auditError } = await admin.from("audit_logs").insert({
    actor_type: "user",
    actor_user_id: actorId,
    action_key: "student_password_reset",
    entity_type: "profile",
    entity_id: userId,
    before_data: { must_change_password: target.must_change_password },
    after_data: { must_change_password: true },
    metadata: { source: "admin-reset-student-password", student_name: target.full_name },
  });
  if (auditError) {
    console.error("admin-reset-student-password audit insert failed after password reset", { userId, message: auditError.message });
  }

  return json({
    success: true,
    user_id: userId,
    email: target.email,
    temporary_password: password,
    must_change_password: true,
    audit_warning: auditError ? "Password reset succeeded, but the audit event could not be recorded." : undefined,
  });
});
