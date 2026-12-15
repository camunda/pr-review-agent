// Tests for gate.sh — the deterministic, config-driven escalation gate.

const { test } = require('node:test');
const assert = require('node:assert');
const { runScript, resolveConfig, ghStubDir, MINIMAL_CONFIG } = require('./helpers');

const { file: CONFIG_FILE } = resolveConfig(`${MINIMAL_CONFIG}
policy:
  skills:
    - path: .agents/skills/review/SKILL.md
escalation:
  rules:
    - reason: db migration
      paths: ["restapi/db/*"]
    - reason: security-sensitive
      paths: ["*/auth/*"]
    - reason: repo config
      paths: ["AGENTS.md", "*/AGENTS.md"]
`);

// `files` entries are paths, or [path, previousPath] for a rename.
function gate(files, { ghFails = false, config = CONFIG_FILE } = {}) {
  const lines = files.map((f) => (Array.isArray(f) ? f : [f, '']).join('\t'));
  const bin = ghStubDir(
    ghFails
      ? 'echo "boom" >&2; exit 1'
      : `[ "$1 $2 $3" = "api --paginate repos/{owner}/{repo}/pulls/7/files" ] || { echo "unexpected: $*" >&2; exit 2; }\nprintf '%b\\n' ${lines.map((l) => `'${l}'`).join(' ')}`,
  );
  const res = runScript('gate.sh', {
    env: { PR: '7', CONFIG_FILE: config, PATH: `${bin}:${process.env.PATH}` },
  });
  assert.strictEqual(res.status, 0, res.stderr);
  return res.outputs;
}

test('no matching path -> no escalation', () => {
  assert.deepStrictEqual(gate(['src/app.js', 'README.md']), { escalate: 'false', reason: '', match: '', matches: '[]' });
});

test('`*` matches across directories', () => {
  const out = gate(['restapi/db/src/main/resources/V1__init.sql']);
  assert.strictEqual(out.escalate, 'true');
  assert.strictEqual(out.reason, 'db migration');
});

test('a leading `*/` pattern matches at any depth', () => {
  assert.strictEqual(gate(['restapi/modeler/auth/Login.java']).reason, 'security-sensitive');
  assert.strictEqual(gate(['frontend/AGENTS.md']).reason, 'repo config');
  assert.strictEqual(gate(['AGENTS.md']).reason, 'repo config');
});

test('the built-in reviewer-workflow rule applies to every team', () => {
  const out = gate(['src/a.js', '.github/workflows/ai-pr-review.yml']);
  assert.strictEqual(out.reason, 'reviewer workflow');
  assert.strictEqual(out.match, '.github/workflows/ai-pr-review.yml');
});

test('editing a repo-sourced review skill escalates', () => {
  assert.strictEqual(gate(['.agents/skills/review/SKILL.md']).reason, 'review policy change');
});

test('renaming a file out of a protected path escalates on its old path', () => {
  const out = gate([['archive/SKILL.md', '.agents/skills/review/SKILL.md']]);
  assert.strictEqual(out.reason, 'review policy change');
  assert.strictEqual(out.match, '.agents/skills/review/SKILL.md');
  assert.strictEqual(gate([['old-ci/x.yml', '.github/workflows/ai-pr-review.yml']]).reason, 'reviewer workflow');
});

test('a PR at the 3000-file API cap fails closed (escalates)', () => {
  const out = gate(Array.from({ length: 3000 }, (_, i) => `src/f${i}.js`));
  assert.strictEqual(out.escalate, 'true');
  assert.strictEqual(out.reason, 'gate error');
});

test('a glob-like filename is treated as data, not a pattern', () => {
  assert.strictEqual(gate(['*']).escalate, 'false');
});

test('an unreadable diff fails closed (escalates)', () => {
  const out = gate([], { ghFails: true });
  assert.strictEqual(out.escalate, 'true');
  assert.strictEqual(out.reason, 'gate error');
});

