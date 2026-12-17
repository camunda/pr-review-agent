// Tests for should-review.sh — the trigger filter.

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { runScript, tmpdir, resolveConfig, ghStubDir, MINIMAL_CONFIG } = require('./helpers');

const { file: CONFIG_FILE } = resolveConfig(MINIMAL_CONFIG);
const { file: CAP_CONFIG } = resolveConfig(`${MINIMAL_CONFIG}\ntriggers:\n  max_auto_reviews: 3\n`);
const { file: DRAFTS_CONFIG } = resolveConfig(`${MINIMAL_CONFIG}\ntriggers:\n  review_drafts: true\n`);
const { file: BOTS_CONFIG } = resolveConfig(`${MINIMAL_CONFIG}\nagent:\n  allowed_bots: [claude, Some-App]\n`);

/** `actor` is the event sender; decide() also passes it as GITHUB_ACTOR unless overridden. */
function event({ action = 'opened', number = 7, draft = false, labels = [], label, author = 'alice', headRepo = 'acme/widgets', actor = 'alice', actorType = actor.endsWith('[bot]') ? 'Bot' : 'User' } = {}) {
  return {
    action,
    ...(label ? { label: { name: label } } : {}),
    sender: { login: actor, type: actorType },
    pull_request: {
      number,
      draft,
      labels: labels.map((name) => ({ name })),
      user: { login: author },
      head: { repo: { full_name: headRepo } },
    },
  };
}

function decide(ev, { eventName = 'pull_request', config = CONFIG_FILE, env = {}, reviews, ghFails = false } = {}) {
  const dir = tmpdir('should');
  const evPath = path.join(dir, 'event.json');
  fs.writeFileSync(evPath, JSON.stringify(ev));
  // `gh` is stubbed: it serves `reviews` as one --slurp page and logs its arguments.
  const ghLog = path.join(dir, 'gh.log');
  const reviewsFile = path.join(dir, 'reviews.json');
  fs.writeFileSync(reviewsFile, JSON.stringify([reviews || []]));
  const bin = ghStubDir(`echo "$*" >> '${ghLog}'
${ghFails ? 'echo "gh: Server Error (HTTP 500)" >&2; exit 1' : `cat '${reviewsFile}'`}`);
  const res = runScript('should-review.sh', {
    cwd: dir,
    env: {
      GITHUB_EVENT_NAME: eventName, GITHUB_EVENT_PATH: evPath, GITHUB_REPOSITORY: 'acme/widgets', CONFIG_FILE: config,
      GITHUB_ACTOR: ev.sender ? ev.sender.login : '',
      PATH: `${bin}:${process.env.PATH}`, GITHUB_RUN_ATTEMPT: '1', ...env,
    },
  });
  assert.strictEqual(res.status, 0, res.stderr);
  res.outputs.ghCalls = fs.existsSync(ghLog) ? fs.readFileSync(ghLog, 'utf8').trim().split('\n').filter(Boolean) : [];
  res.outputs.stderr = res.stderr + res.stdout;
  return res.outputs;
}

const MARKER = '<!-- ai-review verdict=NEEDS_HUMAN escalation_type=POLICY confidence=high shadow=true -->';
/** n agent reviews, plus noise that must not be counted. */
function agentReviews(n, { noise = true } = {}) {
  const mine = Array.from({ length: n }, (_, i) => ({ id: i + 1, user: { login: 'github-actions[bot]' }, body: `Summary\n${MARKER}\n` }));
  const other = noise ? [
    { id: 90, user: { login: 'github-actions[bot]' }, body: 'a bot review without the marker' },
    { id: 91, user: { login: 'github-actions[bot]' }, body: null },
    { id: 92, user: { login: 'mallory' }, body: `quoting the marker: ${MARKER}` },
  ] : [];
  return [...mine, ...other];
}

test('a ready same-repo PR is reviewed', () => {
  assert.strictEqual(decide(event()).run, 'true');
});

test('a draft is skipped unless it carries the opt-in label', () => {
  assert.strictEqual(decide(event({ draft: true })).run, 'false');
  assert.strictEqual(decide(event({ draft: true, labels: ['ai-review'] })).run, 'true');
});

test('review_drafts: true reviews drafts without the label', () => {
  assert.strictEqual(decide(event({ draft: true }), { config: DRAFTS_CONFIG }).run, 'true');
});

test('a fork PR is skipped', () => {
  const out = decide(event({ headRepo: 'mallory/widgets' }));
  assert.strictEqual(out.run, 'false');
  assert.match(out.skip_reason, /fork/);
});

