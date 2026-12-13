#!/usr/bin/env python3
"""Stub-worker tests for wins-adlc, run in throwaway repos. Each scenario runs in-place and in worktree mode.

Usage:
    python3 tests/test_driver.py [path-to-adlc] [name-filter]

With no path, it tests the adlc next to this file (../bin/adlc). No real
provider, GitHub or repo is touched: `cursor` and `gh` are stubs on PATH.
"""
from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ADLC = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "bin" / "adlc"
ONLY = sys.argv[2] if len(sys.argv) > 2 else ""
RESULTS: list[tuple[bool, str]] = []

STUB_CURSOR = r'''#!/bin/bash
if [ "$1 $2" = "agent status" ]; then echo "Logged in as stub"; exit 0; fi
ws=""; prev=""
for a in "$@"; do [ "$prev" = "--workspace" ] && ws="$a"; prev="$a"; done
echo "$ADLC_ROLE attempt=$ADLC_ATTEMPT cwd=$(pwd -P) workspace=$ws root=$ADLC_ROOT home=$ADLC_HOME dir=$ADLC_DIR run=$ADLC_RUN_DIR look=$ADLC_LOOK_DIR" >> "$STUB_LOG"
calls="$STUB_STATE/calls-$ADLC_ROLE"; n=$(( $(cat "$calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$calls"
case "$ADLC_ROLE" in
  check_author)
    mkdir -p "$(dirname "$ADLC_ROOT/$ADLC_CHECK")"
    if [ -n "$STUB_CHECK_PLAIN" ]; then
      printf '#!/bin/bash\necho "plain $(cd "$1" && pwd -P)" >> "$STUB_CHECK_LOG"\n[ -f "$1/feature-%s.txt" ] || { echo FAIL; exit 1; }\necho PASS\n' "$ADLC_SLICE_ID" > "$ADLC_ROOT/$ADLC_CHECK"
    else
      cat > "$ADLC_ROOT/$ADLC_CHECK" <<EOF
#!/bin/bash
root="\$1"
echo "\${ADLC_CHECK_MODE:-unset} \$(cd "\$root" && pwd -P) shared=\$SHARED_THING" >> "\$STUB_CHECK_LOG"
[ -f "\$root/feature-$ADLC_SLICE_ID.txt" ] || { echo "FAIL feature missing"; exit 1; }
if [ "\${ADLC_CHECK_MODE:-full}" = fast ]; then echo "SKIP slow: fast mode"; exit 0; fi
[ ! -f "\$root/slow-fails" ] || { echo "FAIL slow"; exit 1; }
[ -z "\$STUB_END_FAIL" ] || [ -f "\$root/regression-fixed" ] || { echo "FAIL chain"; exit 1; }
echo PASS
EOF
    fi
    chmod +x "$ADLC_ROOT/$ADLC_CHECK"
    ;;
  plan) echo "plan: write the feature file" ;;
  build)
    [ -f "$ADLC_FEEDBACK_FILE" ] && cp "$ADLC_FEEDBACK_FILE" "$STUB_STATE/feedback-seen-$n"
    case "$STUB_BUILD" in
      fail1) if [ "$ADLC_ATTEMPT" = 1 ]; then echo "did nothing"; echo '{"is_error": false}'; exit 0; fi ;;
      slowfail1) if [ "$ADLC_ATTEMPT" = 1 ]; then touch "$ADLC_ROOT/slow-fails"; else rm -f "$ADLC_ROOT/slow-fails"; fi ;;
      hang) echo partial-stdout; echo partial > "$ADLC_ROOT/partial.txt"; touch "$STUB_STATE/hanging"; sleep 600 ;;
      infra1) if [ "$n" = 1 ]; then echo "Error: ECONNRESET"; exit 1; fi ;;
      switch) git -C "$ADLC_ROOT" switch -q -c somewhere-else ;;
    esac
    if [ -f "$ADLC_FEEDBACK_FILE" ] && grep -q "full check for the queue" "$ADLC_FEEDBACK_FILE"; then
      echo fixed > "$ADLC_ROOT/regression-fixed"
    fi
    echo "built by attempt $ADLC_ATTEMPT" > "$ADLC_ROOT/feature-$ADLC_SLICE_ID.txt"
    ;;
  review|pr_review) echo "VERDICT: PASS" ;;
esac
echo '{"is_error": false, "usage": {"inputTokens": 10, "outputTokens": 5}}'
'''

