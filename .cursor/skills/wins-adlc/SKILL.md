---
name: wins-adlc
description: >-
  Opt-in Agent Development Life Cycle workflow with done-check-first gates,
  queue/state management, and a repo-local driver. Use only when the user
  explicitly invokes ADLC, /adlc, adlc init/status/run/verify, done-check-first
  slice automation, or asks to install or operate an ADLC loop.
disable-model-invocation: true
---

# ADLC

Use this skill only when the user explicitly asks for ADLC or an `adlc` subcommand. Do not invoke ADLC automatically for ordinary implementation, bug fix, refactor, or review work.

ADLC is a driver-owned workflow:

1. A slice has a done check.
2. If the check is missing, the configured check-author worker writes it.
3. The driver proves the done check fails on the base branch before build.
4. The driver creates or reuses the slice branch.
5. A worker builds, then the driver runs the done check.
6. A reviewer worker must return `VERDICT: PASS`.
7. The driver pushes and opens or updates a PR.
8. A PR-review worker must return `VERDICT: PASS`; otherwise its findings feed the next build attempt.
9. The driver merges the PR, pulls the base branch, reruns the check, then records evidence and state.

Agents never decide pass/fail. The driver does.

## Commands

Run the repo-local or personal driver:

```bash
~/.cursor/skills/wins-adlc/bin/adlc <command>
```

Main commands:

```bash
adlc init
adlc doctor
adlc status
adlc queue list
adlc queue add <id> <spec> <section> <check> [previous_check]
adlc verify <slice-id>
adlc run <slice-id|next>
adlc run --all
adlc run --all --detach
adlc wait [--timeout MIN]
adlc resume [run-id] [--more-attempts N] [--all] [--detach]
adlc stop <run-id|all>
adlc artifacts <run-id>
```

`adlc init` makes the current git repo ADLC-capable and installs a repo-local copy of this skill under `.cursor/skills/wins-adlc/` unless `--no-skill` is given.

## Guardrails

- Treat the driver as the authority.
- Do not hand-edit `.wins-adlc/state.tsv` unless the user explicitly asks.
- Do not mark a slice done because an agent says it is done.
- Do not let a builder edit done checks, specs, or frozen fixtures.
- Do not run long ADLC workers in the chat foreground. Use detached/cloud execution when configured.
- If a command reports `STOPPED`, summarize the stop reason and evidence path.
- Use `adlc run --all --detach` for unattended queue runs. It writes a driver run folder with `pid` and `driver.log`.
- Use `adlc stop all` to request a queue run to stop between slices.
- Before starting a run, run `adlc doctor`. If it warns that cursor agent is not logged in, stop and ask the user to run `cursor agent login` in Terminal.app or iTerm (or set `CURSOR_API_KEY`). Do not start the run until `adlc doctor` reports `OK  worker providers logged in`.
- Workers use `CURSOR_API_KEY` when it is set. When it is not, the driver reads it from the Keychain item `apikey:CURSOR_API_KEY` (what `apikey set CURSOR_API_KEY` stores) and passes it to every worker. A key does not expire or rotate, so it holds where a saved `cursor agent login` can be lost; `adlc doctor` says where the key came from.
- `adlc run` refuses to start when a configured `cursor` worker is not logged in, and the driver re-checks before every slice. A worker that fails with the cursor login error stops the slice instead of using up build attempts. If the user is logged in in their own terminal but the driver still reports this, the driver was started from a sandboxed shell; have the user start it from a real terminal.

## Generic Layout

`adlc init` creates:

```text
.wins-adlc/
  config.json
  slices.tsv
  state.tsv
  ledger.tsv
  REPORT.md
  runs/          # ignored
```

The default driver is intentionally conservative. Without configured worker commands, `adlc run` prepares the run folder and prompt files, then stops before letting an agent build or review.

Configure `.wins-adlc/config.json` to choose workers and models. The four ADLC roles are separate:

- `check_author`: writes a missing done check.
- `plan`: writes the implementation plan.
- `build`: writes code.
- `review`: reviews the diff and must print `VERDICT: PASS`.
- `pr_review`: reviews the created PR before merge and must print `VERDICT: PASS`.

Supported provider names are `claude`, `cursor`, `codex`, `antigravity`, and `command`. `cursor` and `claude` have default commands. For `codex` and `antigravity`, set the matching `provider_commands` entry to the command used in your environment. A provider command can be one command string for all roles, or a map with `check_author`, `plan`, `build`, `review`, or `default`. Explicit `*_command` values still override provider/model selection for that role.

