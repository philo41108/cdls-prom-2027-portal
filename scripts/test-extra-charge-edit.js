import { readFile } from 'node:fs/promises';
import assert from 'node:assert/strict';

const app=await readFile('src/app.js','utf8');
const migration=await readFile('supabase/migrations/20261229173000_edit_extra_charge_allocation_in_place.sql','utf8');
const handler=app.slice(app.indexOf("detail.querySelectorAll('[data-edit-extra-charge]'"),app.indexOf("detail.querySelectorAll('[data-remove-obligation]'"));

assert.match(migration,/public\\.require_super_admin\\(\\)/,'only Super Admins may edit an extra charge');
assert.match(migration,/v_target\\.obligation_type\\s*<>\\s*'adjustment'/,'only individual adjustment obligations may be edited');
assert.match(migration,/v_target\\.deposit_round_id\\s+is\\s+not\\s+null/,'deposit-round obligations must be excluded');
assert.match(migration,/v_target\\.parent_obligation_id\\s+is\\s+not\\s+null/,'dependent child obligations must be excluded');
assert.match(migration,/pg_advisory_xact_lock/,'student wallet changes must serialize');
assert.match(migration,/e\\.payment_id=a\\.payment_id/,'legacy edit-only negative rows must be folded into their source allocation');
assert.match(migration,/update public\\.payment_allocations\\s+set amount_minor=amount_minor-v_release/,'a decrease must update current allocations in place');
assert.match(migration,/delete from public\\.payment_allocations where id=v_base\\.id/,'a fully released allocation must be removed instead of writing a zero row');
assert.doesNotMatch(migration,/insert into public\\.payment_allocations\\s*\\(/,'an amount edit must not create reversal or adjustment allocation rows');
assert.doesNotMatch(migration,/drop index[^;]*one_reversal_per_allocation/i,'the one-reversal-per-allocation invariant must remain intact');
assert.match(migration,/allocate_student_credit_oldest_first_internal\\(v_student_id\\)/,'released and available credit must be reallocated oldest-first');
assert.match(migration,/v_paid_total_after\\s+is distinct from v_paid_total_before/,'paid total must be invariant');
assert.match(migration,/v_wallet_total_after\\s+is distinct from v_paid_total_after/,'the complete wallet must reconcile');
assert.match(migration,/public\\.write_audit\\(/,'the edit must be audited with before/after snapshots and reason');
assert.match(handler,/admin_update_student_extra_charge_amount/,'the dossier UI must call the edit RPC');
assert.match(handler,/Reason for amount change/,'the UI must collect an audit reason');
assert.match(handler,/catch\\{/,'the UI must handle rejected RPC requests');
assert.match(handler,/finally\\{/,'the UI must always restore the save button');
assert.doesNotMatch(handler,/toast\\(error\\.message/,'raw database errors must never be shown');
assert.match(handler,/We could not save this amount change/,'database failures must be translated to actionable prose');
assert.match(app,/data-edit-extra-charge=/,'the profile UI must expose editing on an extra charge');
assert.doesNotMatch(migration,/late_fee|global_deadline|extension/i,'this migration must not touch late-fee policy or global deadline extensions');

console.log('Repeatable extra-charge edit guardrails passed.');