STUB_GH = r'''#!/bin/bash
echo "cwd=$(pwd -P) gh $*" >> "$STUB_GH_LOG"
key() { echo "$1" | tr -c 'A-Za-z0-9\n' '_'; }
case "$1 $2" in
  "auth token") echo stub; exit 0 ;;
  "pr list")
    head=""; prev=""; for a in "$@"; do [ "$prev" = "--head" ] && head="$a"; prev="$a"; done
    f="$STUB_STATE/open-$(key "$head")"; [ -f "$f" ] && cat "$f"; exit 0 ;;
  "pr create")
    head=""; prev=""; for a in "$@"; do [ "$prev" = "--head" ] && head="$a"; prev="$a"; done
    url="https://example.test/pr/$(key "$head")"
    echo "$url" > "$STUB_STATE/open-$(key "$head")"; echo "$head" > "$STUB_STATE/head-$(key "$url")"
    echo "$url"; exit 0 ;;
  "pr view") [ -f "$STUB_STATE/merged-$(key "$3")" ] && echo MERGED || echo OPEN; exit 0 ;;
  "pr merge")
    head=$(cat "$STUB_STATE/head-$(key "$3")") || exit 1
    remote=$(git remote get-url origin) || exit 1
    tmp=$(mktemp -d); git clone -q "$remote" "$tmp/c" || exit 1
    ( cd "$tmp/c" && git checkout -q main && git -c user.name=gh -c user.email=gh@example.test merge -q --no-ff "origin/$head" -m "Merge $head" && git push -q origin main ) || exit 1
    rm -rf "$tmp"; rm -f "$STUB_STATE/open-$(key "$head")"; touch "$STUB_STATE/merged-$(key "$3")"; exit 0 ;;
esac
exit 0
'''


def sh(cmd, cwd=None, env=None, check=True):
    p = subprocess.run(cmd, cwd=cwd, env=env, text=True, capture_output=True, shell=isinstance(cmd, str))
    if check and p.returncode != 0:
        raise RuntimeError(f"{cmd} failed in {cwd}: {p.stdout}{p.stderr}")
    return p


def git(cwd, *args, check=True):
    return sh(["git", *args], cwd=cwd, check=check).stdout.strip()


class Env:
    def __init__(self, name: str, mode: str, ship: bool = True, slices: int = 1, extra_cfg: dict | None = None):
        self.name, self.mode = name, mode
        self.t = Path(tempfile.mkdtemp(prefix=f"adlc-{name}-{mode}-")).resolve()
        self.remote, self.repo, self.wt = self.t / "remote.git", self.t / "repo", self.t / "wt"
        self.bin, self.state = self.t / "bin", self.t / "stub-state"
        for d in (self.bin, self.state):
            d.mkdir()
        for nm, text in (("cursor", STUB_CURSOR), ("gh", STUB_GH)):
            (self.bin / nm).write_text(text)
            (self.bin / nm).chmod(0o755)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("ADLC_", "STUB_"))}
        self.env.update(
            PATH=f"{self.bin}:{os.environ['PATH']}",
            CURSOR_API_KEY="stub-not-a-key",
            PYTHONDONTWRITEBYTECODE="1",
            STUB_LOG=str(self.t / "workers.log"),
            STUB_GH_LOG=str(self.t / "gh.log"),
            STUB_CHECK_LOG=str(self.t / "checks.log"),
            STUB_STATE=str(self.state),
            GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.test", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.test",
        )
        sh(["git", "init", "-q", "--bare", "-b", "main", str(self.remote)])
        sh(["git", "clone", "-q", str(self.remote), str(self.repo)], env=self.env)
        git(self.repo, "checkout", "-q", "-b", "main")
        (self.repo / "specs").mkdir()
        (self.repo / "README.md").write_text("readme\n")
        (self.repo / ".gitignore").write_text("target/\n")
        for i in range(1, slices + 1):
            (self.repo / "specs" / f"s{i}.md").write_text(f"# slice {i}\n")
        self.adlc("init", "--no-skill")
        cfg = json.loads((self.repo / ".wins-adlc/config.json").read_text())
        cfg.update(worktree=(mode == "worktree"), worktree_dir=str(self.wt), ship=ship, notify=False, min_free_gb=0, infra_retry_minutes=[0.01])
        cfg.update(extra_cfg or {})
        self.write_cfg(cfg)
        with (self.repo / ".wins-adlc/slices.tsv").open("a") as f:
            for i in range(1, slices + 1):
                f.write(f"s{i}\tspecs/s{i}.md\t\tdone/s{i}.sh\t\n")
        sh("git add -A && git commit -qm init && git push -q -u origin main", cwd=self.repo, env=self.env)

    @property
    def work(self) -> Path:
        return self.wt if self.mode == "worktree" else self.repo

    def cfg(self) -> dict:
        return json.loads((self.repo / ".wins-adlc/config.json").read_text())

    def write_cfg(self, cfg: dict) -> None:
        (self.repo / ".wins-adlc/config.json").write_text(json.dumps(cfg, indent=2) + "\n")

    def adlc(self, *args, check=False, **extra):
        env = {**self.env, **{k: str(v) for k, v in extra.items()}}
        p = subprocess.run([sys.executable, str(ADLC), *args], cwd=self.repo, env=env, text=True, capture_output=True)
        if check and p.returncode != 0:
            raise RuntimeError(f"adlc {args} exited {p.returncode}\n{p.stdout}{p.stderr}")
        return p

    def adlc_bg(self, *args, **extra):
        env = {**self.env, **{k: str(v) for k, v in extra.items()}}
        out = (self.t / "bg.out").open("w")
        return subprocess.Popen([sys.executable, str(ADLC), *args], cwd=self.repo, env=env, stdout=out, stderr=subprocess.STDOUT)

    def kill_mid_build(self, *args, **extra) -> int:
        p = self.adlc_bg(*args, STUB_BUILD="hang", **extra)
        deadline = time.time() + 60
        while not (self.state / "hanging").exists():
            if p.poll() is not None or time.time() > deadline:
                raise RuntimeError("driver never reached the hanging build:\n" + (self.t / "bg.out").read_text())
            time.sleep(0.1)
        time.sleep(0.3)
        p.send_signal(signal.SIGTERM)
        code = p.wait(timeout=30)
        (self.state / "hanging").unlink()
        return code

    def read(self, rel: str) -> str:
        path = self.repo / ".wins-adlc" / rel
        return path.read_text() if path.exists() else ""

    def workers(self) -> list[dict]:
        log = self.t / "workers.log"
        rows = []
        for line in log.read_text().splitlines() if log.exists() else []:
            role, *rest = line.split(" ")
            rows.append({"role": role, **dict(part.split("=", 1) for part in rest)})
        return rows

    def checks(self) -> list[str]:
        log = self.t / "checks.log"
        return log.read_text().splitlines() if log.exists() else []

    def done(self) -> list[str]:
        return [line.split("\t")[0] for line in self.read("state.tsv").splitlines() if "\tdone\t" in line]

    def ok(self, cond, what: str, detail: str = "") -> None:
        RESULTS.append((bool(cond), f"[{self.name}/{self.mode}] {what}"))
        if not cond:
            print(f"  FAIL [{self.name}/{self.mode}] {what}\n      {str(detail)[-1500:]}")

    def workers_in_work(self, what: str = "every worker ran in the right checkout") -> None:
        rows = self.workers()
        work, repo = str(self.work), str(self.repo)
        bad = [r for r in rows if not (r["cwd"] == work and r["workspace"] == work and r["root"] == work and r["home"] == repo and r["dir"] == f"{repo}/.wins-adlc" and r["run"].startswith(f"{repo}/.wins-adlc/runs/"))]
        self.ok(rows and not bad, what, bad[:2])

    def cleanup(self) -> None:
        shutil.rmtree(self.t, ignore_errors=True)


