// Tests for scripts/local-bootstrap.sh — finds the caller workflow and its pin,
// chooses the review logic (local checkout or the pinned commit, downloaded and
// cached) and starts scripts/local-review.sh from it.

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync, execFileSync } = require('node:child_process');
const { ROOT, tmpdir, git, ghStubDir } = require('./helpers');

const BOOTSTRAP = path.join(ROOT, 'scripts', 'local-bootstrap.sh');
const SHA_OK = 'a'.repeat(40);
const SHA_OLD = 'b'.repeat(40);
const SHA_FORK = 'c'.repeat(40);

function write(dir, rel, content) {
  fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
  fs.writeFileSync(path.join(dir, rel), content);
}

function caller(sha, config = 'team', comment = ' # v9.9.9') {
  return `on: pull_request
jobs:
  review:
    uses: camunda/pr-review-agent/.github/workflows/pr-review.yml@${sha}${comment}
    with:
      config: ${config}
  build:
    runs-on: ubuntu-latest
    steps: []
`;
}

/** A tar.gz like GitHub's tarball endpoint: one top-level folder. */
function tarball(root, name, { withScript }) {
  const src = path.join(root, `src-${name}`);
  const top = path.join(src, `camunda-pr-review-agent-${name}`);
  fs.mkdirSync(path.join(top, 'scripts'), { recursive: true });
  if (withScript) {
    fs.writeFileSync(path.join(top, 'scripts', 'local-review.sh'), `echo "API=$LOCAL_REVIEW_API"
echo "CONFIG_NAME=$CONFIG_NAME"
echo "AGENT_REF_LABEL=$AGENT_REF_LABEL"
echo "AGENT_DIR=$AGENT_DIR"
echo "BASE_BRANCH=\${BASE_BRANCH:-}"
echo "DESCRIPTION_FILE=\${DESCRIPTION_FILE:-}"
echo "LOCAL_REVIEW_MODEL=\${LOCAL_REVIEW_MODEL:-}"
echo "LOCAL_REVIEW_FETCHED=\${LOCAL_REVIEW_FETCHED:-}"
echo "PWD=$PWD"
`);
  }
  const out = path.join(root, `${name}.tgz`);
  execFileSync('tar', ['-czf', out, '-C', src, `camunda-pr-review-agent-${name}`]);
  return out;
}

/** opts: { workflows: {file: content} on origin/main, noOrigin } */
function setup(opts = {}) {
  const root = tmpdir('boot');
  fs.mkdirSync(path.join(root, 'acme'));
  const origin = path.join(root, 'acme', 'widgets.git');
  const dir = path.join(root, 'work');
  git(root, 'init', '-q', '--bare', '-b', 'main', origin);
  git(root, 'clone', '-q', origin, dir);
  git(dir, 'config', 'user.email', 't@e');
  git(dir, 'config', 'user.name', 't');
  const workflows = opts.workflows || { 'ai-pr-review.yml': caller(SHA_OK) };
  write(dir, 'src/a.js', 'x\n');
  for (const [f, c] of Object.entries(workflows)) write(dir, `.github/workflows/${f}`, c);
  git(dir, 'add', '.');
  git(dir, 'commit', '-q', '-m', 'base');
  git(dir, 'push', '-q', 'origin', 'HEAD:main');
  git(dir, 'checkout', '-q', '-b', 'feature/x');
  // The working tree pins something else: bootstrap must read origin/main.
  if (workflows['ai-pr-review.yml']) write(dir, '.github/workflows/ai-pr-review.yml', caller(SHA_FORK));
  // GitHub-style URLs that git maps to local bare repositories (see
  // local-review.test.js): gh selects acme/widgets.
  git(dir, 'config', `url.${root}/acme/.insteadOf`, 'https://github.com/acme/');
  git(dir, 'remote', 'set-url', 'origin', 'https://github.com/acme/widgets.git');
  if (opts.brokenOrigin) {
    git(dir, 'config', 'url./nonexistent/.insteadOf', 'git@github.com:');
    git(dir, 'remote', 'set-url', 'origin', 'git@github.com:acme/widgets.git');
  }
  if (opts.forkOrigin) {
    // A fork whose main pins another commit than acme/widgets.
    fs.mkdirSync(path.join(root, 'someone'));
    const fork = path.join(root, 'someone', 'widgets.git');
    git(root, 'clone', '-q', '--bare', origin, fork);
    const tmp = path.join(root, 'forkwork');
    git(root, 'clone', '-q', fork, tmp);
    git(tmp, 'config', 'user.email', 't@e');
    git(tmp, 'config', 'user.name', 't');
    write(tmp, '.github/workflows/ai-pr-review.yml', caller(SHA_OLD, 'team', ' # v2.1.0'));
    git(tmp, 'commit', '-q', '-am', 'fork pins an old release');
    git(tmp, 'push', '-q', 'origin', 'HEAD:main');
    git(dir, 'config', `url.${root}/someone/.insteadOf`, 'https://github.com/someone/');
    git(dir, 'remote', 'set-url', 'origin', 'https://github.com/someone/widgets.git');
  }
  if (opts.noOrigin) git(dir, 'remote', 'remove', 'origin');

  const okTgz = tarball(root, 'ok', { withScript: true });
  const oldTgz = tarball(root, 'old', { withScript: false });
  const ghLog = path.join(root, 'gh.log');
  const bin = ghStubDir(`echo "$*" >> '${ghLog}'
case "$*" in
  "repo view --json defaultBranchRef,url") echo '{"defaultBranchRef":{"name":"main"},"url":"https://github.com/acme/widgets"}' ;;
  "api repos/camunda/pr-review-agent/compare/main...${SHA_OK} --jq .status") echo behind ;;
  "api repos/camunda/pr-review-agent/compare/main...${SHA_OLD} --jq .status") echo behind ;;
  "api repos/camunda/pr-review-agent/compare/main...${SHA_FORK} --jq .status") echo diverged ;;
  "api repos/camunda/pr-review-agent/tarball/${SHA_OK}") cat '${okTgz}' ;;
  "api repos/camunda/pr-review-agent/tarball/${SHA_FORK}") cat '${okTgz}' ;;
  "api repos/camunda/pr-review-agent/tarball/${SHA_OLD}") cat '${oldTgz}' ;;
  "api repos/camunda/pr-review-agent/commits/v9.9.9 --jq .sha") echo '${SHA_OK}' ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac`);
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, XDG_CACHE_HOME: path.join(root, 'cache') };
  return { root, dir, env, ghLog };
}

