import { readFile } from 'node:fs/promises';

const source = await readFile('src/app.js', 'utf8');
const obligationRemovalMigration = await readFile('supabase/migrations/20261229233000_unified_student_obligation_removal.sql', 'utf8');
const roundAudienceMigration = await readFile('supabase/migrations/20261229234000_round_audience_management.sql', 'utf8');
const permissionCapabilityMigration = await readFile('supabase/migrations/20261229235900_permissions_panel_capability_expansion.sql', 'utf8');
const deleteStudentFunction = await readFile('supabase/functions/admin-delete-student/index.ts', 'utf8');
const deleteCommitteeFunction = await readFile('supabase/functions/admin-delete-committee-account/index.ts', 'utf8');
const passwordResetFunction = await readFile('supabase/functions/admin-reset-student-password/index.ts', 'utf8');
const passwordResetRequestMigration = await readFile('supabase/migrations/20261229210357_student_password_reset_requests.sql', 'utf8');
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
  ['paid-fee dialog explains credit release', source.includes('This late fee is already paid. Waiving it turns the money back into credit for the student.')],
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
  ['fully paid case preserves the confirmed payment', source.includes('This charge is already paid in full. Removing it does not touch what the student paid.')],
  ['released credit is described as credit that pays other charges', source.includes('becomes credit and pays any charge they still owe')],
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
  ['student profile selection is shareable and restored', source.includes("setRouteParam('student',r.dataset.detail)") && source.includes("const selectedId=routeParams.get('student')") && source.includes('await openStudent(selectedId)') && source.includes("sheet.hidden=true")],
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
const duplicatedCreditExpression = Boolean(source.includes('Math.max(0,paid-allocated-refunded'));
if (!source.includes(creditHelper) || creditCallCount !== 3 || duplicatedCreditExpression) {
  failures.push('student and dossier available credit share one calculation');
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
  ['administrator-initiated links remain restricted to active super admins', passwordResetFunction.includes('actor.role !== "super_admin"') && passwordResetFunction.includes('!actor.is_active')],
  ['target must be a student with a linked student row', passwordResetFunction.includes('target.role !== "student"') && passwordResetFunction.includes('from("students")')],
  ['student is forced through the existing password-change gate', passwordResetFunction.includes('update({ must_change_password: true })') && source.includes("supabase.rpc('complete_password_change')")],
  ['link generation is recorded with actor and target in the audit log', passwordResetFunction.includes('action_key: "student_password_reset_link_generated"') && passwordResetFunction.includes('actor_user_id: actorId') && passwordResetFunction.includes('entity_id: userId')],
  ['audit data never stores the bearer reset link', !auditInsert.includes('action_link') && !auditInsert.includes('hashed_token')],
  ['recovery link is returned only to the authenticated admin', passwordResetFunction.includes('reset_url: resetUrl.toString()') && passwordResetFunction.includes('SUPABASE_SERVICE_ROLE_KEY')],
  ['WhatsApp previews cannot redeem the token before student confirmation', passwordResetFunction.includes('properties?.hashed_token') && passwordResetFunction.includes('reset-password?') && source.includes("verifyOtp({token_hash:tokenHash,type:'recovery'})") && source.includes("if(recoveryToken){pendingRecoveryTokenHash=recoveryToken;recoveryLinkScreen();return;}")],
  ['only super admins see the profile reset-link and welcome-email actions', source.includes("profile?.role==='super_admin'?'<button class=\"small-button\" id=\"send-welcome-email\">Send welcome email</button><button class=\"small-button\" id=\"reset-student-password\">Generate reset link</button>':''")],
  ['admin profile action copies the generated link rather than a password', resetUi.includes('copyText:data.reset_url') && resetUi.includes('Copy reset link') && !resetUi.includes('data.temporary_password')]
];
for (const [label, passed] of passwordResetChecks) {
  if (!passed) failures.push(`Password reset regression: ${label}`);
}