def scenario(fn):
    for mode in getattr(fn, "modes", ("inplace", "worktree")):
        if ONLY and ONLY not in fn.__name__:
            continue
        print(f"-- {fn.__name__} [{mode}]")
        fn(mode)
    return fn


def only(*modes):
    def mark(fn):
        fn.modes = modes
        return fn
    return mark


# ----------------------------------------------------------------------------- both modes

@scenario
def ship_two_slices(mode):
    e = Env("ship2", mode, slices=2, extra_cfg={"env": {"SHARED_THING": "from-config"}, "full_check_every": 1})
    head_before, branch_before = git(e.repo, "rev-parse", "HEAD"), git(e.repo, "branch", "--show-current")
    if mode == "worktree":
        # The user keeps working in their checkout while the run goes on.
        (e.repo / "README.md").write_text("readme, being edited by the user\n")
        (e.repo / "notes.txt").write_text("my notes\n")
    p = e.adlc("run", "--all")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0, "run --all exits 0", out)
    e.ok(e.done() == ["s1", "s2"], "both slices are marked done", e.read("state.tsv"))
    files = git(e.remote, "ls-tree", "-r", "--name-only", "main").splitlines()
    e.ok({"feature-s1.txt", "feature-s2.txt", "done/s1.sh", "done/s2.sh"} <= set(files), "remote main has both slices and their checks", files)
    e.workers_in_work()
    e.ok(len({r["role"] for r in e.workers()}) == 5, "all five roles ran", e.workers())
    checks = e.checks()
    where = {c.split(" ")[1] for c in checks}
    e.ok(where == {str(e.work)}, "every check ran in the right checkout", where)
    e.ok(all("shared=from-config" in c for c in checks), "config env reaches the checks", checks)
    modes = [c.split(" ")[0] for c in checks]
    # per slice: fast fails before build, fast passes after build, full once after review; the merged base is the same tree, so not run again
    e.ok(modes == ["fast", "fast", "full"] * 2, "each slice runs fast, fast, full and nothing twice", modes)
    e.ok(out.count("not run again") >= 2, "the check on the merged base is taken from the cache", out)
    e.ok(len(e.read("check-cache.tsv").splitlines()) == 4 and not (e.wt / ".wins-adlc/check-cache.tsv").exists(), "check cache is kept in the home checkout", e.read("check-cache.tsv"))
    e.ok(len(e.read("ledger.tsv").splitlines()) >= 10 and "DONE: merged" in e.read("REPORT.md"), "ledger and report are kept in the home checkout")
    gh = (e.t / "gh.log").read_text()
    e.ok(gh.count("gh pr merge") == 2 and gh.count("gh pr create") == 2 and {line.split(" ")[0] for line in gh.splitlines() if line.startswith("cwd=") and " gh pr " in line} == {f"cwd={e.work}"}, "gh ran from the right checkout", gh)
    if mode == "worktree":
        e.ok(git(e.repo, "rev-parse", "HEAD") == head_before and git(e.repo, "branch", "--show-current") == branch_before, "home checkout HEAD and branch are unchanged")
        e.ok((e.repo / "README.md").read_text().startswith("readme, being edited") and (e.repo / "notes.txt").exists(), "the user's uncommitted edits are intact")
        e.ok("notes.txt" not in files and git(e.remote, "show", "main:README.md") == "readme", "the user's edits did not leak into the slices")
        e.ok(not (e.repo / "feature-s1.txt").exists(), "slice files did not appear in the home checkout")
        e.ok(git(e.wt, "branch", "--show-current") == "" and git(e.wt, "rev-parse", "HEAD") == git(e.remote, "rev-parse", "main"), "worktree ends detached on the merged base")
        e.ok(git(e.repo, "rev-parse", "main") == head_before, "local main was not moved")
        st = e.adlc("status").stdout
        e.ok(f"worktree: on; slices are built in {e.wt}" in st, "status shows the worktree", st)
        doc = e.adlc("doctor").stdout
        e.ok("worktree: on" in doc and "working tree clean" not in doc, "doctor shows the worktree and does not ask for a clean checkout", doc)
    else:
        e.ok(git(e.repo, "rev-parse", "HEAD") == git(e.remote, "rev-parse", "main") and git(e.repo, "branch", "--show-current") == "main", "in-place run leaves the checkout on the pulled base")
        e.ok(not e.wt.exists(), "no worktree is made when worktree is off")
        e.ok("worktree: off" in e.adlc("status").stdout and "OK  working tree clean" in e.adlc("doctor").stdout, "status says worktree is off and doctor checks the tree")
    e.cleanup()


