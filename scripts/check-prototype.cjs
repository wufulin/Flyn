// Rebuild in isolation so checks never overwrite the checked-in preview or QA evidence.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { execFileSync } = require('node:child_process');
const { checkDocs } = require('./check-docs.cjs');

const args = new Set(process.argv.slice(2));
const prototypeOnly = args.has('--prototype-only');

const root = path.resolve(__dirname, '..');
const prototype = path.join(root, 'docs/prototype');
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'flyn-check-'));
try {
  for (const folder of ['Source', 'QA']) {
    fs.cpSync(path.join(prototype, folder), path.join(temp, folder), { recursive: true });
  }
  const run = (file, ...runArgs) => execFileSync(process.execPath, [file, ...runArgs], {
    cwd: temp, stdio: 'inherit', timeout: 90000
  });
  run('Source/build.cjs');
  const preview = fs.readFileSync(path.join(temp, 'Flyn.html'));
  assert(preview.equals(fs.readFileSync(path.join(prototype, 'Flyn.html'))),
    'Stale Flyn.html. Run node docs/prototype/Source/build.cjs');
  assert.doesNotMatch(preview.toString(), /@(MARK|LAKE)@|\/\*(STYLE|SCRIPTS)\*\/|<script[^>]+src=/i);
  if (prototypeOnly) {
    console.log('Standalone prototype build passed.');
  } else {
    const { fileCount, linkCount } = checkDocs(root);
    console.log(`Standalone build and local document links passed (${fileCount} files, ${linkCount} links).`);
  }
  if (process.env.FLYN_HEADLESS_SHELL) {
    run('QA/verify.cjs', process.env.FLYN_HEADLESS_SHELL, '1440,900', '390,844');
  }
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}
