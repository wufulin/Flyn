// Verify all local relative Markdown links across root docs and docs/**.
const fs = require('node:fs');
const path = require('node:path');

const IGNORED_DIRS = new Set(['.git', 'node_modules', '.build', 'DerivedData', '.worktrees']);

function collectMarkdownInDir(root, relDir) {
  const full = path.join(root, relDir);
  if (!fs.existsSync(full)) return [];
  const results = [];
  for (const entry of fs.readdirSync(full, { withFileTypes: true })) {
    if (IGNORED_DIRS.has(entry.name)) continue;
    const rel = relDir ? path.join(relDir, entry.name) : entry.name;
    if (entry.isDirectory()) {
      results.push(...collectMarkdownInDir(root, rel));
    } else if (entry.isFile() && entry.name.endsWith('.md')) {
      results.push(rel);
    }
  }
  return results;
}

function collectDocFiles(root) {
  const rootMarkdown = fs
    .readdirSync(root, { withFileTypes: true })
    .filter(entry => entry.isFile() && entry.name.endsWith('.md'))
    .map(entry => entry.name);
  const docsMarkdown = collectMarkdownInDir(root, 'docs');
  return [...new Set([...rootMarkdown, ...docsMarkdown])].sort();
}

function stripCode(markdown) {
  return markdown
    .replace(/^```[\s\S]*?^```[ \t]*$/gm, '')
    .replace(/^~~~[\s\S]*?^~~~[ \t]*$/gm, '')
    .replace(/`[^`\n]+`/g, '');
}

function parseLinkTarget(rawTarget) {
  const trimmed = rawTarget.trim();
  if (!trimmed) return '';
  if (trimmed.startsWith('<')) {
    const close = trimmed.indexOf('>');
    if (close !== -1) return trimmed.slice(1, close).trim();
  }
  const spaceIndex = trimmed.search(/\s/);
  return spaceIndex === -1 ? trimmed : trimmed.slice(0, spaceIndex);
}

function checkDocs(root = path.resolve(__dirname, '..')) {
  const files = collectDocFiles(root);
  const resolvedRoot = path.resolve(root);
  const failures = [];
  let checkedLinks = 0;

  for (const file of files) {
    const doc = path.join(resolvedRoot, file);
    const content = stripCode(fs.readFileSync(doc, 'utf8'));
    for (const [, rawTarget] of content.matchAll(/\]\(([^)]+)\)/g)) {
      const href = parseLinkTarget(rawTarget);
      if (!href || /^(https?:|mailto:|tel:|data:|#)/i.test(href)) continue;

      const pathPart = href.split('#')[0].split('?')[0];
      if (!pathPart) continue;

      checkedLinks += 1;
      let decoded;
      try {
        decoded = decodeURIComponent(pathPart);
      } catch {
        failures.push(`${file} invalid URI encoding in link target: ${href}`);
        continue;
      }

      const target = path.resolve(path.dirname(doc), decoded);
      const withinRepo = target === resolvedRoot || target.startsWith(resolvedRoot + path.sep);
      if (!withinRepo) {
        failures.push(`${file} link escapes repository root: ${href}`);
        continue;
      }
      if (!fs.existsSync(target)) {
        failures.push(`${file} missing link target: ${href}`);
      }
    }
  }

  if (failures.length > 0) {
    const err = new Error(`Broken local document links (${failures.length}):\n- ${failures.join('\n- ')}`);
    err.failures = failures;
    throw err;
  }

  return { fileCount: files.length, linkCount: checkedLinks };
}

if (require.main === module) {
  try {
    const { fileCount, linkCount } = checkDocs();
    console.log(`Local document links passed (${fileCount} files, ${linkCount} links).`);
  } catch (err) {
    console.error(err.message);
    process.exit(1);
  }
}

module.exports = { checkDocs, collectDocFiles };
