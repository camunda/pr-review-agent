// Tests for ai-review-api-error.sh: it reports the status code and error type of
// a failed Anthropic API call from the session transcript, with a fixed hint
// per type, and never echoes free text from the transcript or fails.

const { test } = require('node:test');
const assert = require('node:assert');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { ROOT, runScript, tmpdir } = require('./helpers');

const INIT = { type: 'system', subtype: 'init', model: 'claude-opus-5-5', claude_code_version: '2.1.329' };

/** A result entry of a session that failed at the API. */
function failed(status, type, result = 'Invalid API key · Fix external API key') {
  return { type: 'result', subtype: 'success', is_error: true, api_error_status: status, api_error_type: type, result };
}

/**
 * Write `content` as the transcript (undefined: no file) and run the script.
 * Returns { stdout, summary }.
 */
function run(content, env = {}) {
  const dir = tmpdir('api-error');
  let file = '';
  if (content !== undefined) {
    file = path.join(dir, 'execution.json');
    fs.writeFileSync(file, typeof content === 'string' ? content : JSON.stringify(content));
  }
  const summary = path.join(dir, 'summary.md');
  fs.writeFileSync(summary, '');
  const res = runScript('ai-review-api-error.sh', {
    cwd: dir, env: { EXECUTION_FILE: file, GITHUB_STEP_SUMMARY: summary, LOCAL_REVIEW: '', ...env },
  });
  assert.strictEqual(res.status, 0, res.stderr);
  return { stdout: res.stdout, summary: fs.readFileSync(summary, 'utf8') };
}

/** The `::error::` lines of the output. */
const errors = (stdout) => stdout.split('\n').filter((l) => l.startsWith('::error::'));

test('authentication_error: one error line with status, type and the Vault hint, also in the summary', () => {
  const { stdout, summary } = run([INIT, { type: 'assistant', message: {} }, failed(401, 'authentication_error')]);
  const lines = errors(stdout);
  assert.deepStrictEqual(lines, [
    '::error::Anthropic API call failed: 401 authentication_error. Check the API key at the configured Vault path '
      + '(vault.anthropic_api_key.path in the team config), and replace it if it is invalid or revoked.',
  ]);
  assert.ok(summary.includes(lines[0].slice('::error::'.length)), summary);
});

const HINTS = {
  authentication_error: /Check the API key at the configured Vault path/,
  permission_error: /no access to this workspace or model/,
  not_found_error: /Check the model name \(agent\.model\)/,
  invalid_request_error: /rejected the request.*see the session transcript artifact \(ai-review-session\)/,
  rate_limit_error: /rate limit\. Retry later with "Re-run all jobs"\./,
  overloaded_error: /overloaded\. Retry later with "Re-run all jobs"\./,
  api_error: /internal error\. Retry later with "Re-run all jobs"\./,
};
const STATUS = {
  authentication_error: 401, permission_error: 403, not_found_error: 404, invalid_request_error: 400,
  rate_limit_error: 429, overloaded_error: 529, api_error: 500,
};

for (const [type, hint] of Object.entries(HINTS)) {
  test(`${type}: a fixed hint for the known type`, () => {
    const lines = errors(run([failed(STATUS[type], type)]).stdout);
    assert.strictEqual(lines.length, 1, lines.join('\n'));
    assert.ok(lines[0].startsWith(`::error::Anthropic API call failed: ${STATUS[type]} ${type}. `), lines[0]);
    assert.match(lines[0], hint);
  });
}

test('an unknown type: status and type with the generic hint', () => {
  const lines = errors(run([failed(402, 'billing_error')]).stdout);
  assert.deepStrictEqual(lines, [
    '::error::Anthropic API call failed: 402 billing_error. For details, see the session transcript artifact (ai-review-session).',
  ]);
});

test('a status as a string is accepted; only the type is shown when the status is missing', () => {
  assert.match(errors(run([failed('401', 'authentication_error')]).stdout)[0], /failed: 401 authentication_error\./);
  const r = failed(null, 'overloaded_error');
  delete r.api_error_status;
  assert.match(errors(run([r]).stdout)[0], /failed: overloaded_error\. The Anthropic API is overloaded/);
});

test('is_error without API fields: a generic error line', () => {
  const lines = errors(run([{ type: 'result', subtype: 'error_during_execution', is_error: true, result: 'boom' }]).stdout);
  assert.deepStrictEqual(lines, [
    '::error::The agent session ended with an error, with no API error status in the transcript. '
      + 'For details, see the session transcript artifact (ai-review-session).',
  ]);
});

