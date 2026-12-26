// Tests for wait-required-checks.sh: the approve step's wait for REQUIRED checks.
//
// `gh pr checks` also reads each check's workflow run, which needs `actions: read`.
// The decide job does not have it, so `gh pr checks --required` failed with
// "Resource not accessible by integration" and no PR was ever approved. The script
// reads only fields that `checks: read` and `statuses: read` allow.

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { runScript, tmpdir, ghStubDir } = require('./helpers');

const run = (name, status, conclusion, { required = true, startedAt = '2026-12-17T10:00:00Z' } = {}) =>
  ({ __typename: 'CheckRun', name, status, conclusion, startedAt, isRequired: required });
const ctx = (context, state, { required = true, createdAt = '2026-12-17T10:00:00Z' } = {}) =>
  ({ __typename: 'StatusContext', context, state, createdAt, isRequired: required });
const page = (nodes) => ({
  data: { repository: { pullRequest: { commits: { nodes: [{ commit: { statusCheckRollup: nodes === null ? null : { contexts: { nodes } } } }] } } } },
});

/** @param {Array<object|'error'>} pages successive answers to the GraphQL query; the last one repeats. */
function wait(pages) {
  const dir = tmpdir('checks');
  pages.forEach((p, i) => fs.writeFileSync(path.join(dir, `page${i}`), p === 'error' ? 'error' : JSON.stringify(p)));
  fs.writeFileSync(path.join(dir, 'n'), '0');
  const bin = ghStubDir(`
echo "$*" | tr '\\n' ' ' >> "${dir}/calls"; echo >> "${dir}/calls"
n=$(cat "${dir}/n"); last=${pages.length - 1}
[ "$n" -gt "$last" ] && n=$last
echo $((n + 1)) > "${dir}/n"
if [ "$(cat "${dir}/page$n")" = error ]; then echo "gh: Server Error (HTTP 502)" >&2; exit 1; fi
cat "${dir}/page$n"`);
  const res = runScript('wait-required-checks.sh', {
    cwd: dir,
    env: { PATH: `${bin}:${process.env.PATH}`, PR: '42', GH_REPO: 'acme/widgets', CHECKS_POLL_INTERVAL: '0' },
  });
  res.calls = fs.existsSync(path.join(dir, 'calls')) ? fs.readFileSync(path.join(dir, 'calls'), 'utf8').trim().split('\n') : [];
  return res;
}

test('passes when every required check succeeded', () => {
  const res = wait([page([run('Tests', 'COMPLETED', 'SUCCESS'), ctx('ci/legacy', 'SUCCESS')])]);
  assert.strictEqual(res.status, 0, res.stdout + res.stderr);
});

test('the query does not read workflow runs (needs actions: read)', () => {
  const res = wait([page([run('Tests', 'COMPLETED', 'SUCCESS')])]);
  assert.strictEqual(res.calls.length, 1);
  assert.match(res.calls[0], /^api graphql /);
  assert.match(res.calls[0], /isRequired\(pullRequestNumber/);
  assert.doesNotMatch(res.calls[0], /workflowRun|checkSuite/);
  assert.match(res.calls[0], /owner=acme/);
  assert.match(res.calls[0], /repo=widgets/);
  assert.match(res.calls[0], /pr=42/);
});

test('waits while a required check runs, then passes', () => {
  const res = wait([
    page([run('Tests', 'IN_PROGRESS', null)]),
    page([run('Tests', 'QUEUED', null)]),
    page([run('Tests', 'COMPLETED', 'SUCCESS')]),
  ]);
  assert.strictEqual(res.status, 0, res.stdout + res.stderr);
  assert.strictEqual(res.calls.length, 3);
});

test('fails as soon as a required check failed, even if another still runs', () => {
  const res = wait([page([run('Tests', 'COMPLETED', 'FAILURE'), run('Lint', 'IN_PROGRESS', null)])]);
  assert.strictEqual(res.status, 1);
  assert.strictEqual(res.calls.length, 1);
  assert.match(res.stdout + res.stderr, /Tests/);
});

test('neutral and skipped required checks pass; cancelled and timed-out fail', () => {
  assert.strictEqual(wait([page([run('a', 'COMPLETED', 'NEUTRAL'), run('b', 'COMPLETED', 'SKIPPED')])]).status, 0);
  for (const c of ['CANCELLED', 'TIMED_OUT', 'ACTION_REQUIRED', 'STARTUP_FAILURE', 'STALE']) {
    assert.strictEqual(wait([page([run('Tests', 'COMPLETED', c)])]).status, 1, c);
  }
});

test('a required commit status waits while pending and fails on error', () => {
  assert.strictEqual(wait([page([ctx('ci/legacy', 'PENDING')]), page([ctx('ci/legacy', 'SUCCESS')])]).status, 0);
  assert.strictEqual(wait([page([ctx('ci/legacy', 'ERROR')])]).status, 1);
  assert.strictEqual(wait([page([ctx('ci/legacy', 'FAILURE')])]).status, 1);
});

test('checks that are not required are ignored', () => {
  const res = wait([page([run('Tests', 'COMPLETED', 'SUCCESS'), run('ai-pr-review', 'IN_PROGRESS', null, { required: false }), run('flaky', 'COMPLETED', 'FAILURE', { required: false })])]);
  assert.strictEqual(res.status, 0, res.stdout + res.stderr);
  assert.strictEqual(res.calls.length, 1);
});

test('the latest run of a check counts (a re-run that passed)', () => {
  const res = wait([page([
    run('Tests', 'COMPLETED', 'FAILURE', { startedAt: '2026-12-17T10:00:00Z' }),
    run('Tests', 'COMPLETED', 'SUCCESS', { startedAt: '2026-12-17T10:05:00Z' }),
  ])]);
  assert.strictEqual(res.status, 0, res.stdout + res.stderr);
});

test('fails when no required check is reported (as gh pr checks --required did)', () => {
  assert.strictEqual(wait([page([run('ai-pr-review', 'COMPLETED', 'SUCCESS', { required: false })])]).status, 1);
  assert.strictEqual(wait([page(null)]).status, 1);
});

test('fails closed when the checks cannot be read', () => {
  const res = wait(['error']);
  assert.strictEqual(res.status, 1);
  assert.match(res.stdout + res.stderr, /HTTP 502/);
});
