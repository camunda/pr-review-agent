// Tests for local-review.sh — one review of local changes, end to end, with
// stubbed `gh` and `claude`.

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { ROOT, runScript, tmpdir, git, ghStubDir, MINIMAL_CONFIG } = require('./helpers');

const CONFIG = `${MINIMAL_CONFIG}
escalation:
  rules:
    - reason: db migration
      paths: ["restapi/db/*"]
`;

const VERDICT = {
  verdict: 'AUTO_APPROVE',
  escalation_type: 'NONE',
  escalation_paths: [],
  blockers: [],
  confidence: 0.9,
  reason: 'Small change.',
  test_coverage: 'PASS',
  test_coverage_note: 'Covered.',
  inline_findings: [{ path: 'src/a.js', line: 1, side: 'RIGHT', body: '❌ Inline problem in a.js.' }],
  findings_markdown: '❌ Missing null check somewhere.',
};

function write(dir, rel, content) {
  fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
  fs.writeFileSync(path.join(dir, rel), content);
}

/**
 * A repo with a bare origin (main, release-1) and a feature branch, plus stubs.
 * opts: { model, prBase, stub: 'ok'|'fail'|'apierror'|'noverdict', noChange }
 */
function setup(opts = {}) {
  const root = tmpdir('lrev');
  fs.mkdirSync(path.join(root, 'acme'));
  const origin = path.join(root, 'acme', 'widgets.git');
  const dir = path.join(root, 'work');
  git(root, 'init', '-q', '--bare', '-b', 'main', origin);
  git(root, 'clone', '-q', origin, dir);
  git(dir, 'config', 'user.email', 't@e');
  git(dir, 'config', 'user.name', 'Dev');
  fs.appendFileSync(path.join(dir, '.git', 'info', 'exclude'), 'gh_output_*\n');
  write(dir, 'src/a.js', 'base\n');
  git(dir, 'add', '.');
  git(dir, 'commit', '-q', '-m', 'base');
  git(dir, 'push', '-q', 'origin', 'HEAD:main');
  git(dir, 'checkout', '-q', '-b', 'release-1');
  write(dir, 'RELEASE', '1\n');
  git(dir, 'add', '.');
  git(dir, 'commit', '-q', '-m', 'release');
  git(dir, 'push', '-q', 'origin', 'release-1');
  git(dir, 'checkout', '-q', 'main');
  git(dir, 'checkout', '-q', '-b', 'feature/x');
  if (!opts.noChange) {
    write(dir, 'src/a.js', 'changed\n');
    write(dir, 'restapi/db/V1.sql', 'create table t();\n');
    git(dir, 'add', '.');
    git(dir, 'commit', '-q', '-m', 'feat: change');
  }

  const yaml = path.join(root, 'team.yml');
  fs.writeFileSync(yaml, (opts.model ? `${CONFIG}agent:\n  model: ${opts.model}\n` : CONFIG) + (opts.extraConfig || ''));
  const ghLog = path.join(root, 'gh.log');
  // `gh pr list` result for the branch. `gh pr view` without arguments always
  // fails here, as it does in a clone whose remotes name the repository
  // differently (for example origin = old name, branch remote = new name).
  const prs = (opts.prs || (opts.prBase ? [{ base: opts.prBase, state: opts.prState }] : []))
    .map((p) => ({
      number: 7, baseRefName: p.base, title: p.title || 'feat: x', body: p.body ?? 'Tested.', author: { login: 'octo' },
      labels: [], state: p.state || 'OPEN', isCrossRepository: !!p.cross,
    }));
  const prList = path.join(root, 'pr-list.json');
  fs.writeFileSync(prList, JSON.stringify(prs));
  const bin = ghStubDir(`echo "$*" >> '${ghLog}'
case "$*" in
  "repo view --json nameWithOwner,defaultBranchRef,url") echo '{"nameWithOwner":"acme/widgets","defaultBranchRef":{"name":"main"},"url":"https://github.com/acme/widgets"}' ;;
  "pr view"*) echo 'no pull requests found for branch "acme:feature/x"' >&2; exit 1 ;;
  "pr list --repo acme/widgets --head feature/x --state open --json "*) ${opts.prListFail ? 'echo "HTTP 502" >&2; exit 1' : `cat '${prList}'`} ;;
  "auth token") echo x ;;
  *"repos/acme/widgets/contents/.github/pr-review-agent/team.yml?ref=main"*) cat '${yaml}' ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac`);

  const claudeLog = path.join(root, 'claude.log');
  const claude = path.join(root, 'claude-stub');
  const verdictFile = path.join(root, 'verdict.json');
  fs.writeFileSync(verdictFile, JSON.stringify(VERDICT));
  const stub = opts.stub || 'ok';
  fs.writeFileSync(claude, `#!/usr/bin/env bash
if [ "$1" = --help ]; then ${opts.oldClaude ? "echo '  --setting-sources <sources>'" : "echo '  --restricted   Restricted mode'"}; exit 0; fi
printf '%s\\n' "$@" > '${claudeLog}'
echo "ANTHROPIC_MODEL=\${ANTHROPIC_MODEL:-}" > '${claudeLog}.env'
echo "GH_TOKEN=\${GH_TOKEN:-}" >> '${claudeLog}.env'
${stub === 'fail' ? 'exit 3' : ''}
${stub === 'apierror' ? `echo '{"type":"result","is_error":true,"api_error_status":401,"api_error_type":"authentication_error","result":"Invalid API key ::error::x"}'; exit 1` : ''}
${stub === 'steal' ? `echo ${process.pid} > "$(git rev-parse --git-path local-review.lock)/pid"` : ''}
${stub === 'ok' || stub === 'wipe' || stub === 'body' || stub === 'steal' ? `cp '${verdictFile}' ai-review/verdict.json` : ''}
${stub === 'wipe' ? ': > ai-review/changed-files.txt' : ''}
${stub === 'badjson' ? "printf '{' > ai-review/verdict.json" : ''}
${stub === 'sleep' ? 'exec sleep 30' : ''}
${stub === 'body' ? "jq '.body = \"I tested it.\"' ai-review/local-pr.json > ai-review/x && mv ai-review/x ai-review/local-pr.json" : ''}
echo '{"type":"system","subtype":"init","model":"claude-x","claude_code_version":"2.1.346"}'
echo '{"type":"result","total_cost_usd":0.5}'
`);
  fs.chmodSync(claude, 0o755);

  // The developer's Claude settings (user scope), empty unless opts.userModel.
  const claudeConfig = path.join(root, 'claude-config');
  fs.mkdirSync(claudeConfig);
  if (opts.userModel) fs.writeFileSync(path.join(claudeConfig, 'settings.json'), JSON.stringify({ model: opts.userModel }));
  const env = {
    CLAUDE_CONFIG_DIR: claudeConfig, ANTHROPIC_MODEL: '',
    LOCAL_REVIEW_API: '1', AGENT_DIR: ROOT, CONFIG_NAME: 'team', AGENT_REF_LABEL: 'local checkout (NOT the pin)',
    CLAUDE_BIN: claude, PATH: `${bin}:${process.env.PATH}`,
  };
  const remotes = githubRemotes(root, dir, opts);
  return { dir, env, ghLog, claudeLog, ...remotes };
}

