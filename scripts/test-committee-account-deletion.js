import { readFile } from "node:fs/promises";
import assert from "node:assert/strict";

const migration=await readFile("supabase/migrations/20261229180000_committee_account_deletion.sql","utf8");
const edge=await readFile("supabase/functions/admin-delete-committee-account/index.ts","utf8");
const app=await readFile("src/app.js","utf8");
const workflow=await readFile("supabase/functions/_shared/committee-deletion-workflow.js","utf8");

assert.match(migration,/p_user_id\s*=\s*v_actor/,"SQL must reject deleting the signed-in actor");
assert.match(migration,/v_target\.role\s+not in\s*\('committee_member'.*'super_admin'/s,"SQL must reject student and other non-staff accounts");
assert.match(migration,/v_admin_count\s*<=\s*1/,"SQL must protect the last active administrator");
assert.match(migration,/full_name\s+is distinct from trim\(coalesce\(p_confirm_name/,"SQL must enforce exact full-name confirmation");
assert.match(migration,/pg_advisory_xact_lock/,"concurrent deletions must serialize the administrator-count guard");
assert.match(migration,/nullif\(trim\(coalesce\(p_reason/,"SQL must require a reason");
assert.match(migration,/foreign key \(id\) references auth\.users\(id\) on delete cascade/i,"Auth deletion must remove the linked profile");
assert.match(migration,/foreign key \(recorded_by\) references public\.profiles\(id\) on delete set null/i,"payment history must survive staff profile deletion");
assert.match(migration,/foreign key \(actor_user_id\) references public\.profiles\(id\) on delete set null/i,"audit rows must survive profile deletion");
assert.match(edge,/admin_begin_committee_account_deletion/,"Edge Function must call the guarded database RPC");
assert.match(edge,/restoreProfile:\(\)=>admin\.from\("profiles"\)\.update\(\{is_active:true/,"Auth failure path must reactivate the profile");
assert.match(workflow,/if\(!deleted\?\.error\)[\s\S]*?const restored=await restoreProfile\(\)/,"workflow must restore profile after Auth deletion error");
assert.match(app,/confirm_name:v\.confirm_name,reason:v\.reason\.trim\(\)/,"UI must send the typed name and reason");
assert.match(app,/if\(v\.confirm_name!==name\)/,"UI must abort when the exact typed name differs");
assert.match(app,/Type the full name exactly/,"UI must ask for exact full-name confirmation");
assert.match(app,/Reason for deleting this account/,"UI must collect the reason");
assert.match(app,/u\.id===session\.user\.id\?'<span class="tag muted">Current account/,"UI must not offer deletion for the signed-in account");
assert.match(app,/The profile record is removed as well/,"UI must disclose that the profile is removed");
assert.match(app,/data-role=/,"UI must include account type in the deletion preview");
assert.match(app,/actor_name\|\|'Former account \/ system'/,"audit screen must display the stored actor name");
console.log("Committee account deletion static guardrail checks passed.");
