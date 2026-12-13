#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-r6-apartment-rule-pack
# Spec: specs/v18-residential-generator.md (Rules for every slice, How the look is measured, R6 Apartment Rule Pack)
# Previous check: done/v18-r5-wider-living.sh (must not be weakened; run last, full mode only, and only when every gate of this
# check passed). It holds R5's gates on the sample ("R5's gates on the sample hold") and the chain below it.
#
# As rule 10 asks, nothing here is a hash of the apartment family's drawings or a comparison of the engine's code with base: the
# gates say what is true of the pack, of `rule_check`, and of the family's plans judged by it, so a later slice can run this check.
#
# The pack is checked from outside, through the CLI:
# - its file: ids, origin, no plan named, every rule exploratory, AP-001 and up, and a note that says the ranges and links are
#   the project's own; its kinds, roles and ranges are the family file's (read live, so a later family change carries over); its
#   connections allow every link the family can draw, bedroom and laundry off the dining room too, and none between a bath and
#   the living or dining room;
# - `rule-pack check --archetype residential-multifamily-low-rise` on hand-made graphs in the generator's own form: a whole
#   apartment passes every rule, and each hand-broken copy fails the rule it breaks and nothing else. The rule ids are learnt from
#   the breaks, not assumed from the pack's order: counts, areas and connections first (a break of each fails one rule alone), then
#   each other break's failures less the rules it also breaks by its nature (a bath off the living room is a connection the pack
#   forbids as well). Every AP rule of the pack must be accounted for by one break, the outside-wall rule by the swap below;
# - the sample's plans of the six delivered outlines, judged on their generated graph and on their extracted graph (`run
#   --script`, then `topology`, with each room's kind and role from the generated graph, as the engine does when a family names a
#   pack): every rule but the outside-wall one passes on every plan, and the outside-wall rule on 95% or more. The outside-wall
#   rule is shown to look at the walls: on a passing plan, a bedroom's boundary swapped with that of a lobby no outside wall
#   touches fails it and nothing else; and its verdict agrees with this check's own measure of each bedroom's outside wall (from
#   `building-ir.json`'s rectangles, at wall centre lines) wherever that measure is clear: 2.0 m or more passes, 0.6 m or less fails;
# - the pack switched on in a copy of the family file (`pack_id` naming it), run with `--family-file` on the same runs: for every
#   seed whose plan passes every rule, the same topology graph, building file and script; a program graph that differs only in
#   `pack_id`; a report that adds the rules. It prints how many seeds would change.
#
# ADLC_CHECK_MODE=fast runs every gate of this slice (the sample is 120 runs, each a fraction of a second), the Rust tests of what it
# changes and the repo's checks, and prints `SKIP previous_check_v18_r5_wider_living: fast mode`. ADLC_CHECK_MODE=full (or unset) adds
# the previous check, with the same build command.

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"
MODE="${ADLC_CHECK_MODE:-full}"
if [ "$MODE" != "fast" ]; then
  MODE="full"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-r6-apartment-rule-pack.XXXXXX")"
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

GV="dwg_generator-0.3.0+0123456789ab"

rc=0
python3 - "$ROOT" "$WORK" "$GV" "$MODE" <<'PY' || rc=$?
import collections
import concurrent.futures
import copy
import json
import math
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(sys.argv[1])
WORK = Path(sys.argv[2])
GV = sys.argv[3]
MODE = sys.argv[4]
FAST = MODE == "fast"

BIN = ROOT / "target" / "release" / "bimcraft-cli"
PREV_CHECK = ROOT / "done" / "v18-r5-wider-living.sh"
PREV_ID = "previous_check_v18_r5_wider_living"
FAMILY_ID = "residential-multifamily-low-rise"
PACK_ID = f"{FAMILY_ID}.graph-rules/1"
FAMILY_FILE = ROOT / "crates" / "core" / "data" / "shape-families" / f"{FAMILY_ID}.json"
PACK_FILE = ROOT / "crates" / "core" / "data" / "graph-rules" / f"{FAMILY_ID}.json"
RULE_DOCS = ROOT / "docs" / "areas" / "rule-packs.md"
CORE_SRC = ROOT / "crates" / "core" / "src"

JOBS_INT = min(8, max(1, os.cpu_count() or 4))

SIX = ["bar", "l_shape", "corner_notch", "t_shape", "side_nub", "opposite_wings"]
UNPLACEABLE = ("unplaceable_shape", "unplaceable_graph")
SAME_FILES = ("topology-graph.json", "building-ir.json", "script.bimcraft.txt")
OW_MIN_M = 1.2
OW_CLEAR_PASS_M = 2.0
OW_CLEAR_FAIL_M = 0.6
OW_SHARE = 0.95
SWAP_CLEARANCE_MM = 1000.0
SWAP_PLANS = 3

# A family link type: the edge the generator writes for it, and the pack's means.
CONN = {
    "open_full": ("open", None, "open"),
    "cased": ("open", None, "open"),
    "single": ("door", "swing", "swing"),
    "double": ("door", "double-swing", "swing"),
    "unequal_double": ("door", "double-swing", "swing"),
    "sliding": ("door", "sliding", "sliding"),
    "double_sliding": ("door", "double-sliding", "sliding"),
    "pocket": ("door", "sliding", "sliding"),
    "bifold": ("door", "folding", "folding"),
}

counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}


def report(status, check_id, detail):
    counts[status] += 1
    print(f"{status} {check_id}: {detail}", flush=True)


def finish():
    print(f"SUMMARY ({MODE}): {counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped", flush=True)
    sys.exit(0 if counts["FAIL"] == 0 and counts["PASS"] > 0 else 1)


def skip_all(check_ids, reason):
    for cid in check_ids:
        report("SKIP", cid, reason)


def run_cmd(cmd, cwd=None, env=None):
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        [str(c) for c in cmd],
        cwd=str(cwd or ROOT),
        env=merged,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def parallel(fn, items):
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        return list(ex.map(fn, items))


def last_json(text):
    text = (text or "").strip()
    for cand in [text] + list(reversed(text.splitlines())):
        try:
            obj = json.loads(cand)
        except Exception:
            continue
        if isinstance(obj, dict):
            return obj
    return None


def err_code(proc):
    obj = last_json(proc.stderr) or last_json(proc.stdout)
    if obj is None:
        return None, (proc.stderr or proc.stdout or "").strip()[:200]
    return obj.get("error"), str(obj.get("message") or "")[:200]


