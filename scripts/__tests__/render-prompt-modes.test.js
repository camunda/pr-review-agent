// Tests for render-prompt.sh modes: `pr` (CI, must stay byte-identical) and
// `local` (the developer's local changes, written to PROMPT_FILE).

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { runScript, tmpdir, resolveConfig, git, MINIMAL_CONFIG } = require('./helpers');

const GOLDEN = path.join(__dirname, 'fixtures', 'prompt-pr-golden.md');

// The fixture the golden file was rendered from (same as the placeholder test
// in policy-and-prompt.test.js).
const CONFIG = `${MINIMAL_CONFIG}
policy:
  skills:
    - path: .agents/skills/review/SKILL.md
  instructions: |
    Tests live in \`tests/\` and cost $5 & more \\1.
`;

function policyRepo() {
  const { file, agentDir } = resolveConfig(CONFIG);
  const dir = tmpdir('repo');
  git(dir, 'init', '-q', '-b', 'main');
  git(dir, 'config', 'user.email', 't@e');
  git(dir, 'config', 'user.name', 't');
  fs.mkdirSync(path.join(dir, '.agents/skills/review'), { recursive: true });
  fs.writeFileSync(path.join(dir, '.agents/skills/review/SKILL.md'), 'BASE SKILL\n');
  git(dir, 'add', '.');
  git(dir, 'commit', '-q', '-m', 'b');
  const base = git(dir, 'rev-parse', 'HEAD');
  const res = runScript('load-policy.sh', { cwd: dir, env: { CONFIG_FILE: file, AGENT_DIR: agentDir, BASE_SHA: base } });
  assert.strictEqual(res.status, 0, res.stderr);
  return { dir, file, agentDir };
}

function render(env) {
  const { dir, file, agentDir } = policyRepo();
  return runScript('render-prompt.sh', {
    cwd: dir,
    env: { GITHUB_REPOSITORY: 'acme/widgets', AGENT_DIR: agentDir, CONFIG_FILE: file, ...env },
  });
}

test('pr mode renders byte-identical to the golden prompt', () => {
  const r = render({ PR_NUMBER: '123' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.outputs.text, fs.readFileSync(GOLDEN, 'utf8'));
});

test('explicit REVIEW_MODE=pr renders the same golden prompt', () => {
  const r = render({ PR_NUMBER: '123', REVIEW_MODE: 'pr' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.outputs.text, fs.readFileSync(GOLDEN, 'utf8'));
});

test('local mode writes PROMPT_FILE and leaves GITHUB_OUTPUT empty', () => {
  const promptFile = path.join(tmpdir('prompt'), 'prompt.md');
  const r = render({ PR_NUMBER: 'local', REVIEW_MODE: 'local', PROMPT_FILE: promptFile });
  assert.strictEqual(r.status, 0, r.stderr);
  const text = fs.readFileSync(promptFile, 'utf8');
  assert.ok(text.includes('ai-review/local.diff'));
  assert.ok(text.includes('ai-review/local-pr.json'));
  assert.ok(!text.includes('gh pr view local'));
  assert.ok(!/__[A-Z_]+__/.test(text), 'no placeholder is left behind');
  assert.ok(text.includes('Tests live in `tests/` and cost $5 & more \\1.'));
  assert.deepStrictEqual(r.outputs, {});
});

test('local mode tells the agent to check a draft description in body', () => {
  const promptFile = path.join(tmpdir('prompt'), 'prompt.md');
  const r = render({ PR_NUMBER: 'local', REVIEW_MODE: 'local', PROMPT_FILE: promptFile });
  assert.strictEqual(r.status, 0, r.stderr);
  const text = fs.readFileSync(promptFile, 'utf8');
  assert.ok(text.includes('If `body` is not empty, it is the developer\'s draft PR description'), text);
  assert.ok(text.includes('When `hasPullRequest` is true, `body` is the PR description, also when it is'), text);
  assert.ok(!text.includes('there is no title and no description yet'));
});

test('local mode rejects a numeric PR number', () => {
  const r = render({ PR_NUMBER: '123', REVIEW_MODE: 'local', PROMPT_FILE: path.join(tmpdir('p'), 'p.md') });
  assert.notStrictEqual(r.status, 0);
});

test('pr mode rejects PR_NUMBER=local', () => {
  const r = render({ PR_NUMBER: 'local' });
  assert.notStrictEqual(r.status, 0);
});

test('unknown REVIEW_MODE fails', () => {
  const r = render({ PR_NUMBER: '123', REVIEW_MODE: 'foo' });
  assert.notStrictEqual(r.status, 0);
  assert.match(r.stdout + r.stderr, /REVIEW_MODE must be pr or local/);
});
