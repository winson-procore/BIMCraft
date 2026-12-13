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
9. The driver merges the PR, updates to the merged base branch, reruns the check, then records evidence and state.

With `"worktree": true` all of this happens in a separate checkout kept for ADLC, so the user's own checkout is never switched, pulled or committed to. See "Where The Work Happens".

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

`adlc init` makes the current git repo ADLC-capable and installs a repo-local copy of this skill under `.cursor/skills/wins-adlc/` unless `--no-skill` is given. On a repo that already has a config, it adds new keys (`worktree`, `full_check_every`, …) and leaves models, workers and paths you set unchanged.

## Guardrails

- Treat the driver as the authority.
- Do not hand-edit `.wins-adlc/state.tsv` unless the user explicitly asks.
- Do not mark a slice done because an agent says it is done.
- Do not let a builder edit done checks, specs, or frozen fixtures.
- Do not run long ADLC workers in the chat foreground. Use detached/cloud execution when configured.
- If a command reports `STOPPED`, summarize the stop reason and evidence path.
- Use `adlc run --all --detach` for unattended queue runs. It writes a driver run folder with `pid` and `driver.log`.
- Use `adlc stop all` to stop the live driver (SIGTERM to the Python `adlc run` process, not the launchd wrapper) and to leave a STOP file so a restarted queue does not continue. Resume with `adlc resume`.
- `adlc status` and `adlc doctor` say whether the worktree is on. When it is off, the driver switches branches and commits in the user's checkout: nobody, person or agent, may edit, commit or switch branches there while a run is going. When it is on, leave the ADLC worktree alone instead, and commit and push specs before running their slices.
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
  "worktree": true,
  "worktree_dir": "",
  "worktree_setup": "",
  "check_cache": true,
  "full_check_every": 0,
  "env": {},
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

Provider commands receive environment variables including `ADLC_ROOT` (the checkout the slice is built in: the ADLC worktree, or the repo when the worktree is off), `ADLC_HOME` (the repo the driver was started in), `ADLC_DIR`, `ADLC_RUN_DIR`, `ADLC_SLICE_ID`, `ADLC_SPEC`, `ADLC_SECTION`, `ADLC_CHECK`, `ADLC_PREVIOUS_CHECK`, `ADLC_ATTEMPT`, `ADLC_BRANCH`, `ADLC_BASE_BRANCH`, `ADLC_ROLE`, `ADLC_PROVIDER`, `ADLC_MODEL`, `ADLC_PROMPT_FILE`, prompt file paths, `ADLC_CONTEXT_FILE`, `ADLC_FEEDBACK_FILE`, and `ADLC_PR` for PR review and custom PR commands.

Every provider call appends one row to `.wins-adlc/ledger.tsv` with timestamp, slice, role, provider, model, attempt, exit code, duration, log path and any JSON usage fields the provider reported (`cost_usd`, token counts, turns). Providers that only print text still get duration and exit-code rows. `cursor agent` reports input and output tokens but no cost, so its rows have tokens and an empty `cost_usd`.

## Where The Work Happens

With `"worktree": true` the driver builds every slice in a git worktree of the repo, not in the checkout it was started from. New repos get this from `adlc init`. A config without the key keeps the old behaviour (build in the checkout itself), so a repo that is part-way through a queue does not change until someone sets it.

- **What stays put.** The checkout the driver was started in is only read and written under `.wins-adlc/`: the queue, state, run folders, logs, ledger and check cache. Its branch, its files and its local base branch are not touched, so the user (or another agent) can keep working, committing and switching branches there during a run. Nothing uncommitted there can end up in a slice.
- **Where the worktree is.** `worktree_dir`, default `~/.wins-adlc/worktrees/<repo>-<id>`. There is one per repo and it is reused for every slice, so build output in it stays warm. It is created on the first run. If it is deleted, the next run or resume makes it again; commits are safe on the slice branch, only uncommitted work in it is lost.
- **What it builds on.** Each slice starts from `<remote>/<base_branch>` after a fetch, not from the local base branch. Specs, done checks and code a slice needs must be pushed. The driver stops before any worker runs when the slice's spec or done check exists in the user's checkout but not on the remote base, and logs a note when local base commits are unpushed or the local spec differs.
- **After a merge.** The driver fetches and runs the check on the merged remote base inside the worktree. It does not pull the user's checkout; `git pull` there when convenient.
- **Files that are not in git.** A new worktree has only tracked files. Put whatever else a build needs (an `.env`, downloaded fixtures, `npm ci`) in `worktree_setup`, a shell command run once in a new worktree with `ADLC_ROOT` (the worktree) and `ADLC_HOME` (the repo), for example `"cp \"$ADLC_HOME/.env\" . && npm ci"`. The first build in a new worktree compiles from nothing unless `env` points it at a shared cache or build folder (see "Checking Once").
- **Stops to expect.** The slice branch is checked out in the user's checkout (switch that checkout to another branch); the worktree has uncommitted changes left by an interrupted run (`adlc resume`, or discard them with the command in the message); `worktree_dir` is a folder that is not this repo's worktree.
- **Resume** continues in the mode the run started in, whatever the config says now. A resumed **queue** does pick up the current `full_check_every`: if the slice has not already started its full check, it defers the chain the way the config says now.
- One driver per repo still runs one slice at a time. The worktree keeps the driver and the user apart; it does not yet run slices side by side.