@scenario
def no_ship_plain_check(mode):
    e = Env("noship", mode, ship=False)
    head_before = git(e.repo, "rev-parse", "HEAD")
    p = e.adlc("run", "s1", STUB_CHECK_PLAIN=1)
    e.ok(p.returncode == 0 and e.done() == ["s1"], "slice done with ship off", p.stdout + p.stderr)
    e.ok([c.split(" ")[0] for c in e.checks()] == ["plain", "plain"], "a check without a fast part runs once before and once after the build", e.checks())
    e.workers_in_work()
    e.ok(git(e.work, "branch", "--show-current") == "adlc/s1" and (e.work / "feature-s1.txt").exists(), "work is committed on the slice branch")
    e.ok(not (e.t / "gh.log").exists() or " gh pr " not in (e.t / "gh.log").read_text(), "no PR is opened")
    if mode == "worktree":
        e.ok(git(e.repo, "rev-parse", "HEAD") == head_before and git(e.repo, "branch", "--show-current") == "main", "home checkout unchanged")
    e.cleanup()


@scenario
def retry_then_pass(mode):
    e = Env("retry", mode)
    p = e.adlc("run", "s1", STUB_BUILD="fail1")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1"], "second attempt passes", out)
    e.ok("done check still fails" in out and (e.state / "feedback-seen-2").exists(), "attempt 2 was given the feedback from attempt 1")
    e.workers_in_work()
    e.cleanup()


@scenario
def full_check_fails_once(mode):
    e = Env("fullfail", mode)
    p = e.adlc("run", "s1", STUB_BUILD="slowfail1")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1"], "passes on attempt 2", out)
    e.ok("the fast part of the done check passes, but the full check fails" in out, "attempt 1 fails only on the full check")
    modes = [c.split(" ")[0] for c in e.checks()]
    e.ok(modes == ["fast", "fast", "full", "fast", "full"], "fast after each build, full once per reviewed attempt", modes)
    e.cleanup()


@scenario
def kill_then_resume(mode):
    e = Env("resume", mode)
    code = e.kill_mid_build("run", "s1")
    e.ok(code != 0 and "SIGTERM" in e.read("LAST_STOP"), "killed driver leaves a stop record", e.read("LAST_STOP"))
    e.ok((e.work / "partial.txt").exists(), "the interrupted build's file is in the work checkout")
    if mode == "worktree":
        e.ok(not (e.repo / "partial.txt").exists() and git(e.repo, "status", "--porcelain") == "", "home checkout is clean after the kill")
    fresh = e.adlc("run", "s1")
    msg = fresh.stdout + fresh.stderr
    if mode == "worktree":
        e.ok(fresh.returncode != 0 and f"the ADLC worktree {e.wt} has uncommitted changes" in msg and "adlc resume" in msg, "a fresh run refuses a dirty worktree and names resume", msg)
    else:
        e.ok(fresh.returncode != 0 and "working tree has uncommitted changes" in msg, "a fresh run refuses a dirty tree", msg)
    if mode == "worktree":
        # Meanwhile the user commits on main and moves to a branch of their own.
        (e.repo / "mine.txt").write_text("mine\n")
        sh("git add mine.txt && git commit -qm 'my own work' && git switch -q -c my-branch", cwd=e.repo, env=e.env)
    p = e.adlc("resume")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1"], "resume finishes the slice", out)
    if mode == "worktree":
        e.ok(git(e.repo, "branch", "--show-current") == "my-branch" and git(e.repo, "status", "--porcelain") == "", "the user's branch and commit are untouched by the resumed run")
        e.ok("mine.txt" not in git(e.remote, "ls-tree", "-r", "--name-only", "main"), "the user's local commit was not shipped")
    e.ok("keeping 1 uncommitted change(s) left by the interrupted build" in out, "resume keeps the unfinished changes")
    roles = [r["role"] for r in e.workers()]
    e.ok(roles.count("plan") == 1 and roles.count("check_author") == 1, "plan and check author are not redone", roles)
    e.workers_in_work()
    e.cleanup()