test('a skip_authors PR is skipped, judged by PR author', () => {
  assert.strictEqual(decide(event({ author: 'renovate[bot]' })).run, 'false');
  assert.strictEqual(decide(event({ author: 'claude[bot]' })).run, 'true');
});

test('a labeled event only triggers for the opt-in label', () => {
  assert.strictEqual(decide(event({ action: 'labeled', label: 'review/needs-human', labels: ['review/needs-human'] })).run, 'false');
  assert.strictEqual(decide(event({ action: 'labeled', label: 'ai-review', labels: ['ai-review'] })).run, 'true');
});

// claude-code-action fails the job when GITHUB_ACTOR is a bot that is not in
// allowed_bots. should-review skips those events instead, on the same login.
test('a bot actor that is not in allowed_bots is skipped, not failed later', () => {
  const out = decide(event({ action: 'synchronize', actor: 'claude[bot]' }));
  assert.strictEqual(out.run, 'false');
  assert.strictEqual(out.skip_reason, 'bot actor claude[bot] is not in agent.allowed_bots (add the ai-review label to request a review)');
  assert.match(out.stderr, /should-review: skipping \(bot actor claude\[bot\]/);
});

test('a bot actor is skipped on a PR whose author is not in skip_authors', () => {
  // e.g. renovate[bot] pushes to (or rebases) a PR a human opened.
  const out = decide(event({ action: 'synchronize', author: 'alice', actor: 'renovate[bot]' }));
  assert.strictEqual(out.run, 'false');
  assert.match(out.skip_reason, /^bot actor renovate\[bot\]/);
});

test('a bot actor in allowed_bots is reviewed, matched without [bot] and case-insensitively', () => {
  assert.strictEqual(decide(event({ action: 'synchronize', actor: 'claude[bot]' }), { config: BOTS_CONFIG }).run, 'true');
  assert.strictEqual(decide(event({ actor: 'some-app[bot]' }), { config: BOTS_CONFIG }).run, 'true');
  const other = decide(event({ actor: 'other-app[bot]' }), { config: BOTS_CONFIG });
  assert.strictEqual(other.run, 'false');
  assert.match(other.skip_reason, /^bot actor other-app\[bot\]/);
});

test('an app actor without the [bot] suffix is a bot when the sender type says so', () => {
  const out = decide(event({ actor: 'Copilot', actorType: 'Bot' }));
  assert.strictEqual(out.run, 'false');
  assert.match(out.skip_reason, /^bot actor Copilot /);
  assert.strictEqual(decide(event({ actor: 'copilot', actorType: 'Bot' }), { config: resolveConfig(`${MINIMAL_CONFIG}\nagent:\n  allowed_bots: [Copilot]\n`).file }).run, 'true');
});

test('the sender type only counts when the sender is the actor', () => {
  // GITHUB_ACTOR decides, as in claude-code-action; a bot sender with a human actor is reviewed.
  assert.strictEqual(decide(event({ actor: 'some-app', actorType: 'Bot' }), { env: { GITHUB_ACTOR: 'alice' } }).run, 'true');
  // A [bot] actor is a bot whatever the sender says.
  assert.strictEqual(decide(event({ actor: 'alice' }), { env: { GITHUB_ACTOR: 'claude[bot]' } }).run, 'false');
});

test('human actors are unaffected: pushes, the opt-in label and bot-authored PRs', () => {
  assert.strictEqual(decide(event({ action: 'synchronize', actor: 'alice' })).run, 'true');
  // A human adds the opt-in label to a PR that a bot opened or pushed to.
  assert.strictEqual(decide(event({ action: 'labeled', label: 'ai-review', labels: ['ai-review'], author: 'claude[bot]', actor: 'alice' })).run, 'true');
  // A human pushing to a skip_authors PR keeps the existing skip and its reason.
  assert.match(decide(event({ action: 'synchronize', author: 'renovate[bot]', actor: 'alice' })).skip_reason, /skip_authors/);
});

test('a bot adding the opt-in label is skipped too', () => {
  const out = decide(event({ action: 'labeled', label: 'ai-review', labels: ['ai-review'], actor: 'some-app[bot]' }));
  assert.strictEqual(out.run, 'false');
  assert.match(out.skip_reason, /^bot actor some-app\[bot\]/);
});

test('existing skip reasons win over the bot-actor skip', () => {
  assert.match(decide(event({ author: 'renovate[bot]', actor: 'renovate[bot]' })).skip_reason, /skip_authors/);
  assert.match(decide(event({ headRepo: 'mallory/widgets', actor: 'claude[bot]' })).skip_reason, /fork/);
  assert.match(decide(event({ draft: true, actor: 'claude[bot]' })).skip_reason, /draft/);
});

test('a bot actor never reaches the cap check or raises the cap notice', () => {
  const out = decide(event({ action: 'synchronize', actor: 'claude[bot]' }), { config: CAP_CONFIG, reviews: agentReviews(9) });
  assert.strictEqual(out.run, 'false');
  assert.strictEqual(out.cap_reached, undefined);
  assert.deepStrictEqual(out.ghCalls, []);
});

test('without GITHUB_ACTOR the actor check is not made', () => {
  assert.strictEqual(decide(event({ actor: 'claude[bot]' }), { env: { GITHUB_ACTOR: '' } }).run, 'true');
});

test('pull_request_target is never reviewed', () => {
  const out = decide(event(), { eventName: 'pull_request_target' });
  assert.strictEqual(out.run, 'false');
  assert.match(out.skip_reason, /only pull_request/);
});

test('max_auto_reviews unset: no limit and the reviews are never listed', () => {
  const out = decide(event(), { reviews: agentReviews(50) });
  assert.strictEqual(out.run, 'true');
  assert.deepStrictEqual(out.ghCalls, []);
  assert.strictEqual(out.cap_reached, undefined);
});

test('max_auto_reviews: below the cap the review runs', () => {
  const out = decide(event(), { config: CAP_CONFIG, reviews: agentReviews(2) });
  assert.strictEqual(out.run, 'true');
  assert.strictEqual(out.cap_reached, undefined);
  assert.match(out.ghCalls[0], /repos\/acme\/widgets\/pulls\/7\/reviews/);
});

test('max_auto_reviews: at the cap the run is skipped and flagged', () => {
  const out = decide(event(), { config: CAP_CONFIG, reviews: agentReviews(3) });
  assert.strictEqual(out.run, 'false');
  assert.strictEqual(out.skip_reason, 'auto-review cap reached (3/3)');
  assert.strictEqual(out.cap_reached, 'true');
  assert.strictEqual(out.review_count, '3');
});

test('max_auto_reviews: above the cap the run is skipped too', () => {
  const out = decide(event(), { config: CAP_CONFIG, reviews: agentReviews(5) });
  assert.strictEqual(out.run, 'false');
  assert.strictEqual(out.skip_reason, 'auto-review cap reached (5/3)');
  assert.strictEqual(out.review_count, '5');
});

test('max_auto_reviews: only github-actions[bot] reviews with the marker are counted', () => {
  const out = decide(event(), { config: CAP_CONFIG, reviews: agentReviews(2) });
  assert.strictEqual(out.run, 'true', 'two real reviews plus three look-alikes stay under a cap of 3');
});

test('max_auto_reviews: an approval posted by a GitHub App (approval_app_vault_path) counts', () => {
  // With approval_app_vault_path the approving review comes from the App, not from
  // github-actions[bot]. It carries the same marker and must use up the budget too.
  const app = { id: 50, user: { login: 'camunda-pr-review-agent[bot]', type: 'Bot' }, body: `Summary\n${MARKER}\n` };
  const out = decide(event(), { config: CAP_CONFIG, reviews: [...agentReviews(2), app] });
  assert.strictEqual(out.run, 'false');
  assert.strictEqual(out.review_count, '3');
});

test('max_auto_reviews: a human account that quotes the marker never counts', () => {
  const human = { id: 51, user: { login: 'mallory', type: 'User' }, body: `Summary\n${MARKER}\n` };
  const out = decide(event(), { config: CAP_CONFIG, reviews: [...agentReviews(2), human] });
  assert.strictEqual(out.run, 'true');
});

test('max_auto_reviews: a labeled event for the opt-in label bypasses the cap', () => {
  const out = decide(event({ action: 'labeled', label: 'ai-review', labels: ['ai-review'] }), { config: CAP_CONFIG, reviews: agentReviews(9) });
  assert.strictEqual(out.run, 'true');
  assert.strictEqual(out.cap_reached, undefined);
  assert.deepStrictEqual(out.ghCalls, []);
});

test('max_auto_reviews: an Actions re-run bypasses the cap', () => {
  const out = decide(event(), { config: CAP_CONFIG, reviews: agentReviews(9), env: { GITHUB_RUN_ATTEMPT: '2' } });
  assert.strictEqual(out.run, 'true');
  assert.strictEqual(out.cap_reached, undefined);
});

test('max_auto_reviews: events that are skipped anyway do not raise the cap notice', () => {
  const out = decide(event({ headRepo: 'mallory/widgets' }), { config: CAP_CONFIG, reviews: agentReviews(9) });
  assert.strictEqual(out.run, 'false');
  assert.match(out.skip_reason, /fork/);
  assert.strictEqual(out.cap_reached, undefined);
});

test('max_auto_reviews: if the reviews cannot be listed the review still runs, with a warning', () => {
  const out = decide(event(), { config: CAP_CONFIG, ghFails: true });
  assert.strictEqual(out.run, 'true');
  assert.strictEqual(out.cap_reached, undefined);
  assert.match(out.stderr, /not enforced/);
});

// Per-config caps. Two configs in one repository (two teams) each get their own
// budget: a review counts only for the config named in its marker.
const marker = (config) => `<!-- ai-review verdict=NEEDS_HUMAN escalation_type=POLICY confidence=0.90 shadow=true${config ? ` config=${config}` : ''} -->`;
const botReview = (id, config, extra = '') => ({ id, user: { login: 'github-actions[bot]' }, body: `Summary${extra}\n${marker(config)}\n` });

test('max_auto_reviews: reviews of another config do not count against this config', () => {
  const reviews = [botReview(1, 'tasklist'), botReview(2, 'tasklist'), botReview(3, 'tasklist'), botReview(4, 'operate-admin')];
  const out = decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'operate-admin' } });
  assert.strictEqual(out.run, 'true', '1 of 3 own reviews');
  assert.strictEqual(out.cap_reached, undefined);
  const other = decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'tasklist' } });
  assert.strictEqual(other.run, 'false', '3 of 3 own reviews');
  assert.strictEqual(other.review_count, '3');
  assert.strictEqual(other.skip_reason, 'auto-review cap reached (3/3)');
});