/**
 * GitHub-style remote URLs that git maps to the local bare repositories, so the
 * scripts can compare them: https://github.com/acme/widgets is the repository
 * gh selects. opts.brokenOrigin: origin is that repository over SSH, which git
 * cannot reach. opts.forkOrigin: origin is a stale fork (someone/widgets) while
 * acme/widgets moved on.
 */
function githubRemotes(root, dir, opts) {
  git(dir, 'config', `url.${root}/acme/.insteadOf`, 'https://github.com/acme/');
  git(dir, 'remote', 'set-url', 'origin', 'https://github.com/acme/widgets.git');
  if (opts.brokenOrigin) {
    git(dir, 'config', 'url./nonexistent/.insteadOf', 'git@github.com:');
    git(dir, 'remote', 'set-url', 'origin', 'git@github.com:acme/widgets.git');
  }
  let upstreamMain = '';
  if (opts.forkOrigin) {
    fs.mkdirSync(path.join(root, 'someone'));
    git(root, 'clone', '-q', '--bare', path.join(root, 'acme', 'widgets.git'), path.join(root, 'someone', 'widgets.git'));
    upstreamMain = git(dir, 'commit-tree', 'origin/main^{tree}', '-p', 'origin/main', '-m', 'upstream moved on');
    git(dir, 'push', '-q', path.join(root, 'acme', 'widgets.git'), `${upstreamMain}:refs/heads/main`);
    git(dir, 'config', `url.${root}/someone/.insteadOf`, 'https://github.com/someone/');
    git(dir, 'remote', 'set-url', 'origin', 'https://github.com/someone/widgets.git');
  }
  return { upstreamMain };
}

