import { readFile } from 'node:fs/promises';

const source = await readFile('src/app.js', 'utf8');
const obligationRemovalMigration = await readFile('supabase/migrations/20261229233000_unified_student_obligation_removal.sql', 'utf8');
const roundAudienceMigration = await readFile('supabase/migrations/20261229234000_round_audience_management.sql', 'utf8');
const permissionCapabilityMigration = await readFile('supabase/migrations/20261229235900_permissions_panel_capability_expansion.sql', 'utf8');
const deleteStudentFunction = await readFile('supabase/functions/admin-delete-student/index.ts', 'utf8');
const deleteCommitteeFunction = await readFile('supabase/functions/admin-delete-committee-account/index.ts', 'utf8');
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


const proofViewerChecks = [
  ['every admin proof row has its own View action', source.includes('data-open-proof="${p.id}"')],
  ['every admin proof row has its own Download action', source.includes('data-download-proof="${p.id}"')],
  ['View uses an overlay instead of a new browser tab', source.includes('payment-proof-viewer-root') && !source.includes("window.open('about:blank'")],
  ['overlay closes with a close button and Escape', source.includes('data-proof-viewer-close') && source.includes("e.key==='Escape'")],
  ['overlay preserves the underlying proof list DOM', source.includes("document.body.appendChild(root)") && source.includes("root.remove()")],
  ['preview supports images and PDFs', source.includes('proof-viewer-image') && source.includes('proof-viewer-pdf')],
  ['file load failures are displayed inside the overlay', source.includes('Could not load this proof.') && source.includes('The proof record has not been changed.')],
  ['download fetches the object and uses a contextual filename', source.includes('fetchPaymentProofBlob(proof)') && source.includes('anchor.download=filename')],
  ['filenames include student, context and submitted date', source.includes('proof.student_name') && source.includes('proof.context_label') && source.includes('proof.submitted_at')],
  ['approved proofs can be labelled with their late-fee allocation', source.includes("target?.obligation_type==='late_fee'")],
  ['review modal uses the same preview and download handlers', source.includes('bindPaymentProofButtons(modal)')],
  ['proof rows remain filterable after adding file actions', source.includes("$('#proof-filter').onchange")],
  ['proof storage records and upload paths are not mutated', !source.includes("update({storage_path") && !source.includes("delete().eq('id',p.id)")]
];
for (const [label, passed] of proofViewerChecks) {
  if (!passed) failures.push(`Payment proof viewer regression: ${label}`);
}


const routingChecks = [
  ['workspace routes are encoded in the URL hash', source.includes("function routeHash(") && source.includes("window.location.hash")],
  ['hash changes restore the route for back and forward navigation', source.includes("addEventListener('hashchange'") && source.includes('restoreRoute();loadTab();')],
  ['navigation writes browser history without a router dependency', source.includes('function navigateRoute(') && source.includes("window.location.hash=hash") && !source.includes('react-router')],
  ['shared links restore the requested tab after authentication', source.includes('await refreshPermissions();restoreRoute();shell(\'\');await loadTab();')],
  ['student directory search survives reload', source.includes("search.value=routeParams.get('search')||''") && source.includes("setRouteParam('search',e.target.value)")],
  ['student profile selection is shareable and restored', source.includes("navigateRoute('students',{student:b.dataset.detail})") && source.includes("const selectedId=routeParams.get('student')") && source.includes('await studentDetail(selectedId,students)')],
  ['Open-as-student binding is guarded when its button is absent', source.includes("const openAsStudent=$('#open-as-student'); if(openAsStudent) openAsStudent.onclick=()=>startImpersonation(id);")],
  ['closing a student profile clears its URL selection', source.includes("setRouteParam('student',null)")],
  ['proof status filter survives reload and participates in browser history', source.includes("routeParams.get('status')") && source.includes("setRouteParam('status',e.target.value==='all'?null:e.target.value,{replace:false})")],
  ['selected payment obligation survives reload', source.includes("routeParams.get('obligation')") && source.includes("navigateRoute('payments',{obligation:b.dataset.payObligation})")],
  ['hash route access is checked against the current role and permissions', source.includes('function canAccessTab(') && source.includes('if(!canAccessTab(activeTab))')]
];
for (const [label, passed] of routingChecks) {
  if (!passed) failures.push(`Routing regression: ${label}`);
}


const permissionCapabilityChecks = [
  ['permission panel shows committee defaults and individual overrides side by side', source.includes('Committee default') && source.includes('Individual override') && source.includes('permissionSummaryRow')],
  ['existing override RPC wiring remains intact', source.includes("set_committee_role_permission") && source.includes("set_committee_user_permission") && source.includes("clear_committee_user_permission_override")],
  ['permission cache loads the full capability set', source.includes("'delete_deposit_rounds'") && source.includes("'refund_student_credit'") && source.includes("'edit_extra_charge_amount'") && source.includes("'remove_student_obligations'") && source.includes("'delete_students'") && source.includes("'delete_committee_accounts'") && source.includes("'edit_payment_schedule'")],
  ['new committee capabilities default to denied', ['delete_deposit_rounds','refund_student_credit','edit_extra_charge_amount','remove_student_obligations','delete_students','delete_committee_accounts'].every(k => permissionCapabilityMigration.includes("('committee_member'::public.app_role,'"+k+"',false)") )],
  ['delegated database actions consult has_permission-backed permission keys', permissionCapabilityMigration.includes("public.require_permission('delete_deposit_rounds')") && permissionCapabilityMigration.includes("public.require_permission('edit_extra_charge_amount')") && permissionCapabilityMigration.includes("public.require_permission('remove_student_obligations')") && permissionCapabilityMigration.includes("public.require_permission('delete_students')") && permissionCapabilityMigration.includes("public.require_permission('delete_committee_accounts')")],
  ['student deletion Edge Function checks delete_students through the caller session', deleteStudentFunction.includes('caller.rpc("has_permission",{required_permission:"delete_students"})')],
  ['committee deletion Edge Function checks delete_committee_accounts through the caller session', deleteCommitteeFunction.includes('caller.rpc("has_permission",{required_permission:"delete_committee_accounts"})')],
  ['deposit-round editing reuses the existing edit_payment_schedule permission', permissionCapabilityMigration.includes("where permission_key='edit_payment_schedule'") && source.includes('allowed.edit_payment_schedule')],
  ['credit refund is implemented and permission remains configurable', source.includes("supabase.rpc('record_payment_refund'") && source.includes("refund_student_credit:'Refund an exact amount from available student credit.'")],
];
for (const [label, passed] of permissionCapabilityChecks) {
  if (!passed) failures.push(`Permission capability regression: ${label}`);
}

// Student-facing and dossier credit must share one calculation.
const creditHelper = 'function studentAvailableCreditMinor(paidMinor,allocatedMinor,refundedMinor){return Math.max(0,Number(paidMinor||0)-Number(allocatedMinor||0)-Number(refundedMinor||0));}';
const creditCallCount = source.split('studentAvailableCreditMinor(').length - 1;
const duplicatedCreditExpression = source.includes('Math.max(0,paid-allocated-refunded');
if (!source.includes(creditHelper) || creditCallCount !== 3 || duplicatedCreditExpression.test(source)) {
  failures.push('student and dossier available credit share one calculation');
}

if (failures.length) {
  console.error(failures.join('\n'));
  process.exit(1);
}
console.log(`Dollar-helper DOM smoke check passed; ${requiredScreens.length} routed screen entry points found.`);