function boot(s, args = [], { cwd } = {}) {
  const res = spawnSync('bash', [BOOTSTRAP, ...args], { cwd: cwd || s.dir, env: s.env, encoding: 'utf8' });
  const vars = Object.fromEntries(res.stdout.split('\n').filter((l) => l.includes('=')).map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
  return { ...res, vars };
}

const ghCalls = (s) => (fs.existsSync(s.ghLog) ? fs.readFileSync(s.ghLog, 'utf8') : '');

test('reads the pin and config from origin/main, not the working tree', () => {
  const s = setup();
  const r = boot(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.API, '1');
  assert.strictEqual(r.vars.CONFIG_NAME, 'team');
  assert.strictEqual(r.vars.AGENT_REF_LABEL, 'aaaaaaa (pinned v9.9.9)');
  assert.strictEqual(r.vars.AGENT_DIR, path.join(s.root, 'cache', 'pr-review-agent', SHA_OK));
  assert.strictEqual(fs.realpathSync(r.vars.PWD), fs.realpathSync(s.dir));
});

test('uses a cache copy of the pin without a download', () => {
  const s = setup();
  const cached = path.join(s.root, 'cache', 'pr-review-agent', SHA_OK);
  fs.cpSync(path.join(s.root, 'src-ok', 'camunda-pr-review-agent-ok'), cached, { recursive: true });
  const r = boot(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.AGENT_REF_LABEL, 'aaaaaaa (pinned v9.9.9)');
  assert.strictEqual(r.vars.AGENT_DIR, cached);
  assert.ok(/compare/.test(ghCalls(s)), 'the pin is still checked against main');
  assert.ok(!/tarball/.test(ghCalls(s)), 'no download');
});

test('--agent-dir skips the download and the pin check', () => {
  const s = setup();
  const agent = path.join(s.root, 'src-ok', 'camunda-pr-review-agent-ok');
  const r = boot(s, ['--agent-dir', agent]);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.AGENT_DIR, agent);
  assert.strictEqual(r.vars.AGENT_REF_LABEL, `local checkout ${agent} (NOT the pin)`);
  assert.ok(!/tarball|compare/.test(ghCalls(s)));
});