test('never echoes free text: no `result` text, and invalid status or type values are dropped', () => {
  const evil = failed('401::warning::x', 'auth\n::error::injected', '::error::from the model ghs_secret');
  const { stdout, summary } = run([evil]);
  for (const out of [stdout, summary]) {
    assert.ok(!out.includes('injected'), out);
    assert.ok(!out.includes('from the model'), out);
    assert.ok(!out.includes('ghs_secret'), out);
    assert.ok(!out.includes('::warning::'), out);
  }
  assert.deepStrictEqual(errors(stdout), [
    '::error::The agent session ended with an error, with no API error status in the transcript. '
      + 'For details, see the session transcript artifact (ai-review-session).',
  ]);
  // An uppercase or over-long type fails the pattern too.
  assert.match(errors(run([failed(401, 'Authentication_Error')]).stdout)[0], /^::error::Anthropic API call failed: 401\. For details/);
  assert.match(errors(run([failed(401, 'a'.repeat(65))]).stdout)[0], /^::error::Anthropic API call failed: 401\. For details/);
});

test('reads the LAST result entry', () => {
  const ok = { type: 'result', subtype: 'success', is_error: false, result: 'done' };
  assert.deepStrictEqual(errors(run([failed(401, 'authentication_error'), ok]).stdout), []);
  assert.strictEqual(errors(run([ok, failed(429, 'rate_limit_error')]).stdout).length, 1);
});

test('no error: is_error false, no result entry, a missing, empty or broken transcript', () => {
  const cases = [
    [INIT, { type: 'result', is_error: false, total_cost_usd: 0.5 }],
    [INIT, { type: 'assistant', message: {} }],
    undefined,
    '',
    '[{"type":"result","is_error":true',
    '"just a string"',
  ];
  for (const c of cases) {
    const { stdout, summary } = run(c);
    assert.deepStrictEqual(errors(stdout), [], `case ${JSON.stringify(c)}: ${stdout}`);
    assert.strictEqual(summary, '');
  }
});

test('a symlinked transcript is not read', () => {
  const dir = tmpdir('api-error-link');
  const real = path.join(dir, 'real.json');
  fs.writeFileSync(real, JSON.stringify([failed(401, 'authentication_error')]));
  const link = path.join(dir, 'link.json');
  fs.symlinkSync(real, link);
  const res = runScript('ai-review-api-error.sh', { cwd: dir, env: { EXECUTION_FILE: link } });
  assert.strictEqual(res.status, 0);
  assert.deepStrictEqual(errors(res.stdout), []);
});

test('a JSON stream (local review transcript) works too', () => {
  const stream = `${JSON.stringify(INIT)}\n${JSON.stringify(failed(401, 'authentication_error'))}\n`;
  assert.strictEqual(errors(run(stream).stdout).length, 1);
});

test('LOCAL_REVIEW=true: plain text with local hints, no workflow command, no summary', () => {
  const { stdout, summary } = run([failed(401, 'authentication_error')], { LOCAL_REVIEW: 'true' });
  assert.strictEqual(stdout,
    'Anthropic API call failed: 401 authentication_error. '
    + 'Check the API key or the login that Claude Code uses (ANTHROPIC_API_KEY, or claude /login).\n');
  assert.strictEqual(summary, '');
  assert.match(run([failed(429, 'rate_limit_error')], { LOCAL_REVIEW: 'true' }).stdout, /Run the local review again later\./);
  assert.match(run([failed(402, 'billing_error')], { LOCAL_REVIEW: 'true' }).stdout, /see ai-review\/transcript\.jsonl\./);
  // Nothing at all when there is no error.
  assert.strictEqual(run([{ type: 'result', is_error: false }], { LOCAL_REVIEW: 'true' }).stdout, '');
  assert.strictEqual(run(undefined, { LOCAL_REVIEW: 'true' }).stdout, '');
});

// ---------------------------------------------------------------------------
// Workflow wiring
// ---------------------------------------------------------------------------

const WORKFLOW = path.join(ROOT, '.github', 'workflows', 'pr-review.yml');
const yq = (expr) => JSON.parse(execFileSync('yq', ['-o=json', expr, WORKFLOW], { encoding: 'utf8' }));

test('workflow: the review job reports the API error from the masked transcript and never fails on it', () => {
  const steps = yq('.jobs.review.steps');
  const claude = steps.findIndex((s) => s.id === 'claude');
  const clear = steps.findIndex((s) => (s.run || '') === 'rm -rf .trusted-agent');
  const mask = steps.findIndex((s) => (s.run || '') === 'bash .trusted-agent/scripts/ai-review-mask-session.sh');
  const report = steps.findIndex((s) => (s.run || '') === 'bash .trusted-agent/scripts/ai-review-api-error.sh');
  assert.ok(claude >= 0 && clear > claude && mask > clear, 'the trusted bundle is fresh before the mask step');
  assert.ok(report > mask, 'the report step runs after the transcript mask step');
  const step = steps[report];
  assert.strictEqual(step.if, 'always()');
  assert.strictEqual(step['continue-on-error'], true);
  // The masked copy, never the raw execution_file, and no secrets.
  assert.deepStrictEqual(step.env, { EXECUTION_FILE: '${{ env.SESSION_MASKED_FILE }}' });
});
