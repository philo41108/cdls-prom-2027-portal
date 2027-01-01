// Offline checks for the two changes:
//   1. the committee Statement shows only money movement (cash in, cash back
//      out) and reconciles to the cash balance, not to what students owe;
//   2. the students list re-reads its figures when a profile closes and after a
//      money action, so the row, the Settled/Owing chip and the profile agree.
// No network, no database: it reads the source and runs the pure helpers.
import { readFile } from 'node:fs/promises';

const source = await readFile('src/app.js', 'utf8');
const failures = [];
const check = (ok, message) => { if (!ok) failures.push(message); };

// ---------------------------------------------------------------- Statement
check(
  /const MOVEMENT_TYPES=new Set\(\['payment','payment_reversal','payment_refund','refund'\]\)/.test(source),
  'statement: the cash-movement set is missing or holds the wrong types'
);
check(
  /const entries=ledgerResults\.flat\(\)\.filter\(entry=>MOVEMENT_TYPES\.has\(String\(entry\.type\|\|''\)\)\)/.test(source),
  'statement: entries are not filtered to cash movement'
);
check(
  !/Charges and waivers are shown for context/.test(source),
  'statement: the old "charges and waivers shown for context" copy is still there'
);
check(
  /Money received and money sent back, newest first\./.test(source),
  'statement: the subtitle should say the rows are newest first'
);
check(
  /<tbody>\$\{\[\.\.\.rows\]\.reverse\(\)\.map\(entry=>/.test(source),
  'statement: the money movement rows are not rendered newest first'
);
check(
  /<h3>Money movement<\/h3>/.test(source),
  'statement: the panel heading was not updated'
);

// The delta helper decides the sign of every statement row.
const deltaSource = source.match(/function statementCashDelta\(entry\)\{[\s\S]*?\n\}/);
check(Boolean(deltaSource), 'statement: statementCashDelta not found');
if (deltaSource) {
  const statementCashDelta = new Function('return ' + deltaSource[0].replace('function statementCashDelta', 'function'))();
  const cases = [
    [{ type: 'payment', amount_minor: 150000 }, 150000],
    [{ type: 'payment_reversal', amount_minor: 150000 }, -150000],
    [{ type: 'payment_refund', amount_minor: 20000 }, -20000],
    [{ type: 'refund', amount_minor: 20000 }, -20000],
    [{ type: 'obligation', amount_minor: 150000 }, 0],
    [{ type: 'waiver', amount_minor: 27000 }, 0],
    [{ type: 'waiver_reinstatement', amount_minor: 27000 }, 0],
  ];
  for (const [entry, expected] of cases) {
    const got = statementCashDelta(entry);
    check(got === expected, `statement: ${entry.type} should move ${expected}, moved ${got}`);
  }

  // A ledger with charges and waivers in it must produce a statement that
  // reconciles to the cash, using the same filter the page applies.
  const movementTypes = new Set(['payment', 'payment_reversal', 'payment_refund', 'refund']);
  const ledger = [
    { type: 'obligation', amount_minor: 150000, date: '2026-12-31' },
    { type: 'payment', amount_minor: 150000, date: '2026-12-11' },
    { type: 'waiver', amount_minor: 27000, date: '2027-01-01' },
    { type: 'refund', amount_minor: 20000, date: '2027-01-02' },
  ];
  const rows = ledger.filter((entry) => movementTypes.has(entry.type));
  let balance = 0;
  for (const entry of rows) balance += statementCashDelta(entry);
  check(rows.length === 2, `statement: expected 2 money rows, got ${rows.length}`);
  check(balance === 130000, `statement: balance should reconcile to 130000, got ${balance}`);
}

// ------------------------------------------------- Students list freshness
check(/let refreshStudentList=null;/.test(source), 'students list: the refresh handle is not declared');
check(/let students=directory\|\|\[\];/.test(source), 'students list: students is not reassignable');
check(
  /refreshStudentList=async\(\)=>\{[\s\S]*?students=data;[\s\S]*?renderList\(\);/.test(source),
  'students list: the refresh does not re-read the directory and re-render'
);
check(
  /const closeSheet=\(\)=>\{[\s\S]*?refreshStudentList\?\.\(\);/.test(source),
  'students list: closing the profile sheet does not refresh the list'
);
check(
  /if\(error\|\|refundError\)\{[\s\S]*?refreshStudentList\?\.\(\);/.test(source),
  'students list: opening or acting in a profile does not refresh the list'
);
check(
  /const renderList=\(\)=>\{\$\('#student-list'\)\.innerHTML=students\.map\(rowHtml\)\.join\(''\);bindRowClicks\(\);applyFilters\(\);\}/.test(source),
  'students list: the list re-render does not rebind clicks and re-apply filters'
);

// Every money action in a profile ends by re-rendering the profile, which now
// also refreshes the list; make sure none of them bypasses studentDetail.
for (const handler of ['individual-payment-form', 'extra-charge-form']) {
  check(source.includes(handler), `students list: ${handler} handler is missing`);
}

// ------------------------------------ Committee permission changes ask nothing
check(
  !/id="override-reason"/.test(source),
  'permissions: the override form still has a reason field'
);
check(
  !/Reason for this change/.test(source),
  'permissions: the role toggle still asks for a reason'
);
check(
  !/Reason for clearing this override/.test(source),
  'permissions: clearing an override still asks for a reason'
);
check(
  /set_committee_role_permission'\,\{p_permission_key:input\.dataset\.perm,p_enabled:next,p_reason:'Changed from the committee permissions panel'\}/.test(source),
  'permissions: the role toggle no longer sends a fixed logged reason'
);
check(
  /p_reason:'Individual override set from the committee permissions panel'/.test(source),
  'permissions: the override form no longer sends a fixed logged reason'
);
check(
  /p_reason:'Individual override cleared from the committee permissions panel'/.test(source),
  'permissions: clearing an override no longer sends a fixed logged reason'
);

if (failures.length) {
  console.error('FAIL');
  for (const f of failures) console.error('  ' + f);
  process.exit(1);
}
console.log('PASS: statement shows money movement only and reconciles to cash; students list refreshes after a profile closes or acts; permission changes apply without a reason prompt and are still logged.');