```json
{
  "base_branch": "main",
  "remote": "origin",
  "branch_prefix": "adlc/",
  "attempts": 3,
  "check_author_attempts": 2,
  "worker_timeout_minutes": 120,
  "infra_retry_minutes": [1, 5, 15],
  "min_free_gb": 10,
  "agent_provider": "cursor",
  "check_model": "gemini-4-neon-high",
  "plan_model": "gemini-4-neon-high",
  "review_model": "gemini-4-neon-high",
  "pr_review_model": "gemini-4-neon-high",
  "code_model": "gemini-4-neon-medium",
  "role_workers": {
    "check_author": { "provider": "cursor", "model": "gemini-4-neon-high" },
    "plan": { "provider": "cursor", "model": "gemini-4-neon-high" },
    "build": { "provider": "cursor", "model": "gemini-4-neon-medium" },
    "review": { "provider": "cursor", "model": "gemini-4-neon-high" },
    "pr_review": { "provider": "cursor", "model": "gemini-4-neon-high" }
  },
  "provider_commands": {
    "claude": "claude -p --model \"$ADLC_MODEL\" --output-format json --no-session-persistence < \"$ADLC_PROMPT_FILE\"",
    "cursor": "cursor agent -p --model \"$ADLC_MODEL\" --output-format json --trust --workspace \"$ADLC_ROOT\" \"$(cat \"$ADLC_PROMPT_FILE\")\"",
    "codex": "",
    "antigravity": ""
  },
  "check_author_command": "",
  "plan_command": "",
  "build_command": "",
  "review_command": "",
  "pr_review": true,
  "pr_review_command": "",
  "ship": true,
  "pr_repo": "",
  "pr_base": "",
  "pr_create_command": "",
  "pr_merge_command": "",
  "artifact_retention": "local",
  "detach_via": "launchd",
  "heartbeat_minutes": 5,
  "notify": true,
  "notify_command": "",
  "protect_paths": ["done", "specs"]
}
```

Provider commands receive environment variables including `ADLC_ROOT`, `ADLC_DIR`, `ADLC_RUN_DIR`, `ADLC_SLICE_ID`, `ADLC_SPEC`, `ADLC_SECTION`, `ADLC_CHECK`, `ADLC_PREVIOUS_CHECK`, `ADLC_ATTEMPT`, `ADLC_BRANCH`, `ADLC_BASE_BRANCH`, `ADLC_ROLE`, `ADLC_PROVIDER`, `ADLC_MODEL`, `ADLC_PROMPT_FILE`, prompt file paths, `ADLC_CONTEXT_FILE`, `ADLC_FEEDBACK_FILE`, and `ADLC_PR` for PR review and custom PR commands.

Every provider call appends one row to `.wins-adlc/ledger.tsv` with timestamp, slice, role, provider, model, attempt, exit code, duration, log path and any JSON usage fields the provider reported (`cost_usd`, token counts, turns). Providers that only print text still get duration and exit-code rows. `cursor agent` reports input and output tokens but no cost, so its rows have tokens and an empty `cost_usd`.

## Running From A Chat

Keep the chat free and report when the driver finishes:

1. Run `adlc doctor`; fix any login warning first.
2. Start the driver with `adlc run --all --detach` (or `adlc run <slice> --detach`). On macOS this submits a launchd job, so the driver and its workers run outside the chat's sandbox and survive the chat closing. It refuses to start a second driver in the same repo.
3. Immediately run `adlc wait` as a background shell command (do not block on it: start it with a 0 ms foreground wait). It streams the driver's events and exits when the driver exits. Optionally watch its output for `DONE |STOPPED|CRASH` to post per-slice updates.
4. Tell the user the run started, where to watch (`tail -f .wins-adlc/events.log`), and that you will report when it ends. Then stay available for other work.
5. When the background `adlc wait` finishes, read its last lines and report the `RESULT:` line, slices done, and for a stop the reason and evidence path from `LAST_STOP`. Exit codes: `0` all done, `1` stopped, `3` wait timed out, `4` driver exited without a stop record, `2` no driver was running.

After a stop is fixed, continue with `adlc resume --detach` (add `--all` to carry on with the queue), then `adlc wait` in the background as above.

If the chat was closed or restarted, run `adlc wait` again in the background; it attaches to the running driver (found by pid file, or by any `adlc run` process whose working directory is this repo). Never run `adlc run` without `--detach` in the chat.

## Resuming A Stopped Run

Each slice run keeps `progress.json` in its run folder, recording every step that finished: the fail-first proof, the plan, and for each attempt the build, done check, review and PR review, then the PR, the merge and the final check. `adlc resume` continues the same run folder from the first unfinished step, so finished (and paid) steps are not redone.

```bash
adlc resume                      # the newest stopped run
adlc resume <run-id>             # a named run folder
adlc resume --more-attempts 2    # after "STOPPED after N attempts"
adlc resume --detach             # in the background; follow with adlc wait
adlc resume --all                # then carry on with the rest of the queue
```