test('max_auto_reviews: two configs with 3 reviews each, only own reviews are counted', () => {
  // The W47 shape: both pods reviewed the same PR. Neither is at its cap of 4.
  const reviews = [1, 2, 3].flatMap((i) => [botReview(i, 'tasklist'), botReview(i + 10, 'operate-admin')]);
  const { file: cap4 } = resolveConfig(`${MINIMAL_CONFIG}\ntriggers:\n  max_auto_reviews: 4\n`);
  for (const name of ['tasklist', 'operate-admin']) {
    assert.strictEqual(decide(event(), { config: cap4, reviews, env: { CONFIG_NAME: name } }).run, 'true', name);
  }
});

test('max_auto_reviews: a legacy marker without config= counts toward every config', () => {
  const reviews = [botReview(1, ''), botReview(2, ''), botReview(3, 'tasklist')];
  const a = decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'tasklist' } });
  assert.strictEqual(a.run, 'false');
  assert.strictEqual(a.review_count, '3');
  const b = decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'operate-admin' } });
  assert.strictEqual(b.run, 'true', '2 legacy reviews, none of its own');
  const c = decide(event(), { config: CAP_CONFIG, reviews: [...reviews, botReview(4, 'operate-admin')], env: { CONFIG_NAME: 'operate-admin' } });
  assert.strictEqual(c.run, 'false', '2 legacy + 1 own');
  assert.strictEqual(c.review_count, '3');
});