@scenario
def infra_retry_and_time_limit(mode):
    e = Env("infra", mode, ship=False)
    p = e.adlc("run", "s1", STUB_BUILD="infra1")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and "provider or network error" in out and "This does not use an attempt" in out, "a network error is retried without using an attempt", out)
    e.cleanup()
    e = Env("limit", mode, ship=False)
    cfg = e.cfg()
    cfg["role_workers"]["build"]["timeout_minutes"] = 0.03
    e.write_cfg(cfg)
    sh("git commit -qam cfg && git push -q", cwd=e.repo, env=e.env)
    p = e.adlc("run", "s1", STUB_BUILD="hang")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "ran past the 0.03-minute limit" in e.read("LAST_STOP") and "ran past" in e.read("REPORT.md"), "a worker past its limit is ended and reported in the home checkout", out)
    e.ok(sh("pgrep -f 'sleep 600'", check=False).stdout.strip() == "", "nothing the worker started is left running")
    e.cleanup()


# ----------------------------------------------------------------------------- worktree only

@scenario
@only("worktree")
def branch_checked_out_at_home(mode):
    e = Env("busybranch", mode, ship=False)
    git(e.repo, "switch", "-q", "-c", "adlc/s1")
    p = e.adlc("run", "s1")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "could not switch to adlc/s1" in out and "switch that one to a different branch first" in out, "stops with a hint when the slice branch is checked out at home", out)
    e.ok(git(e.repo, "branch", "--show-current") == "adlc/s1", "home checkout is left on its branch")
    git(e.repo, "switch", "-q", "main")
    p = e.adlc("run", "s1")
    e.ok(p.returncode == 0 and e.done() == ["s1"], "runs once the branch is free", p.stdout + p.stderr)
    e.cleanup()


@scenario
@only("worktree")
def deleted_worktree_then_resume(mode):
    e = Env("gone", mode)
    e.kill_mid_build("run", "s1")
    shutil.rmtree(e.wt)
    p = e.adlc("resume")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1"], "resume recreates a deleted worktree and finishes", out)
    e.ok("is gone" in out and "worktree: created" in out, "the log says the worktree was recreated", out)
    e.workers_in_work()
    e.cleanup()


@scenario
@only("worktree")
def setup_command(mode):
    e = Env("setup", mode, ship=False, slices=2, extra_cfg={"worktree_setup": 'echo "$ADLC_HOME" >> "$STUB_STATE/setup-ran" && [ ! -f "$STUB_STATE/setup-broken" ]'})
    (e.state / "setup-broken").touch()
    p = e.adlc("run", "s1")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "worktree_setup exited 1" in out, "a failing setup stops the run", out)
    e.ok(e.workers() == [], "no worker starts when setup fails")
    (e.state / "setup-broken").unlink()
    p = e.adlc("run", "s1")
    e.ok(p.returncode == 0, "setup runs again and the slice passes", p.stdout + p.stderr)
    p = e.adlc("run", "s2")
    e.ok(p.returncode == 0 and e.done() == ["s1", "s2"], "second slice reuses the worktree", p.stdout + p.stderr)
    ran = (e.state / "setup-ran").read_text().splitlines()
    e.ok(ran == [str(e.repo)] * 2, "setup ran once failing and once passing, not for the second slice", ran)
    e.cleanup()


@scenario
@only("worktree")
def inputs_not_pushed(mode):
    e = Env("unpushed", mode, ship=False)
    (e.repo / "specs/s9.md").write_text("# new spec, not committed\n")
    with (e.repo / ".wins-adlc/slices.tsv").open("a") as f:
        f.write("s9\tspecs/s9.md\t\tdone/s9.sh\t\n")
    p = e.adlc("run", "s9")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "the spec specs/s9.md is in your checkout but not on origin/main" in out and "Commit and push" in out, "stops when the spec was never pushed", out)
    e.ok(e.workers() == [], "no worker starts")
    e.ok(git(e.repo, "branch", "--list", "adlc/s9") == "", "and no slice branch is made")
    # a local commit that was not pushed is called out, and an edited spec is noted
    (e.repo / "specs/s1.md").write_text("# slice 1, edited locally\n")
    sh("git add specs/s1.md && git commit -qm 'local only'", cwd=e.repo, env=e.env)
    p = e.adlc("run", "s1")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0, "s1 still runs", out)
    e.ok("local main has 1 commit(s) that are not on origin/main" in out, "notes unpushed commits on the local base", out)
    e.ok("the spec specs/s1.md in your checkout differs" in out, "notes a spec that differs from the one used", out)
    # a done check that only exists at home
    (e.repo / "done").mkdir(exist_ok=True)
    (e.repo / "done/s9.sh").write_text("#!/bin/bash\nexit 1\n")
    sh("git add specs/s9.md && git commit -qm spec && git push -q", cwd=e.repo, env=e.env)
    p = e.adlc("run", "s9")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "the done check done/s9.sh is in your checkout but not on" in out, "stops when the done check was never pushed", out)
    e.cleanup()


