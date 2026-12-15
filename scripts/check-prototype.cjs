// Rebuild in isolation so checks never overwrite the checked-in preview or QA evidence.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { execFileSync } = require('node:child_process');

const root = path.resolve(__dirname, '..');
const prototype = path.join(root, 'docs/prototype');
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'flyn-check-'));
try {
  for (const folder of ['Source', 'QA']) {
    fs.cpSync(path.join(prototype, folder), path.join(temp, folder), { recursive: true });
  }
  const run = (file, ...args) => execFileSync(process.execPath, [file, ...args], {
    cwd: temp, stdio: 'inherit', timeout: 90000
  });
  run('Source/build.cjs');
  const preview = fs.readFileSync(path.join(temp, 'Flyn.html'));
  assert(preview.equals(fs.readFileSync(path.join(prototype, 'Flyn.html'))),
    'Stale Flyn.html. Run node docs/prototype/Source/build.cjs');
  assert.doesNotMatch(preview.toString(), /@(MARK|LAKE)@|\/\*(STYLE|SCRIPTS)\*\/|<script[^>]+src=/i);
  const decisions = fs.readdirSync(path.join(root, 'docs/decisions'))
    .filter(name => name.endsWith('.md')).map(name => 'docs/decisions/' + name);
  for (const file of ['README.md', 'AGENTS.md', 'docs/architecture.md', 'docs/glossary.md', 'docs/prototype/使用说明.md', ...decisions]) {
    const doc = path.join(root, file);
    for (const [, href] of fs.readFileSync(doc, 'utf8').matchAll(/\]\(([^)]+)\)/g)) {
      if (/^(https?:|#)/.test(href)) continue;
      const target = path.resolve(path.dirname(doc), decodeURIComponent(href.split('#')[0]));
      assert(fs.existsSync(target), file + ' missing link target: ' + href);
    }
  }
  console.log('Standalone build and local document links passed.');
  if (process.env.FLYN_HEADLESS_SHELL) {
    run('QA/verify.cjs', process.env.FLYN_HEADLESS_SHELL, '1440,900', '390,844');
  }
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}
