// Tests for local-context.sh — writes the local review input (diff, PR-like
// metadata, changed-file list) from git, without touching the user's index.

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { runScript, tmpdir, git } = require('./helpers');

function write(dir, rel, content) {
  fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
  fs.writeFileSync(path.join(dir, rel), content);
}

/** base commit on main, one feature commit, then working-tree changes of every kind. */
function repo({ workingChanges = true } = {}) {
  const dir = tmpdir('lctx');
  git(dir, 'init', '-q', '-b', 'main');
  git(dir, 'config', 'user.email', 't@e');
  git(dir, 'config', 'user.name', 'Dev Eloper');
  // runScript drops its $GITHUB_OUTPUT file into the working directory.
  fs.appendFileSync(path.join(dir, '.git', 'info', 'exclude'), 'gh_output_*\n');
  write(dir, 'keep.txt', 'one\n');
  write(dir, 'old name.txt', 'rename me\nline 2\nline 3\n');
  write(dir, 'del.txt', 'delete me\n');
  write(dir, '.gitignore', 'ignored.log\n');
  git(dir, 'add', '.');
  git(dir, 'commit', '-q', '-m', 'base');
  const base = git(dir, 'rev-parse', 'HEAD');
  git(dir, 'checkout', '-q', '-b', 'feature/x');
  write(dir, 'keep.txt', 'one\ntwo\n');
  git(dir, 'mv', 'old name.txt', 'new name.txt');
  git(dir, 'commit', '-q', '-am', 'feat: first change');
  if (workingChanges) {
    write(dir, 'staged.txt', 'staged\n');
    git(dir, 'add', 'staged.txt');
    write(dir, 'keep.txt', 'one\ntwo\nthree\n');
    write(dir, 'untracked.txt', 'untracked\n');
    fs.rmSync(path.join(dir, 'del.txt'));
    write(dir, 'ignored.log', 'noise\n');
    write(dir, '.policy/rubric.md', 'policy\n');
  }
  fs.mkdirSync(path.join(dir, 'ai-review'), { recursive: true });
  write(dir, 'ai-review/stale.txt', 'old output\n');
  return { dir, base };
}

function run(dir, base, env = {}) {
  const res = runScript('local-context.sh', { cwd: dir, env: { DIFF_BASE: base, BASE_SHA: base, ...env } });
  assert.strictEqual(res.status, 0, res.stderr);
  const read = (f) => fs.readFileSync(path.join(dir, 'ai-review', f), 'utf8');
  return { res, diff: read('local.diff'), pr: JSON.parse(read('local-pr.json')), files: read('changed-files.txt') };
}

test('includes committed, staged, unstaged and untracked changes', () => {
  const { dir, base } = repo();
  const { diff } = run(dir, base);
  for (const f of ['keep.txt', 'staged.txt', 'untracked.txt', 'del.txt']) assert.ok(diff.includes(f), f);
  assert.ok(diff.includes('+three'));
});

test('respects .gitignore and never includes ai-review/ or .policy/', () => {
  const { dir, base } = repo();
  const { diff, files } = run(dir, base);
  for (const f of ['ignored.log', 'ai-review/', '.policy/']) {
    assert.ok(!diff.includes(f), `diff has ${f}`);
    assert.ok(!files.includes(f), `file list has ${f}`);
  }
});

test("does not change the user's index", () => {
  const { dir, base } = repo();
  const before = git(dir, 'diff', '--cached', '--name-only');
  const statusBefore = git(dir, 'status', '--porcelain');
  run(dir, base);
  assert.strictEqual(git(dir, 'diff', '--cached', '--name-only'), before);
  assert.strictEqual(git(dir, 'status', '--porcelain'), statusBefore);
});

test('renames carry the old path; names with spaces and deleted files survive', () => {
  const { dir, base } = repo();
  const lines = run(dir, base).files.trimEnd().split('\n');
  assert.ok(lines.includes('new name.txt\told name.txt'), lines.join('|'));
  assert.ok(lines.includes('del.txt\t'), lines.join('|'));
  assert.ok(lines.includes('keep.txt\t'), lines.join('|'));
});