@scenario
@only("worktree")
def bad_worktree_dir(mode):
    e = Env("baddir", mode, ship=False)
    e.wt.mkdir()
    (e.wt / "something").write_text("x\n")
    p = e.adlc("run", "s1")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "exists but is not a worktree of this repo" in out, "refuses a folder that is not this repo's worktree", out)
    e.ok((e.wt / "something").exists(), "and leaves that folder alone")
    e.ok("is not a worktree of this repo" in e.adlc("doctor").stdout, "doctor reports it")
    e.cleanup()


@scenario
@only("worktree")
def builder_leaves_branch(mode):
    e = Env("wander", mode, ship=False)
    p = e.adlc("run", "s1", STUB_BUILD="switch")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "build left the ADLC worktree on somewhere-else instead of adlc/s1" in out, "stops when the builder switches branch", out)
    e.cleanup()


@scenario
@only("worktree")
def default_worktree_location(mode):
    e = Env("defaultdir", mode, ship=False)
    fake_home = e.t / "fakehome"
    fake_home.mkdir()
    cfg = e.cfg()
    cfg["worktree_dir"] = ""
    e.write_cfg(cfg)
    sh("git commit -qam cfg && git push -q", cwd=e.repo, env=e.env)
    gitcfg = {"GIT_CONFIG_GLOBAL": "/dev/null"}
    p = e.adlc("run", "s1", HOME=fake_home, **gitcfg)
    made = list((fake_home / ".wins-adlc/worktrees").glob("repo-*"))
    e.ok(p.returncode == 0 and len(made) == 1 and (made[0] / "feature-s1.txt").exists(), "default worktree is ~/.wins-adlc/worktrees/<repo>-<id>", p.stdout + p.stderr)
    e.cleanup()


@scenario
@only("inplace")
def mode_is_kept_on_resume(mode):
    e = Env("keepmode", mode)
    e.kill_mid_build("run", "s1")
    cfg = e.cfg()
    cfg["worktree"] = True
    e.write_cfg(cfg)
    p = e.adlc("resume")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1"], "a run started in place resumes in place after worktree is turned on", out)
    e.ok(all(r["cwd"] == str(e.repo) for r in e.workers()) and not e.wt.exists(), "no worker moved to a worktree", e.workers())
    e.cleanup()


@scenario
@only("inplace")
def old_config_without_worktree_key(mode):
    e = Env("oldcfg", mode, ship=False)
    cfg = e.cfg()
    for k in ("worktree", "worktree_dir", "worktree_setup", "env", "check_cache"):
        cfg.pop(k, None)
    e.write_cfg(cfg)
    sh("git commit -qam cfg && git push -q", cwd=e.repo, env=e.env)
    p = e.adlc("run", "s1")
    e.ok(p.returncode == 0 and e.done() == ["s1"] and (e.repo / "feature-s1.txt").exists(), "a config from before this change still runs in place", p.stdout + p.stderr)
    e.cleanup()


@scenario
def detached_run_and_wait(mode):
    e = Env("detach", mode, extra_cfg={"detach_via": "process"})
    sh("git commit -qam cfg --allow-empty && git push -q", cwd=e.repo, env=e.env)
    p = e.adlc("run", "s1", "--detach")
    e.ok(p.returncode == 0 and "detached via process" in p.stdout, "run --detach starts", p.stdout + p.stderr)
    w = e.adlc("wait", "--interval", "0.5", "--timeout", "2")
    e.ok(w.returncode == 0 and "RESULT: all queued slices done" in w.stdout, "adlc wait reports the result", w.stdout + w.stderr)
    e.workers_in_work()
    e.cleanup()


def link_chain(e: Env) -> None:
    """Point each slice's previous check at the slice before it, so one full run covers the chain."""
    path = e.repo / ".wins-adlc" / "slices.tsv"
    lines, prev = [], ""
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            lines.append(line)
            continue
        fields = line.split("\t")
        while len(fields) < 5:
            fields.append("")
        fields[4] = prev
        prev = fields[3]
        lines.append("\t".join(fields))
    path.write_text("\n".join(lines) + "\n")


@scenario
def stop_all_ends_the_current_slice(mode):
    e = Env("stopnow", mode, extra_cfg={"detach_via": "process"})
    sh("git commit -qam cfg --allow-empty && git push -q", cwd=e.repo, env=e.env)
    started = e.adlc("run", "s1", "--detach", STUB_BUILD="hang")
    e.ok(started.returncode == 0 and "detached" in started.stdout, "detach starts", started.stdout)
    deadline = time.time() + 60
    while not (e.state / "hanging").exists():
        if time.time() > deadline:
            raise RuntimeError("detached driver never hung:\n" + (e.repo / ".wins-adlc/events.log").read_text())
        time.sleep(0.1)
    time.sleep(0.3)
    fake = e.repo / ".wins-adlc/runs/old-driver-stale/pid"
    fake.parent.mkdir(parents=True)
    fake.write_text(f"{os.getpid()}\n")
    stopped = e.adlc("stop", "all")
    e.ok(stopped.returncode == 0 and "SIGTERM" in stopped.stdout, "stop all signals the live driver", stopped.stdout)
    w = e.adlc("wait", "--interval", "0.2", "--timeout", "1")
    e.ok(w.returncode == 1 and "STOPPED" in w.stdout, "wait follows the live driver and reports the stop, not a stale pid", w.stdout + w.stderr)
    e.ok("SIGTERM" in e.read("LAST_STOP"), "the driver recorded the signal", e.read("LAST_STOP"))
    (e.state / "hanging").unlink(missing_ok=True)
    e.cleanup()