test('several callers -> exit 10 with the list; --config picks one', () => {
  const s = setup({ workflows: { 'ai-pr-review.yml': caller(SHA_OK, 'team'), 'other.yml': caller(SHA_OK, 'infra') } });
  const r = boot(s);
  assert.strictEqual(r.status, 10, r.stderr);
  assert.match(r.stdout, /^config=team workflow=\.github\/workflows\/ai-pr-review\.yml$/m);
  assert.match(r.stdout, /^config=infra workflow=\.github\/workflows\/other\.yml$/m);
  const r2 = boot(s, ['--config', 'infra']);
  assert.strictEqual(r2.status, 0, r2.stderr);
  assert.strictEqual(r2.vars.CONFIG_NAME, 'infra');
});

test('several workflows with the same config and pin count as one caller', () => {
  const s = setup({ workflows: { 'ai-pr-review.yml': caller(SHA_OK, 'team'), 'merge-queue.yml': caller(SHA_OK, 'team') } });
  const r = boot(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.CONFIG_NAME, 'team');
  assert.strictEqual(r.vars.AGENT_REF_LABEL, 'aaaaaaa (pinned v9.9.9)');
});

test('one config pinned to different commits -> exit 1, names the workflows; --ref still works', () => {
  const s = setup({ workflows: { 'ai-pr-review.yml': caller(SHA_OK, 'team'), 'merge-queue.yml': caller(SHA_OLD, 'team', ' # v2.1.0') } });
  for (const args of [[], ['--config', 'team']]) {
    const r = boot(s, args);
    assert.strictEqual(r.status, 1, r.stderr);
    assert.match(r.stderr, /config 'team' is pinned to different commits in \.github\/workflows\/ai-pr-review\.yml, \.github\/workflows\/merge-queue\.yml/);
  }
  const r = boot(s, ['--ref', 'v9.9.9']);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.CONFIG_NAME, 'team');
});

test('no caller -> exit 11', () => {
  const s = setup({ workflows: { 'ci.yml': 'on: push\njobs: {}\n' } });
  const r = boot(s);
  assert.strictEqual(r.status, 11);
  assert.match(r.stderr, /no workflow on the default branch 'main' calls camunda\/pr-review-agent/);
});

test('a pin without scripts/local-review.sh -> exit 12', () => {
  const s = setup({ workflows: { 'ai-pr-review.yml': caller(SHA_OLD, 'team', ' # v2.1.0') } });
  const r = boot(s);
  assert.strictEqual(r.status, 12);
  assert.match(r.stderr, /pins v2\.1\.0; local review needs a newer release/);
});

test('a SHA that is not on main -> exit 13; --ref runs it unverified', () => {
  const s = setup({ workflows: { 'ai-pr-review.yml': caller(SHA_FORK) } });
  const r = boot(s);
  assert.strictEqual(r.status, 13);
  assert.match(r.stderr, /is not on main of camunda\/pr-review-agent/);
  const r2 = boot(s, ['--ref', SHA_FORK]);
  assert.strictEqual(r2.status, 0, r2.stderr);
  assert.match(r2.vars.AGENT_REF_LABEL, /^ccccccc \(NOT the pin, unverified\)$/);
});

test('downloads once per SHA', () => {
  const s = setup();
  assert.strictEqual(boot(s).status, 0);
  assert.strictEqual(boot(s).status, 0);
  assert.strictEqual(ghCalls(s).split('\n').filter((l) => l.includes('/tarball/')).length, 1);
});

test('works from a subdirectory', () => {
  const s = setup();
  const r = boot(s, [], { cwd: path.join(s.dir, 'src') });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(fs.realpathSync(r.vars.PWD), fs.realpathSync(s.dir));
});

test('no origin remote -> exit 14', () => {
  const s = setup({ noOrigin: true });
  const r = boot(s);
  assert.strictEqual(r.status, 14);
  assert.match(r.stderr, /needs a git repository with a GitHub remote 'origin'/);
});

test('outside a git repository -> exit 14', () => {
  const s = setup();
  const r = boot(s, [], { cwd: s.root });
  assert.strictEqual(r.status, 14);
});

test('a tag pin is resolved to its SHA', () => {
  const s = setup({ workflows: { 'ai-pr-review.yml': caller('v9.9.9', 'team', '') } });
  const r = boot(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.AGENT_DIR, path.join(s.root, 'cache', 'pr-review-agent', SHA_OK));
  assert.strictEqual(r.vars.AGENT_REF_LABEL, 'aaaaaaa (pinned v9.9.9)');
});

test('--base and --description are passed on, the description as an absolute path', () => {
  const s = setup();
  write(s.dir, 'src/desc.md', 'Tested.\n');
  const r = boot(s, ['--base', 'release-1', '--description', 'desc.md'], { cwd: path.join(s.dir, 'src') });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.BASE_BRANCH, 'release-1');
  assert.strictEqual(fs.realpathSync(r.vars.DESCRIPTION_FILE), fs.realpathSync(path.join(s.dir, 'src', 'desc.md')));
});

