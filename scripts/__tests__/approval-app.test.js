// Tests the optional approval App (`approval_app_vault_path`) in pr-review.yml.
//
// With the input set, the decide job reads the App's key from Vault, mints an
// installation token scoped to pull-requests: write, and submits the approval
// with it. The steps must run only when an approval is due, and the review job
// (the agent, PR code) must still never get `id-token: write`.

const { test } = require('node:test');
const assert = require('node:assert');
const { execFileSync } = require('node:child_process');
const path = require('node:path');

const WORKFLOW = path.resolve(__dirname, '..', '..', '.github', 'workflows', 'pr-review.yml');

const yq = (expr) => execFileSync('yq', ['-o=json', expr, WORKFLOW], { encoding: 'utf8' });
const json = (expr) => JSON.parse(yq(expr));
const step = (id) => json(`.jobs.decide.steps[] | select(.id == "${id}")`);
const APPROVE_IF = json('.jobs.decide.steps[] | select(.name | test("^Approve")) | .if');

test('approval_app_vault_path is an optional input that defaults to empty', () => {
  const input = json('.on.workflow_call.inputs.approval_app_vault_path');
  assert.strictEqual(input.type, 'string');
  assert.strictEqual(input.required, false);
  assert.strictEqual(input.default, '');
});

test('only the config and decide jobs can mint OIDC tokens', () => {
  const perms = json('.jobs | map_values(.permissions["id-token"] // "none")');
  const withOidc = Object.keys(perms).filter((job) => perms[job] === 'write').sort();
  assert.deepStrictEqual(withOidc, ['config', 'decide']);
});

test('the App steps run only when the input is set and an approval is due', () => {
  for (const id of ['approval-app-check', 'approval-app-secrets', 'approval-app-token']) {
    const cond = step(id).if;
    assert.ok(cond.includes("inputs.approval_app_vault_path != ''"), `${id}: ${cond}`);
    assert.ok(cond.includes(APPROVE_IF), `${id} must repeat the approve step's condition: ${cond}`);
  }
});

test('the Vault step reads only the App client id and private key from the given path', () => {
  const { with: w } = step('approval-app-secrets');
  assert.strictEqual(w.method, 'jwt');
  assert.strictEqual(w.exportEnv, false);
  const lines = w.secrets.split(';').map((l) => l.trim()).filter(Boolean);
  assert.deepStrictEqual(lines, [
    '${{ inputs.approval_app_vault_path }} GITHUB_APP_CLIENT_ID | APP_CLIENT_ID',
    '${{ inputs.approval_app_vault_path }} GITHUB_APP_PRIVATE_KEY | APP_PRIVATE_KEY',
  ]);
});

test('the App token is scoped to pull-requests: write and nothing else', () => {
  const { uses, with: w } = step('approval-app-token');
  assert.match(uses, /^actions\/create-github-app-token@[0-9a-f]{40}$/);
  const pin = yq('.jobs.decide.steps[] | select(.id == "approval-app-token") | .uses | line_comment').trim();
  assert.match(pin, /^"?v\d+\.\d+\.\d+"?$/, 'pinned with the full version as a comment');
  const scopes = Object.keys(w).filter((k) => k.startsWith('permission-'));
  assert.deepStrictEqual(scopes, ['permission-pull-requests']);
  assert.strictEqual(w['permission-pull-requests'], 'write');
});

test('the approve step submits with the App token, and falls back to GITHUB_TOKEN without it', () => {
  const env = json('.jobs.decide.steps[] | select(.name | test("^Approve")) | .env');
  assert.strictEqual(env.APPROVE_TOKEN, '${{ steps.approval-app-token.outputs.token }}');
  assert.strictEqual(json('.jobs.decide.env.GH_TOKEN'), '${{ github.token }}');
});