@scenario
def reclaim_incremental_when_disk_is_tight(mode):
    e = Env("reclaim", mode, extra_cfg={"min_free_gb": 100000})
    cache = e.repo / "target/debug/incremental"
    cache.mkdir(parents=True)
    (cache / "chunk").write_bytes(b"x" * 4096)
    p = e.adlc("run", "s1")
    out = p.stdout + p.stderr
    e.ok(p.returncode != 0 and "preflight failed" in out, "still stops when free space is under min_free_gb", out)
    e.ok("reclaimed" in out and not cache.exists(), "incremental cache is dropped before the slice", out)
    e.cleanup()


@scenario
def chain_once_at_end(mode):
    e = Env("chain", mode, slices=2)
    link_chain(e)
    p = e.adlc("run", "--all")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1", "s2"], "both slices finish", out)
    modes = [c.split(" ")[0] for c in e.checks()]
    e.ok(modes == ["fast", "fast", "fast", "fast", "full"], "each slice runs only its fast check, and the chain runs full once", modes)
    e.ok(out.count("full chain: not run for this slice") == 2, "both slices defer the chain", out)
    e.ok("regression: passed" in out and "done/s2.sh" in out and out.count("regression: done/s1.sh") == 0, "only the tip of the chain is run in full", out)
    roles = [r["role"] for r in e.workers()]
    e.ok(roles.count("build") == 2 and "fix" not in out, "no fix builder runs when the chain passes", roles)
    if mode == "worktree":
        e.ok(git(e.repo, "branch", "--show-current") == "main" and not (e.repo / "feature-s1.txt").exists(), "the home checkout is untouched")
    e.cleanup()


@scenario
def skipped_earlier_check_is_not_a_tip(mode):
    """R3-style: a later slice points previous_check at an ancestor, not at the check it replaced."""
    e = Env("skipfork", mode, slices=3)
    path = e.repo / ".wins-adlc" / "slices.tsv"
    path.write_text(
        "# id\tspec\tsection\tdone_check\tprevious_check\n"
        "s1\tspecs/s1.md\t\tdone/s1.sh\t\n"
        "s2\tspecs/family.md\t\tdone/s2.sh\tdone/s1.sh\n"
        "s3\tspecs/family.md\t\tdone/s3.sh\tdone/s1.sh\n"
    )
    (e.repo / "specs" / "family.md").write_text("# family\n")
    sh("git add -A && git commit -qm slices && git push -q", cwd=e.repo, env=e.env)
    p = e.adlc("run", "--all")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1", "s2", "s3"], "all three slices finish", out)
    e.ok("regression: done/s3.sh" in out, "the later family slice is the chain tip", out)
    e.ok(out.count("regression: done/s2.sh") == 0, "the skipped family check is not run", out)
    e.cleanup()


@scenario
def chain_failure_is_fixed(mode):
    e = Env("fixchain", mode, slices=1)
    p = e.adlc("run", "--all", STUB_END_FAIL=1)
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1"], "the slice finishes and the chain is fixed", out)
    modes = [c.split(" ")[0] for c in e.checks()]
    e.ok(modes == ["fast", "fast", "full", "full"], "the chain fails once, the fix runs it once more", modes)
    roles = [r["role"] for r in e.workers()]
    e.ok(roles.count("plan") == 1 and roles.count("build") == 2, "the fix builds without a new plan", roles)
    e.ok("regression-fixed" in git(e.remote, "ls-tree", "-r", "--name-only", "main"), "the fix is merged to the base", git(e.remote, "ls-tree", "-r", "--name-only", "main"))
    if mode == "worktree":
        e.ok(not (e.repo / "regression-fixed").exists() and git(e.repo, "branch", "--show-current") == "main", "the fix does not land in the home checkout")
    e.cleanup()


@scenario
def resume_picks_up_deferred_full(mode):
    e = Env("resumefull", mode, slices=2, extra_cfg={"full_check_every": 1})
    link_chain(e)
    e.kill_mid_build("run", "--all")
    cfg = e.cfg()
    cfg["full_check_every"] = 0
    e.write_cfg(cfg)
    p = e.adlc("resume", "--all")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and e.done() == ["s1", "s2"], "resumed queue finishes", out)
    e.ok("picking up current config" in out, "resume defers the chain from the new config", out)
    modes = [c.split(" ")[0] for c in e.checks()]
    e.ok(modes.count("full") == 1, "only the end-of-queue chain runs full", modes)
    e.cleanup()


@scenario
@only("inplace")
def cache_ignores_driver_files(mode):
    e = Env("cachedrv", mode)
    p = e.adlc("run", "s1")
    e.ok(p.returncode == 0 and e.done() == ["s1"], "slice finishes", p.stdout + p.stderr)
    skill = e.repo / ".cursor/skills/wins-adlc"
    skill.mkdir(parents=True)
    (skill / "note.txt").write_text("driver bump\n")
    sh("git add -A && git commit -qm driver && git push -q", cwd=e.repo, env=e.env)
    v = e.adlc("verify", "s1")
    log = next((e.repo / ".wins-adlc/runs").glob("*/verify.log"))
    text = log.read_text()
    e.ok(v.returncode == 0 and "Not run:" in text and "passed on this exact code" in text, "a driver-only commit does not rerun the check", f"exit={v.returncode} {text}")
    e.cleanup()