function review(s, extraEnv = {}) {
  return runScript('local-review.sh', { cwd: s.dir, env: { ...s.env, ...extraEnv } });
}

test('prints the body with the gate escalation and the findings', () => {
  const s = setup();
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /Local review · config team · pr-review-agent local checkout \(NOT the pin\) · base main/);
  assert.match(r.stdout, /db migration/);
  assert.match(r.stdout, /❌ Missing null check somewhere\./);
  assert.match(r.stdout, /❌ Inline problem in a\.js\./);
  assert.match(r.stdout, /\$0\.50/);
  assert.ok(!r.stdout.includes('<!-- ai-review'), 'no calibration marker');
  assert.match(r.stdout, /Local run: nothing is posted or approved\./);
  assert.match(r.stdout, /Details — \[LOCAL\] /);
  assert.strictEqual(fs.readFileSync(path.join(s.dir, 'ai-review', 'body.md'), 'utf8').trim(), r.stdout.trim());
  assert.ok(!fs.existsSync(path.join(s.dir, '.policy')), '.policy/ is removed after the run');
});

test("never makes the developer's clone shallow", () => {
  const s = setup();
  assert.strictEqual(review(s).status, 0);
  assert.ok(!fs.existsSync(path.join(s.dir, '.git', 'shallow')), 'a --depth fetch made the clone shallow');
  assert.strictEqual(git(s.dir, 'rev-list', '--count', 'HEAD'), '2');
});

test('passes exactly the isolated tool set', () => {
  const s = setup();
  assert.strictEqual(review(s).status, 0);
  const args = fs.readFileSync(s.claudeLog, 'utf8').split('\n');
  const pairs = [
    ['--allowedTools', 'Read,Grep,Glob,Edit(ai-review/**)'],
    ['--disallowedTools', 'Read(//proc/**)'],
    ['--permission-mode', 'default'],
  ];
  assert.ok(args.includes('--restricted'));
  for (const [flag, value] of pairs) assert.strictEqual(args[args.indexOf(flag) + 1], value, flag);
  assert.ok(args.includes('--strict-mcp-config'));
  assert.ok(args.includes('-p'));
  assert.ok(!args.some((a) => /\bBash\b/.test(a) && !a.includes('You are')), 'no Bash tool');
});