test('a --description file that does not exist -> exit 2', () => {
  const s = setup();
  const r = boot(s, ['--description', 'missing/desc.md']);
  assert.strictEqual(r.status, 2);
  assert.match(r.stderr, /cannot read the --description file 'missing\/desc\.md'/);
});

/** A copy of this bootstrap inside an unpacked logic folder, as a launcher downloads it. */
function launchedCopy(s) {
  const logic = path.join(s.root, 'src-ok', 'camunda-pr-review-agent-ok');
  for (const f of fs.readdirSync(path.join(ROOT, 'scripts')).filter((n) => n.startsWith('local-') && n.endsWith('.sh') && n !== 'local-review.sh')) {
    fs.copyFileSync(path.join(ROOT, 'scripts', f), path.join(logic, 'scripts', f));
  }
  return logic;
}

test('LOCAL_REVIEW_LOGIC_LABEL: runs the logic next to it, with no pin check and no download', () => {
  const s = setup();
  const logic = launchedCopy(s);
  const res = spawnSync('bash', [path.join(logic, 'scripts', 'local-bootstrap.sh')], {
    cwd: s.dir, env: { ...s.env, LOCAL_REVIEW_LOGIC_LABEL: 'aaaaaaa (pinned v9.9.9)' }, encoding: 'utf8',
  });
  assert.strictEqual(res.status, 0, res.stderr);
  assert.match(res.stdout, new RegExp(`^AGENT_DIR=${logic.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}$`, 'm'));
  assert.match(res.stdout, /^AGENT_REF_LABEL=aaaaaaa \(pinned v9\.9\.9\)$/m);
  assert.match(res.stdout, /^CONFIG_NAME=team$/m);
  assert.ok(!/tarball|compare|commits/.test(ghCalls(s)), ghCalls(s));
});

test('LOCAL_REVIEW_LOGIC_LABEL with --ref or --agent-dir -> exit 2', () => {
  const s = setup();
  const logic = launchedCopy(s);
  for (const args of [['--ref', SHA_OK], ['--agent-dir', logic]]) {
    const res = spawnSync('bash', [path.join(logic, 'scripts', 'local-bootstrap.sh'), ...args], {
      cwd: s.dir, env: { ...s.env, LOCAL_REVIEW_LOGIC_LABEL: 'x' }, encoding: 'utf8',
    });
    assert.strictEqual(res.status, 2, res.stderr);
    assert.match(res.stderr, /the launcher already chose the review logic/);
  }
});

test('an unknown option -> exit 2 with usage', () => {
  const s = setup();
  const r = boot(s, ['--nope']);
  assert.strictEqual(r.status, 2);
  assert.match(r.stderr, /usage: local-bootstrap\.sh/);
});

test('falls back to the gh repository URL when git cannot fetch origin', () => {
  const s = setup({ brokenOrigin: true });
  const r = boot(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.CONFIG_NAME, 'team');
  assert.match(r.stderr, /git fetch origin failed; fetched main from .* with your gh login instead/);
});

test('--model is passed on as LOCAL_REVIEW_MODEL', () => {
  const s = setup();
  const r = boot(s, ['--model', 'opus']);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.LOCAL_REVIEW_MODEL, 'opus');
});

test('passes the fetched default branch on as LOCAL_REVIEW_FETCHED', () => {
  const s = setup();
  const r = boot(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.LOCAL_REVIEW_FETCHED, 'main');
});

test('reads the pin from the repository gh selects when origin is a fork', () => {
  const s = setup({ forkOrigin: true });
  const r = boot(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(r.vars.AGENT_REF_LABEL, 'aaaaaaa (pinned v9.9.9)');
  assert.match(r.stderr, /origin is not acme\/widgets; fetched main from https:\/\/github\.com\/acme\/widgets/);
});

test('skips the fetch of a branch in LOCAL_REVIEW_FETCHED', () => {
  const s = setup({ brokenOrigin: true });
  git(s.dir, 'update-ref', 'refs/local-review/main', 'refs/remotes/origin/main');
  const res = spawnSync('bash', [BOOTSTRAP], {
    cwd: s.dir, env: { ...s.env, LOCAL_REVIEW_FETCHED: 'main' }, encoding: 'utf8',
  });
  assert.strictEqual(res.status, 0, res.stderr);
  assert.doesNotMatch(res.stderr, /git fetch origin failed/);
});