const resetRequestSubmitStart = passwordResetRequestMigration.indexOf('create or replace function public.submit_student_password_reset_request');
const resetRequestReviewStart = passwordResetRequestMigration.indexOf('create or replace function public.review_student_password_reset_request');
const resetRequestSubmit = passwordResetRequestMigration.slice(resetRequestSubmitStart, resetRequestReviewStart);
const resetRequestReview = passwordResetRequestMigration.slice(resetRequestReviewStart);
const studentResetRequestChecks = [
  ['request table stores the typed number, typed name and pressed timestamp', passwordResetRequestMigration.includes('student_number text not null') && passwordResetRequestMigration.includes('typed_name text not null') && passwordResetRequestMigration.includes('requested_at timestamptz not null')],
  ['one pending request per normalized student number is enforced by a partial unique index', passwordResetRequestMigration.includes('unique index student_password_reset_requests_one_open_per_student_idx') && passwordResetRequestMigration.includes("where status='pending'")],
  ['request table is RLS-protected and committee reads require view_students', passwordResetRequestMigration.includes('enable row level security') && passwordResetRequestMigration.includes("using (public.has_permission('view_students'))")],
  ['public submission stores only the typed number and name with a database-captured timestamp', resetRequestSubmit.includes('p_student_number text') && resetRequestSubmit.includes('p_typed_name text') && resetRequestSubmit.includes('p_pressed_at timestamptz') && resetRequestSubmit.includes('values(p_student_number,p_typed_name,clock_timestamp())') && !resetRequestSubmit.includes('values(p_student_number,p_typed_name,p_pressed_at)') && !resetRequestSubmit.includes('from public.students')],
  ['duplicate open requests return already_pending without inserting another row', resetRequestSubmit.includes('on conflict (lower(btrim(student_number)))') && resetRequestSubmit.includes("'already_pending',true")],
  ['review requires committee student-directory permission', resetRequestReview.includes("public.require_permission('view_students')")],
  ['approval resolves an active student account only after committee action', resetRequestReview.includes("p_decision='reject'") && resetRequestReview.includes("p.role='student'::public.app_role")],
  ['approval and rejection both write distinct audit events', resetRequestReview.includes("'student_password_reset_request_approved'") && resetRequestReview.includes("'student_password_reset_request_rejected'")],
  ['rejection deletes the request after recording its audit event', resetRequestReview.includes("delete from public.student_password_reset_requests") && resetRequestReview.indexOf("'student_password_reset_request_rejected'") < resetRequestReview.indexOf('delete from public.student_password_reset_requests')],
  ['student sign-in asks for a link by registered email only, and never sends its own timestamp', source.includes('open-password-reset-request') && source.includes('studentPasswordResetRequestScreen') && source.includes("functions.invoke('student-password-reset',{body:{email}})") && !source.includes('reset-request-typed-name') && !source.includes('p_pressed_at:new Date().toISOString()')],
  ['committee page is a read-only history with no approve or reject actions', source.includes('Password resets') && !source.includes('data-approve-reset') && !source.includes('data-reject-reset') && source.includes('Password changed') && source.includes('What happened')],
  ['request link generation is available only after approval and requires committee permission', passwordResetFunction.includes('body.request_id') && passwordResetFunction.includes('has_permission') && passwordResetFunction.includes('resetRequest.status !== "approved"')],
  ['the history records what happened to each request, including when a link was sent and used', source.includes('sent_at,redeemed_at,resolved_student_id,source') && source.includes('mark_password_reset_redeemed') && source.includes("'Link used, password changed'")],
  ['student-initiated link generation never invokes an email-sending method', passwordResetFunction.includes('auth.admin.generateLink') && !passwordResetFunction.includes('sendEmail')]
];
for (const [label, passed] of studentResetRequestChecks) {
  if (!passed) failures.push(`Student reset request regression: ${label}`);
}



const workbookChecks = [
  ['finance workbook uses ExcelJS', source.includes("import('https://esm.sh/exceljs@4.4.0')") && !source.includes("import('https://esm.sh/xlsx@0.18.5')")],
  ['workbook sheet order is Summary, Students, Obligations, Payments, Refunds, Proofs', (()=>{const names=['Summary','Students','Obligations','Payments','Refunds','Proofs'];const positions=names.map(name=>source.indexOf(`makeSheet('${name}'`));return positions.every((position,index)=>position>=0&&(index===0||position>positions[index-1]));})()],
  ['Students export retains its eight original columns in order', source.includes("makeSheet('Students',['Student','Student number','Package fee (EGP)','Total obligations (EGP)','Net paid (EGP)','Net collected (EGP)','Outstanding (EGP)','Available credit (EGP)'],studentRows)")],
  ['all sheets freeze the header, filter used range and style alternating rows', source.includes("state:'frozen',ySplit:1") && source.includes('ws.autoFilter=') && source.includes('rowNumber%2===0')],
  ['all sheets use dark white-text headers', source.includes("fgColor:{argb:'FF17365D'}") && source.includes("color:{argb:'FFFFFFFF'}")],
  ['currency and date cells use Excel number formats', source.includes("column.numFmt='dd mmm yyyy'") && source.includes("column.numFmt=currencyFormat") && source.includes("const currencyFormat='#,##0.00'")],
  ['summary includes money in, money out, net, student count and every round', source.includes("Item:'Money in'") && source.includes("Item:'Money out'") && source.includes("Item:'Net'") && source.includes("Item:'Students count'") && source.includes('...rounds.map(round=>')],
  ['CSV and proof archive handlers remain present', source.includes("$('#export-csv')?.addEventListener") && source.includes("$('#export-proofs-zip')?.addEventListener")]
];
for (const [label, passed] of workbookChecks) {
  if (!passed) failures.push(`Finance workbook regression: ${label}`);
}

if (failures.length) {
  console.error(failures.join('\n'));
  process.exit(1);
}
console.log(`Dollar-helper DOM smoke check passed; ${requiredScreens.length} routed screen entry points found.`);