test('local-pr.json without a PR', () => {
  const { dir, base } = repo();
  const { pr, files, res } = run(dir, base);
  assert.strictEqual(pr.hasPullRequest, false);
  assert.strictEqual(pr.title, '');
  assert.strictEqual(pr.body, '');
  assert.strictEqual(pr.branch, 'feature/x');
  assert.deepStrictEqual(pr.commits, ['feat: first change']);
  assert.strictEqual(pr.dirty, true);
  assert.strictEqual(pr.baseRefOid, base);
  assert.strictEqual(pr.headRefOid, git(dir, 'rev-parse', 'HEAD'));
  assert.deepStrictEqual(pr.author, { login: 'Dev Eloper' });
  assert.deepStrictEqual(pr.labels, []);
  assert.strictEqual(pr.changedFiles, files.trimEnd().split('\n').length);
  assert.ok(pr.additions > 0);
  assert.ok(pr.deletions > 0);
  assert.match(res.stdout.trimEnd().split('\n').pop(), new RegExp(`^changed=${pr.changedFiles}$`));
});

test('DESCRIPTION_FILE fills body', () => {
  const { dir, base } = repo();
  const desc = path.join(tmpdir('desc'), 'd.md');
  fs.writeFileSync(desc, 'I tested this manually.\n');
  assert.strictEqual(run(dir, base, { DESCRIPTION_FILE: desc }).pr.body, 'I tested this manually.\n');
});

test('PR_VIEW_JSON fills title, body, author, labels and sets hasPullRequest', () => {
  const { dir, base } = repo();
  const view = path.join(tmpdir('view'), 'v.json');
  fs.writeFileSync(view, JSON.stringify({
    title: 'feat: x', body: 'Tested manually.', author: { login: 'octo' }, labels: [{ name: 'ai-review' }], baseRefName: 'main',
  }));
  const { pr } = run(dir, base, { PR_VIEW_JSON: view });
  assert.strictEqual(pr.hasPullRequest, true);
  assert.strictEqual(pr.title, 'feat: x');
  assert.strictEqual(pr.body, 'Tested manually.');
  assert.deepStrictEqual(pr.author, { login: 'octo' });
  assert.deepStrictEqual(pr.labels, [{ name: 'ai-review' }]);
});

test('a path with a newline or tab stays one escaped record, like the gate API input', () => {
  const { dir, base } = repo({ workingChanges: false });
  write(dir, 'notes\nrestapi/db/V1.sql', 'x\n');
  write(dir, 'a\tb.txt', 'y\n');
  const { files, pr } = run(dir, base);
  const lines = files.replace(/\n$/, '').split('\n');
  assert.ok(lines.includes('notes\\nrestapi/db/V1.sql\t'), lines.join('|'));
  assert.ok(lines.includes('a\\tb.txt\t'), lines.join('|'));
  assert.ok(!lines.includes('restapi/db/V1.sql\t'), 'no record from a split path');
  assert.strictEqual(pr.changedFiles, lines.length);
});

test('prints the number of uncommitted and untracked files', () => {
  const { dir, base } = repo();
  write(dir, 'newdir/one.txt', '1\n');
  write(dir, 'newdir/two.txt', '2\n');
  git(dir, 'config', 'status.showUntrackedFiles', 'no');
  // staged.txt, keep.txt, untracked.txt, del.txt and both files in newdir/;
  // not ignored.log, .policy/ or ai-review/, whatever status.showUntrackedFiles says
  assert.match(run(dir, base).res.stdout, /^uncommitted=6$/m);
  const clean = repo({ workingChanges: false });
  assert.match(run(clean.dir, clean.base).res.stdout, /^uncommitted=0$/m);
});

test('no changes -> changed=0 and a clean tree is not dirty', () => {
  const { dir } = repo({ workingChanges: false });
  const head = git(dir, 'rev-parse', 'HEAD');
  const { res, pr, diff } = run(dir, head);
  assert.match(res.stdout, /changed=0\s*$/);
  assert.strictEqual(pr.dirty, false);
  assert.strictEqual(diff, '');
});