def read_json(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def same_num(a, b):
    return is_num(a) and is_num(b) and abs(float(a) - float(b)) <= 1e-9


def short(items, n=5):
    items = list(items)
    return "; ".join(str(x) for x in items[:n]) + (f" (and {len(items) - n} more)" if len(items) > n else "")


# ---------------------------------------------------------------------------------------------------------------------
# rule-pack check, from outside

def rule_check(graph_path):
    """The pack's verdict on one graph file: ({rule id: status}, reply or None, error or None)."""
    p = run_cmd([BIN, "rule-pack", "check", "--archetype", FAMILY_ID, "--graph", graph_path])
    if p.returncode == 0:
        reply = last_json(p.stdout)
        if reply is None or not isinstance(reply.get("checks"), list):
            return None, None, f"exit 0 without a reply holding `checks`: {(p.stdout or '').strip()[:160]}"
        if reply.get("pass") is not True:
            return None, reply, "exit 0 with `pass` not true"
    else:
        reply = last_json(p.stderr)
        if reply is None or reply.get("error") != "rule_violation" or not isinstance(reply.get("checks"), list):
            return None, reply, f"not judged (exit {p.returncode}): {(p.stderr or p.stdout or '').strip()[:200]}"
    verdict = {}
    for c in reply["checks"]:
        if isinstance(c, dict) and isinstance(c.get("id"), str):
            verdict[c["id"]] = c.get("status")
    if not verdict:
        return None, reply, "the reply holds no checks"
    return verdict, reply, None


def failing(verdict):
    return {k for k, v in verdict.items() if v != "PASS"}


def judge_value(name, graph):
    gdir = WORK / "graphs"
    gdir.mkdir(parents=True, exist_ok=True)
    path = gdir / f"{name}.json"
    path.write_text(json.dumps(graph, indent=1) + "\n", encoding="utf-8")
    return rule_check(path)


# ---------------------------------------------------------------------------------------------------------------------
# This check's own measure of outside wall: the building file's rectangles at wall centre lines, as the look measures read them

def subtract_intervals(segs, lo, hi):
    out = []
    for a, b in segs:
        if hi <= a or lo >= b:
            out.append((a, b))
        else:
            if a < lo:
                out.append((a, lo))
            if hi < b:
                out.append((hi, b))
    return out


def outside_segments(all_rects, tr):
    """The pieces of a rectangle's sides that no other rectangle shares: (vertical, at, lo, hi)."""
    x, y, w, h = tr
    out = []
    for vert, at, slo, shi in ((False, y, x, x + w), (False, y + h, x, x + w), (True, x, y, y + h), (True, x + w, y, y + h)):
        segs = [(slo, shi)]
        for r in all_rects:
            if r is tr:
                continue
            rx, ry, rw, rh = r
            if vert and (abs(rx - at) <= 1e-6 or abs(rx + rw - at) <= 1e-6):
                lo, hi = max(slo, ry), min(shi, ry + rh)
                if hi > lo:
                    segs = subtract_intervals(segs, lo, hi)
            if not vert and (abs(ry - at) <= 1e-6 or abs(ry + rh - at) <= 1e-6):
                lo, hi = max(slo, rx), min(shi, rx + rw)
                if hi > lo:
                    segs = subtract_intervals(segs, lo, hi)
        out.extend((vert, at, a, b) for a, b in segs)
    return out


def box_to_segment(rect, seg):
    x, y, w, h = rect
    vert, at, lo, hi = seg
    if vert:
        dx = max(0.0, x - at, at - (x + w))
        dy = max(0.0, lo - (y + h), y - hi)
    else:
        dy = max(0.0, y - at, at - (y + h))
        dx = max(0.0, lo - (x + w), x - hi)
    return math.hypot(dx, dy)


def plan_walls(plan_dir):
    """Per generated room id: its outside wall (m) and how far its rectangles are from the plan's outside (mm)."""
    bldg = read_json(plan_dir / "building-ir.json")
    rects = {}
    all_rects = []
    for sp in bldg.get("spaces") or []:
        rs = [(float(b["x"]), float(b["y"]), float(b["width"]), float(b["depth"])) for b in (sp.get("bounds") or [])]
        rects[sp.get("source_2d")] = rs
        all_rects.extend(rs)
    outline = [s for r in all_rects for s in outside_segments(all_rects, r)]
    out = {}
    for rid, rs in rects.items():
        mine = [s for r in rs for s in outside_segments(all_rects, r)]
        length = sum(b - a for _, _, a, b in mine) / 1000.0
        clearance = min((box_to_segment(r, s) for r in rs for s in outline), default=0.0)
        out[rid] = {"outside_m": length, "clearance_mm": clearance}
    return out


# ---------------------------------------------------------------------------------------------------------------------
# Generating

def sample_params(seed):
    return 6 + (seed % 5), ("jogged" if seed % 2 == 1 else "aligned"), ("on" if seed % 3 == 0 else "off")


def plan_cmd(source, shape, seed, out_dir):
    rooms, interior, bumps = sample_params(seed)
    return [BIN, "generate"] + source + [
        "--seed", str(seed), "--rooms", str(rooms), "--rooms-tol", "0", "--shape", shape,
        "--interior", interior, "--bumps", bumps, "--gridlines", "off", "--out", str(out_dir),
    ]


# =====================================================================================================================
# 1. Release build with the fixed generator version (the same command in both modes)
build = run_cmd(["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"], env={"BIMCRAFT_GENERATOR_VERSION": GV})
OWN = [
    "r6_pack_file",
    "r6_pack_kinds",
    "r6_pack_connections",
    "r6_family_pack_id_null",
    "r6_cli_usage",
    "r6_command_doc",
    "r6_docs",
    "r6_rule_check_dispatch",
    "r6_broken_graphs",
    "r6_sample_builds",
    "r6_family_plans_unjudged",
    "r6_sample_rules",
    "r6_outside_wall_rule",
    "r6_rules_accounted",
    "r6_pack_switched_on",
    "r6_rust_tests",
]
REPO = ["repo_cargo_fmt", "repo_cargo_clippy", "repo_test_generate", "repo_test_cli"]
print(f"MODE {MODE}: {'fast part; ' + PREV_ID + ' skipped' if FAST else 'everything'}", flush=True)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    tail = (build.stderr or build.stdout or "").strip().splitlines()[-8:]
    report("FAIL", "release_build", f"cargo build --release --locked -p bimcraft-cli failed (rc={build.returncode}): {' | '.join(tail)}")
    skip_all(OWN + REPO, "release build failed")
    report("SKIP", PREV_ID, "fast mode" if FAST else "release build failed")
    finish()
report("PASS", "release_build", f"built {BIN.relative_to(ROOT)} with BIMCRAFT_GENERATOR_VERSION={GV}")

# ---------------------------------------------------------------------------------------------------------------------
# 2. The family file, read for what the pack must match
fam = None
fam_err = None
try:
    fam = read_json(FAMILY_FILE)
    if not isinstance(fam, dict) or not isinstance(fam.get("rooms"), dict) or not isinstance(fam.get("links"), list):
        fam_err = f"{FAMILY_FILE.name} has no `rooms` object or `links` list"
        fam = None
except Exception as exc:
    fam_err = f"{FAMILY_FILE.relative_to(ROOT)} unreadable: {exc}"
ROOMS = fam["rooms"] if fam else {}


def type_kind(t):
    rd = ROOMS.get(t)
    return rd.get("kind") if isinstance(rd, dict) else None


def family_link_types(a, b):
    """The link types of the family's link between room types a and b (either way), or []."""
    for l in (fam or {}).get("links") or []:
        if isinstance(l, dict) and {l.get("from"), l.get("to")} == {a, b}:
            return [t for t in (l.get("types") or []) if isinstance(t, str)]
    return []


# 3. The pack file
pack = None
pack_errs = []
if not PACK_FILE.is_file():
    pack_errs.append(f"missing {PACK_FILE.relative_to(ROOT)}")
else:
    try:
        pack = read_json(PACK_FILE)
        if not isinstance(pack, dict):
            pack_errs.append("the pack file is not a JSON object")
            pack = None
    except Exception as exc:
        pack_errs.append(f"invalid JSON in {PACK_FILE.name}: {exc}")
RULE_IDS = []
if pack is not None:
    expect = {
        "schema_version": "graph-rule-pack/1",
        "pack_id": PACK_ID,
        "archetype": FAMILY_ID,
        "origin": "authored_from_generator",
        "reference_plan_count": 0,
    }
    for k, v in expect.items():
        if pack.get(k) != v:
            pack_errs.append(f"{k}={pack.get(k)!r} != {v!r}")
    if pack.get("reference_plans") != []:
        pack_errs.append(f"reference_plans={pack.get('reference_plans')!r} is not empty")
    if pack.get("sources") not in (None, []):
        pack_errs.append(f"sources={pack.get('sources')!r}: a pack with no plan traced names none")
    rules = pack.get("rules")
    if not isinstance(rules, list) or not rules:
        pack_errs.append("no `rules` list")
    else:
        RULE_IDS = [r.get("id") if isinstance(r, dict) else None for r in rules]
        want = [f"AP-{i:03d}" for i in range(1, len(rules) + 1)]
        if RULE_IDS != want:
            pack_errs.append(f"rule ids {RULE_IDS} are not AP-001 and up, in order")
        if len(rules) < 13:
            pack_errs.append(f"{len(rules)} rules; R6 lists at least 13")
        not_expl = [r.get("id") for r in rules if isinstance(r, dict) and r.get("classification") != "exploratory"]
        if not_expl:
            pack_errs.append(f"rules not exploratory: {not_expl}")
    note = pack.get("note") if isinstance(pack.get("note"), str) else ""
    sentences = re.split(r"(?<=[.;:])\s+", note.lower())
    if not any(re.search(r"\bown\b", s) for s in sentences):
        pack_errs.append("the note does not say the ranges and links are the project's own")
    if "family" not in note.lower():
        pack_errs.append("the note does not say the pack was written from the family")
    if not any("trac" in s and re.search(r"\b(no|not|none|never|without)\b", s) for s in sentences):
        pack_errs.append("the note does not say no plan was traced")
if pack_errs:
    report("FAIL", "r6_pack_file", short(pack_errs, 8))
else:
    report("PASS", "r6_pack_file", f"{PACK_ID}: {len(RULE_IDS)} exploratory rules AP-001 to {RULE_IDS[-1]}, authored_from_generator, no plan named; the note says the ranges and links are the project's own, from the family, none traced")

# 4. Its kinds are the family's, with the roles and ranges of its file
kind_errs = []
if fam is None:
    kind_errs.append(fam_err or "no family file")
elif pack is None:
    kind_errs.append("no pack file")
else:
    want = {}
    for t, rd in sorted(ROOMS.items()):
        if not isinstance(rd, dict):
            kind_errs.append(f"rooms.{t} is not an object")
            continue
        k = rd.get("kind")
        c, a = rd.get("count"), rd.get("area_m2")
        if not (isinstance(c, list) and len(c) == 2 and all(is_num(v) for v in c)) or not (
            isinstance(a, list) and len(a) == 2 and all(is_num(v) for v in a)
        ):
            kind_errs.append(f"rooms.{t}: count or area_m2 is not two numbers")
            continue
        w = want.setdefault(k, {"roles": set(), "count": [0, 0], "area": [a[0], a[1]]})
        w["roles"].add(rd.get("role"))
        w["count"] = [w["count"][0] + c[0], w["count"][1] + c[1]]
        w["area"] = [min(w["area"][0], a[0]), max(w["area"][1], a[1])]
    pk = pack.get("kinds") if isinstance(pack.get("kinds"), dict) else {}
    if set(pk) != set(want):
        kind_errs.append(f"kinds {sorted(pk)} != the family's {sorted(want)}")
    for k, w in sorted(want.items()):
        if len(w["roles"]) != 1:
            kind_errs.append(f"the family's room types of kind {k} have roles {sorted(map(str, w['roles']))}")
            continue
        got = pk.get(k)
        if not isinstance(got, dict):
            continue
        role = next(iter(w["roles"]))
        if got.get("role") != role:
            kind_errs.append(f"kinds.{k}.role={got.get('role')!r} != the family's {role!r}")
        gc, ga = got.get("count"), got.get("area_m2")
        if not (isinstance(gc, list) and len(gc) == 2 and same_num(gc[0], w["count"][0]) and same_num(gc[1], w["count"][1])):
            kind_errs.append(f"kinds.{k}.count={gc!r} != the family's {w['count']}")
        if not (isinstance(ga, list) and len(ga) == 2 and same_num(ga[0], w["area"][0]) and same_num(ga[1], w["area"][1])):
            kind_errs.append(f"kinds.{k}.area_m2={ga!r} != the family's {w['area']}")
if kind_errs:
    report("FAIL", "r6_pack_kinds", short(kind_errs, 8))
else:
    report("PASS", "r6_pack_kinds", f"{len(want)} kinds, each with the role, the summed count and the area range of the family's room types: {', '.join(sorted(want))}")

# 5. Its connections allow every link the family can draw, bedroom and laundry off the dining room too, none bath to living/dining
conn_errs = []
if fam is None or pack is None:
    conn_errs.append(fam_err or "no pack file")
else:
    allowed = collections.defaultdict(set)
    for key in ("connections", "folding_connections"):
        for c in pack.get(key) or []:
            pair, means = (c or {}).get("pair"), (c or {}).get("means")
            if isinstance(pair, list) and len(pair) == 2 and isinstance(means, list):
                allowed[tuple(sorted(map(str, pair)))].update(map(str, means))
            else:
                conn_errs.append(f"{key}: a connection without a two-kind `pair` and a `means` list: {c!r}")
    need = []
    for l in fam["links"]:
        a, b = l.get("from"), l.get("to")
        for t in l.get("types") or []:
            need.append((type_kind(a), type_kind(b), t, f"{a} to {b} by {t}"))
            if a == "living" and b in ("bedroom", "laundry"):
                need.append((type_kind("dining"), type_kind(b), t, f"dining to {b} by {t} (as off the living room)"))
    for ka, kb, t, what in need:
        if t not in CONN:
            conn_errs.append(f"the family's link {what}: unknown link type")
            continue
        if CONN[t][2] not in allowed.get(tuple(sorted((str(ka), str(kb)))), set()):
            conn_errs.append(f"{what}: the pack does not allow {ka}-{kb} by {CONN[t][2]}")
    bath_k = type_kind("bath")
    for other in ("living", "dining"):
        pair = tuple(sorted((str(bath_k), str(type_kind(other)))))
        if pair in allowed:
            conn_errs.append(f"the pack joins a {pair[0]} and a {pair[1]} by {sorted(allowed[pair])}")
    for b in ("bedroom", "laundry"):
        if not family_link_types("living", b):
            conn_errs.append(f"the family has no link from living to {b} to carry to the dining room")
if conn_errs:
    report("FAIL", "r6_pack_connections", short(conn_errs, 8))
else:
    report("PASS", "r6_pack_connections", f"{len(need)} kind pairs and means of the family's links allowed (bedroom and laundry off dining too); no bath to living or dining")

# 6. The family's pack_id stays null
if fam is None:
    report("FAIL", "r6_family_pack_id_null", fam_err or "no family file")
elif "pack_id" not in fam or fam.get("pack_id") is not None:
    report("FAIL", "r6_family_pack_id_null", f"{FAMILY_FILE.name}: pack_id={fam.get('pack_id', '(missing)')!r}, not null")
else:
    report("PASS", "r6_family_pack_id_null", f"{FAMILY_FILE.name}: pack_id null, so the pack is ready and not switched on")

# 7. The CLI's usage text names the archetype for `rule-pack check`
usage = run_cmd([BIN])
usage_text = (usage.stdout or "") + (usage.stderr or "")
lines = [ln for ln in usage_text.splitlines() if "rule-pack check" in ln]
if not lines:
    report("FAIL", "r6_cli_usage", "the CLI's usage text has no `rule-pack check` line")
elif not any(FAMILY_ID in ln for ln in lines):
    report("FAIL", "r6_cli_usage", f"the `rule-pack check` usage line does not name {FAMILY_ID}: {lines[0].strip()[:200]}")
else:
    report("PASS", "r6_cli_usage", f"the `rule-pack check` usage line names {FAMILY_ID}")

# 8. The command's docs (`commands`) name it
cmds = run_cmd([BIN, "commands"])
doc = None
try:
    listed = json.loads(cmds.stdout)
    items = listed if isinstance(listed, list) else (listed.get("commands") if isinstance(listed, dict) else None)
    for c in items or []:
        if isinstance(c, dict) and c.get("id") == "rule_check":
            doc = str(c.get("params") or "")
except Exception:
    doc = None
if doc is None:
    report("FAIL", "r6_command_doc", f"`commands` lists no rule_check (exit {cmds.returncode})")
elif FAMILY_ID not in doc:
    report("FAIL", "r6_command_doc", f"rule_check's params doc does not name {FAMILY_ID}: {doc[:160]}")
else:
    report("PASS", "r6_command_doc", f"rule_check's params doc names {FAMILY_ID}")

# 9. docs/areas/rule-packs.md has a paragraph on the pack
doc_errs = []
if not RULE_DOCS.is_file():
    doc_errs.append(f"missing {RULE_DOCS.relative_to(ROOT)}")
else:
    paras = re.split(r"\n\s*\n", RULE_DOCS.read_text(encoding="utf-8"))
    on_pack = [p for p in paras if FAMILY_ID in p and "AP-" in p]
    if not on_pack:
        doc_errs.append(f"no paragraph names the {FAMILY_ID} pack and its AP- rules")
if doc_errs:
    report("FAIL", "r6_docs", "; ".join(doc_errs))
else:
    report("PASS", "r6_docs", f"{RULE_DOCS.relative_to(ROOT)} has a paragraph on the {FAMILY_ID} pack")

# ---------------------------------------------------------------------------------------------------------------------
# 10 and 11. Hand-made graphs in the generator's form: a whole apartment passes; each hand-broken copy fails what it breaks alone

NEEDED_TYPES = ("entry", "living", "dining", "kitchen", "lobby", "bath", "ensuite", "bedroom", "storage", "laundry")


def mk_node(t, label, i, area=None):
    rd = ROOMS[t]
    lo, hi = rd["area_m2"]
    return {
        "id": label, "number": str(101 + i), "name": rd.get("name", t), "level": "Level 1",
        "kind": rd["kind"], "role": rd["role"], "room_type": t,
        "area_m2": round(float(area if area is not None else (lo + hi) / 2.0), 3),
    }


def mk_edge(a, b, conn, exterior=False):
    kind, op, _ = CONN[conn]
    e = {"id": f"{kind}:{a}:{b}", "from": a, "to": b, "kind": kind, "connection": conn}
    if op:
        e["operation"] = op
    if exterior:
        e["exterior"] = True
    return e


def fam_edge(a, b):
    """The family's own edge between two labelled rooms (their type is the label before `_n`), by its first link type."""
    ta, tb = a.split("_")[0] if a.split("_")[-1].isdigit() else a, b.split("_")[0] if b.split("_")[-1].isdigit() else b
    types = family_link_types(ta, tb)
    if not types:
        raise ValueError(f"the family has no link between {ta} and {tb}")
    return mk_edge(a, b, types[0])


def mk_graph(rooms, links, entry="entry"):
    nodes = [mk_node(t, label, i, area) for i, (t, label, area) in enumerate(rooms)]
    return {
        "schema_version": 1, "graph_kind": "2d_topology", "archetype": FAMILY_ID, "seed": 0, "shell": "bar",
        "nodes": nodes,
        "edges": [mk_edge("entry", "exterior", "single", exterior=True)] + [fam_edge(a, b) for a, b in links],
        "entry": {"room": entry},
    }


def drop_edge(g, a, b):
    before = len(g["edges"])
    g["edges"] = [e for e in g["edges"] if {e["from"], e["to"]} != {a, b}]
    if len(g["edges"]) == before:
        raise ValueError(f"no edge {a}-{b} to drop")


def set_area(g, label, area):
    for n in g["nodes"]:
        if n["id"] == label:
            n["area_m2"] = area
            return
    raise ValueError(f"no node {label}")


def add_node(g, t, label, kind=None, area=None):
    n = mk_node(t, label, len(g["nodes"]), area)
    if kind is not None:
        n["kind"] = kind
        n["room_type"] = kind
        n["name"] = kind.title()
    g["nodes"].append(n)


BASE_ROOMS = [
    ("entry", "entry", None), ("living", "living", None), ("dining", "dining", None), ("kitchen", "kitchen", None),
    ("lobby", "lobby", None), ("bath", "bath", None), ("bedroom", "bedroom_1", None), ("bedroom", "bedroom_2", None),
    ("ensuite", "ensuite", None), ("storage", "storage_1", None), ("storage", "storage_2", None), ("laundry", "laundry", None),
]
BASE_LINKS = [
    ("entry", "living"), ("living", "dining"), ("living", "kitchen"), ("living", "lobby"), ("living", "bedroom_1"),
    ("living", "bedroom_2"), ("living", "laundry"), ("lobby", "bath"), ("bedroom_1", "ensuite"), ("bedroom_1", "storage_1"),
    ("bedroom_2", "storage_2"),
]
# One bedroom: the living room has 4 links (entry, kitchen, lobby, bedroom), the bedroom 2 plus its storages.
HUB_ROOMS = [
    ("entry", "entry", None), ("living", "living", None), ("kitchen", "kitchen", None), ("lobby", "lobby", None),
    ("bath", "bath", None), ("bedroom", "bedroom_1", None), ("ensuite", "ensuite", None),
]
HUB_LINKS = [("entry", "living"), ("living", "kitchen"), ("living", "lobby"), ("living", "bedroom_1"), ("lobby", "bath"), ("bedroom_1", "ensuite")]


def hub_graph(storages, living_area=None, bedroom_area=None):
    rooms = [(t, l, (living_area if l == "living" else bedroom_area if l == "bedroom_1" else a)) for t, l, a in HUB_ROOMS]
    rooms += [("storage", f"storage_{i}", None) for i in range(1, storages + 1)]
    return mk_graph(rooms, HUB_LINKS + [("bedroom_1", f"storage_{i}") for i in range(1, storages + 1)])


def base():
    return mk_graph(BASE_ROOMS, BASE_LINKS)


def br_areas(g):
    set_area(g, "bath", 0.5)


def br_counts(g):
    add_node(g, "kitchen", "kitchen_2")
    g["edges"].append(fam_edge("living", "kitchen_2"))


def br_connections(g):
    g["edges"].append(mk_edge("bedroom_1", "bedroom_2", "single"))


def br_edges(g):
    g["edges"].append(mk_edge("living", "ghost", "single"))


def br_kinds(g):
    add_node(g, "storage", "sauna", kind="sauna", area=4.0)
    g["edges"].append(mk_edge("living", "sauna", "single"))


def br_one_entry(g):
    g["entry"] = {"room": "ghost"}
    g["edges"].append(mk_edge("bedroom_2", "exterior", "single", exterior=True))
    add_node(g, "entry", "entry_2")
    g["edges"].append(fam_edge("living", "entry_2"))


def br_entry_opens(g):
    drop_edge(g, "entry", "living")
    g["edges"].append(mk_edge("entry", "laundry", "single"))


def br_kitchen(g):
    drop_edge(g, "living", "kitchen")
    g["edges"].append(mk_edge("lobby", "kitchen", "single"))


def br_storage(g):
    drop_edge(g, "bedroom_2", "storage_2")
    g["edges"].append(mk_edge("living", "storage_2", "sliding"))


def br_bath_living(g):
    g["edges"].append(mk_edge("living", "bath", "single"))


def br_bath_dining(g):
    g["edges"].append(mk_edge("dining", "bath", "single"))


def br_ensuite(g):
    g["edges"].append(mk_edge("bedroom_2", "ensuite", "single"))


def br_reach(g):
    drop_edge(g, "living", "laundry")


def broken(change):
    def make():
        g = base()
        change(g)
        return g

    return make


# name: (graph maker, what it breaks)
CASES = {
    "whole": (base, "nothing"),
    "areas": (broken(br_areas), "areas: a bath of 0.5 m2"),
    "counts": (broken(br_counts), "counts: a second kitchen off the living room"),
    "connections": (broken(br_connections), "connections: a door between two bedrooms"),
    "edges": (broken(br_edges), "edges name spaces: a door to `ghost`"),
    "kinds": (broken(br_kinds), "kinds known: a `sauna` off the living room"),
    "one_entry": (broken(br_one_entry), "one entry: the entry is `ghost`, a second outside door and a second entry space"),
    "entry_opens": (broken(br_entry_opens), "the entry opens into the laundry alone"),
    "kitchen": (broken(br_kitchen), "the kitchen opens off the lobby alone"),
    "storage": (broken(br_storage), "a storage off the living room"),
    "bath_living": (broken(br_bath_living), "the bath off the living room too"),
    "bath_dining": (broken(br_bath_dining), "the bath off the dining room too"),
    "ensuite": (broken(br_ensuite), "the en-suite off a second bedroom"),
    "reach": (broken(br_reach), "the laundry joined to nothing"),
    "hub_whole": (lambda: hub_graph(1), "nothing (one bedroom: living 4 links, bedroom 3)"),
    "hub": (lambda: hub_graph(3), "the hub: the bedroom has 5 links to the living room's 4"),
    "hub_tie": (lambda: hub_graph(2, living_area=17.0, bedroom_area=19.5), "the hub: 4 links each, the bedroom (19.5 m2) larger than the living room (17 m2)"),
    "hub_tie_whole": (lambda: hub_graph(2, living_area=30.0, bedroom_area=19.5), "nothing at the hub: 4 links each, the living room (30 m2) larger"),
}

SYN = {}
syn_errs = []
if fam is None or pack is None:
    syn_errs.append(fam_err or "no pack file")
else:
    missing = [t for t in NEEDED_TYPES if not isinstance(ROOMS.get(t), dict)]
    if missing:
        syn_errs.append(f"the family has no room types {missing} to build the hand-made graphs from")
    else:
        def judge_case(name):
            try:
                g = CASES[name][0]()
            except Exception as exc:
                return name, None, f"{name}: could not build the graph: {exc}"
            verdict, reply, err = judge_value(f"syn-{name}", g)
            return name, (verdict, reply), err

        for name, res, err in parallel(judge_case, list(CASES)):
            if err:
                syn_errs.append(f"{name}: {err}")
            else:
                SYN[name] = res

# 10. rule_check dispatches to the pack: the whole apartment passes, judged by every rule of the pack
disp_errs = list(syn_errs)
if "whole" in SYN:
    verdict, reply = SYN["whole"]
    if reply.get("archetype") != FAMILY_ID or reply.get("pack_id") != PACK_ID:
        disp_errs.append(f"reply archetype={reply.get('archetype')!r}, pack_id={reply.get('pack_id')!r}")
    ap = sorted(k for k in verdict if k.startswith("AP-"))
    if ap != sorted(RULE_IDS):
        disp_errs.append(f"the reply's AP checks {ap} are not the pack's rules {RULE_IDS}")
    if failing(verdict):
        disp_errs.append(f"the whole apartment fails {sorted(failing(verdict))}")
    for n in ("hub_whole",):
        if n in SYN and failing(SYN[n][0]):
            disp_errs.append(f"{n} ({CASES[n][1]}) fails {sorted(failing(SYN[n][0]))}")
elif not disp_errs:
    disp_errs.append("the whole apartment was not judged")
if disp_errs:
    report("FAIL", "r6_rule_check_dispatch", short(disp_errs, 6))
else:
    report("PASS", "r6_rule_check_dispatch", f"rule-pack check --archetype {FAMILY_ID}: {PACK_ID}, all {len(RULE_IDS)} rules pass on a whole apartment (12 rooms) and on a one-bedroom one")

# 11. Each hand-broken graph fails the rule it breaks and nothing else; the rules are learnt from the breaks
ID = {}
brk_errs = list(syn_errs)


def fails_of(name):
    return failing(SYN[name][0]) if name in SYN else None


def learn(concept, case, less=(), must_also=()):
    f = fails_of(case)
    if f is None:
        brk_errs.append(f"{case}: not judged")
        return
    unknown_less = [c for c in less if c not in ID]
    if unknown_less:
        brk_errs.append(f"{case} ({CASES[case][1]}): cannot read it before {unknown_less} are known")
        return
    for c in must_also:
        if ID.get(c) not in f:
            brk_errs.append(f"{case} ({CASES[case][1]}): the {c} rule ({ID.get(c)}) passes, though the break is one of its too; failed {sorted(f)}")
    rest = f - {ID[c] for c in less}
    if len(rest) != 1:
        brk_errs.append(f"{case} ({CASES[case][1]}): fails {sorted(f)}; expected one rule besides {[ID[c] for c in less]}")
        return
    rid = next(iter(rest))
    if concept in ID and ID[concept] != rid:
        brk_errs.append(f"{case}: fails {rid}, where an earlier break of the {concept} rule failed {ID[concept]}")
        return
    ID[concept] = rid


if not brk_errs:
    learn("areas", "areas")
    learn("counts", "counts")
    learn("connections", "connections")
    learn("edges", "edges", less=("connections",))
    learn("kinds", "kinds", less=("connections", "areas", "counts"))
    learn("entry_opens", "entry_opens", less=("connections",))
    learn("kitchen", "kitchen", less=("connections",))
    learn("storage", "storage", less=("connections",))
    learn("bath", "bath_living", less=("connections",), must_also=("connections",))
    learn("bath", "bath_dining", less=("connections",), must_also=("connections",))
    learn("ensuite", "ensuite")
    learn("reach", "reach")
    learn("one_entry", "one_entry", less=("reach", "entry_opens", "counts"))
    learn("hub", "hub", less=("storage",))
    learn("hub", "hub_tie", less=("storage",))
    f = fails_of("hub_tie_whole")
    if f is not None and "hub" in ID and ID["hub"] in f:
        brk_errs.append(f"hub_tie_whole ({CASES['hub_tie_whole'][1]}) fails the hub rule {ID['hub']}: a tie goes to the larger room")
    if f is not None and "storage" in ID and f - {ID["storage"]}:
        brk_errs.append(f"hub_tie_whole fails {sorted(f)}")
    by_id = collections.defaultdict(list)
    for c, rid in ID.items():
        by_id[rid].append(c)
    for rid, cs in by_id.items():
        if len(cs) > 1 and set(cs) != {"bath", "ensuite"}:
            brk_errs.append(f"{rid} is failed by breaks of {sorted(cs)}, which are rules of their own")
if brk_errs:
    report("FAIL", "r6_broken_graphs", short(brk_errs, 6))
else:
    report("PASS", "r6_broken_graphs", f"{len(CASES) - 3} hand-broken graphs each fail what they break and nothing else: " + ", ".join(f"{c}={r}" for c, r in sorted(ID.items(), key=lambda kv: kv[1])))

# ---------------------------------------------------------------------------------------------------------------------
# 12. The sample (the six delivered outlines, seeds 1 to 20, no --unreviewed)
sample_root = WORK / "sample"
sample_root.mkdir(parents=True, exist_ok=True)


def run_sample(task):
    shape, seed = task
    out = sample_root / f"{shape}-s{seed:02d}"
    p = run_cmd(plan_cmd(["--archetype", FAMILY_ID], shape, seed, out))
    rec = {"shape": shape, "seed": seed, "tag": f"{shape}/s{seed}", "out": out, "built": p.returncode == 0, "error": None, "hard": None}
    if p.returncode != 0:
        rec["error"], msg = err_code(p)
        if rec["error"] not in UNPLACEABLE:
            rec["hard"] = f"{rec['tag']}: refused {rec['error']!r} ({msg[:100]})"
    elif not all((out / f).is_file() for f in SAME_FILES + ("program-graph.json", "report.json")):
        rec["built"] = False
        rec["hard"] = f"{rec['tag']}: built without its files"
    return rec


TASKS = [(sh, s) for sh in SIX for s in range(1, 21)]
sample = parallel(run_sample, TASKS)
built = [r for r in sample if r["built"]]
by_shape = collections.Counter(r["shape"] for r in built)
sb_errs = [r["hard"] for r in sample if r["hard"]]
thin = [f"{sh}:{by_shape[sh]}" for sh in SIX if by_shape[sh] < 18]
if thin:
    sb_errs.append(f"outlines under 18 of 20: {thin}")
if sb_errs:
    report("FAIL", "r6_sample_builds", short(sb_errs, 6))
else:
    report("PASS", "r6_sample_builds", f"{len(built)}/120 built, the rest refused as unplaceable; " + ", ".join(f"{sh}:{by_shape[sh]}" for sh in SIX))

# 13. The family's plans are not judged by a pack: program graph pack_id null, report without rules
un_errs = []
for r in built:
    try:
        prog = read_json(r["out"] / "program-graph.json")
        rep = read_json(r["out"] / "report.json")
    except Exception as exc:
        un_errs.append(f"{r['tag']}: unreadable: {exc}")
        continue
    if prog.get("pack_id") is not None:
        un_errs.append(f"{r['tag']}: program-graph pack_id={prog.get('pack_id')!r}")
    if rep.get("rule_set") is not None or rep.get("rules") not in (None, []):
        un_errs.append(f"{r['tag']}: report.json holds rule_set={rep.get('rule_set')!r} and {len(rep.get('rules') or [])} rules")
if not built:
    un_errs.append("no built plans")
if un_errs:
    report("FAIL", "r6_family_plans_unjudged", short(un_errs, 5))
else:
    report("PASS", "r6_family_plans_unjudged", f"{len(built)} plans: program-graph pack_id null, no rules in report.json")

# 14. Each built plan judged on its generated graph and on its extracted graph (run --script, topology, the generated kinds)
ext_root = WORK / "extracted"
ext_root.mkdir(parents=True, exist_ok=True)


def judge_plan(r):
    res = {"gen": None, "ext": None, "errs": [], "ext_graph": None, "walls": None, "type_of": {}, "num_of": {}}
    tag = r["tag"]
    if pack is None:
        res["errs"].append("no pack")
        return r, res
    v, _, err = rule_check(r["out"] / "topology-graph.json")
    if err:
        res["errs"].append(f"{tag} generated graph: {err}")
    res["gen"] = v
    try:
        topo = read_json(r["out"] / "topology-graph.json")
        gen_nodes = {str(n.get("number")): n for n in topo.get("nodes") or []}
        res["type_of"] = {n["id"]: str(n.get("room_type")) for n in topo.get("nodes") or []}
        res["num_of"] = {n["id"]: str(n.get("number")) for n in topo.get("nodes") or []}
        res["walls"] = plan_walls(r["out"])
    except Exception as exc:
        res["errs"].append(f"{tag}: unreadable plan files: {exc}")
        return r, res
    model = ext_root / f"{r['shape']}-s{r['seed']:02d}.bimcraft"
    raw = ext_root / f"{r['shape']}-s{r['seed']:02d}.json"
    p = run_cmd([BIN, "run", "--script", r["out"] / "script.bimcraft.txt", "--save", model])
    if p.returncode != 0 or not model.is_file():
        res["errs"].append(f"{tag}: run --script failed: {(p.stderr or p.stdout).strip()[:120]}")
        return r, res
    p = run_cmd([BIN, "topology", "--model", model, "--out", raw])
    if p.returncode != 0 or not raw.is_file():
        res["errs"].append(f"{tag}: topology failed: {(p.stderr or p.stdout).strip()[:120]}")
        return r, res
    ext = read_json(raw)
    for n in ext.get("nodes") or []:
        g = gen_nodes.get(str(n.get("number")))
        if g is None:
            res["errs"].append(f"{tag}: extracted room {n.get('id')!r} (number {n.get('number')!r}) is not in the generated graph")
            return r, res
        n["kind"] = g.get("kind")
        n["role"] = g.get("role")
    ext["archetype"] = FAMILY_ID
    res["ext_graph"] = ext
    v, _, err = judge_value(f"ext-{r['shape']}-s{r['seed']:02d}", ext)
    if err:
        res["errs"].append(f"{tag} extracted graph: {err}")
    res["ext"] = v
    return r, res


judged = parallel(judge_plan, built)
JUDGED = {r["tag"]: res for r, res in judged}

# The outside-wall rule, learnt from a swap: on a plan that passes every rule on its extracted graph, a bedroom with outside wall
# takes the boundary of a lobby (or another room that is not a bedroom) that no outside wall comes within a metre of.
ow_errs = []
swaps = []
for r, res in judged:
    if len(swaps) >= SWAP_PLANS:
        break
    if res["errs"] or res["ext"] is None or failing(res["ext"]) or res["ext_graph"] is None:
        continue
    walls, type_of, num_of = res["walls"], res["type_of"], res["num_of"]
    beds = [k for k, t in type_of.items() if t == "bedroom" and walls.get(k, {}).get("outside_m", 0) >= OW_CLEAR_PASS_M]
    inner = [
        k for k, t in type_of.items()
        if t != "bedroom" and walls.get(k, {}).get("outside_m", 1) <= 1e-6 and walls.get(k, {}).get("clearance_mm", 0) >= SWAP_CLEARANCE_MM
    ]
    if not beds or not inner:
        continue
    g = copy.deepcopy(res["ext_graph"])
    nodes = {str(n.get("number")): n for n in g["nodes"]}
    b, x = nodes.get(num_of[beds[0]]), nodes.get(num_of[inner[0]])
    if b is None or x is None:
        continue
    for key in ("boundary", "holes"):
        b[key], x[key] = x.get(key), b.get(key)
    v, _, err = judge_value(f"swap-{r['shape']}-s{r['seed']:02d}", g)
    swaps.append((r["tag"], beds[0], inner[0], v, err))
for tag, bed, inner, v, err in swaps:
    if err:
        ow_errs.append(f"swap on {tag}: {err}")
        continue
    f = failing(v)
    if len(f) != 1:
        ow_errs.append(f"{tag}: {bed} given the boundary of {inner} (no outside wall) fails {sorted(f)}, not the outside-wall rule alone")
        continue
    rid = next(iter(f))
    if "outside_wall" in ID and ID["outside_wall"] != rid:
        ow_errs.append(f"{tag}: the swap fails {rid}, another plan's swap {ID['outside_wall']}")
    ID.setdefault("outside_wall", rid)
if not swaps:
    ow_errs.append("no plan that passes every rule has a bedroom with 2 m of outside wall and a room a metre clear of the outside to swap it with")
OW = ID.get("outside_wall")

# 14a. Every rule but the outside-wall one passes on every plan, on both graphs
sr_errs = ["no pack file"] if pack is None else []
ow_pass = {"gen": 0, "ext": 0}
for r, res in judged if pack is not None else []:
    sr_errs.extend(res["errs"])
    for which in ("gen", "ext"):
        v = res[which]
        if v is None:
            continue
        f = failing(v)
        other = sorted(f - ({OW} if OW else set()))
        if other:
            sr_errs.append(f"{r['tag']} {'generated' if which == 'gen' else 'extracted'} graph fails {other}")
        if not OW or OW not in f:
            ow_pass[which] += 1
n_j = len(judged)
if not OW:
    sr_errs.append("the outside-wall rule was not identified, so every rule is required of every plan")
if not judged:
    sr_errs.append("no built plans")
if sr_errs:
    report("FAIL", "r6_sample_rules", f"{len(sr_errs)} problem(s): " + short(sr_errs, 5))
else:
    report("PASS", "r6_sample_rules", f"{n_j} plans of the six outlines pass every rule but {OW} on their generated graph and on their extracted graph (with the generated kinds and roles)")

# 14b. The outside-wall rule: the swap, agreement with this check's own measure, and 95% or more passing
agree = {"pass": 0, "fail": 0, "unclear": 0}
if OW:
    for r, res in judged:
        if res["ext"] is None or res["walls"] is None:
            continue
        beds = [res["walls"].get(k, {}).get("outside_m", 0.0) for k, t in res["type_of"].items() if t == "bedroom"]
        if not beds:
            continue
        least = min(beds)
        failed = OW in failing(res["ext"])
        if least >= OW_CLEAR_PASS_M:
            agree["pass"] += 1
            if failed:
                ow_errs.append(f"{r['tag']}: every bedroom has {least:.2f} m or more of outside wall at the wall centres, and {OW} fails")
        elif least <= OW_CLEAR_FAIL_M:
            agree["fail"] += 1
            if not failed:
                ow_errs.append(f"{r['tag']}: a bedroom has {least:.2f} m of outside wall at the wall centres, and {OW} passes")
        else:
            agree["unclear"] += 1
    for which, label in (("gen", "generated"), ("ext", "extracted")):
        if n_j and ow_pass[which] / n_j < OW_SHARE:
            ow_errs.append(f"{OW} passes on {ow_pass[which]}/{n_j} {label} graphs ({ow_pass[which] / n_j * 100:.1f}% < 95%)")
if ow_errs or not OW:
    report("FAIL", "r6_outside_wall_rule", short(ow_errs or ["not identified"], 6))
else:
    report(
        "PASS",
        "r6_outside_wall_rule",
        f"{OW}: a bedroom given an inner room's boundary fails it alone ({', '.join(t for t, *_ in swaps)}); agrees with the measure on "
        f"{agree['pass']} clear passes and {agree['fail']} clear fails ({agree['unclear']} unclear); passes on {ow_pass['ext']}/{n_j} extracted "
        f"and {ow_pass['gen']}/{n_j} generated graphs",
    )

# 15. Every rule of the pack is accounted for by one break
acc_errs = []
if not RULE_IDS:
    acc_errs.append("no rules")
else:
    seen = collections.defaultdict(list)
    for c, rid in ID.items():
        seen[rid].append(c)
    unaccounted = [rid for rid in RULE_IDS if rid not in seen]
    if unaccounted:
        acc_errs.append(f"rules no break accounts for: {unaccounted}")
    shared = {rid: cs for rid, cs in seen.items() if len(cs) > 1 and set(cs) != {"bath", "ensuite"}}
    if shared:
        acc_errs.append(f"one rule failed by breaks of different rules: {shared}")
    stray = [rid for rid in seen if rid not in RULE_IDS]
    if stray:
        acc_errs.append(f"breaks fail checks that are not rules of the pack: {stray}")
    concepts = {"kinds", "edges", "counts", "areas", "connections", "one_entry", "entry_opens", "kitchen", "storage", "bath", "ensuite", "reach", "hub", "outside_wall"}
    if concepts - set(ID):
        acc_errs.append(f"rules R6 lists that no break found: {sorted(concepts - set(ID))}")
if acc_errs:
    report("FAIL", "r6_rules_accounted", short(acc_errs, 4))
else:
    report("PASS", "r6_rules_accounted", f"all {len(RULE_IDS)} rules are R6's: " + ", ".join(f"{rid} {'/'.join(sorted(c for c, r_ in ID.items() if r_ == rid))}" for rid in RULE_IDS))

# 16. The pack switched on: a copy of the family file naming it, run with --family-file on the same runs
on_errs = []
on_note = ""
if fam is None or pack is None:
    on_errs.append(fam_err or "no pack file")
else:
    on_fam = copy.deepcopy(fam)
    on_fam["pack_id"] = FAMILY_ID
    on_file = WORK / "family-with-pack.json"
    on_file.write_text(json.dumps(on_fam, indent=1) + "\n", encoding="utf-8")
    on_root = WORK / "pack-on"
    on_root.mkdir(parents=True, exist_ok=True)

    def run_on(rec):
        out = on_root / f"{rec['shape']}-s{rec['seed']:02d}"
        p = run_cmd(plan_cmd(["--family-file", on_file], rec["shape"], rec["seed"], out))
        code = None if p.returncode == 0 else err_code(p)
        return rec, out, p.returncode == 0, code

    passing = 0
    changed = 0
    for rec, out, ok, code in parallel(run_on, sample):
        tag = rec["tag"]
        if not ok and code[0] not in UNPLACEABLE:
            on_errs.append(f"{tag}: the family with the pack is refused {code[0]!r} ({code[1][:100]})")
            continue
        if not rec["built"]:
            changed += ok
            continue
        res = JUDGED.get(tag) or {}
        clean = res.get("gen") is not None and res.get("ext") is not None and not failing(res["gen"]) and not failing(res["ext"])
        same = ok and all((out / f).is_file() and (out / f).read_bytes() == (rec["out"] / f).read_bytes() for f in SAME_FILES)
        if not clean:
            if same:
                on_errs.append(f"{tag}: the plan fails {sorted(failing(res.get('gen') or {}) | failing(res.get('ext') or {}))} and the pack, switched on, keeps it")
            changed += 1
            continue
        passing += 1
        if not same:
            on_errs.append(f"{tag}: passes every rule, and the pack switched on " + ("refuses it" if not ok else f"changes {[f for f in SAME_FILES if (out / f).read_bytes() != (rec['out'] / f).read_bytes()]}"))
            changed += 1
            continue
        try:
            p0, p1 = read_json(rec["out"] / "program-graph.json"), read_json(out / "program-graph.json")
            r0, r1 = read_json(rec["out"] / "report.json"), read_json(out / "report.json")
        except Exception as exc:
            on_errs.append(f"{tag}: unreadable: {exc}")
            continue
        if p1.get("pack_id") != PACK_ID:
            on_errs.append(f"{tag}: program-graph pack_id={p1.get('pack_id')!r} != {PACK_ID!r}")
        if {k: v for k, v in p0.items() if k != "pack_id"} != {k: v for k, v in p1.items() if k != "pack_id"}:
            on_errs.append(f"{tag}: program-graph.json differs in more than pack_id")
        rules = r1.get("rules") if isinstance(r1.get("rules"), list) else []
        if sorted(str(x.get("id")) for x in rules if isinstance(x, dict)) != sorted(RULE_IDS) or any(x.get("status") != "PASS" for x in rules if isinstance(x, dict)):
            on_errs.append(f"{tag}: report.json's rules {[(x.get('id'), x.get('status')) for x in rules if isinstance(x, dict)][:4]} are not the pack's, passing")
        if not r1.get("rule_set"):
            on_errs.append(f"{tag}: report.json names no rule_set")
        c0, c1 = r0.get("checks") or [], r1.get("checks") or []
        if any(c not in c1 for c in c0):
            on_errs.append(f"{tag}: report.json loses or changes a check the built-in family's has")
        rest = ("rule_set", "rules", "checks", "summary")
        if {k: v for k, v in r0.items() if k not in rest} != {k: v for k, v in r1.items() if k not in rest}:
            on_errs.append(f"{tag}: report.json differs in more than the rules")
    on_note = f"{changed} of {len(sample)} seeds would change if the pack were switched on; {passing} plans that pass every rule keep their files"
    if passing == 0:
        on_errs.append("no plan passes every rule to compare")
if on_errs:
    report("FAIL", "r6_pack_switched_on", (on_note + "; " if on_note else "") + short(on_errs, 5))
else:
    report("PASS", "r6_pack_switched_on", on_note + ": the same topology graph, building file and script, program graph but pack_id, report plus the rules")

# 17. The Rust tests: the pack's (the family fits it, hand-broken graphs) and the_engine_quotes_no_room_kind with `entry` set aside
rt = run_cmd(["cargo", "test", "--locked", "-p", "bimcraft-core", "--lib", "--", "graph_rules::", "the_engine_quotes_no_room_kind"])
rt_out = (rt.stdout or "") + "\n" + (rt.stderr or "")
ok_tests = re.findall(r"^test\s+(\S+)\s+\.\.\.\s+ok$", rt_out, re.MULTILINE)


def test_file(path):
    parts = path.split("::")[:-1]
    while parts:
        for cand in (CORE_SRC.joinpath(*parts).with_suffix(".rs"), CORE_SRC.joinpath(*parts, "mod.rs")):
            if cand.is_file():
                return cand
        parts = parts[:-1]
    return None


pack_tests = []
for t in ok_tests:
    if not t.startswith("graph_rules::"):
        continue
    f = test_file(t)
    if f is not None and FAMILY_ID in f.read_text(encoding="utf-8"):
        pack_tests.append(t)
quotes = [t for t in ok_tests if t.endswith("the_engine_quotes_no_room_kind")]
if rt.returncode != 0:
    tail = rt_out.strip().splitlines()[-6:]
    report("FAIL", "r6_rust_tests", f"cargo test ... graph_rules:: the_engine_quotes_no_room_kind exited {rt.returncode}: {' | '.join(tail)}")
elif len(pack_tests) < 2 or not quotes:
    report("FAIL", "r6_rust_tests", f"{len(pack_tests)} passing graph_rules:: test(s) in files that name {FAMILY_ID} (want 2: the family fits the pack, hand-broken graphs); the_engine_quotes_no_room_kind passed: {quotes}")
else:
    report("PASS", "r6_rust_tests", f"{len(ok_tests)} tests passed, {len(pack_tests)} of the pack's ({', '.join(t.rsplit('::', 1)[-1] for t in pack_tests[:4])}), and {len(quotes)} the_engine_quotes_no_room_kind")

# ---------------------------------------------------------------------------------------------------------------------
# Repo checks, then the previous check, only when every gate of this slice passed
if counts["FAIL"] > 0:
    skip_all(REPO, "an earlier R6 check failed")
    report("SKIP", PREV_ID, "fast mode" if FAST else "an earlier R6 check failed")
    finish()

for cid, cmd in (
    ("repo_cargo_fmt", ["cargo", "fmt", "--check"]),
    ("repo_cargo_clippy", ["cargo", "clippy", "--locked", "-p", "bimcraft-core", "-p", "bimcraft-cli", "--all-targets", "--", "-D", "warnings"]),
    ("repo_test_generate", ["cargo", "test", "--locked", "-p", "bimcraft-core", "--lib", "generate::"]),
    ("repo_test_cli", ["cargo", "test", "--locked", "-p", "bimcraft-cli"]),
):
    p = run_cmd(cmd)
    if p.returncode != 0:
        tail = ((p.stderr or "") + "\n" + (p.stdout or "")).strip().splitlines()[-6:]
        report("FAIL", cid, f"exited {p.returncode}: {' | '.join(tail)}")
    else:
        report("PASS", cid, " ".join(cmd))

if FAST:
    report("SKIP", PREV_ID, "fast mode")
    finish()
if counts["FAIL"] > 0:
    report("SKIP", PREV_ID, "an earlier repo check failed")
    finish()
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", PREV_ID, f"missing or not executable: {PREV_CHECK.relative_to(ROOT)}")
    finish()
prev_env = dict(os.environ)
prev_env["ADLC_CHECK_MODE"] = "full"
prev = subprocess.run([str(PREV_CHECK), str(ROOT)], cwd=str(ROOT), env=prev_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
prev_lines = (prev.stdout or "").splitlines()
prev_summary = next((ln for ln in reversed(prev_lines) if ln.startswith("SUMMARY")), "(no summary)")
if prev.returncode != 0:
    prev_fails = [ln for ln in prev_lines if ln.startswith("FAIL ")]
    report("FAIL", PREV_ID, f"exited {prev.returncode} ({prev_summary}): " + ("; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]))
else:
    report("PASS", PREV_ID, prev_summary)
finish()
PY
exit "$rc"
