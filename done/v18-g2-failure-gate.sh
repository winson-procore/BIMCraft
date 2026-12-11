#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-g2-failure-gate
# Spec: specs/v18-synthetic-drawing-handoff.md (Section 3 G2, Section 4 P0 Gates)
# Previous check: done/v18-g4-layout-gate.sh (must not be weakened)

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-g2-failure-gate.XXXXXX")"
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

GV="dwg_generator-0.3.0+0123456789ab"

rc=0
python3 - "$ROOT" "$WORK" "$GV" <<'PY' || rc=$?
import collections
import concurrent.futures
import csv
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
BIN = ROOT / "target" / "release" / "bimcraft-cli"
PREV_CHECK = ROOT / "done" / "v18-g4-layout-gate.sh"
JOBS = str(min(8, max(1, os.cpu_count() or 4)))
JOBS_INT = int(JOBS)

BASELINE_SHAPES = {
    "bar",
    "corner_notch",
    "court",
    "l_shape",
    "narrow_bar",
    "opposite_wings",
    "side_nub",
    "stepped",
    "t_shape",
}
SLUG_RE = re.compile(r"^[a-z][a-z-]*$")

# Pre-G2 baseline room net-area ranges (m^2) by reviewed archetype and room_type (non-spine rooms).
# G2 requires widening room size distributions across archetypes without producing degenerate geometry.
PRE_G2_AREA_BOUNDS = {
    "clinic": {
        "lobby": (8.0, 36.0),
        "waiting": (10.0, 40.0),
        "exam": (7.5, 14.0),
        "restroom": (2.5, 8.0),
        "staff_room": (7.0, 22.0),
        "nurse_station": (5.0, 16.0),
        "clean_storage": (2.5, 10.0),
    },
    "hospital": {
        "entry_lobby": (20.0, 90.0),
        "waiting_reception": (10.0, 60.0),
        "exam": (8.0, 16.0),
        "consult": (9.0, 18.0),
        "patient_room": (7.0, 30.0),
        "treatment_bay": (6.0, 14.0),
        "nurse_station": (6.0, 25.0),
        "staff_support": (8.0, 30.0),
        "clean_utility": (6.0, 16.0),
        "dirty_utility": (6.0, 16.0),
        "med_supply": (5.0, 16.0),
        "equipment_storage": (4.0, 25.0),
        "restroom": (3.0, 12.0),
        "imaging_diagnostic": (18.0, 50.0),
        "procedure_lab": (12.0, 45.0),
    },
    "medical-day": {
        "waiting": (10.0, 60.0),
        "treatment_bay": (8.0, 20.0),
        "treatment_room": (10.0, 22.0),
        "anteroom": (3.0, 9.0),
        "isolation": (12.0, 26.0),
        "iso_washroom": (3.0, 8.0),
        "washroom": (3.0, 8.0),
        "medication": (6.0, 16.0),
        "clean_utility": (6.0, 16.0),
        "soiled_utility": (6.0, 16.0),
        "staff_work": (8.0, 30.0),
        "staff_station": (1.0, 4.0),
        "office": (8.0, 16.0),
        "meeting": (12.0, 36.0),
        "storage": (4.0, 14.0),
        "alcove": (2.0, 7.0),
        "shell": (15.0, 50.0),
        "shell_annex": (15.0, 50.0),
        "plant": (8.0, 32.0),
        "shaft": (2.0, 11.0),
    },
    "office-pattern": {
        "lobby": (12.0, 60.0),
        "private_office": (6.0, 28.0),
        "conference": (8.0, 45.0),
        "restroom": (4.0, 16.0),
        "pantry": (6.0, 28.0),
        "focus_room": (4.0, 18.0),
        "open_office": (30.0, 180.0),
    },
    "studio-office": {
        "reception": (8.0, 55.0),
        "passage": (3.0, 55.0),
        "meeting": (8.0, 45.0),
        "store": (2.0, 18.0),
        "wc": (2.0, 10.0),
        "studio": (60.0, 300.0),
    },
    "school": {
        "lobby": (12.0, 100.0),
        "classroom": (35.0, 85.0),
        "restroom": (6.0, 30.0),
        "office": (9.0, 30.0),
        "staff_room": (15.0, 50.0),
        "library": (30.0, 160.0),
        "storage": (3.0, 20.0),
    },
    "house": {
        "bath": (2.5, 10.0),
        "bedroom": (7.0, 25.0),
        "closet": (0.5, 6.0),
        "deck": (6.0, 30.0),
        "dining": (6.0, 25.0),
        "garage": (15.0, 45.0),
        "kitchen": (8.0, 30.0),
        "laundry": (1.5, 8.0),
        "library": (4.0, 20.0),
        "living": (12.0, 45.0),
        "porch": (3.0, 25.0),
        "utility": (1.5, 8.0),
    },
}

counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}


def report(status, check_id, detail):
    counts[status] += 1
    print(f"{status} {check_id}: {detail}", flush=True)


