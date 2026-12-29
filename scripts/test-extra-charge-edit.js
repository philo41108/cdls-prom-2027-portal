import { readFile } from 'node:fs/promises';
import assert from 'node:assert/strict';

const app=await readFile('src/app.js','utf8');
const migration=await readFile('supabase/migrations/20261229164951_edit_student_extra_charge_amount_wallet.sql','utf8');

assert.match(migration,/public\.require_super_admin\(\)/,'only Super Admins may edit an extra charge');
assert.match(migration,/v_target\.obligation_type\s*<>\s*'adjustment'/,'only adjustment obligations may be edited');
assert.match(migration,/v_target\.deposit_round_id\s+is\s+not\s+null/,'deposit-round obligations must be excluded');
assert.match(migration,/v_target\.parent_obligation_id\s+is\s+not\s+null/,'dependent child obligations must be excluded');
assert.match(migration,/pg_advisory_xact_lock/,'student wallet changes must serialize');
assert.match(migration,/reverses_allocation_id=a\.id/,'released allocations must retain reversal lineage');
assert.match(migration,/select\s+a\.payment_id,a\.obligation_id,-v_release,a\.id/,'excess allocation must be released through negative allocation rows linked to their originals');
assert.match(migration,/allocate_student_credit_oldest_first_internal\(v_student_id\)/,'released and available credit must be reallocated oldest-first');
assert.match(migration,/paid total then|net_paid_total_before_minor/s,'paid total must be captured');
assert.match(migration,/v_paid_total_after\s+is distinct from v_paid_total_before/,'paid total must be invariant');
assert.match(migration,/v_wallet_total_after\s+is distinct from v_paid_total_after/,'the complete wallet must reconcile as allocated funds plus available credit equals net paid total');
assert.match(migration,/public\.write_audit\(/,'the edit must be audited with its reason');
assert.match(app,/data-edit-extra-charge=/,'the profile UI must expose editing only on an extra charge');
assert.match(app,/o\.obligation_type==='adjustment'/,'the edit control must be restricted to adjustment obligations');
assert.match(app,/admin_update_student_extra_charge_amount/,'the UI must call the new RPC');
assert.match(app,/Reason for amount change/,'the UI must collect an audit reason');
assert.match(app,/Paid total unchanged/,'the UI must explain the paid-total invariant');
assert.doesNotMatch(migration,/late_fee|global_deadline|extension/i,'this migration must not touch late-fee policy or global deadline extensions');

console.log('Extra charge amount edit static guardrails passed.');
