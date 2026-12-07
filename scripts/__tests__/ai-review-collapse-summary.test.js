// Tests that ai-review-compute-verdict.sh folds the summary detail into a
// collapsed <details> so each review keeps a small default footprint, while the
// verdict headline stays visible and the trusted marker stays in its own file
// (so the post step can keep it as the LAST line of the review body).
//
// Posting behaviour is covered by ai-review-post-summary-as-review.test.js.
//
// The script is executed as a subprocess so the test exercises the real
// bash/jq logic, not a reimplementation.

const { test } = require('node:test');
const assert = require('node:assert');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const SCRIPTS = path.resolve(__dirname, '..');
const COMPUTE = path.join(SCRIPTS, 'ai-review-compute-verdict.sh');

const ZWSP = '\u200b';

const baseVerdict = (overrides = {}) => ({
  verdict: 'NEEDS_HUMAN',
  escalation_type: 'POLICY',
  escalation_paths: ['restapi/db/foo.sql'],
  confidence: '0.90',
  reason: 'touches the db',
  test_coverage: 'PASS',
  test_coverage_note: 'covered',
  inline_findings: [],
  findings_markdown: 'A non-line finding.',
  ...overrides,
});

/** Run ai-review-compute-verdict.sh in a throwaway dir and return its artifacts. */
function compute(verdict, env = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ai-review-collapse-'));
  fs.mkdirSync(path.join(dir, 'ai-review'));
  fs.writeFileSync(path.join(dir, 'ai-review', 'verdict.json'), JSON.stringify(verdict));
  const ghOut = path.join(dir, 'gh_output');
  fs.writeFileSync(ghOut, '');
  execFileSync('bash', [COMPUTE], {
    cwd: dir,
    env: {
      ...process.env,
      GATE_ESCALATE: 'false',
      GATE_REASON: '',
      GATE_MATCH: '',
      SHADOW_MODE: 'true',
      HEAD_SHA: 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef',
      GITHUB_OUTPUT: ghOut,
      ...env,
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  return {
    dir,
    body: fs.readFileSync(path.join(dir, 'body.md'), 'utf8'),
    marker: fs.readFileSync(path.join(dir, 'summary-marker.md'), 'utf8'),
  };
}

test('the details are one collapsed <details>, after the findings that are not shown inline', () => {
  const { body } = compute(baseVerdict());

  assert.strictEqual((body.match(/<details>/g) || []).length, 2, 'the findings section and the details');
  assert.strictEqual((body.match(/<\/details>/g) || []).length, 2);

  // Findings that are not tied to a line have their own section, above the details.
  const findingsIdx = body.indexOf('<summary>💬 Findings that are not shown inline</summary>');
  const detailsIdx = body.indexOf('<summary>Details — ');
  assert.ok(findingsIdx >= 0, 'the findings section is there');
  assert.ok(findingsIdx < detailsIdx, 'the findings come before the details');
  const findings = body.slice(findingsIdx, body.indexOf('</details>', findingsIdx));
  assert.ok(findings.includes('A non-line finding.'));

  // The verdict is visible in the always-shown <summary> line of the details.
  const summaryLine = body.slice(detailsIdx, body.indexOf('</summary>', detailsIdx));
  assert.ok(summaryLine.includes('NEEDS_HUMAN'), 'verdict appears in the visible <summary> line');

  // The bulky detail lives INSIDE the collapsed block.
  const inside = body.slice(detailsIdx, body.indexOf('</details>', detailsIdx));
  assert.ok(inside.includes('**Reason:**'), 'reason is inside the collapsed block');
  assert.ok(!inside.includes('A non-line finding.'), 'the findings are not repeated in the details');
});

test('without findings that are not tied to a line there is no findings section', () => {
  const { body } = compute(baseVerdict({ findings_markdown: '' }));
  assert.strictEqual((body.match(/<details>/g) || []).length, 1, 'only the details');
  assert.ok(!body.includes('not shown inline'));
});

test('"Verification not performed" stays in the details, and the findings are counted', () => {
  const { body } = compute(baseVerdict({
    findings_markdown: '🔧 Rename it.\n\n💭 A thought.\n\n### Verification not performed\n- Tests were not run.',
  }));
  assert.ok(body.includes('<summary>💬 2 findings not shown inline</summary>'));
  const details = body.slice(body.indexOf('<summary>Details — '));
  assert.ok(details.includes('### Verification not performed\n- Tests were not run.'));
  assert.ok(!body.slice(0, body.indexOf('<summary>Details — ')).includes('Verification not performed'));
});

test('the trusted marker stays out of body.md so the post step keeps it last', () => {
  const { body, marker } = compute(baseVerdict());
  assert.ok(!body.includes('<!-- ai-review verdict='), 'marker is not embedded in body.md');
  assert.match(marker.trim(), /^<!-- ai-review verdict=NEEDS_HUMAN .* -->$/);
  // Nothing agent-authored may follow the marker: it is a single trailing line.
  assert.strictEqual(marker.trim().split('\n').length, 1, 'marker is a single line');
});

test('anti-injection neutralisation still holds inside the collapsed block', () => {
  const { body } = compute(
    baseVerdict({ reason: 'ping @org/team and <!-- sneak --> here' }),
  );
  assert.ok(!body.includes('@org/team'), '@mention is neutralised even when collapsed');
  assert.ok(body.includes(`@${ZWSP}org/team`), '@ gets a zero-width space');
  assert.ok(!body.includes('<!-- sneak -->'), 'HTML-comment opener is neutralised');
});

// The marker is machine-read: the usage report parses verdict, escalation_type,
// confidence and shadow by name, and the review cap counts reviews per config.
// `blockers=` follows `shadow=` and `config=` is appended LAST, so those
// parsers keep working.
test('the marker carries the config name as its last attribute', () => {
  const { marker } = compute(baseVerdict(), { CONFIG_NAME: 'operate-admin' });
  assert.strictEqual(
    marker,
    '<!-- ai-review verdict=NEEDS_HUMAN escalation_type=POLICY confidence=0.90 shadow=true blockers=human:1,fixable:0 config=operate-admin -->\n',
  );
  // The pre-config attributes still parse with the regex an older consumer uses.
  const m = marker.match(/^<!-- ai-review verdict=(\S+) escalation_type=(\S+) confidence=(\S+) shadow=(\S+)(?: .*)? -->$/m);
  assert.deepStrictEqual(m.slice(1), ['NEEDS_HUMAN', 'POLICY', '0.90', 'true']);
  // The review cap reads config= as the last attribute.
  assert.match(marker, / config=operate-admin -->$/m);
  assert.ok(marker.indexOf(' blockers=') < marker.indexOf(' config='), 'blockers= comes before config=');
});

test('without a config name the marker ends with the blockers counts', () => {
  const { marker } = compute(baseVerdict(), { CONFIG_NAME: '' });
  assert.strictEqual(marker, '<!-- ai-review verdict=NEEDS_HUMAN escalation_type=POLICY confidence=0.90 shadow=true blockers=human:1,fixable:0 -->\n');
});

test('a config name that is not a valid config name never reaches the marker', () => {
  for (const bad of ['Team', 'a b', 'a-->b', 'a..b', '-x', 'x\ny']) {
    const { marker } = compute(baseVerdict(), { CONFIG_NAME: bad });
    assert.ok(!marker.includes('config='), `'${bad}' is left out`);
    assert.strictEqual(marker.trim().split('\n').length, 1, 'marker stays one line');
  }
});