def run_cmd(cmd, cwd=None, env=None):
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=merged_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def write_json(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")


def read_manifest(path):
    with path.open("r", encoding="utf-8", newline="") as f:
        reader = csv.DictReader(f)
        return list(reader.fieldnames or []), list(reader)


def percentile(sorted_vals, p):
    if not sorted_vals:
        return 0.0
    idx = (len(sorted_vals) - 1) * p
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return float(sorted_vals[lo])
    frac = idx - lo
    return sorted_vals[lo] * (1.0 - frac) + sorted_vals[hi] * frac


def deliver_run(brief_obj, delivery_id, out_dir, jobs=JOBS, rerun=0):
    brief_path = WORK / f"brief-{delivery_id}.json"
    write_json(brief_path, brief_obj)
    return run_cmd(
        [
            str(BIN),
            "deliver",
            "--brief",
            str(brief_path),
            "--delivery-id",
            delivery_id,
            "--rights",
            "emailed",
            "--out",
            str(out_dir),
            "--rerun",
            str(rerun),
            "--jobs",
            str(jobs),
        ],
        cwd=ROOT,
    )


def verify_failure_report_schema(reply, rows, expected_requested, is_v2, label):
    errors = []
    if not isinstance(reply, dict):
        return [f"{label}: reply is not a JSON object"]

    for key in (
        "requested_seeds",
        "delivered_seeds",
        "skipped_seeds",
        "failure_rate",
        "skip_codes",
        "failure_by_building_type",
        "failure_by_shape",
    ):
        if key not in reply:
            errors.append(f"{label}: missing required G2 field {key!r}")
    if errors:
        return errors

    req = reply["requested_seeds"]
    deliv = reply["delivered_seeds"]
    skp = reply["skipped_seeds"]
    frate = reply["failure_rate"]
    scodes = reply["skip_codes"]
    skipped_list = reply.get("skipped")

    if not isinstance(req, int) or req != expected_requested:
        errors.append(f"{label}: requested_seeds={req!r} != {expected_requested}")
    if not isinstance(deliv, int) or deliv != len(rows) or deliv != reply.get("files"):
        errors.append(f"{label}: delivered_seeds={deliv!r} != manifest={len(rows)} / files={reply.get('files')!r}")
    if not isinstance(skipped_list, list) or not isinstance(skp, int) or skp != len(skipped_list):
        errors.append(f"{label}: skipped_seeds={skp!r} != len(skipped)={len(skipped_list) if isinstance(skipped_list, list) else 'N/A'}")
    if isinstance(req, int) and isinstance(deliv, int) and isinstance(skp, int) and deliv + skp != req:
        errors.append(f"{label}: delivered_seeds({deliv}) + skipped_seeds({skp}) != requested_seeds({req})")

    expected_rate = (skp / req) if (isinstance(req, int) and req > 0 and isinstance(skp, int)) else 0.0
    if not isinstance(frate, (int, float)) or not math.isfinite(frate):
        errors.append(f"{label}: failure_rate={frate!r} is not finite numeric")
    elif abs(frate - expected_rate) > 0.0005:
        errors.append(f"{label}: failure_rate={frate} != skipped/requested={expected_rate:.6f}")

    if not isinstance(scodes, dict):
        errors.append(f"{label}: skip_codes is not an object")
    elif isinstance(skipped_list, list):
        actual_codes = collections.Counter()
        for idx, item in enumerate(skipped_list):
            if not isinstance(item, dict) or not isinstance(item.get("error"), str) or not item["error"].strip():
                errors.append(f"{label}: skipped[{idx}] missing non-empty string error code")
            else:
                actual_codes[item["error"]] += 1
        if scodes != dict(actual_codes):
            errors.append(f"{label}: skip_codes={scodes} != counted skipped codes {dict(actual_codes)}")

    if is_v2:
        manifest_bt = collections.Counter(r["building_type"] for r in rows)
        manifest_sh = collections.Counter(r["shape"] for r in rows)
        for field_name, manifest_counts, check_slugs in (
            ("failure_by_building_type", manifest_bt, True),
            ("failure_by_shape", manifest_sh, False),
        ):
            grp = reply[field_name]
            if not isinstance(grp, dict) or not grp:
                errors.append(f"{label}: {field_name} missing or empty")
                continue
            sum_req = 0
            sum_del = 0
            sum_skp = 0
            for k, entry in grp.items():
                if check_slugs and not SLUG_RE.match(k):
                    errors.append(f"{label}: {field_name} has invalid slug {k!r}")
                if not isinstance(entry, dict):
                    errors.append(f"{label}: {field_name}[{k!r}] is not an object")
                    continue
                missing_k = [f for f in ("requested", "delivered", "skipped", "failure_rate") if f not in entry]
                if missing_k:
                    errors.append(f"{label}: {field_name}[{k!r}] missing {missing_k}")
                    continue
                g_req, g_del, g_skp, g_rate = (
                    entry["requested"],
                    entry["delivered"],
                    entry["skipped"],
                    entry["failure_rate"],
                )
                if not (isinstance(g_req, int) and isinstance(g_del, int) and isinstance(g_skp, int)):
                    errors.append(f"{label}: {field_name}[{k!r}] non-integer counts")
                    continue
                if g_req < 0 or g_del < 0 or g_skp < 0 or g_del + g_skp != g_req:
                    errors.append(f"{label}: {field_name}[{k!r}] invalid partition {entry}")
                exp_r = (g_skp / g_req) if g_req > 0 else 0.0
                if not isinstance(g_rate, (int, float)) or abs(g_rate - exp_r) > 0.0005:
                    errors.append(f"{label}: {field_name}[{k!r}] failure_rate={g_rate} != {exp_r:.6f}")
                if g_del != manifest_counts.get(k, 0):
                    errors.append(f"{label}: {field_name}[{k!r}].delivered={g_del} != manifest {manifest_counts.get(k, 0)}")
                sum_req += g_req
                sum_del += g_del
                sum_skp += g_skp
            extra_manifest = set(manifest_counts.keys()) - set(grp.keys())
            if extra_manifest:
                errors.append(f"{label}: {field_name} missing delivered keys {sorted(extra_manifest)}")
            if sum_req != req or sum_del != deliv or sum_skp != skp:
                errors.append(
                    f"{label}: {field_name} totals ({sum_req}, {sum_del}, {sum_skp}) != top-level ({req}, {deliv}, {skp})"
                )

    return errors


def check_walls_no_overlap(walls):
    """Verify every wall has valid length and no two walls overlap collinearly or cross strictly in interior."""
    segs = []
    for idx, w in enumerate(walls):
        s = w.get("start")
        e = w.get("end")
        if not (isinstance(s, list) and len(s) == 2 and isinstance(e, list) and len(e) == 2):
            return f"wall[{idx}] malformed endpoints"
        x0, y0 = float(s[0]), float(s[1])
        x1, y1 = float(e[0]), float(e[1])
        if not all(math.isfinite(v) for v in (x0, y0, x1, y1)):
            return f"wall[{idx}] non-finite coords"
        length = math.hypot(x1 - x0, y1 - y0)
        if length < 50.0:
            return f"wall[{idx}] degenerate length {length:.1f} mm (< 50 mm)"
        segs.append((x0, y0, x1, y1))

    n = len(segs)
    for i in range(n):
        ax0, ay0, ax1, ay1 = segs[i]
        a_vert = abs(ax1 - ax0) <= 1.0
        a_horiz = abs(ay1 - ay0) <= 1.0
        for j in range(i + 1, n):
            bx0, by0, bx1, by1 = segs[j]
            b_vert = abs(bx1 - bx0) <= 1.0
            b_horiz = abs(by1 - by0) <= 1.0
            if a_vert and b_vert:
                if abs(ax0 - bx0) <= 1.0:
                    alo, ahi = (ay0, ay1) if ay0 <= ay1 else (ay1, ay0)
                    blo, bhi = (by0, by1) if by0 <= by1 else (by1, by0)
                    ov = min(ahi, bhi) - max(alo, blo)
                    if ov > 1.0:
                        return f"vertical walls {i} & {j} overlap by {ov:.1f} mm at x={ax0:.0f}"
            elif a_horiz and b_horiz:
                if abs(ay0 - by0) <= 1.0:
                    alo, ahi = (ax0, ax1) if ax0 <= ax1 else (ax1, ax0)
                    blo, bhi = (bx0, bx1) if bx0 <= bx1 else (bx1, bx0)
                    ov = min(ahi, bhi) - max(alo, blo)
                    if ov > 1.0:
                        return f"horizontal walls {i} & {j} overlap by {ov:.1f} mm at y={ay0:.0f}"
            elif a_vert and b_horiz:
                blo, bhi = (bx0, bx1) if bx0 <= bx1 else (bx1, bx0)
                alo, ahi = (ay0, ay1) if ay0 <= ay1 else (ay1, ay0)
                if blo + 1.0 < ax0 < bhi - 1.0 and alo + 1.0 < by0 < ahi - 1.0:
                    return f"walls {i} & {j} cross strictly at ({ax0:.0f}, {by0:.0f})"
            elif a_horiz and b_vert:
                alo, ahi = (ax0, ax1) if ax0 <= ax1 else (ax1, ax0)
                blo, bhi = (by0, by1) if by0 <= by1 else (by1, by0)
                if alo + 1.0 < bx0 < ahi - 1.0 and blo + 1.0 < ay0 < bhi - 1.0:
                    return f"walls {i} & {j} cross strictly at ({bx0:.0f}, {ay0:.0f})"
    return None


def inspect_plan(idx, row):
    pdir = WORK / "sampled_plans" / f"p{idx:03d}-{row['archetype']}-s{row['seed']}"
    gen = run_cmd(
        [
            str(BIN),
            "generate",
            "--archetype",
            row["archetype"],
            "--seed",
            row["seed"],
            "--rooms",
            row["rooms"],
            "--rooms-tol",
            "0",
            "--shape",
            row["shape"],
            "--interior",
            row["interior"],
            "--bumps",
            row["bumps"],
            "--gridlines",
            row["gridlines"],
            "--out",
            str(pdir),
        ],
        cwd=ROOT,
    )
    tag = f"{row['archetype']} s{row['seed']}"
    if gen.returncode != 0:
        return {"tag": tag, "row": row, "error": f"generate failed: {(gen.stderr or gen.stdout).strip()[:160]}"}

    try:
        topo = json.loads((pdir / "topology-graph.json").read_text(encoding="utf-8"))
        bldg = json.loads((pdir / "building-ir.json").read_text(encoding="utf-8"))
        rep = json.loads((pdir / "report.json").read_text(encoding="utf-8"))
        mf = json.loads((pdir / "manifest.json").read_text(encoding="utf-8"))
    except Exception as exc:
        return {"tag": tag, "row": row, "error": f"failed to read generated JSON artifacts: {exc}"}

    geom_errors = []

    # Layout hash parity with manifest.csv
    if mf.get("building") != row["layout"]:
        geom_errors.append(f"{tag}: manifest.json building={mf.get('building')!r} != manifest.csv layout={row['layout']!r}")

    # Internal report & rule-pack checks
    fail_cnt = (rep.get("summary") or {}).get("fail", -1)
    if fail_cnt != 0:
        geom_errors.append(f"{tag}: report.summary.fail={fail_cnt} != 0")
    failed_rules = [r.get("id") for r in (rep.get("rules") or []) if r.get("status") == "FAIL"]
    if failed_rules:
        geom_errors.append(f"{tag}: failed pack rules {failed_rules}")

    # Plan extents within [3,000, 2,000,000] mm
    fp = bldg.get("footprint") or {}
    fw, fd = fp.get("width"), fp.get("depth")
    if not (isinstance(fw, (int, float)) and isinstance(fd, (int, float))):
        geom_errors.append(f"{tag}: missing footprint width/depth")
    else:
        if not (3000 <= fw <= 2_000_000 and 3000 <= fd <= 2_000_000):
            geom_errors.append(f"{tag}: footprint {fw}x{fd} mm outside [3000, 2000000] mm")

    # Walls: extents and no overlapping/crossing walls
    walls = bldg.get("walls") or []
    if not walls:
        geom_errors.append(f"{tag}: building-ir.json has no walls")
    else:
        wall_err = check_walls_no_overlap(walls)
        if wall_err:
            geom_errors.append(f"{tag}: {wall_err}")
        else:
            xs = [p[0] for w in walls for p in (w["start"], w["end"])]
            ys = [p[1] for w in walls for p in (w["start"], w["end"])]
            wx = max(xs) - min(xs)
            wy = max(ys) - min(ys)
            if not (3000 <= wx <= 2_000_000 and 3000 <= wy <= 2_000_000):
                geom_errors.append(f"{tag}: wall bbox {wx}x{wy} mm outside [3000, 2000000] mm")

    # Rooms: no slivers, no degenerate areas, no overlapping room rectangles
    nodes = topo.get("nodes") or []
    node_by_id = {n.get("id"): n for n in nodes}
    rooms_out = []
    for n in nodes:
        area = n.get("area_m2")
        if not isinstance(area, (int, float)) or not math.isfinite(area) or area < 0.5:
            geom_errors.append(f"{tag}: room {n.get('id')} degenerate area_m2={area!r}")
        else:
            rooms_out.append(
                {
                    "room_type": n.get("room_type", ""),
                    "role": n.get("role", ""),
                    "area_m2": float(area),
                }
            )

    spaces = bldg.get("spaces") or []
    all_rects = []
    for sp in spaces:
        bounds = sp.get("bounds")
        src = sp.get("source_2d")
        node = node_by_id.get(src) or {}
        role = node.get("role", "")
        if not isinstance(bounds, list) or not bounds:
            geom_errors.append(f"{tag}: space {src} has empty bounds")
            continue
        for b in bounds:
            x, y, w, d = b.get("x"), b.get("y"), b.get("width"), b.get("depth")
            if not all(isinstance(v, (int, float)) and math.isfinite(v) for v in (x, y, w, d)):
                geom_errors.append(f"{tag}: space {src} non-finite rect {b}")
                continue
            if w <= 0 or d <= 0:
                geom_errors.append(f"{tag}: space {src} non-positive rect {w}x{d} mm")
            elif (role != "circulation" or len(bounds) == 1) and (w < 600 or d < 600):
                geom_errors.append(f"{tag}: space {src} sliver rect {w}x{d} mm (< 600 mm)")
            all_rects.append((src, x, y, w, d))
        if bounds:
            xs0 = [b["x"] for b in bounds if isinstance(b.get("x"), (int, float))]
            ys0 = [b["y"] for b in bounds if isinstance(b.get("y"), (int, float))]
            xs1 = [b["x"] + b["width"] for b in bounds if isinstance(b.get("x"), (int, float)) and isinstance(b.get("width"), (int, float))]
            ys1 = [b["y"] + b["depth"] for b in bounds if isinstance(b.get("y"), (int, float)) and isinstance(b.get("depth"), (int, float))]
            if xs0 and ys0 and xs1 and ys1:
                span_w = max(xs1) - min(xs0)
                span_d = max(ys1) - min(ys0)
                if span_w < 600 or span_d < 600:
                    geom_errors.append(f"{tag}: space {src} sliver bbox {span_w}x{span_d} mm (< 600 mm)")
        if role != "circulation" and len(bounds) == 1:
            w, d = bounds[0].get("width"), bounds[0].get("depth")
            if isinstance(w, (int, float)) and isinstance(d, (int, float)) and min(w, d) > 0:
                ratio = max(w, d) / min(w, d)
                if ratio > 7.0:
                    geom_errors.append(f"{tag}: non-circulation space {src} sliver aspect ratio {ratio:.2f} (> 7.0)")

    for i in range(len(all_rects)):
        s1, x1, y1, w1, d1 = all_rects[i]
        for j in range(i + 1, len(all_rects)):
            s2, x2, y2, w2, d2 = all_rects[j]
            if x1 < x2 + w2 and x2 < x1 + w1 and y1 < y2 + d2 and y2 < y1 + d1:
                geom_errors.append(f"{tag}: overlapping room rectangles between {s1} and {s2}")
                break

    return {"tag": tag, "row": row, "error": None, "geom_errors": geom_errors, "rooms": rooms_out}


def finish():
    print(
        f"SUMMARY: {counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped",
        flush=True,
    )
    sys.exit(0 if counts["FAIL"] == 0 and counts["PASS"] > 0 else 1)


# 1. Run previous check (done/v18-g4-layout-gate.sh) without weakening it
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", "previous_check_v18_g4_layout_gate", f"missing or not executable: {PREV_CHECK}")
else:
    prev = run_cmd([str(PREV_CHECK), str(ROOT)], cwd=ROOT)
    prev_lines = (prev.stdout or "").splitlines()
    prev_summary = next((l for l in reversed(prev_lines) if l.startswith("SUMMARY:")), "(no summary)")
    if prev.returncode != 0:
        prev_fails = [l for l in prev_lines if l.startswith("FAIL ")]
        detail = "; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]
        report("FAIL", "previous_check_v18_g4_layout_gate", f"exited {prev.returncode} ({prev_summary}): {detail}")
    else:
        report("PASS", "previous_check_v18_g4_layout_gate", prev_summary)

# Build the release binary with this check's generator version, whatever the previous check left behind
build = run_cmd(
    ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
    cwd=ROOT,
    env={"BIMCRAFT_GENERATOR_VERSION": GV},
)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    for sid in (
        "g2_failure_report_schema_and_exact_parity",
        "g2_failure_rate_thresholds_and_non_starvation",
        "g2_deterministic_skip_codes_and_unplaceable_handling",
        "g2_pinned_building_types_failure_reporting",
        "g2_wider_room_size_distributions",
        "g2_geometry_quality_no_slivers_overlaps_or_bad_extents",
    ):
        report("SKIP", sid, "release binary unavailable")
    finish()

# 2. 1,000-seed unpinned v2 delivery for G2 failure-rate reporting & room-size sampling
bench_out = WORK / "g2-bench1000"
bench_brief = {"schema_version": 2, "batches": [{"first_seed": 1000000, "count": 1000}]}
bench_proc = deliver_run(bench_brief, "g2bench1000", bench_out, jobs=JOBS, rerun=0)
bench_reply = None
bench_rows = []
bench_dir = bench_out / GV / "g2bench1000"

if bench_proc.returncode != 0:
    report(
        "FAIL",
        "g2_failure_report_schema_and_exact_parity",
        f"deliver exited {bench_proc.returncode}: {(bench_proc.stderr or bench_proc.stdout).strip()[:260]}",
    )
else:
    try:
        bench_reply = json.loads(bench_proc.stdout)
    except Exception as exc:
        report("FAIL", "g2_failure_report_schema_and_exact_parity", f"stdout is not valid JSON: {exc}")
    else:
        manifest_path = bench_dir / "manifest.csv"
        if not manifest_path.is_file():
            report("FAIL", "g2_failure_report_schema_and_exact_parity", f"missing {manifest_path}")
        else:
            _, bench_rows = read_manifest(manifest_path)
            errs = verify_failure_report_schema(bench_reply, bench_rows, 1000, True, "g2bench1000")
            if errs:
                report("FAIL", "g2_failure_report_schema_and_exact_parity", "; ".join(errs[:8]))
            else:
                report(
                    "PASS",
                    "g2_failure_report_schema_and_exact_parity",
                    (
                        f"requested={bench_reply['requested_seeds']}, delivered={bench_reply['delivered_seeds']}, "
                        f"skipped={bench_reply['skipped_seeds']}, failure_rate={bench_reply['failure_rate']:.4f}, "
                        f"skip_codes={bench_reply['skip_codes']}, "
                        f"types={len(bench_reply['failure_by_building_type'])}, shapes={len(bench_reply['failure_by_shape'])}"
                    ),
                )

# 3. G2 failure-rate thresholds & non-starvation on 1,000 seeds + independent 200-seed batch
if bench_reply is None or not bench_rows:
    report("SKIP", "g2_failure_rate_thresholds_and_non_starvation", "bench1000 did not produce rows")
else:
    thresh_errs = []
    overall_rate = bench_reply.get("failure_rate", 1.0)
    if overall_rate > 0.15:
        thresh_errs.append(f"bench1000 overall failure_rate={overall_rate:.4f} > 0.15")

    by_bt = bench_reply.get("failure_by_building_type") or {}
    by_sh = bench_reply.get("failure_by_shape") or {}
    delivered_n = len(bench_rows)

    worst_bt = (0.0, "")
    for bt, entry in sorted(by_bt.items()):
        r = entry.get("failure_rate", 1.0)
        if r > worst_bt[0]:
            worst_bt = (r, bt)
        if r > 0.25:
            thresh_errs.append(f"building_type={bt} failure_rate={r:.4f} > 0.25")
        share = entry.get("delivered", 0) / delivered_n
        if share < 0.05:
            thresh_errs.append(f"building_type={bt} delivered share={share:.4f} < 0.05 (starved)")

    missing_sh = sorted(BASELINE_SHAPES - set(by_sh.keys()))
    if missing_sh:
        thresh_errs.append(f"failure_by_shape missing baseline shapes {missing_sh}")
    worst_sh = (0.0, "")
    for sh, entry in sorted(by_sh.items()):
        r = entry.get("failure_rate", 1.0)
        if r > worst_sh[0]:
            worst_sh = (r, sh)
        if r > 0.25:
            thresh_errs.append(f"shape={sh} failure_rate={r:.4f} > 0.25")
        share = entry.get("delivered", 0) / delivered_n
        if share < 0.05:
            thresh_errs.append(f"shape={sh} delivered share={share:.4f} < 0.05 (starved)")

    # Second independent seed window (200 seeds) to catch seed-window overfitting
    s200_out = WORK / "g2-s200"
    s200_proc = deliver_run(
        {"schema_version": 2, "batches": [{"first_seed": 5000000, "count": 200}]},
        "g2s200",
        s200_out,
        jobs=JOBS,
        rerun=0,
    )
    if s200_proc.returncode != 0:
        thresh_errs.append(f"200-seed window exited {s200_proc.returncode}")
    else:
        try:
            s200_reply = json.loads(s200_proc.stdout)
        except Exception as exc:
            thresh_errs.append(f"g2s200 stdout is not valid JSON: {exc}")
        else:
            s200_manifest = s200_out / GV / "g2s200" / "manifest.csv"
            s200_rows = read_manifest(s200_manifest)[1] if s200_manifest.is_file() else []
            if not s200_manifest.is_file():
                thresh_errs.append(f"g2s200 missing {s200_manifest}")
            thresh_errs.extend(verify_failure_report_schema(s200_reply, s200_rows, 200, True, "g2s200"))
            if s200_reply.get("failure_rate", 1.0) > 0.15:
                thresh_errs.append(f"g2s200 failure_rate={s200_reply['failure_rate']:.4f} > 0.15")
            for bt, e in (s200_reply.get("failure_by_building_type") or {}).items():
                if e.get("failure_rate", 1.0) > 0.25:
                    thresh_errs.append(f"g2s200 building_type={bt} failure_rate={e['failure_rate']:.4f} > 0.25")
            for sh, e in (s200_reply.get("failure_by_shape") or {}).items():
                if e.get("failure_rate", 1.0) > 0.25:
                    thresh_errs.append(f"g2s200 shape={sh} failure_rate={e['failure_rate']:.4f} > 0.25")

    if thresh_errs:
        report("FAIL", "g2_failure_rate_thresholds_and_non_starvation", "; ".join(thresh_errs[:8]))
    else:
        target_note = "meets <=5% target" if overall_rate <= 0.05 else "above 5% target but <=15% gate"
        report(
            "PASS",
            "g2_failure_rate_thresholds_and_non_starvation",
            (
                f"bench1000 failure_rate={overall_rate:.4f} ({target_note}), "
                f"worst_bt={worst_bt[1]}:{worst_bt[0]:.4f}<=0.25, worst_shape={worst_sh[1]}:{worst_sh[0]:.4f}<=0.25; "
                f"200-seed independent window also passes"
            ),
        )

# 4. Deterministic skip codes & non-crashing handling of unplaceable seeds
det_errs = []
mixed_v1_brief = {
    "schema_version": 1,
    "batches": [
        {"archetype": "house", "first_seed": 1, "count": 3, "rooms": [8, 12], "rooms_tol": 2},
        {"archetype": "house", "first_seed": 101, "count": 3, "rooms": [2, 2], "rooms_tol": 0},
    ],
}
v1_runs = []
for tag, jobs in (("mix-j1", 1), ("mix-j4", min(4, JOBS_INT))):
    p = deliver_run(mixed_v1_brief, tag, WORK / tag, jobs=jobs, rerun=0)
    if p.returncode != 0:
        det_errs.append(f"{tag} crashed/exited {p.returncode} on mixed unplaceable brief: {p.stderr.strip()[:140]}")
        continue
    try:
        rep = json.loads(p.stdout)
    except Exception as exc:
        det_errs.append(f"{tag}: stdout not valid JSON: {exc}")
        continue
    tag_manifest = WORK / tag / GV / tag / "manifest.csv"
    if not tag_manifest.is_file():
        det_errs.append(f"{tag}: missing {tag_manifest}")
        continue
    _, rws = read_manifest(tag_manifest)
    det_errs.extend(verify_failure_report_schema(rep, rws, 6, False, tag))
    if rep.get("requested_seeds") != 6 or rep.get("delivered_seeds") != 3 or rep.get("skipped_seeds") != 3:
        det_errs.append(f"{tag}: unexpected counts req={rep.get('requested_seeds')} del={rep.get('delivered_seeds')} skp={rep.get('skipped_seeds')}")
    if rep.get("skip_codes") != {"unsatisfiable_rooms": 3}:
        det_errs.append(f"{tag}: skip_codes={rep.get('skip_codes')} != {{'unsatisfiable_rooms': 3}}")
    v1_runs.append(
        (
            rep.get("skip_codes"),
            [(s["seed"], s["error"]) for s in (rep.get("skipped") or [])],
            [(r["seed"], r["sha256"]) for r in rws],
        )
    )
if len(v1_runs) == 2 and v1_runs[0] != v1_runs[1]:
    det_errs.append("mixed v1 skip codes or delivered SHA-256 differed between --jobs 1 and --jobs 4")

# Also verify v2 skip-code determinism on a chunk containing skipped seeds (if any occurred in bench1000) or first 50 seeds
if bench_reply is not None:
    bench_skipped = bench_reply.get("skipped") or []
    probe_start = 1000000
    if bench_skipped:
        first_sk = int(bench_skipped[0]["seed"])
        probe_start = max(1000000, min(1000950, (first_sk // 50) * 50))
    probe_brief = {"schema_version": 2, "batches": [{"first_seed": probe_start, "count": 50}]}
    p_a = deliver_run(probe_brief, "v2sk-a", WORK / "v2sk-a", jobs=1, rerun=0)
    p_b = deliver_run(probe_brief, "v2sk-b", WORK / "v2sk-b", jobs=min(4, JOBS_INT), rerun=0)
    if p_a.returncode != 0 or p_b.returncode != 0:
        det_errs.append(f"v2 skip-determinism chunk failed: rc=({p_a.returncode}, {p_b.returncode})")
    else:
        try:
            ra = json.loads(p_a.stdout)
            rb = json.loads(p_b.stdout)
        except Exception as exc:
            det_errs.append(f"v2 skip-determinism stdout not valid JSON: {exc}")
        else:
            sa = [(int(s["seed"]), s["error"]) for s in (ra.get("skipped") or [])]
            sb = [(int(s["seed"]), s["error"]) for s in (rb.get("skipped") or [])]
            s_bench = sorted(
                (int(s["seed"]), s["error"])
                for s in bench_skipped
                if probe_start <= int(s["seed"]) < probe_start + 50
            )
            if sorted(sa) != sorted(sb) or sorted(sa) != s_bench:
                det_errs.append(f"v2 skipped seeds/codes not deterministic across chunks/jobs: a={sa}, b={sb}, bench={s_bench}")
            if ra.get("skip_codes") != rb.get("skip_codes"):
                det_errs.append(f"v2 skip_codes differed between runs: {ra.get('skip_codes')} vs {rb.get('skip_codes')}")

if det_errs:
    report("FAIL", "g2_deterministic_skip_codes_and_unplaceable_handling", "; ".join(det_errs[:8]))
else:
    report(
        "PASS",
        "g2_deterministic_skip_codes_and_unplaceable_handling",
        "unplaceable seeds skip cleanly without crashing; skip_codes and skipped seed codes match 100% across runs and job counts",
    )

# 5. Pinned building_types subset failure reporting
pin_out = WORK / "g2-pinned"
pin_brief = {
    "schema_version": 2,
    "batches": [{"first_seed": 4000000, "count": 200, "building_types": ["clinic", "office"]}],
}
pin_proc = deliver_run(pin_brief, "g2pinned", pin_out, jobs=JOBS, rerun=0)
if pin_proc.returncode != 0:
    report(
        "FAIL",
        "g2_pinned_building_types_failure_reporting",
        f"deliver exited {pin_proc.returncode}: {(pin_proc.stderr or pin_proc.stdout).strip()[:200]}",
    )
else:
    try:
        pin_reply = json.loads(pin_proc.stdout)
    except Exception as exc:
        report("FAIL", "g2_pinned_building_types_failure_reporting", f"stdout is not valid JSON: {exc}")
    else:
        pin_manifest = pin_out / GV / "g2pinned" / "manifest.csv"
        pin_rows = read_manifest(pin_manifest)[1] if pin_manifest.is_file() else []
        pin_errs = [] if pin_manifest.is_file() else [f"missing {pin_manifest}"]
        pin_errs += verify_failure_report_schema(pin_reply, pin_rows, 200, True, "g2pinned")
        bt_keys = set((pin_reply.get("failure_by_building_type") or {}).keys())
        if bt_keys != {"clinic", "office"}:
            pin_errs.append(f"failure_by_building_type keys {sorted(bt_keys)} != ['clinic', 'office']")
        if pin_reply.get("failure_rate", 1.0) > 0.15:
            pin_errs.append(f"pinned failure_rate={pin_reply['failure_rate']:.4f} > 0.15")
        for bt, e in (pin_reply.get("failure_by_building_type") or {}).items():
            if e.get("failure_rate", 1.0) > 0.25:
                pin_errs.append(f"pinned {bt} failure_rate={e['failure_rate']:.4f} > 0.25")
            sh = e.get("delivered", 0) / max(1, len(pin_rows))
            if not (0.38 <= sh <= 0.62):
                pin_errs.append(f"pinned {bt} share={sh:.4f} outside 0.38..0.62")
        if pin_errs:
            report("FAIL", "g2_pinned_building_types_failure_reporting", "; ".join(pin_errs[:8]))
        else:
            report(
                "PASS",
                "g2_pinned_building_types_failure_reporting",
                f"clinic+office pinned 200-seed batch delivered={len(pin_rows)}/200, failure_rate={pin_reply['failure_rate']:.4f}",
            )

# 6 & 7. Room size distribution widening & geometry quality across all reviewed archetypes
if not bench_rows:
    report("SKIP", "g2_wider_room_size_distributions", "no delivered rows to sample")
    report("SKIP", "g2_geometry_quality_no_slivers_overlaps_or_bad_extents", "no delivered rows to sample")
else:
    rows_by_arch = collections.defaultdict(list)
    for r in bench_rows:
        rows_by_arch[r["archetype"]].append(r)

    sampled = []
    for arch in sorted(rows_by_arch.keys()):
        sampled.extend(rows_by_arch[arch][:25])

    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        futs = [ex.submit(inspect_plan, idx, row) for idx, row in enumerate(sampled)]
        for fut in concurrent.futures.as_completed(futs):
            results.append(fut.result())

    # Sort deterministically by (archetype, seed)
    results.sort(key=lambda item: (item["row"]["archetype"], int(item["row"]["seed"])))

    gen_errors = []
    geom_errors = []
    rooms_by_arch = collections.defaultdict(list)
    bt_by_arch = {}

    for res in results:
        if res["error"]:
            gen_errors.append(f"{res['tag']}: {res['error']}")
            continue
        geom_errors.extend(res["geom_errors"])
        arch = res["row"]["archetype"]
        bt_by_arch[arch] = res["row"]["building_type"]
        rooms_by_arch[arch].extend(res["rooms"])

    # Check 6: Wider room size distributions across archetypes
    widen_errs = []
    if gen_errors:
        widen_errs.append(f"{len(gen_errors)} sampled plans failed generate ({gen_errors[0]})")

    widened_archs = []
    widened_bts = set()
    arch_summaries = []
    all_non_spine_areas = []
    MARGIN = 0.5  # m^2 beyond pre-G2 [lo, hi] bounds to avoid any rounding ambiguity

    for arch in sorted(PRE_G2_AREA_BOUNDS.keys()):
        bounds = PRE_G2_AREA_BOUNDS[arch]
        rlist = rooms_by_arch.get(arch, [])
        non_spine = [r for r in rlist if r["role"] != "circulation"]
        areas = sorted(r["area_m2"] for r in non_spine)
        all_non_spine_areas.extend(areas)
        if len(non_spine) < 40:
            widen_errs.append(f"{arch}: too few sampled non-spine rooms ({len(non_spine)})")
            continue
        outside = 0
        for r in non_spine:
            rt = r["room_type"]
            if rt in bounds:
                lo, hi = bounds[rt]
                if r["area_m2"] < lo - MARGIN or r["area_m2"] > hi + MARGIN:
                    outside += 1
        share_out = outside / len(non_spine)
        p10 = percentile(areas, 0.10)
        p90 = percentile(areas, 0.90)
        ratio = (p90 / p10) if p10 > 0 else 0.0
        if ratio < 2.0:
            widen_errs.append(f"{arch}: non-spine p90/p10={ratio:.2f} < 2.0")
        is_widened = outside >= 5 and share_out >= 0.03
        if is_widened:
            widened_archs.append(arch)
            if arch in bt_by_arch:
                widened_bts.add(bt_by_arch[arch])
        arch_summaries.append(f"{arch}={outside}/{len(non_spine)}({share_out*100:.1f}%,max={areas[-1]:.1f})")

    if len(widened_archs) < 5:
        widen_errs.append(
            f"only {len(widened_archs)}/7 baseline archetypes show widened room sizes outside pre-G2 bounds (need >=5): "
            + ", ".join(arch_summaries)
        )
    if len(widened_bts) < 4:
        widen_errs.append(
            f"widened archetypes cover only {len(widened_bts)} building types {sorted(widened_bts)} (need >=4)"
        )

    all_non_spine_areas.sort()
    overall_span = 0.0
    if all_non_spine_areas:
        p05 = percentile(all_non_spine_areas, 0.05)
        p95 = percentile(all_non_spine_areas, 0.95)
        overall_span = (p95 / p05) if p05 > 0 else 0.0
        if overall_span < 8.0:
            widen_errs.append(f"overall non-spine room area p95/p05={overall_span:.2f} < 8.0")
        if all_non_spine_areas[-1] < 90.0:
            widen_errs.append(f"max observed non-spine room area={all_non_spine_areas[-1]:.1f} m^2 < 90.0")

    if widen_errs:
        report("FAIL", "g2_wider_room_size_distributions", "; ".join(widen_errs[:6]))
    else:
        report(
            "PASS",
            "g2_wider_room_size_distributions",
            (
                f"{len(widened_archs)}/7 archetypes widened across {len(widened_bts)} building types "
                f"(overall p95/p05={overall_span:.1f}, max={all_non_spine_areas[-1]:.1f} m^2): "
                + ", ".join(arch_summaries)
            ),
        )

    # Check 7: Geometry quality (no slivers/degenerate rooms, no overlapping walls, extents in [3000, 2000000] mm)
    all_geom_errs = gen_errors + geom_errors
    if all_geom_errs:
        report("FAIL", "g2_geometry_quality_no_slivers_overlaps_or_bad_extents", "; ".join(all_geom_errs[:8]))
    else:
        report(
            "PASS",
            "g2_geometry_quality_no_slivers_overlaps_or_bad_extents",
            (
                f"all {len(results)} sampled plans across {len(rows_by_arch)} archetypes passed: "
                f"extents in [3000, 2000000] mm, 0 slivers/overlaps, 0 wall overlaps, 0 rule/report failures"
            ),
        )

finish()
PY
exit "$rc"