@scenario
@only("inplace")
def init_merges_new_config_keys(mode):
    e = Env("initmerge", mode, ship=False)
    cfg = e.cfg()
    model = cfg.get("code_model")
    for k in ("worktree", "full_check_every", "check_cache", "env"):
        cfg.pop(k, None)
    e.write_cfg(cfg)
    p = e.adlc("init", "--no-skill")
    new = e.cfg()
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and "added config keys" in out, "init reports the keys it added", out)
    e.ok(new.get("full_check_every") == 0 and "worktree" in new, "missing keys come from the template", new)
    e.ok(new.get("code_model") == model, "existing models are left alone", new.get("code_model"))
    e.cleanup()


@scenario
def run_all_when_done_runs_chain(mode):
    e = Env("redone", mode, slices=2)
    link_chain(e)
    first = e.adlc("run", "--all")
    e.ok(first.returncode == 0 and e.done() == ["s1", "s2"], "queue finishes once", first.stdout)
    p = e.adlc("run", "--all")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and "regression:" in out, "a finished queue still runs the deferred full chain", out)
    e.cleanup()


@scenario
def look_dir_is_in_the_run_folder(mode):
    e = Env("lookdir", mode)
    p = e.adlc("run", "s1")
    e.ok(p.returncode == 0, "slice finishes", p.stdout + p.stderr)
    looks = [r.get("look", "") for r in e.workers()]
    e.ok(looks and all("/look" in x and "/.wins-adlc/runs/" in x for x in looks), "workers get ADLC_LOOK_DIR under the run folder", looks)
    e.ok(any((e.repo / ".wins-adlc/runs").glob("*/look")), "the look folder is created")
    e.cleanup()


@scenario
def worker_log_grows_while_running(mode):
    e = Env("livelog", mode, extra_cfg={"detach_via": "process", "heartbeat_minutes": 0.02})
    sh("git commit -qam cfg --allow-empty && git push -q", cwd=e.repo, env=e.env)
    started = e.adlc("run", "s1", "--detach", STUB_BUILD="hang")
    e.ok(started.returncode == 0, "detach starts", started.stdout)
    deadline = time.time() + 60
    while not (e.state / "hanging").exists():
        if time.time() > deadline:
            raise RuntimeError("never hung:\n" + e.read("events.log"))
        time.sleep(0.05)
    logs = lambda: "".join(p.read_text(errors="replace") for p in (e.repo / ".wins-adlc/runs").glob("*/build-1.log"))
    deadline = time.time() + 8
    while "partial-stdout" not in logs() and time.time() < deadline:
        time.sleep(0.1)
    until = time.time() + 5
    while "still running after" not in e.read("events.log") and time.time() < until:
        time.sleep(0.1)
    events = e.read("events.log")
    e.ok("partial-stdout" in logs(), "worker stdout is in the log before it exits", logs() + "\n---\n" + events)
    e.ok("still running after" in events, "heartbeat fires while the worker is up", events)
    e.adlc("stop", "all")
    e.adlc("wait", "--interval", "0.2", "--timeout", "1")
    (e.state / "hanging").unlink(missing_ok=True)
    e.cleanup()


@scenario
def resume_skips_replaced_chain_check(mode):
    e = Env("skipfix", mode, slices=3)
    path = e.repo / ".wins-adlc" / "slices.tsv"
    path.write_text(
        "# id\tspec\tsection\tdone_check\tprevious_check\n"
        "s1\tspecs/s1.md\t\tdone/s1.sh\t\n"
        "s2\tspecs/family.md\t\tdone/s2.sh\tdone/s1.sh\n"
        "s3\tspecs/family.md\t\tdone/s3.sh\tdone/s1.sh\n"
    )
    (e.repo / "specs" / "family.md").write_text("# family\n")
    sh("git add -A && git commit -qm slices && git push -q", cwd=e.repo, env=e.env)
    first = e.adlc("run", "--all")
    e.ok(first.returncode == 0 and e.done() == ["s1", "s2", "s3"], "queue finishes", first.stdout)
    builds_before = [r["role"] for r in e.workers()].count("build")
    rd = e.repo / ".wins-adlc/runs/fake-regression"
    rd.mkdir()
    (rd / "progress.json").write_text(
        json.dumps({"regression": True, "slice": "regression", "fail_first": True, "fixing": "s2", "tip": "s2"}) + "\n"
    )
    (rd / "STOPPED").write_text("stopped mid fix of a replaced check\n")
    p = e.adlc("resume", "fake-regression")
    out = p.stdout + p.stderr
    e.ok(p.returncode == 0 and "Not sending a builder" in out, "a replaced check is not handed to a builder", out)
    e.ok([r["role"] for r in e.workers()].count("build") == builds_before, "no extra build ran", e.workers())
    e.cleanup()


failed = [what for ok, what in RESULTS if not ok]
print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} checks passed")
for what in failed:
    print(f"FAILED: {what}")
sys.exit(1 if failed else 0)
