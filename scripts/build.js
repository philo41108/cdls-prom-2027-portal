import { cp, mkdir, rm, readFile, writeFile, access } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';

const run = (f) => {
  const r = spawnSync(process.execPath, ['--check', f], { encoding: 'utf8' });
  if (r.status !== 0) throw new Error(r.stderr || r.stdout || 'JavaScript parse check failed');
};

// The build stamps itself: the version in the asset query string and the
// portal-build meta tag both come from the commit being built, so a deployed
// page can be compared with the branch tip by reading its own markup.
const buildId = (() => {
  const r = spawnSync('git', ['rev-parse', '--short', 'HEAD'], { encoding: 'utf8' });
  const sha = (r.stdout || '').trim();
  if (r.status === 0 && /^[0-9a-f]{7,40}$/.test(sha)) return sha;
  return String(Date.now());
})();

await rm('dist', { recursive: true, force: true });
await mkdir('dist/src', { recursive: true });
await cp('index.html', 'dist/index.html');
await cp('src', 'dist/src', { recursive: true });
// The site's own icon set: the browser tab, and the home-screen icon on iOS.
await cp('icons', 'dist/icons', { recursive: true });
await cp('icons/favicon.ico', 'dist/favicon.ico');
// The link-preview picture shared by WhatsApp and iMessage.
await cp('images', 'dist/images', { recursive: true });

try {
  await access('node_modules/jszip/dist/jszip.min.js');
  await mkdir('dist/src/vendor', { recursive: true });
  await cp('node_modules/jszip/dist/jszip.min.js', 'dist/src/vendor/jszip.min.js');
} catch {
  // No vendored zip library: the export falls back to the CDN import.
}

const html = await readFile('dist/index.html', 'utf8');
const stamped = html
  .replace(/\?v=[^"']*/g, `?v=${buildId}`)
  .replace('</head>', `<meta name="portal-build" content="${buildId}"></head>`);
await writeFile('dist/index.html', stamped, 'utf8');

if (!stamped.includes('./src/app.js') || !stamped.includes('./src/styles.css')) throw new Error('Generated output is missing app assets');
if (!stamped.includes(`content="${buildId}"`)) throw new Error('Generated output is missing the build stamp');

run('dist/src/app.js');
run('dist/src/config.js');

const smoke = spawnSync(process.execPath, ['scripts/test-dom-smoke.js'], { encoding: 'utf8' });
if (smoke.status !== 0) throw new Error(smoke.stderr || smoke.stdout || 'DOM smoke check failed');
console.log(smoke.stdout.trim());

const test = spawnSync(process.execPath, ['scripts/test-build-guard.js'], { encoding: 'utf8' });
if (test.status !== 0) throw new Error(test.stderr || test.stdout || 'Negative parse-guard test failed');
console.log(test.stdout.trim());

console.log(`Tracked sources copied and stamped as ${buildId}; generated output passed JavaScript parse checks.`);
