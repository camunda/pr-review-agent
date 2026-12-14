---
name: local-review
description: Runs the pr-review-agent review bot on the local changes of the current branch before a pull request exists, with the same prompt, rubric, review skills and escalation gate that CI uses for this repository, and shows the summary the bot would post. Use when the user asks to "review my changes like the bot", for a "local review" or "pre-PR review", or to "check before I open a PR".
---

# Local pr-review-agent review

The review runs in a separate, isolated Claude session started by a script.
Do not review the code yourself, and do not add your own findings to its result.

## Run it

1. Run the launcher with the Bash tool, **in the background** (a review can take
   longer than 10 minutes), and pass the user's options through unchanged:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/bootstrap.sh" <options>
   ```

   Options: `--agent-dir PATH` (use a local pr-review-agent checkout instead of
   the pinned commit), `--ref REF` (a pr-review-agent branch, tag or SHA),
   `--config NAME`, `--base BRANCH`, `--description FILE`, `--model MODEL`
   (overrides the config's `agent.model`; the header then says the run
   differs from CI).

2. Wait for it to finish, then act on the exit code:

   | Exit | What to do |
   |---|---|
   | 0 | Show stdout to the user exactly as printed. |
   | 10 | stdout lists `config=<name> workflow=<file>` lines. Ask the user which config, then run again with `--config <name>`. |
   | 11, 12, 13, 14 | Show the message from stderr. It names the fix. |
   | 1, 2 | Show stderr. |

3. After a review (exit 0) with ❌ or ❓ findings, offer to fix them. Fixing is
   normal work in this session. After fixes, offer to run the review again.

## Never

- Post anything to GitHub, add labels, or open a pull request as part of this skill.
- Change `ai-review/` files; they are the review's output.