test('an unreadable config fails closed (escalates)', () => {
  const out = gate(['src/a.js'], { config: '/nonexistent.json' });
  assert.strictEqual(out.escalate, 'true');
});

test('every matched rule is listed, in config order, with its files', () => {
  const out = gate([
    'src/a.js',
    'restapi/modeler/auth/Login.java',
    'restapi/db/V1__init.sql',
    'restapi/db/V2__more.sql',
    'AGENTS.md',
  ]);
  // escalate/reason/match keep naming the first match only.
  assert.strictEqual(out.escalate, 'true');
  assert.strictEqual(out.reason, 'security-sensitive');
  assert.strictEqual(out.match, 'restapi/modeler/auth/Login.java');
  assert.deepStrictEqual(JSON.parse(out.matches), [
    { reason: 'db migration', files: ['restapi/db/V1__init.sql', 'restapi/db/V2__more.sql'], more: 0 },
    { reason: 'security-sensitive', files: ['restapi/modeler/auth/Login.java'], more: 0 },
    { reason: 'repo config', files: ['AGENTS.md'], more: 0 },
  ]);
});

test('each rule lists at most 5 files and counts the rest', () => {
  const files = Array.from({ length: 8 }, (_, i) => `restapi/db/V${i}.sql`);
  const [m] = JSON.parse(gate(files).matches);
  assert.strictEqual(m.reason, 'db migration');
  assert.deepStrictEqual(m.files, files.slice(0, 5));
  assert.strictEqual(m.more, 3);
});

test('a renamed file is listed once per rule, under its old path', () => {
  const out = gate([['archive/SKILL.md', '.agents/skills/review/SKILL.md']]);
  assert.deepStrictEqual(JSON.parse(out.matches), [
    { reason: 'review policy change', files: ['.agents/skills/review/SKILL.md'], more: 0 },
  ]);
});

test('matches stays one line when a filename is hostile', () => {
  const out = gate(['restapi/db/a"b\\\\c.sql']);
  const [m] = JSON.parse(out.matches);
  assert.strictEqual(m.files.length, 1);
  assert.ok(m.files[0].startsWith('restapi/db/a"b'));
});

test('a gate error lists itself as the only rule', () => {
  assert.deepStrictEqual(JSON.parse(gate([], { ghFails: true }).matches), [
    { reason: 'gate error', files: [], more: 0 },
  ]);
});

// --- CHANGED_FILES_FILE (local review: the file list comes from git, not the API)

const fs = require('node:fs');
const path = require('node:path');
const { tmpdir } = require('./helpers');

function gateFromFile(files, { file } = {}) {
  const dir = tmpdir('gatefile');
  const list = file || path.join(dir, 'changed-files.txt');
  if (!file) {
    fs.writeFileSync(list, files.map((f) => (Array.isArray(f) ? f : [f, '']).join('\t')).join('\n') + '\n');
  }
  const bin = ghStubDir('echo "gh must not be called: $*" >&2; exit 2');
  const res = runScript('gate.sh', {
    env: { PR: '', CONFIG_FILE, CHANGED_FILES_FILE: list, PATH: `${bin}:${process.env.PATH}` },
  });
  assert.strictEqual(res.status, 0, res.stderr);
  return res.outputs;
}

test('CHANGED_FILES_FILE gives the same outputs as the API for the same files', () => {
  const files = ['restapi/db/V1.sql', ['src/x.js', '.agents/skills/review/SKILL.md'], 'my dir/a b.txt', 'a/auth/b.js'];
  assert.deepStrictEqual(gateFromFile(files), gate(files));
});

test('CHANGED_FILES_FILE with no matching file does not escalate', () => {
  assert.deepStrictEqual(gateFromFile(['src/app.js']), { escalate: 'false', reason: '', match: '', matches: '[]' });
});

test('an unreadable CHANGED_FILES_FILE fails closed', () => {
  const out = gateFromFile([], { file: '/nonexistent/changed-files.txt' });
  assert.strictEqual(out.escalate, 'true');
  assert.strictEqual(out.reason, 'gate error');
});