test('uses agent.model when set', () => {
  const s = setup({ model: 'claude-y' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  const args = fs.readFileSync(s.claudeLog, 'utf8').split('\n');
  assert.strictEqual(args[args.indexOf('--model') + 1], 'claude-y');
  assert.ok(!r.stdout.includes('model may differ from CI'));
});

test('warns when the config sets no agent.model', () => {
  const s = setup();
  const r = review(s);
  assert.ok(!fs.readFileSync(s.claudeLog, 'utf8').split('\n').includes('--model'));
  assert.match(r.stdout, /model may differ from CI: the config sets no agent\.model/);
});

test('uses the model from the Claude user settings when the config sets none', () => {
  const s = setup({ userModel: 'opus' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  const args = fs.readFileSync(s.claudeLog, 'utf8').split('\n');
  assert.strictEqual(args[args.indexOf('--model') + 1], 'opus');
  assert.match(r.stdout, /model opus \(from your Claude settings\); may differ from CI: the config sets no agent\.model/);
});

test('the config model wins over the Claude user settings', () => {
  const s = setup({ model: 'claude-y', userModel: 'opus' });
  const args = (review(s), fs.readFileSync(s.claudeLog, 'utf8').split('\n'));
  assert.strictEqual(args[args.indexOf('--model') + 1], 'claude-y');
});

test('LOCAL_REVIEW_MODEL wins over the config and says so', () => {
  const s = setup({ model: 'claude-y', userModel: 'opus' });
  const r = review(s, { LOCAL_REVIEW_MODEL: 'claude-z' });
  assert.strictEqual(r.status, 0, r.stderr);
  const args = fs.readFileSync(s.claudeLog, 'utf8').split('\n');
  assert.strictEqual(args[args.indexOf('--model') + 1], 'claude-z');
  assert.match(r.stdout, /model claude-z \(from --model\); differs from CI: the config sets claude-y/);
});

test('an invalid LOCAL_REVIEW_MODEL is refused', () => {
  const s = setup();
  const r = review(s, { LOCAL_REVIEW_MODEL: 'x; rm -rf /' });
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /invalid model/);
});

test('does not pass a parent ANTHROPIC_MODEL to the agent', () => {
  const s = setup();
  const r = review(s, { ANTHROPIC_MODEL: 'claude-sonnet-5-5' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(fs.readFileSync(`${s.claudeLog}.env`, 'utf8'), /^ANTHROPIC_MODEL=$/m);
});

test('nothing to review: no claude call', () => {
  const s = setup({ noChange: true });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /Nothing to review: no changes against main\./);
  assert.ok(!fs.existsSync(s.claudeLog));
});

test('agent exit code fails the run and leaves no old body', () => {
  const s = setup({ stub: 'fail' });
  write(s.dir, 'ai-review/.local-review', '');
  write(s.dir, 'ai-review/body.md', 'OLD BODY\n');
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /claude exited with 3/);
  assert.ok(!r.stdout.includes('OLD BODY'));
  assert.ok(!fs.existsSync(path.join(s.dir, 'ai-review', 'body.md')));
});

test('a failed API call prints the status, type and local hint, never the result text', () => {
  const s = setup({ stub: 'apierror' });
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /local-review: Anthropic API call failed: 401 authentication_error\. Check the API key or the login that Claude Code uses/);
  assert.match(r.stderr, /claude exited with 1/);
  assert.ok(!r.stderr.includes('Invalid API key'), r.stderr);
  assert.ok(!r.stderr.includes('::error::'), r.stderr);
});

test('an agent failure without an API error adds no API line', () => {
  const s = setup({ stub: 'fail' });
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.ok(!r.stderr.includes('Anthropic API call failed'), r.stderr);
});

test('no verdict file fails the run', () => {
  const s = setup({ stub: 'noverdict' });
  write(s.dir, 'ai-review/.local-review', '');
  write(s.dir, 'ai-review/verdict.json', '{"verdict":"AUTO_APPROVE"}');
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /the agent wrote no ai-review\/verdict\.json/);
});

test('keeps the agent transcript and names it when there is no verdict', () => {
  const s = setup({ stub: 'noverdict' });
  const r = review(s);
  const transcript = path.join(s.dir, 'ai-review', 'transcript.jsonl');
  assert.match(fs.readFileSync(transcript, 'utf8'), /"type":"result"/);
  assert.match(r.stderr, /ai-review\/transcript\.jsonl/);
});

test('refuses a foreign .policy/', () => {
  const s = setup();
  write(s.dir, '.policy/x', 'mine\n');
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /\.policy\/ exists and was not created by local review/);
  assert.ok(fs.existsSync(path.join(s.dir, '.policy', 'x')));
});

test('adds ai-review/ and .policy/ to .git/info/exclude once', () => {
  const s = setup();
  assert.strictEqual(review(s).status, 0);
  assert.strictEqual(review(s).status, 0);
  const lines = fs.readFileSync(path.join(s.dir, '.git', 'info', 'exclude'), 'utf8').split('\n');
  assert.strictEqual(lines.filter((l) => l === '/ai-review/').length, 1);
  assert.strictEqual(lines.filter((l) => l === '/.policy/').length, 1);
});