## Running From A Chat

Keep the chat free and report when the driver finishes:

1. Run `adlc doctor`; fix any login warning first.
2. Start the driver with `adlc run --all --detach` (or `adlc run <slice> --detach`). On macOS this submits a launchd job, so the driver and its workers run outside the chat's sandbox and survive the chat closing. It refuses to start a second driver in the same repo.
3. Immediately run `adlc wait` as a background shell command (do not block on it: start it with a 0 ms foreground wait). It streams the driver's events and exits when the driver exits. Optionally watch its output for `DONE |STOPPED|CRASH` to post per-slice updates.
4. Tell the user the run started, where to watch (`tail -f .wins-adlc/events.log`), and that you will report when it ends. Then stay available for other work.
5. When the background `adlc wait` finishes, read its last lines and report the `RESULT:` line, slices done, and for a stop the reason and evidence path from `LAST_STOP`. Exit codes: `0` all done, `1` stopped, `3` wait timed out, `4` driver exited without a stop record, `2` no driver was running.

After a stop is fixed, continue with `adlc resume --detach` (add `--all` to carry on with the queue), then `adlc wait` in the background as above.

If the chat was closed or restarted, run `adlc wait` again in the background; it attaches to a live Python `adlc run` / `adlc resume` for this repo, not a stale pid file or the launchd wrapper. Never run `adlc run` without `--detach` in the chat.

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
- Resume does not fetch or move the base branch before the merge. It reuses an open PR for the branch and skips the merge when the PR is already merged.
- A run that stopped before its done check was proven to fail has nothing to resume; start it again with `adlc run`.

## Checking Once

Done checks are the slow part of a slice, so the driver avoids running them twice:

- **Fast per slice, full chain once per queue.** A check that reads `ADLC_CHECK_MODE` has a fast part (`fast`: only this slice's gates and the tests of what it changes) and a full part (`full`: everything, including the previous check and slow benchmarks). The driver runs the fast part for the fail-first proof and after every build attempt. During `adlc run --all` it does not run the full part per slice. When the queue finishes it runs the full part once, of the latest check in each chain. A later slice covers its `previous_check` and every ancestor. An earlier slice that points at an ancestor already covered, instead of at the check it replaced, is not a tip when it shares a spec with the covering slice (V18: R3 and R2 point at G1, so R1's check is not run). A later slice of another spec that forks from the same ancestor stays a tip. If that fails, a builder fixes the code and the same full check is run again, up to `attempts` times, and the fix is merged only when it passes. `"full_check_every": 1` restores a full check before every slice merges; a larger number runs the chain after that many slices and again at the end. A single `adlc run <slice>` always runs the full check before merging. A check that does not read `ADLC_CHECK_MODE` runs whole each time, so give long checks a fast part. The check-author prompt asks for both.
- **Once per version of the code.** A check that passed on a committed tree is not run again on the same product tree: the driver records each pass in `.wins-adlc/check-cache.tsv` (tree, check, mode, log) and logs `already passed on this code` instead. Done checks and specs are in the tree, so changing either runs the check again. Files under `.wins-adlc/` and `.cursor/skills/wins-adlc/` are left out of the key, so a driver-only commit does not rerun a 40-minute check. Set `"check_cache": false` to always run. The record is keyed by the tree, not the folder, so a pass in the ADLC worktree and a pass in the repo count the same.
- **Look reports.** Checks receive `ADLC_LOOK_DIR` (`.wins-adlc/runs/<id>/look/`). Put contact sheets and look reports there, not in `target/`.
- **One fail-first run.** When the check author has just written the check and the driver's proof run failed, that run is the fail-first proof; the check is not run a second time on the same code before the build.
- **Workers don't repeat it.** The builder runs the tests of what it changed and at most the fast part; reviewers read the driver's check logs instead of running checks.
- **Shared environment.** `env` in `config.json` is a map of variables every worker and check gets, for example a compile cache (`"RUSTC_WRAPPER": "sccache"`) or a build folder shared between worktrees (`"CARGO_TARGET_DIR": "~/…"`). Only share a build folder when no check hard-codes `target/`.

