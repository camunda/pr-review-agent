// Tests for scripts/ai-review-build-body.sh — the order and the collapsed
// sections of the review body, built from the part files in the working
// directory.

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { ROOT, tmpdir } = require('./helpers');

const BUILD = path.join(ROOT, 'scripts', 'ai-review-build-body.sh');

/** Writes `files` into a temp dir, runs the script there, returns stdout. */
function build(files, env = {}) {
  const dir = tmpdir('build-body');
  for (const [name, content] of Object.entries(files)) {
    fs.writeFileSync(path.join(dir, name), content);
  }
  return execFileSync('bash', [BUILD], {
    cwd: dir,
    encoding: 'utf8',
    env: { ...process.env, WITH_EXTRAS: 'false', ...env },
  });
}

test('FOLD_INLINE with an inline-fallback.md of only a newline prints no fallback notice', () => {
  const out = build(
    {
      'findings-other.md': '💭 note\n',
      'findings-other-count': '1',
      'inline-fallback.md': '\n',
      'body-details.md': 'D\n',
    },
    { FOLD_INLINE: 'true' },
  );
  assert.ok(out.includes('<summary>💬 1 finding not shown inline</summary>'), out);
  assert.ok(!out.includes('could not be posted'), out);
});

test('FOLD_INLINE with fallback lines prints the notice and the lines', () => {
  const out = build(
    {
      'inline-fallback.md': '- `a.js:3` - x\n',
      'body-details.md': 'D\n',
    },
    { FOLD_INLINE: 'true' },
  );
  assert.ok(out.includes('could not be posted'), out);
  assert.ok(out.includes('- `a.js:3` - x'), out);
  assert.ok(out.includes('<summary>💬 1 finding not shown inline</summary>'), out);
});

test('LOCAL_REVIEW titles the block Findings and prints no fallback notice', () => {
  const out = build(
    {
      'findings-other.md': '💭 note\n',
      'findings-other-count': '1',
      'inline-fallback.md': '- `a.js:3` - x\n',
      'body-details.md': 'D\n',
    },
    { FOLD_INLINE: 'true', LOCAL_REVIEW: 'true' },
  );
  assert.ok(out.includes('<summary>💬 2 findings</summary>'), out);
  assert.ok(!out.includes('not shown inline'), out);
  assert.ok(!out.includes('could not be posted'), out);
  assert.ok(out.includes('- `a.js:3` - x'), out);
});