test('uses the PR base and PR data when a PR exists', () => {
  const s = setup({ prBase: 'release-1' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /· base release-1/);
  const pr = JSON.parse(fs.readFileSync(path.join(s.dir, 'ai-review', 'local-pr.json'), 'utf8'));
  assert.strictEqual(pr.hasPullRequest, true);
  assert.strictEqual(pr.title, 'feat: x');
  assert.strictEqual(pr.baseRefOid, git(s.dir, 'rev-parse', 'origin/release-1'));
});

test('finds the open PR in the repository of gh repo view, not by the remotes', () => {
  const s = setup({ prBase: 'release-1' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stderr, /open PR found, reviewing against its base 'release-1'/);
  assert.match(fs.readFileSync(s.ghLog, 'utf8'), /^pr list --repo acme\/widgets --head feature\/x --state open /m);
});

test('ignores a PR from a fork that has the same branch name', () => {
  const s = setup({ prs: [{ base: 'release-1', cross: true, title: 'fork' }] });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /· base main/);
  const pr = JSON.parse(fs.readFileSync(path.join(s.dir, 'ai-review', 'local-pr.json'), 'utf8'));
  assert.strictEqual(pr.hasPullRequest, false);
});

test('takes the PR from this repository when a fork PR has the same branch name', () => {
  const s = setup({ prs: [{ base: 'main', cross: true, title: 'fork' }, { base: 'release-1', title: 'ours' }] });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /· base release-1/);
  const pr = JSON.parse(fs.readFileSync(path.join(s.dir, 'ai-review', 'local-pr.json'), 'utf8'));
  assert.strictEqual(pr.title, 'ours');
});

test('says that the description was not checked when there is no PR', () => {
  const s = setup();
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /There is no PR description yet, so this run did not check it\./);
});