- After a stop, fix the cause, then prefer `adlc resume` over `adlc run`. `adlc status` and `.wins-adlc/LAST_STOP` print the exact resume command and the step it continues at. A fresh `adlc run` of the same slice starts a new run, redoes the plan, and stops at the fail-first gate if an earlier build already made the check pass.
- A build that was interrupted is run again as the same attempt. Its uncommitted changes are kept, and the builder is told about them.
- A run that used all its attempts needs `--more-attempts N`. The last feedback is passed to the next build.
- If done checks or specs changed since the run started, resume stops. When the change is the user's own fix, they confirm it with `--accept-protected-changes`. Never add that flag without asking the user.
- Resume does not fetch or move the base branch. It reuses an open PR for the branch and skips the merge when the PR is already merged.
- A run that stopped before its done check was proven to fail has nothing to resume; start it again with `adlc run`.

## Checking Once

Done checks are the slow part of a slice, so the driver avoids running them twice:

- **Fast and full parts.** A check that reads `ADLC_CHECK_MODE` has a fast part (`fast`: the slice's own gates and the tests of what it changes) and a full part (`full`: everything, with the previous check and slow benchmarks). The driver runs the fast part for the fail-first proof and after every build attempt, and the full part once, after the reviewer and PR reviewer pass; if the full part fails, the attempt fails with its log as feedback. A check that does not read the variable runs whole each time, as before. The check-author prompt asks for both parts.
- **Once per version of the code.** A check that passed on a committed tree is not run again on the same tree: the driver records each pass in `.wins-adlc/check-cache.tsv` (tree, check, mode, log) and logs `already passed on this code` instead. Done checks and specs are in the tree, so changing either runs the check again. This skips the check on the base branch after a merge that changed nothing. Set `"check_cache": false` to always run.
- **Workers don't repeat it.** The builder runs the tests of what it changed and at most the fast part; reviewers read the driver's check logs instead of running checks.
- **Shared environment.** `env` in `config.json` is a map of variables every worker and check gets, for example a compile cache (`"RUSTC_WRAPPER": "sccache"`) or a build folder shared between worktrees (`"CARGO_TARGET_DIR": "~/…"`). Only share a build folder when no check hard-codes `target/`.

## Limits, Outages And Preflight

- **Time limit.** Every worker call has a limit: `worker_timeout_minutes` (default 120, `0` for none), or `timeout_minutes` inside a `role_workers` entry for one role. At the limit the driver ends the worker and everything it started, and stops the slice with `ran past the N-minute limit`. Each worker runs in its own process group, and is also ended when the driver itself is stopped.
- **Provider and network errors.** A worker that fails with a connection error, rate limit, overload or 5xx in its last lines is retried after `infra_retry_minutes` (default 1, 5 and 15 minutes). These retries do not use a build attempt. When they run out, the slice stops with `failed N times on a provider or network error, not on the slice`. Each failed try's output is kept as `<log>.infra-N.log`. Set `infra_error_patterns` (a list of regular expressions) to replace the built-in list.
- **Worker says it failed.** A worker that exits 0 but reports `"is_error": true` in its JSON result counts as failed.
- **Preflight.** Before each slice the driver stops, without starting a worker, when free disk is under `min_free_gb` (default 10) or, with `ship` on, when `gh` is missing or not logged in. `adlc doctor` shows the limits, the retry delays, free disk and any preflight warning.

When a run stops for one of these reasons, report it as an environment problem, not a problem with the slice.

## Watching A Run

Every driver step is a timestamped line in `.wins-adlc/events.log` (also in the driver's `driver.log`): driver start, each slice, base sha, branch, every done check with pass/fail and time taken, every worker start and exit with duration, retry reasons, push/PR/merge, and the stop or crash. While a worker runs, a `still running after …` heartbeat is written every `heartbeat_minutes` (default 5), so a quiet log means the driver is gone, not busy. Failed workers log their last three output lines; failed git and `gh` steps include git's error text.

```bash
tail -f .wins-adlc/events.log
```

Every stop, crash, finished queue, and merged slice sends a notification: a macOS notification by default, or `notify_command` if set (it gets `ADLC_NOTIFY_TITLE` and `ADLC_NOTIFY_MESSAGE`; use it for Slack or ntfy). Set `"notify": false` to turn off the macOS notification. The latest stop reason is also written to `.wins-adlc/LAST_STOP`.

`adlc status` shows the last stop, the last ten events, and warns when the latest detached driver is no longer running but left no stop record (killed by SIGKILL, logout, reboot, or a sandbox). When asked about a run, read `adlc status` and `.wins-adlc/events.log` before digging into run folders.

`adlc run --all` runs queued slices one by one until all are done or one slice stops. Between slices it checks `.wins-adlc/STOP`, which `adlc stop all` creates. Unexpected crashes and SIGHUP/SIGTERM/SIGINT write a `STOPPED` file in the active run folder when possible.

If `pr_create_command` or `pr_merge_command` is empty, the driver uses `gh pr create` and `gh pr merge`. A custom `pr_create_command` should write the PR URL to `$ADLC_RUN_DIR/pr-url.txt` when possible.

The existing `adlc-claude-slices` and `adlc-progress` skills are the BIMCraft-specific prototype. This skill is the reusable, repo-generic form.