test('max_auto_reviews: config= is read by name, wherever it sits in the marker', () => {
  const reordered = { id: 1, user: { login: 'github-actions[bot]' }, body: '<!-- ai-review verdict=NEEDS_HUMAN config=tasklist shadow=true -->' };
  const reviews = [reordered, reordered, reordered];
  assert.strictEqual(decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'tasklist' } }).run, 'false');
  assert.strictEqual(decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'operate-admin' } }).run, 'true');
});

test('max_auto_reviews: a config name that is a prefix of another is not confused with it', () => {
  const reviews = [botReview(1, 'app'), botReview(2, 'app'), botReview(3, 'app')];
  assert.strictEqual(decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'app-integrations' } }).run, 'true');
  assert.strictEqual(decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'app' } }).run, 'false');
});

test('max_auto_reviews: the last marker in the body decides the config', () => {
  // The agent cannot forge a marker (its text is escaped), but a stray earlier
  // marker-like string must not win over the trusted one on the last line.
  const body = `quote: <!-- ai-review verdict=NEEDS_HUMAN config=tasklist -->\n${marker('operate-admin')}\n`;
  const reviews = [1, 2, 3].map((id) => ({ id, user: { login: 'github-actions[bot]' }, body }));
  assert.strictEqual(decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'tasklist' } }).run, 'true');
  assert.strictEqual(decide(event(), { config: CAP_CONFIG, reviews, env: { CONFIG_NAME: 'operate-admin' } }).run, 'false');
});

test('max_auto_reviews: without CONFIG_NAME every review counts, as before', () => {
  const reviews = [botReview(1, 'tasklist'), botReview(2, 'operate-admin'), botReview(3, '')];
  const out = decide(event(), { config: CAP_CONFIG, reviews });
  assert.strictEqual(out.run, 'false');
  assert.strictEqual(out.review_count, '3');
});
