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
7. The driver pushes, opens and merges a PR, pulls the base branch, reruns the check, then records evidence and state.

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
adlc resume <run-id>
adlc stop <run-id>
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

Supported provider names are `claude`, `cursor`, `codex`, `antigravity`, and `command`. `cursor` and `claude` have default commands. For `codex` and `antigravity`, set the matching `provider_commands` entry to the command used in your environment. A provider command can be one command string for all roles, or a map with `check_author`, `plan`, `build`, `review`, or `default`. Explicit `*_command` values still override provider/model selection for that role.

```json
{
  "base_branch": "main",
  "remote": "origin",
  "branch_prefix": "adlc/",
  "attempts": 3,
  "check_author_attempts": 2,
  "agent_provider": "cursor",
  "check_model": "gemini-4-neon-high",
  "plan_model": "gemini-4-neon-high",
  "review_model": "gemini-4-neon-high",
  "code_model": "gemini-4-neon-medium",
  "role_workers": {
    "check_author": { "provider": "cursor", "model": "gemini-4-neon-high" },
    "plan": { "provider": "cursor", "model": "gemini-4-neon-high" },
    "build": { "provider": "cursor", "model": "gemini-4-neon-medium" },
    "review": { "provider": "cursor", "model": "gemini-4-neon-high" }
  },
  "provider_commands": {
    "claude": "claude -p --model \"$ADLC_MODEL\" --no-session-persistence < \"$ADLC_PROMPT_FILE\"",
    "cursor": "cursor agent -p --model \"$ADLC_MODEL\" --output-format text --trust --workspace \"$ADLC_ROOT\" \"$(cat \"$ADLC_PROMPT_FILE\")\"",
    "codex": "",
    "antigravity": ""
  },
  "check_author_command": "",
  "plan_command": "",
  "build_command": "",
  "review_command": "",
  "ship": true,
  "pr_repo": "",
  "pr_base": "",
  "pr_create_command": "",
  "pr_merge_command": "",
  "artifact_retention": "local",
  "protect_paths": ["done", "specs"]
}
```

Provider commands receive environment variables including `ADLC_ROOT`, `ADLC_DIR`, `ADLC_RUN_DIR`, `ADLC_SLICE_ID`, `ADLC_SPEC`, `ADLC_SECTION`, `ADLC_CHECK`, `ADLC_PREVIOUS_CHECK`, `ADLC_ATTEMPT`, `ADLC_BRANCH`, `ADLC_BASE_BRANCH`, `ADLC_ROLE`, `ADLC_PROVIDER`, `ADLC_MODEL`, `ADLC_PROMPT_FILE`, prompt file paths, `ADLC_CONTEXT_FILE`, and `ADLC_FEEDBACK_FILE`.

If `pr_create_command` or `pr_merge_command` is empty, the driver uses `gh pr create` and `gh pr merge`. A custom `pr_create_command` should write the PR URL to `$ADLC_RUN_DIR/pr-url.txt` when possible.

The existing `adlc-claude-slices` and `adlc-progress` skills are the BIMCraft-specific prototype. This skill is the reusable, repo-generic form.
