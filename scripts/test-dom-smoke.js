import { readFile } from 'node:fs/promises';

const source = await readFile('src/app.js', 'utf8');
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
  ['profile waiver visibility uses waivable balance', source.includes('waivable>0?\`<button class="small-button" data-waive-student')],
  ['finance waiver queue includes fully paid fees', source.includes('rows.filter(o=>o.waivable>0)')],
  ['paid-fee dialog explains credit release', source.includes('This late fee is fully paid. Waiving it releases the allocated amount back to the student’s available credit.')],
  ['both waiver dialogs cap amount to remaining waivable fee', countText(source, 'max:(Number(b.dataset.waivable||0)/100).toFixed(2)') === 2],
  ['both waiver handlers validate amount', countText(source, 'amount>waivable') === 2],
  ['finance queue no longer filters by outstanding amount', !source.includes('rows.filter(o=>o.remaining>0)')]
];
for (const [label, passed] of waiverChecks) {
  if (!passed) failures.push(`Waiver visibility regression: ${label}`);
}

if (failures.length) {
  console.error(failures.join('\n'));
  process.exit(1);
}
console.log(`Dollar-helper DOM smoke check passed; ${requiredScreens.length} routed screen entry points found.`);
