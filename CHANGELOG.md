# Changelog

## [2.2.1](https://github.com/camunda/pr-review-agent/compare/v2.2.0...v2.2.1) (2026-12-19)


### Bug Fixes

* show the Anthropic API error in the job log when the agent call fails ([#62](https://github.com/camunda/pr-review-agent/issues/62)) ([ae2e61f](https://github.com/camunda/pr-review-agent/commit/ae2e61f0cdc881bf36d79ea363eec765dd805af0))


### Dependencies

* update anthropics/claude-code-action action to v1.0.298 ([#68](https://github.com/camunda/pr-review-agent/issues/68)) ([ffb5859](https://github.com/camunda/pr-review-agent/commit/ffb58594eb55f1a56732a81aa1e37ec2b8e24197))

## [2.2.0](https://github.com/camunda/pr-review-agent/compare/v2.1.0...v2.2.0) (2026-12-15)


### Features

* run the review on local changes before a PR exists ([#59](https://github.com/camunda/pr-review-agent/issues/59)) ([6dda813](https://github.com/camunda/pr-review-agent/commit/6dda813e01eefc376ec6bd9b5954c9f500ef0d4c))


### Dependencies

* update anthropics/claude-code-action action to v1.0.296 ([#56](https://github.com/camunda/pr-review-agent/issues/56)) ([4b2310b](https://github.com/camunda/pr-review-agent/commit/4b2310b46bd9345d4be153833deadd8ff339408d))

## [2.1.0](https://github.com/camunda/pr-review-agent/compare/v2.0.0...v2.1.0) (2026-12-07)


### Features

* show a checklist of what blocks auto-approval in the review summary ([#46](https://github.com/camunda/pr-review-agent/issues/46)) ([ad9aa5c](https://github.com/camunda/pr-review-agent/commit/ad9aa5cab96b7c4d3219d152ca60ee5c3691d896))


### Bug Fixes

* remove the harden-runner egress firewall from the review job ([#54](https://github.com/camunda/pr-review-agent/issues/54)) ([82e1745](https://github.com/camunda/pr-review-agent/commit/82e17454651e5ff56a2b88d073eaf840987e2516))


### Dependencies

* update anthropics/claude-code-action action to v1.0.292 ([#47](https://github.com/camunda/pr-review-agent/issues/47)) ([6cc7516](https://github.com/camunda/pr-review-agent/commit/6cc7516676cb182fe8f79e3ab8a28ce8b9eb74cb))
* update anthropics/claude-code-action action to v1.0.293 ([#51](https://github.com/camunda/pr-review-agent/issues/51)) ([89bbbdf](https://github.com/camunda/pr-review-agent/commit/89bbbdff82f588e323b6b0f04486c41bb73b12bc))
* update anthropics/claude-code-action action to v1.0.294 ([#52](https://github.com/camunda/pr-review-agent/issues/52)) ([0541d1f](https://github.com/camunda/pr-review-agent/commit/0541d1f1971bcc225a1aaafeebf6ae68e970591b))
* update dependency camunda/infra-global-github-actions/vault-wrapped-secrets to v1.0.3 ([#49](https://github.com/camunda/pr-review-agent/issues/49)) ([189c270](https://github.com/camunda/pr-review-agent/commit/189c27034c98bd9408f087324a762fab99d1bc51))
* update step-security/harden-runner action to v2.24.0 ([#50](https://github.com/camunda/pr-review-agent/issues/50)) ([d8d74e4](https://github.com/camunda/pr-review-agent/commit/d8d74e44352795ebd88ba78c85cd59c84f7e2186))

## [2.0.0](https://github.com/camunda/pr-review-agent/compare/v1.0.2...v2.0.0) (2026-12-03)


### ⚠ BREAKING CHANGES

* the `VAULT_ROLE_ID` and `VAULT_SECRET_ID` secrets are removed and `vault_auth_method` accepts only `jwt`. Callers stop passing the two AppRole secrets.
* the `vault_auth_method` input now defaults to `jwt`. Callers that still log in with AppRole set `vault_auth_method: approle`.

### Features

* default vault_auth_method to jwt ([#38](https://github.com/camunda/pr-review-agent/issues/38)) ([8f1b046](https://github.com/camunda/pr-review-agent/commit/8f1b046a9733072751f9e6fc08d656e09e6e95d7))
* remove the AppRole Vault login ([#43](https://github.com/camunda/pr-review-agent/issues/43)) ([faf0cde](https://github.com/camunda/pr-review-agent/commit/faf0cde534ad9dabc5230ca4efcdff0b9062244c))
* show the review model and cost in the review comment ([#41](https://github.com/camunda/pr-review-agent/issues/41)) ([65c85f6](https://github.com/camunda/pr-review-agent/commit/65c85f6c4045ff4a53de3ddeffbd6d57da5b2a4a))


### Bug Fixes

* skip the review when a bot that is not in allowed_bots triggers the run ([#37](https://github.com/camunda/pr-review-agent/issues/37)) ([4caf7de](https://github.com/camunda/pr-review-agent/commit/4caf7de55bd31b4cc233f7702ee4a1e342752691))


### Dependencies

* update anthropics/claude-code-action action to v1.0.289 ([#33](https://github.com/camunda/pr-review-agent/issues/33)) ([75a31fb](https://github.com/camunda/pr-review-agent/commit/75a31fbc1dcc65558ac4376a354e9b3954bfddc4))
* update anthropics/claude-code-action action to v1.0.290 ([#35](https://github.com/camunda/pr-review-agent/issues/35)) ([5f18f24](https://github.com/camunda/pr-review-agent/commit/5f18f24d68f10db918e957125c0720f4b655dfa6))
* update dependency camunda/infra-global-github-actions/vault-wrapped-secrets to v1.0.2 ([#36](https://github.com/camunda/pr-review-agent/issues/36)) ([0856c66](https://github.com/camunda/pr-review-agent/commit/0856c661c9158c86b714fbe023329205eb79b70f))

## [1.0.2](https://github.com/camunda/pr-review-agent/compare/v1.0.1...v1.0.2) (2026-11-27)


### Bug Fixes

* stop the reviewer from posting praise as a 💭 musing ([#30](https://github.com/camunda/pr-review-agent/issues/30)) ([ea2eb09](https://github.com/camunda/pr-review-agent/commit/ea2eb0961e57479b9122dfb0a5ccc4783f1e5e49))

## [1.0.1](https://github.com/camunda/pr-review-agent/compare/v1.0.0...v1.0.1) (2026-11-26)


### Bug Fixes

* count the review cap per config, using config= in the review marker ([#24](https://github.com/camunda/pr-review-agent/issues/24)) ([5ffeace](https://github.com/camunda/pr-review-agent/commit/5ffeace76e948d12e3dc65a04ee9b454597a0a25))
* fall back to the default branch when the rubric is missing at the PR base ([#25](https://github.com/camunda/pr-review-agent/issues/25)) ([fc7439b](https://github.com/camunda/pr-review-agent/commit/fc7439bbe0f8b794c671763f704827f6e7d9f4ec))
* name the config in the review-cap notice ([#27](https://github.com/camunda/pr-review-agent/issues/27)) ([d33de78](https://github.com/camunda/pr-review-agent/commit/d33de78b0109ff1090173f9f0c36592876fe6b06))
* pin the review agent's session to the default permission mode ([#18](https://github.com/camunda/pr-review-agent/issues/18)) ([3f0aaa5](https://github.com/camunda/pr-review-agent/commit/3f0aaa55e999ebadf749b542a741c9295f834ea4))


### Dependencies

* update anthropics/claude-code-action action to v1.0.284 ([#21](https://github.com/camunda/pr-review-agent/issues/21)) ([295483e](https://github.com/camunda/pr-review-agent/commit/295483e243b46b535c20ef278fc01d4ccd427e07))
* update step-security/harden-runner action to v2.23.0 ([#22](https://github.com/camunda/pr-review-agent/issues/22)) ([23aa01b](https://github.com/camunda/pr-review-agent/commit/23aa01bcfecba0758e8f472b5e1f448e74a361c6))

## 1.0.0 (2026-11-18)


### Features

* add opt-in cap on automatic reviews per PR ([28ddf69](https://github.com/camunda/pr-review-agent/commit/28ddf6918c6742e26986990fb5eddbb963fb66d9))
* add opt-in cap on automatic reviews per PR ([7d23a3c](https://github.com/camunda/pr-review-agent/commit/7d23a3c985fbe69d8f15052f8bcdbe1633e554e4))
* harden the review job for public repositories ([#7](https://github.com/camunda/pr-review-agent/issues/7)) ([649c5af](https://github.com/camunda/pr-review-agent/commit/649c5afeaf4da3f81a9aa7c9fb13b4ad878a8d47))


### Bug Fixes

* **examples:** keep unrelated label events from cancelling reviews ([6f03e49](https://github.com/camunda/pr-review-agent/commit/6f03e49828b1b6bd1c64f91378c78f8685ed3bd3))
* make the review-cap notice job best effort and one per PR ([b348a44](https://github.com/camunda/pr-review-agent/commit/b348a44d9a8c100e10612719c5ca7e334a451c35))