## Limits, Outages And Preflight

- **Time limit.** Every worker call has a limit: `worker_timeout_minutes` (default 120, `0` for none), or `timeout_minutes` inside a `role_workers` entry for one role. At the limit the driver ends the worker and everything it started, and stops the slice with `ran past the N-minute limit`. Each worker runs in its own process group, and is also ended when the driver itself is stopped.
- **Provider and network errors.** A worker that fails with a connection error, rate limit, overload or 5xx in its last lines is retried after `infra_retry_minutes` (default 1, 5 and 15 minutes). These retries do not use a build attempt. When they run out, the slice stops with `failed N times on a provider or network error, not on the slice`. Each failed try's output is kept as `<log>.infra-N.log`. Set `infra_error_patterns` (a list of regular expressions) to replace the built-in list.
- **Worker says it failed.** A worker that exits 0 but reports `"is_error": true` in its JSON result counts as failed.
- **Preflight.** Before each slice the driver stops, without starting a worker, when free disk is under `min_free_gb` (default 10) or, with `ship` on, when `gh` is missing or not logged in. It measures the repo disk and, when `worktree` is on another volume, that disk too. If space is tight it deletes `target/debug/incremental` and `target/release/incremental` in the repo and the worktree (set `"reclaim_incremental": false` to keep them). `adlc doctor` shows free disk and the cache size.

When a run stops for one of these reasons, report it as an environment problem, not a problem with the slice.

## Watching A Run

Every driver step is a timestamped line in `.wins-adlc/events.log` (also in the driver's `driver.log`): driver start, each slice, base sha, branch, every done check with pass/fail and time taken, every worker start and exit with duration, retry reasons, push/PR/merge, and the stop or crash. While a worker runs, a `still running after …` heartbeat is written every `heartbeat_minutes` (default 5), so a quiet log means the driver is gone, not busy. Worker stdout is copied into the log as it is printed (a pty, so it is not held until the process exits). Failed workers log their last three output lines; failed git and `gh` steps include git's error text.

```bash
tail -f .wins-adlc/events.log
```

Every stop, crash, finished queue, and merged slice sends a notification: a macOS notification by default, or `notify_command` if set (it gets `ADLC_NOTIFY_TITLE` and `ADLC_NOTIFY_MESSAGE`; use it for Slack or ntfy). Set `"notify": false` to turn off the macOS notification. The latest stop reason is also written to `.wins-adlc/LAST_STOP`.

`adlc status` shows the last stop, the last ten events, and warns when the latest detached driver is no longer running but left no stop record (killed by SIGKILL, logout, reboot, or a sandbox). When asked about a run, read `adlc status` and `.wins-adlc/events.log` before digging into run folders.

`adlc run --all` runs queued slices one by one until all are done or one slice stops. When every slice is already done, it still runs the deferred full chain (the current tip rule), so a finished queue can be re-proved without `adlc verify`. `adlc stop all` writes `.wins-adlc/STOP` and SIGTERMs the Python driver so the current worker ends (its `finally` stops the process group). Do not SIGTERM the launchd zsh wrapper: if that dies before it writes `exited`, launchd starts the job again. Unexpected crashes and SIGHUP/SIGTERM/SIGINT write a `STOPPED` file in the active run folder when possible.

A full-chain failure of a check a later same-spec slice replaced on purpose does not start a builder; the covering check is named instead.

If `pr_create_command` or `pr_merge_command` is empty, the driver uses `gh pr create` and `gh pr merge`. A custom `pr_create_command` should write the PR URL to `$ADLC_RUN_DIR/pr-url.txt` when possible.


## Tests

`tests/test_driver.py` runs the driver in throwaway repos with stub `cursor` and `gh` commands, once in place and once in a worktree. It does not touch a real provider, GitHub or repo.

```bash
python3 .cursor/skills/wins-adlc/tests/test_driver.py
python3 .cursor/skills/wins-adlc/tests/test_driver.py /path/to/adlc ship_two
```

The existing `adlc-claude-slices` and `adlc-progress` skills are the BIMCraft-specific prototype. This skill is the reusable, repo-generic form.
