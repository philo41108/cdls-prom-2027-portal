import { readFile } from 'node:fs/promises';
import assert from 'node:assert/strict';

const app=await readFile('src/app.js','utf8');
const handler=app.slice(app.indexOf("$('#create-account-form').onsubmit"),app.indexOf('async function financePage'));
assert.match(handler,/Promise\.race/,'account creation must have a bounded response wait');
assert.match(handler,/setTimeout\(\(\)=>reject/,'a stalled request must release the form');
assert.match(handler,/catch\(error\)/,'network and runtime failures must be handled');
assert.match(handler,/finally\s*\{/,'the submit button must always be restored');
assert.match(handler,/await accountsPage\(\)/,'uncertain outcomes must refresh the account list');
assert.match(handler,/Do not retry until you confirm whether the account was created/,'uncertain outcomes must warn against duplicate submissions');
assert.match(handler,/temporary_password/,'credentials must still be shown on a confirmed success');


assert.match(handler,/const backdrop=modal\\.querySelector\\('\.modal-backdrop'\\)/,'credential teardown must locate its overlay');
assert.match(handler,/backdrop\\.style\\.pointerEvents='none'/,'the overlay must stop receiving pointer events before removal');
assert.match(handler,/backdrop\\.remove\\(\\)/,'the overlay must be removed from the DOM');
assert.match(handler,/modal\\.style\\.pointerEvents='none'/,'the credential root must stop receiving pointer events');
assert.match(handler,/modal\\.remove\\(\\)/,'the credential root and its credential-value descendants must be removed');
assert.doesNotMatch(handler,/modal\\.innerHTML\\s*=\\s*['"]['"]/,'teardown must not leave an empty credential root behind');

console.log('Account creation UI recovery guardrails passed.');