test('does not say that the description was not checked when a PR exists', () => {
  const s = setup({ prBase: 'release-1' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(!r.stdout.includes('There is no PR description yet'), r.stdout);
});

test('an open PR with an empty description counts as checked, like CI', () => {
  const s = setup({ prs: [{ base: 'main', body: '' }] });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(!r.stdout.includes('There is no PR description yet'), r.stdout);
});

test('does not say that the description was not checked with DESCRIPTION_FILE', () => {
  const s = setup();
  const desc = path.join(tmpdir('desc'), 'd.md');
  fs.writeFileSync(desc, 'Tested by hand.\n');
  const r = review(s, { DESCRIPTION_FILE: desc });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(!r.stdout.includes('There is no PR description yet'), r.stdout);
});

test('the agent cannot change whether the description counts as checked', () => {
  const s = setup({ stub: 'body' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /There is no PR description yet/);
});

test('says that --description is ignored when an open PR exists', () => {
  const s = setup({ prBase: 'release-1' });
  const desc = path.join(tmpdir('desc'), 'd.md');
  fs.writeFileSync(desc, 'Draft.\n');
  const r = review(s, { DESCRIPTION_FILE: desc });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stderr, /the open PR's description is reviewed; --description is ignored/);
});

test('a failed PR lookup stops the review instead of guessing the base', () => {
  const s = setup({ prListFail: true });
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /could not look up the open PR of 'feature\/x'/);
  assert.match(r.stderr, /HTTP 502/);
});

test('malformed agent JSON fails the run instead of printing an empty summary', () => {
  const s = setup({ stub: 'badjson' });
  const r = review(s);
  assert.strictEqual(r.status, 1, r.stdout);
  assert.match(r.stderr, /could not build the review summary/);
});

test('the agent stops at the timeout and the run fails', () => {
  const s = setup({ stub: 'sleep' });
  const t0 = Date.now();
  const r = review(s, { LOCAL_REVIEW_TIMEOUT_SECONDS: '1' });
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /the review agent hit the time limit/);
  assert.ok(Date.now() - t0 < 20000, 'did not wait for the agent');
});

test('the agent time limit comes from agent.timeout_minutes', () => {
  const s = setup({ extraConfig: 'agent:\n  timeout_minutes: 7\n' });
  const r = review(s, { LOCAL_REVIEW_DEBUG_TIMEOUT: '1' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stderr, /agent time limit 420s/);
});

test('a fractional agent.timeout_minutes gives whole seconds', () => {
  const s = setup({ extraConfig: 'agent:\n  timeout_minutes: 7.5\n' });
  const r = review(s, { LOCAL_REVIEW_DEBUG_TIMEOUT: '1' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stderr, /agent time limit 450s/);
});

test('a second run in the same checkout stops while the first one runs', () => {
  const s = setup();
  const lock = path.join(s.dir, '.git', 'local-review.lock');
  fs.mkdirSync(lock);
  fs.writeFileSync(path.join(lock, 'pid'), String(process.pid));
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /another local review is running in this checkout/);
  assert.ok(fs.existsSync(lock), 'the running review keeps its lock');
});

test('a lock of a run that no longer exists is taken over and released', () => {
  const s = setup();
  const lock = path.join(s.dir, '.git', 'local-review.lock');
  fs.mkdirSync(lock);
  fs.writeFileSync(path.join(lock, 'pid'), '999999');
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(!fs.existsSync(lock), 'the lock is released after the run');
});

test('--model with the model of the config shows no model warning', () => {
  const s = setup({ model: 'opus' });
  const r = review(s, { LOCAL_REVIEW_MODEL: 'opus' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(!/⚠️ model/.test(r.stdout + r.stderr), r.stdout + r.stderr);
  assert.match(fs.readFileSync(s.claudeLog, 'utf8'), /^--model\nopus$/m);
});

test('a run removes only a lock that it owns', () => {
  // Another run took the lock over while this one ran (the stub writes a live pid).
  const s = setup({ stub: 'steal' });
  const lock = path.join(s.dir, '.git', 'local-review.lock');
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.strictEqual(fs.readFileSync(path.join(lock, 'pid'), 'utf8').trim(), String(process.pid));
});

test('a stale lock is not taken over while another run takes it over', () => {
  const s = setup();
  const lock = path.join(s.dir, '.git', 'local-review.lock');
  fs.mkdirSync(lock);
  fs.writeFileSync(path.join(lock, 'pid'), '999999');
  fs.mkdirSync(`${lock}.takeover`);
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /another local review is starting in this checkout/);
  assert.ok(fs.existsSync(path.join(lock, 'pid')), 'the stale lock stays for the other run');
  assert.ok(fs.existsSync(`${lock}.takeover`), 'the other run keeps its guard');
});

test('a DESCRIPTION_FILE that cannot be read stops the review', () => {
  const s = setup();
  const r = review(s, { DESCRIPTION_FILE: '/nonexistent/d.md' });
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /cannot read the description file/);
  assert.ok(!fs.existsSync(s.claudeLog), 'the agent did not run');
});

test('BASE_BRANCH picks the base when there is no PR', () => {
  const s = setup();
  const r = review(s, { BASE_BRANCH: 'release-1' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /· base release-1/);
});

test('rejects an unknown LOCAL_REVIEW_API', () => {
  const s = setup();
  const r = review(s, { LOCAL_REVIEW_API: '2' });
  assert.strictEqual(r.status, 64);
  assert.match(r.stderr, /unsupported LOCAL_REVIEW_API/);
});

test('the gate reads a copy of the file list that the agent cannot change', () => {
  const s = setup({ stub: 'wipe' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /db migration/);
});

test('refuses an ai-review/ it did not create', () => {
  const s = setup();
  write(s.dir, 'ai-review/notes.md', 'mine\n');
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /ai-review\/ exists and was not created by local review/);
  assert.ok(fs.existsSync(path.join(s.dir, 'ai-review', 'notes.md')));
});

test('outside a git repository it stops before it removes anything', () => {
  const s = setup();
  const outside = tmpdir('nogit');
  write(outside, 'ai-review/.local-review', '');
  write(outside, 'ai-review/keep.txt', 'x\n');
  const r = runScript('local-review.sh', { cwd: outside, env: s.env });
  assert.strictEqual(r.status, 1);
  assert.ok(fs.existsSync(path.join(outside, 'ai-review', 'keep.txt')));
});

test('a failed policy load leaves no .policy/ behind', () => {
  const s = setup({ extraConfig: 'policy:\n  rubric: { from: repo, path: missing.md }\n' });
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /could not load the review policy/);
  assert.ok(!fs.existsSync(path.join(s.dir, '.policy')));
});

test('the agent gets only read and edit tools and no hooks', () => {
  const s = setup();
  assert.strictEqual(review(s).status, 0);
  const args = fs.readFileSync(s.claudeLog, 'utf8').split('\n');
  assert.strictEqual(args[args.indexOf('--tools') + 1], 'Read,Grep,Glob,Edit,Write');
  assert.strictEqual(args[args.indexOf('--settings') + 1], '{"disableAllHooks":true}');
  assert.ok(args.includes('--restricted'), 'restricted mode: no settings files of the reviewed branch');
  assert.ok(!args.includes('--setting-sources'));
});

test('stops with a clear message when Claude Code has no --restricted', () => {
  const s = setup({ oldClaude: true });
  const r = review(s);
  assert.strictEqual(r.status, 1);
  assert.match(r.stderr, /Claude Code .*--restricted.*update/);
  assert.ok(!fs.existsSync(s.claudeLog), 'the agent did not run');
});

test('the agent does not get the GitHub token', () => {
  const s = setup();
  assert.strictEqual(review(s).status, 0);
  assert.match(fs.readFileSync(`${s.claudeLog}.env`, 'utf8'), /^GH_TOKEN=$/m);
});

test('the header names uncommitted and untracked files', () => {
  const s = setup();
  write(s.dir, 'src/scratch.js', 'x\n');
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /^📝 includes 1 uncommitted or untracked file; CI reviews only pushed commits$/m);
});

test('the header has no uncommitted line for a clean tree', () => {
  const s = setup();
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(!r.stdout.includes('📝'), r.stdout);
});

test('ignores a closed or merged PR', () => {
  const s = setup({ prBase: 'release-1', prState: 'MERGED' });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stdout, /· base main/);
  const pr = JSON.parse(fs.readFileSync(path.join(s.dir, 'ai-review', 'local-pr.json'), 'utf8'));
  assert.strictEqual(pr.hasPullRequest, false);
  assert.strictEqual(pr.body, '');
});

