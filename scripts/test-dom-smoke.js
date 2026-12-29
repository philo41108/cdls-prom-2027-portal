import { readFile } from 'node:fs/promises';

const source = await readFile('src/app.js', 'utf8');
const obligationRemovalMigration = await readFile('supabase/migrations/20261229233000_unified_student_obligation_removal.sql', 'utf8');
const roundAudienceMigration = await readFile('supabase/migrations/20261229234000_round_audience_management.sql', 'utf8');
const passwordResetFunction = await readFile('supabase/functions/admin-reset-student-password/index.ts', 'utf8');
const failures = [];

// The $ helper returns one Element. Any direct method call on its result must
// be a real Element/Node method; this catches accidental calls such as
// $('.content').bindPaymentProofButtons().
const elementMethods = new Set([
  'addEventListener','append','appendChild','blur','click','closest','focus',
  'getAttribute','getBoundingClientRect','hasAttribute','insertAdjacentHTML',
  'matches','querySelector','querySelectorAll','remove','removeAttribute',
  'replaceChildren','scrollIntoView','setAttribute','toggleAttribute'
]);
const directDollarCall = /\$\(\s*(['"`])([^'"`]+)\1\s*\)\s*\.\s*([A-Za-z_$][\w$]*)\s*\(/g;
for (const match of source.matchAll(directDollarCall)) {
  const method = match[3];
  const line = source.slice(0, match.index).split('\n').length;
  if (!elementMethods.has(method)) failures.push(`src/app.js:${line}: $('${match[2]}').${method}() is not an allowed DOM method`);
}

// Ensure every routed workspace entry point exists before runtime navigation.
const requiredScreens = [
  'adminOverview','studentsPage','proofsPage','financePage',
  'accountsPage','settingsPage','auditPage','studentOverview'
];
for (const screen of requiredScreens) {
  if (!new RegExp(`function\\s+${screen}\\s*\\(`).test(source)) {
    failures.push(`Missing routed screen function: ${screen}`);
  }
}


// Paid late fees must remain actionable in both student-profile and finance views.
const countText = (text, fragment) => text.split(fragment).length - 1;
const waiverChecks = [
  ['shared late-fee waiver balance helper', source.includes('function waivableLateFeeAmount(')],
  ['profile waiver visibility uses waivable balance', source.includes('waivable>0?') && source.includes('data-waive-student')],
  ['finance waiver queue includes fully paid fees', source.includes('rows.filter(o=>o.waivable>0)')],
  ['paid-fee dialog explains credit release', source.includes('This late fee is fully paid. Waiving it releases the allocated amount back to the student’s available credit.')],
  ['both waiver dialogs cap amount to remaining waivable fee', countText(source, 'max:(Number(b.dataset.waivable||0)/100).toFixed(2)') === 2],
  ['both waiver handlers validate amount', countText(source, 'amount>waivable') === 2],
  ['finance queue no longer filters by outstanding amount', !source.includes('rows.filter(o=>o.remaining>0)')]
];
for (const [label, passed] of waiverChecks) {
  if (!passed) failures.push(`Waiver visibility regression: ${label}`);
}


const obligationRemovalChecks = [
  ['one profile removal control is rendered for every super-admin obligation row', source.includes('data-remove-obligation="${o.id}"') && source.includes("profile?.role==='super_admin'?")],
  ['profile removal control has one delegated handler', countText(source, "querySelectorAll('[data-remove-obligation]')") === 1],
  ['one generic removal RPC handles all obligation types', source.includes("admin_remove_student_obligation") && !source.includes("admin_remove_late_fee")],
  ['removal dialog requires an audit reason', source.includes("label:'Reason for removal',required:true")],
  ['dependent obligations are counted for the dialog', source.includes('dossierDescendantIds(obligations,o.id)')],
  ['fully paid case preserves the confirmed payment', source.includes('the confirmed payment itself will remain untouched.')],
  ['released credit is described as oldest-first reallocated', source.includes('reallocated oldest-first to other outstanding obligations')],
  ['database removal RPC is super-admin guarded', obligationRemovalMigration.includes('public.require_super_admin()')],
  ['allocation mappings are removed without deleting payments', obligationRemovalMigration.includes('delete from public.payment_allocations a') && !obligationRemovalMigration.includes('delete from public.payments')],
  ['released wallet credit is reallocated', obligationRemovalMigration.includes('public.allocate_student_credit_oldest_first_internal(v_student_id)')],
  ['paid total is explicitly verified unchanged', obligationRemovalMigration.includes('v_paid_total_after is distinct from v_paid_total_before')],
  ['late-fee removal is suppressed from automatic recreation', obligationRemovalMigration.includes("al.action_key='obligation_removed'") && obligationRemovalMigration.includes("'removed_late_fee_parent_ids'")]
];
for (const [label, passed] of obligationRemovalChecks) {
  if (!passed) failures.push(`Obligation removal regression: ${label}`);
}


const roundAudienceChecks = [
  ['existing rounds default to everyone', roundAudienceMigration.includes("add column if not exists audience_mode text not null default 'all'")],
  ['selected audience has a persistent round/student membership table', roundAudienceMigration.includes('public.deposit_round_audience_members')],
  ['new round creation uses one audience-aware RPC', source.includes("supabase.rpc('create_deposit_round'") && source.includes('p_audience_mode:mode') && roundAudienceMigration.includes('p_audience_mode text default \'all\'')],
  ['new round audience defaults to everyone in the UI', source.includes('<option value="all" selected>Everyone (default)</option>')],
  ['new round selected audience requires at least one student', source.includes("mode==='selected'&&!studentIds.length")],
  ['new round creation requires an audit reason', source.includes("const reason=$('#round-reason').value.trim()") && roundAudienceMigration.includes("coalesce(trim(p_reason),'')=''")],
  ['round audience can be edited after creation', source.includes("admin_update_deposit_round_audience") && source.includes("data-edit-round-audience")],
  ['round settings show a named student checklist', source.includes('data-round-audience-student') && source.includes('showRoundAudienceDialog')],
  ['round settings always display the current membership list', source.includes('Current audience members') && !source.includes("list.hidden=modeSelect.value!=='selected'")],
  ['all-audience list is read-only until selected mode is chosen', source.includes("input.disabled=modeSelect.value==='all'")],
  ['selected audience reads from its explicit membership table', roundAudienceMigration.includes('from public.deposit_round_audience_members m')],
  ['profile obligation removal synchronizes selected round membership', roundAudienceMigration.includes('sync_round_audience_on_obligation_delete') && roundAudienceMigration.includes('delete from public.deposit_round_audience_members')],
  ['fully paid removals never delete payment records', !roundAudienceMigration.includes('delete from public.payments')],
  ['adding a student creates a same-round instalment', roundAudienceMigration.includes("v_student_id,p_round_id,'instalment'")],
  ['newly added students get oldest-first credit allocation', roundAudienceMigration.includes('allocate_student_credit_oldest_first_internal(v_student_id)')],
  ['removal reuses the unified obligation removal path', roundAudienceMigration.includes('admin_remove_student_obligation(v_obligation_id,p_reason)')],
  ['fully paid removals retain payments and protect paid totals', roundAudienceMigration.includes('admin_remove_student_obligation(v_obligation_id,p_reason)') && roundAudienceMigration.includes('v_paid_after is distinct from v_paid_before')],
  ['audience changes require a reason and are audited', roundAudienceMigration.includes("'deposit_round_audience_updated'") && roundAudienceMigration.includes("trim(p_reason)")],
  ['old rounds are not rewritten into a selected audience', roundAudienceMigration.includes("default 'all'") && !roundAudienceMigration.includes('update public.deposit_rounds set audience_mode')]
];
for (const [label, passed] of roundAudienceChecks) {
  if (!passed) failures.push(`Round audience regression: ${label}`);
}


const routingChecks = [
  ['workspace routes are encoded in the URL hash', source.includes("function routeHash(") && source.includes("window.location.hash")],
  ['hash changes restore the route for back and forward navigation', source.includes("addEventListener('hashchange'") && source.includes('restoreRoute();loadTab();')],
  ['navigation writes browser history without a router dependency', source.includes('function navigateRoute(') && source.includes("window.location.hash=hash") && !source.includes('react-router')],
  ['shared links restore the requested tab after authentication', source.includes('await refreshPermissions();restoreRoute();shell(\'\');await loadTab();')],
  ['student directory search survives reload', source.includes("search.value=routeParams.get('search')||''") && source.includes("setRouteParam('search',e.target.value)")],
  ['student profile selection is shareable and restored', source.includes("navigateRoute('students',{student:b.dataset.detail})") && source.includes("const selectedId=routeParams.get('student')") && source.includes('await studentDetail(selectedId,students)')],
  ['closing a student profile clears its URL selection', source.includes("setRouteParam('student',null)")],
  ['proof status filter survives reload and participates in browser history', source.includes("routeParams.get('status')") && source.includes("setRouteParam('status',e.target.value==='all'?null:e.target.value,{replace:false})")],
  ['selected payment obligation survives reload', source.includes("routeParams.get('obligation')") && source.includes("navigateRoute('payments',{obligation:b.dataset.payObligation})")],
  ['hash route access is checked against the current role and permissions', source.includes('function canAccessTab(') && source.includes('if(!canAccessTab(activeTab))')]
];
for (const [label, passed] of routingChecks) {
  if (!passed) failures.push(`Routing regression: ${label}`);
}


const auditInsertStart = passwordResetFunction.indexOf('from("audit_logs").insert({');
const auditInsertEnd = passwordResetFunction.indexOf('});', auditInsertStart);
const auditInsert = passwordResetFunction.slice(auditInsertStart, auditInsertEnd);
const resetUiStart = source.indexOf("$('#reset-student-password')");
const resetUiEnd = source.indexOf("$('#individual-payment-form').onsubmit", resetUiStart);
const resetUi = source.slice(resetUiStart, resetUiEnd);
const passwordResetChecks = [
  ['server uses Supabase Auth admin recovery-link generation', passwordResetFunction.includes('auth.admin.generateLink') && passwordResetFunction.includes('type: "recovery"')],
  ['server does not set or disclose a generated temporary password', !passwordResetFunction.includes('updateUserById') && !passwordResetFunction.includes('temporaryPassword') && !passwordResetFunction.includes('temporary_password')],
  ['only active super admins can request links', passwordResetFunction.includes('actor.role !== "super_admin"') && passwordResetFunction.includes('!actor.is_active')],
  ['target must be a student with a linked student row', passwordResetFunction.includes('target.role !== "student"') && passwordResetFunction.includes('from("students")')],
  ['student is forced through the existing password-change gate', passwordResetFunction.includes('update({ must_change_password: true })') && source.includes("supabase.rpc('complete_password_change')")],
  ['link generation is recorded with actor and target in the audit log', passwordResetFunction.includes('action_key: "student_password_reset_link_generated"') && passwordResetFunction.includes('actor_user_id: actorId') && passwordResetFunction.includes('entity_id: userId')],
  ['audit data never stores the bearer reset link', !auditInsert.includes('action_link') && !auditInsert.includes('hashed_token')],
  ['recovery link is returned only to the authenticated admin', passwordResetFunction.includes('reset_url: resetUrl.toString()') && passwordResetFunction.includes('SUPABASE_SERVICE_ROLE_KEY')],
  ['WhatsApp previews cannot redeem the token before student confirmation', passwordResetFunction.includes('properties?.hashed_token') && passwordResetFunction.includes('reset-password?') && source.includes("verifyOtp({token_hash:tokenHash,type:'recovery'})") && source.includes("if(recoveryToken){pendingRecoveryTokenHash=recoveryToken;recoveryLinkScreen();return;}")],
  ['only super admins see the profile reset-link action', source.includes("profile?.role==='super_admin'?'<button class=\"small-button\" id=\"reset-student-password\">Generate reset link</button>':''")],
  ['admin profile action copies the generated link rather than a password', resetUi.includes('copyText:data.reset_url') && resetUi.includes('Copy reset link') && !resetUi.includes('data.temporary_password')]
];
for (const [label, passed] of passwordResetChecks) {
  if (!passed) failures.push(`Password reset regression: ${label}`);
}


if (failures.length) {
  console.error(failures.join('\n'));
  process.exit(1);
}
console.log(`Dollar-helper DOM smoke check passed; ${requiredScreens.length} routed screen entry points found.`);