test('falls back to the gh repository URL when git cannot fetch origin', () => {
  const s = setup({ brokenOrigin: true });
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stderr, /git fetch origin failed; fetched main from .* with your gh login instead/);
  assert.match(r.stdout, /db migration/);
});

test('fetches from the repository gh selects when origin is another one (a fork)', () => {
  const s = setup({ forkOrigin: true });
  const originMainBefore = git(s.dir, 'rev-parse', 'refs/remotes/origin/main');
  const r = review(s);
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.stderr, /origin is not acme\/widgets; fetched main from https:\/\/github\.com\/acme\/widgets with your gh login/);
  const pr = JSON.parse(fs.readFileSync(path.join(s.dir, 'ai-review', 'local-pr.json'), 'utf8'));
  assert.strictEqual(pr.baseRefOid, s.upstreamMain, 'the base comes from acme/widgets, not the stale fork');
  assert.strictEqual(git(s.dir, 'rev-parse', 'refs/remotes/origin/main'), originMainBefore, "origin's refs are not touched");
});

test('adds its exclude lines on a new line when the exclude file has no final newline', () => {
  const s = setup();
  const exclude = path.join(s.dir, '.git', 'info', 'exclude');
  fs.writeFileSync(exclude, 'gh_output_*\nprivate.env');
  assert.strictEqual(review(s).status, 0);
  const lines = fs.readFileSync(exclude, 'utf8').split('\n');
  assert.ok(lines.includes('private.env'), lines.join('|'));
  assert.ok(lines.includes('/ai-review/'), lines.join('|'));
});

test('skips the fetch of a base in LOCAL_REVIEW_FETCHED', () => {
  const s = setup({ brokenOrigin: true });
  // An outer launcher fetched main already.
  git(s.dir, 'update-ref', 'refs/local-review/main', 'refs/remotes/origin/main');
  const r = review(s, { LOCAL_REVIEW_FETCHED: 'main' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.doesNotMatch(r.stderr, /git fetch origin failed/);
  assert.match(r.stdout, /db migration/);
});
