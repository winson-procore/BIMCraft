#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-g4-layout-gate
# Spec: specs/v18-synthetic-drawing-handoff.md (Section 2 Universal Contract, Section 3 U3 + G4, Section 4 P0 Gates)

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-g4-layout-gate.XXXXXX")"
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

GV="dwg_generator-0.3.0+0123456789ab"

rc=0
python3 - "$ROOT" "$WORK" "$GV" <<'PY' || rc=$?
import collections
import csv
import hashlib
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
JOBS = str(min(8, max(1, os.cpu_count() or 4)))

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
REQUIRED_DWGPROPS = (
    "generator_version",
    "brief_schema",
    "building_type",
    "archetype",
    "shape",
    "rooms",
    "interior",
    "bumps",
    "gridlines",
)
SLUG_RE = re.compile(r"^[a-z][a-z-]*$")
DWG_VER_RE = re.compile(rb"^AC10(18|21|24|27|32)$")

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


def sha256_file(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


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


def parse_dxf_metadata(dxf_text):
    lines = dxf_text.splitlines()
    insunits = None
    props = {}
    layers_table = set()
    entity_layers = set()
    section = None
    in_layer_table = False
    pending_prop_tag = None
    i = 0
    n = len(lines)
    while i + 1 < n:
        code = lines[i].strip()
        val = lines[i + 1].strip()
        i += 2
        if code == "0" and val == "SECTION":
            if i + 1 < n and lines[i].strip() == "2":
                section = lines[i + 1].strip()
                i += 2
            continue
        if code == "0" and val == "ENDSEC":
            section = None
            in_layer_table = False
            continue
        if section == "HEADER":
            if code == "9" and val == "$INSUNITS":
                if i + 1 < n and lines[i].strip() == "70":
                    insunits = lines[i + 1].strip()
                    i += 2
            elif code == "9" and val == "$CUSTOMPROPERTYTAG":
                if i + 1 < n and lines[i].strip() == "1":
                    pending_prop_tag = lines[i + 1].strip()
                    i += 2
            elif code == "9" and val == "$CUSTOMPROPERTY":
                if i + 1 < n and lines[i].strip() == "1":
                    prop_val = lines[i + 1].strip()
                    i += 2
                    if pending_prop_tag is not None:
                        props[pending_prop_tag] = prop_val
                        pending_prop_tag = None
        elif section == "TABLES":
            if code == "0" and val == "TABLE":
                if i + 1 < n and lines[i].strip() == "2":
                    in_layer_table = lines[i + 1].strip() == "LAYER"
                    i += 2
            elif code == "0" and val == "ENDTAB":
                in_layer_table = False
            elif in_layer_table and code == "2":
                layers_table.add(val)
        elif section == "ENTITIES":
            if code == "8":
                entity_layers.add(val)
    return insunits, props, layers_table, entity_layers


def verify_diversity_against_rows(diversity, rows, label):
    errors = []
    if not isinstance(diversity, dict):
        return [f"{label}: layout_diversity is missing or not an object"]
    required_keys = [
        "delivered_rows",
        "distinct_layouts",
        "duplicate_rows",
        "duplicate_layout_rate",
        "max_copies_per_layout",
        "top_layouts",
        "by_building_type",
    ]
    missing = [k for k in required_keys if k not in diversity]
    if missing:
        return [f"{label}: layout_diversity missing keys {missing}"]

    delivered = len(rows)
    layout_counts = collections.Counter(r["layout"] for r in rows)
    distinct = len(layout_counts)
    dup_rows = delivered - distinct
    expected_rate = (dup_rows / delivered) if delivered else 0.0
    max_copies = max(layout_counts.values()) if layout_counts else 0
    top_sorted = sorted(layout_counts.items(), key=lambda kv: (-kv[1], kv[0]))
    top10_sum = sum(c for _, c in top_sorted[:10])
    expected_top10 = (top10_sum / delivered) if delivered else 0.0

    if diversity["delivered_rows"] != delivered:
        errors.append(f"{label}: delivered_rows={diversity['delivered_rows']} != manifest {delivered}")
    if diversity["distinct_layouts"] != distinct:
        errors.append(f"{label}: distinct_layouts={diversity['distinct_layouts']} != manifest {distinct}")
    if diversity["duplicate_rows"] != dup_rows:
        errors.append(f"{label}: duplicate_rows={diversity['duplicate_rows']} != {dup_rows}")
    if not isinstance(diversity["duplicate_layout_rate"], (int, float)):
        errors.append(f"{label}: duplicate_layout_rate is not numeric")
    elif abs(diversity["duplicate_layout_rate"] - expected_rate) > 0.001:
        errors.append(
            f"{label}: duplicate_layout_rate={diversity['duplicate_layout_rate']} differs from U5 {expected_rate:.6f} by > 0.001"
        )
    if diversity["max_copies_per_layout"] != max_copies:
        errors.append(f"{label}: max_copies_per_layout={diversity['max_copies_per_layout']} != {max_copies}")
    if "top10_layout_share" in diversity:
        if not isinstance(diversity["top10_layout_share"], (int, float)):
            errors.append(f"{label}: top10_layout_share is not numeric")
        elif abs(diversity["top10_layout_share"] - expected_top10) > 0.001:
            errors.append(
                f"{label}: top10_layout_share={diversity['top10_layout_share']} differs from {expected_top10:.6f} by > 0.001"
            )

    top_layouts = diversity["top_layouts"]
    expected_top_len = min(10, distinct)
    if not isinstance(top_layouts, list) or len(top_layouts) != expected_top_len:
        errors.append(
            f"{label}: top_layouts length {len(top_layouts) if isinstance(top_layouts, list) else type(top_layouts).__name__} != {expected_top_len}"
        )
    elif top_layouts:
        prev_copies = None
        for idx, item in enumerate(top_layouts):
            if not isinstance(item, dict) or "layout" not in item or "copies" not in item:
                errors.append(f"{label}: top_layouts[{idx}] missing layout/copies")
                break
            if prev_copies is not None and item["copies"] > prev_copies:
                errors.append(f"{label}: top_layouts not sorted descending")
                break
            prev_copies = item["copies"]
            if layout_counts.get(item["layout"]) != item["copies"]:
                errors.append(
                    f"{label}: top_layouts[{idx}] ({item['layout']}={item['copies']}) != manifest {layout_counts.get(item['layout'])}"
                )
        if top_layouts[0].get("copies") != max_copies:
            errors.append(f"{label}: top_layouts[0].copies != max_copies_per_layout")

    by_type_rows = collections.defaultdict(list)
    for r in rows:
        by_type_rows[r["building_type"]].append(r["layout"])
    by_type = diversity["by_building_type"]
    if not isinstance(by_type, dict):
        errors.append(f"{label}: by_building_type is not an object")
    else:
        if set(by_type.keys()) != set(by_type_rows.keys()):
            errors.append(f"{label}: by_building_type keys {sorted(by_type.keys())} != {sorted(by_type_rows.keys())}")
        for bt, layouts in sorted(by_type_rows.items()):
            entry = by_type.get(bt)
            if not isinstance(entry, dict):
                errors.append(f"{label}: by_building_type[{bt}] missing")
                continue
            n_bt = len(layouts)
            d_bt = len(set(layouts))
            rate_bt = (n_bt - d_bt) / n_bt if n_bt else 0.0
            if entry.get("delivered_rows") != n_bt or entry.get("distinct_layouts") != d_bt:
                errors.append(f"{label}: by_building_type[{bt}] counts {entry} != ({n_bt}, {d_bt})")
            if not isinstance(entry.get("duplicate_layout_rate"), (int, float)) or abs(entry["duplicate_layout_rate"] - rate_bt) > 0.001:
                errors.append(f"{label}: by_building_type[{bt}] rate {entry.get('duplicate_layout_rate')} != {rate_bt:.6f}")

    return errors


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


def finish():
    print(
        f"SUMMARY: {counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped",
        flush=True,
    )
    sys.exit(0 if counts["FAIL"] == 0 and counts["PASS"] > 0 else 1)


# 1. Licenses & NOTICE check
missing_lic = [
    name for name in ("LICENSE-APACHE", "LICENSE-MIT", "NOTICE")
    if not (ROOT / name).is_file() or (ROOT / name).stat().st_size == 0
]
if missing_lic:
    report("FAIL", "licenses_and_notice", f"missing or empty: {', '.join(missing_lic)}")
else:
    report("PASS", "licenses_and_notice", "LICENSE-APACHE, LICENSE-MIT, and NOTICE present")

# 2. Clean release build with BIMCRAFT_GENERATOR_VERSION
build = run_cmd(
    ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
    cwd=ROOT,
    env={"BIMCRAFT_GENERATOR_VERSION": GV},
)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    tail = (build.stderr or build.stdout or "").strip().splitlines()[-8:]
    report("FAIL", "release_build", f"cargo build --release --locked -p bimcraft-cli failed (rc={build.returncode}): {' | '.join(tail)}")
    for skipped_id in (
        "bench1000_deliver_and_partition",
        "g4_layout_diversity_u5_parity",
        "g4_duplicate_rate_hard_gates",
        "default_cap_and_distributions",
        "dwg_format_layers_and_dwgprops",
        "g4_cross_chunk_and_determinism",
        "u3_max_rooms_18_override",
        "u3_invalid_briefs_and_empty_delivery",
        "preview_rebuild_and_layout_hash_parity",
    ):
        report("SKIP", skipped_id, "release build failed")
    finish()
else:
    report("PASS", "release_build", f"built {BIN} with BIMCRAFT_GENERATOR_VERSION={GV}")

# 3. 1,000-seed unpinned v2 benchmark (max_rooms omitted -> default 15)
bench_out = WORK / "bench1000"
bench_brief = {
    "schema_version": 2,
    "batches": [{"first_seed": 1000000, "count": 1000}],
}
bench_proc = deliver_run(bench_brief, "bench1000", bench_out, jobs=JOBS, rerun=0)
bench_reply = None
bench_rows = []
bench_dir = bench_out / GV / "bench1000"
if bench_proc.returncode != 0:
    report(
        "FAIL",
        "bench1000_deliver_and_partition",
        f"deliver exited {bench_proc.returncode}: {(bench_proc.stderr or bench_proc.stdout).strip()[:300]}",
    )
else:
    try:
        bench_reply = json.loads(bench_proc.stdout)
    except Exception as exc:
        report("FAIL", "bench1000_deliver_and_partition", f"stdout is not valid JSON: {exc}")
    else:
        errs = []
        if bench_reply.get("generator_version") != GV:
            errs.append(f"generator_version={bench_reply.get('generator_version')!r} != {GV!r}")
        manifest_path = bench_dir / "manifest.csv"
        if not manifest_path.is_file():
            errs.append(f"missing {manifest_path}")
        else:
            fieldnames, bench_rows = read_manifest(manifest_path)
            required_cols = {
                "seed",
                "file",
                "sha256",
                "generator_version",
                "units",
                "wall_layers",
                "door_layers",
                "window_layers",
                "building",
                "floor",
                "building_type",
                "archetype",
                "shape",
                "rooms",
                "interior",
                "bumps",
                "gridlines",
                "layout",
            }
            missing_cols = sorted(required_cols - set(fieldnames))
            if missing_cols:
                errs.append(f"manifest.csv missing columns: {missing_cols}")
            delivered_seeds = [int(r["seed"]) for r in bench_rows]
            skipped_list = bench_reply.get("skipped") or []
            skipped_seeds = [int(s["seed"]) for s in skipped_list]
            overlap = set(delivered_seeds) & set(skipped_seeds)
            expected_seeds = set(range(1000000, 1001000))
            union_seeds = set(delivered_seeds) | set(skipped_seeds)
            if len(delivered_seeds) != len(set(delivered_seeds)):
                errs.append("duplicate seeds in manifest.csv")
            if overlap:
                errs.append(f"delivered/skipped seed overlap: {len(overlap)}")
            if union_seeds != expected_seeds:
                errs.append(
                    f"seed partition mismatch: missing={len(expected_seeds - union_seeds)}, extra={len(union_seeds - expected_seeds)}"
                )
            if bench_reply.get("files") != len(bench_rows):
                errs.append(f"reply.files={bench_reply.get('files')} != manifest rows {len(bench_rows)}")
            bad_layout = [r["seed"] for r in bench_rows if not r.get("layout", "").strip()]
            if bad_layout:
                errs.append(f"{len(bad_layout)} rows have empty layout hash")
            bad_slugs = sorted({r["building_type"] for r in bench_rows if not SLUG_RE.match(r.get("building_type", ""))})
            if bad_slugs:
                errs.append(f"invalid building_type slugs: {bad_slugs}")
        if errs:
            report("FAIL", "bench1000_deliver_and_partition", "; ".join(errs))
        else:
            report(
                "PASS",
                "bench1000_deliver_and_partition",
                f"delivered={len(bench_rows)}, skipped={len(bench_reply.get('skipped') or [])}, partition exact",
            )

# 4. G4 layout_diversity schema & U5 parity on 1,000 seeds
if bench_reply is None or not bench_rows:
    report("SKIP", "g4_layout_diversity_u5_parity", "bench1000 did not produce rows")
    report("SKIP", "g4_duplicate_rate_hard_gates", "bench1000 did not produce rows")
    report("SKIP", "default_cap_and_distributions", "bench1000 did not produce rows")
    report("SKIP", "dwg_format_layers_and_dwgprops", "bench1000 did not produce rows")
    report("SKIP", "g4_cross_chunk_and_determinism", "bench1000 did not produce rows")
else:
    div = bench_reply.get("layout_diversity")
    div_errs = verify_diversity_against_rows(div, bench_rows, "bench1000")
    if isinstance(div, dict) and bench_reply.get("buildings") != div.get("distinct_layouts"):
        div_errs.append(
            f"reply.buildings={bench_reply.get('buildings')} != layout_diversity.distinct_layouts={div.get('distinct_layouts')}"
        )
    if div_errs:
        report("FAIL", "g4_layout_diversity_u5_parity", "; ".join(div_errs))
    else:
        report(
            "PASS",
            "g4_layout_diversity_u5_parity",
            f"delivered={div['delivered_rows']}, distinct={div['distinct_layouts']}, dup_rate={div['duplicate_layout_rate']:.4f}, matches U5 manifest calculation",
        )

    # 5. G4 hard duplicate-rate targets on N=1000
    gate_errs = []
    if not isinstance(div, dict):
        gate_errs.append("missing layout_diversity")
    else:
        n_rows = len(bench_rows)
        layout_counts = collections.Counter(r["layout"] for r in bench_rows)
        dup_rate = (n_rows - len(layout_counts)) / n_rows
        top10_share = sum(c for _, c in layout_counts.most_common(10)) / n_rows
        max_copies = max(layout_counts.values())
        max_copies_cap = max(10, int(0.005 * n_rows))
        if dup_rate > 0.05:
            gate_errs.append(f"overall duplicate_layout_rate={dup_rate:.4f} > 0.05")
        if top10_share > 0.05:
            gate_errs.append(f"top10_layout_share={top10_share:.4f} > 0.05")
        if max_copies > max_copies_cap:
            gate_errs.append(f"max_copies_per_layout={max_copies} > {max_copies_cap}")
        by_bt = collections.defaultdict(list)
        for r in bench_rows:
            by_bt[r["building_type"]].append(r["layout"])
        for bt, layouts in sorted(by_bt.items()):
            bt_rate = (len(layouts) - len(set(layouts))) / len(layouts)
            if bt_rate > 0.10:
                gate_errs.append(f"building_type={bt} duplicate_layout_rate={bt_rate:.4f} > 0.10")
        # Cross-delivery overlap check between disjoint halves (first 500 vs second 500)
        overlap_rate = 0.0
        half1 = {r["layout"] for r in bench_rows if int(r["seed"]) < 1000500}
        half2_rows = [r["layout"] for r in bench_rows if int(r["seed"]) >= 1000500]
        if half1 and half2_rows:
            overlap_rate = sum(1 for l in half2_rows if l in half1) / len(half2_rows)
            if overlap_rate > 0.15:
                gate_errs.append(f"cross-half layout overlap={overlap_rate:.4f} > 0.15")
    if gate_errs:
        report("FAIL", "g4_duplicate_rate_hard_gates", "; ".join(gate_errs))
    else:
        report(
            "PASS",
            "g4_duplicate_rate_hard_gates",
            f"dup_rate={dup_rate:.4f}<=0.05, top10={top10_share:.4f}<=0.05, max_copies={max_copies}<={max_copies_cap}, cross_half_overlap={overlap_rate:.4f}<=0.15",
        )

    # 6. Default cap (<= 15 rooms) and distribution gates on 1,000 seeds
    dist_errs = []
    n_rows = len(bench_rows)
    over_cap = [r["seed"] for r in bench_rows if not (1 <= int(r["rooms"]) <= 15)]
    if over_cap:
        dist_errs.append(f"{len(over_cap)} rows outside 1..=15 rooms (first seed {over_cap[0]})")

    shape_counts = collections.Counter(r["shape"] for r in bench_rows)
    missing_shapes = sorted(BASELINE_SHAPES - set(shape_counts.keys()))
    if missing_shapes:
        dist_errs.append(f"missing baseline shapes: {missing_shapes}")
    for sh in sorted(BASELINE_SHAPES):
        share = shape_counts[sh] / n_rows
        if not (0.05 <= share <= 0.20):
            dist_errs.append(f"shape {sh} share={share:.4f} outside 0.05..0.20")

    bt_counts = collections.Counter(r["building_type"] for r in bench_rows)
    for bt, cnt in sorted(bt_counts.items()):
        share = cnt / n_rows
        if not (0.05 <= share <= 0.35):
            dist_errs.append(f"building_type {bt} share={share:.4f} outside 0.05..0.35")

    rooms_by_bt = collections.defaultdict(list)
    for r in bench_rows:
        rooms_by_bt[r["building_type"]].append(int(r["rooms"]))
    for bt, vals in sorted(rooms_by_bt.items()):
        vals.sort()
        spread = percentile(vals, 0.90) - percentile(vals, 0.10)
        if spread < 2.0:
            dist_errs.append(f"building_type {bt} rooms p90-p10={spread:.2f} < 2")

    for flag, true_val in (("interior", "jogged"), ("bumps", "on"), ("gridlines", "on")):
        share = sum(1 for r in bench_rows if r[flag] == true_val) / n_rows
        if not (0.45 <= share <= 0.55):
            dist_errs.append(f"{flag}={true_val} share={share:.4f} outside 0.45..0.55")

    if dist_errs:
        report("FAIL", "default_cap_and_distributions", "; ".join(dist_errs))
    else:
        report(
            "PASS",
            "default_cap_and_distributions",
            f"rooms in 1..=15, 9 shapes in 5-20%, {len(bt_counts)} types in 5-35%, binary flags in 45-55%",
        )

    # 7. DWG format (>= R2004 / AC1018), SHA-256 parity, mm units, layers, and all 9 mandatory DWGPROPS
    dwg_errs = []
    for r in bench_rows:
        dwg_path = bench_dir / r["file"]
        if not dwg_path.is_file():
            dwg_errs.append(f"missing DWG {r['file']}")
            if len(dwg_errs) >= 10:
                break
            continue
        with dwg_path.open("rb") as f:
            hdr = f.read(6)
        if not DWG_VER_RE.match(hdr):
            dwg_errs.append(f"{r['file']} bad DWG header {hdr!r}")
        actual_sha = sha256_file(dwg_path)
        if actual_sha != r["sha256"]:
            dwg_errs.append(f"{r['file']} sha256 mismatch")
        if r["units"] != "mm" or r["wall_layers"] != "A-WALL" or r["door_layers"] != "A-DOOR" or r["window_layers"] != "A-GLAZ":
            dwg_errs.append(f"{r['file']} manifest unit/layer metadata mismatch")
        if len(dwg_errs) >= 10:
            break

    # Deterministic 20-DWG deep decode sample spanning all building types & shapes
    sample_rows = []
    seen_seeds = set()
    seen_bts = set()
    seen_shapes = set()
    for r in bench_rows:
        if r["building_type"] not in seen_bts:
            sample_rows.append(r)
            seen_seeds.add(r["seed"])
            seen_bts.add(r["building_type"])
            seen_shapes.add(r["shape"])
    for r in bench_rows:
        if r["shape"] not in seen_shapes and r["seed"] not in seen_seeds:
            sample_rows.append(r)
            seen_seeds.add(r["seed"])
            seen_shapes.add(r["shape"])
    for r in bench_rows:
        if len(sample_rows) >= 20:
            break
        if r["seed"] not in seen_seeds:
            sample_rows.append(r)
            seen_seeds.add(r["seed"])

    glaz_seen = 0
    for r in sample_rows:
        dwg_path = bench_dir / r["file"]
        dec = run_cmd([str(BIN), "--dwg-to-dxf", str(dwg_path)], cwd=ROOT)
        if dec.returncode != 0:
            dwg_errs.append(f"{r['file']} --dwg-to-dxf failed: {dec.stderr.strip()[:120]}")
            continue
        insunits, props, layers_table, entity_layers = parse_dxf_metadata(dec.stdout)
        if insunits != "4":
            dwg_errs.append(f"{r['file']} $INSUNITS={insunits!r} != '4' (mm)")
        if "A-WALL" not in entity_layers:
            dwg_errs.append(f"{r['file']} missing A-WALL entities")
        if "A-DOOR" not in entity_layers:
            dwg_errs.append(f"{r['file']} missing A-DOOR entities")
        if "A-GLAZ" in entity_layers or "A-GLAZ" in layers_table:
            glaz_seen += 1
        expected_props = {
            "generator_version": r["generator_version"],
            "brief_schema": "2",
            "building_type": r["building_type"],
            "archetype": r["archetype"],
            "shape": r["shape"],
            "rooms": r["rooms"],
            "interior": r["interior"],
            "bumps": r["bumps"],
            "gridlines": r["gridlines"],
        }
        for k in REQUIRED_DWGPROPS:
            if props.get(k) != expected_props[k]:
                dwg_errs.append(f"{r['file']} DWGPROP {k}={props.get(k)!r} != {expected_props[k]!r}")
        if len(dwg_errs) >= 12:
            break

    if sample_rows and glaz_seen == 0:
        dwg_errs.append("no sampled DWG contained A-GLAZ layer/entities")

    if dwg_errs:
        report("FAIL", "dwg_format_layers_and_dwgprops", "; ".join(dwg_errs[:8]))
    else:
        report(
            "PASS",
            "dwg_format_layers_and_dwgprops",
            f"all {len(bench_rows)} DWGs >= AC1018 & sha256 verified; {len(sample_rows)} decoded DWGs verified for mm, layers, and 9 DWGPROPS",
        )

    # 8. G4 cross-chunk invariance & determinism (two 50-seed chunks, --jobs 1, different ids & out dirs)
    chunk_errs = []
    chunk_delivered = {}
    chunk_skipped = {}
    for cid, first_seed in (("chunk-a", 1000000), ("chunk-b", 1000050)):
        c_out = WORK / cid
        c_brief = {"schema_version": 2, "batches": [{"first_seed": first_seed, "count": 50}]}
        c_proc = deliver_run(c_brief, cid, c_out, jobs=1, rerun=0)
        if c_proc.returncode != 0:
            chunk_errs.append(f"{cid} exited {c_proc.returncode}: {c_proc.stderr.strip()[:160]}")
            continue
        try:
            c_reply = json.loads(c_proc.stdout)
        except Exception as exc:
            chunk_errs.append(f"{cid} stdout not valid JSON: {exc}")
            continue
        c_manifest = c_out / GV / cid / "manifest.csv"
        if not c_manifest.is_file():
            chunk_errs.append(f"{cid} missing {c_manifest}")
            continue
        _, c_rows = read_manifest(c_manifest)
        chunk_errs.extend(verify_diversity_against_rows(c_reply.get("layout_diversity"), c_rows, cid))
        for r in c_rows:
            chunk_delivered[int(r["seed"])] = r
        for s in c_reply.get("skipped") or []:
            chunk_skipped[int(s["seed"])] = s.get("error")

    bench_100_delivered = {int(r["seed"]): r for r in bench_rows if 1000000 <= int(r["seed"]) < 1000100}
    bench_100_skipped = {
        int(s["seed"]): s.get("error")
        for s in (bench_reply.get("skipped") or [])
        if 1000000 <= int(s["seed"]) < 1000100
    }
    if set(chunk_delivered.keys()) != set(bench_100_delivered.keys()):
        chunk_errs.append("chunk delivered seed set differs from bench1000[0..100]")
    if chunk_skipped != bench_100_skipped:
        chunk_errs.append("chunk skipped seeds/codes differ from bench1000[0..100]")
    layout_mismatches = 0
    sha_mismatches = 0
    meta_mismatches = 0
    for seed, br in bench_100_delivered.items():
        cr = chunk_delivered.get(seed)
        if cr is None:
            continue
        if cr["layout"] != br["layout"]:
            layout_mismatches += 1
        if cr["sha256"] != br["sha256"]:
            sha_mismatches += 1
        for k in ("building_type", "archetype", "shape", "rooms", "interior", "bumps", "gridlines"):
            if cr[k] != br[k]:
                meta_mismatches += 1
                break
    if layout_mismatches:
        chunk_errs.append(f"{layout_mismatches} cross-chunk layout hash mismatches")
    if sha_mismatches:
        chunk_errs.append(f"{sha_mismatches} cross-chunk DWG sha256 determinism mismatches")
    if meta_mismatches:
        chunk_errs.append(f"{meta_mismatches} cross-chunk manifest metadata mismatches")

    if chunk_errs:
        report("FAIL", "g4_cross_chunk_and_determinism", "; ".join(chunk_errs[:8]))
    else:
        report(
            "PASS",
            "g4_cross_chunk_and_determinism",
            f"2x50-seed chunks matched bench1000 with 0 layout hash, 0 sha256, and 0 skip mismatches ({len(chunk_delivered)} delivered, {len(chunk_skipped)} skipped)",
        )

# 9. U3 max_rooms: 18 + gridlines: off override smoke
u3_out = WORK / "u3-max18"
u3_brief = {
    "schema_version": 2,
    "batches": [
        {
            "first_seed": 2000000,
            "count": 100,
            "building_types": ["office"],
            "max_rooms": 18,
            "gridlines": "off",
        }
    ],
}
u3_proc = deliver_run(u3_brief, "u3max18", u3_out, jobs=JOBS, rerun=0)
u3_reply = None
u3_rows = []
if u3_proc.returncode != 0:
    report(
        "FAIL",
        "u3_max_rooms_18_override",
        f"deliver exited {u3_proc.returncode}: {(u3_proc.stderr or u3_proc.stdout).strip()[:240]}",
    )
else:
    try:
        u3_reply = json.loads(u3_proc.stdout)
    except Exception as exc:
        report("FAIL", "u3_max_rooms_18_override", f"stdout not valid JSON: {exc}")
        u3_reply = None
if u3_proc.returncode == 0 and u3_reply is not None:
    u3_manifest = u3_out / GV / "u3max18" / "manifest.csv"
    if not u3_manifest.is_file():
        report("FAIL", "u3_max_rooms_18_override", f"missing {u3_manifest}")
    else:
        _, u3_rows = read_manifest(u3_manifest)
        u3_errs = verify_diversity_against_rows(u3_reply.get("layout_diversity"), u3_rows, "u3max18")
        if len(u3_rows) < 80:
            u3_errs.append(f"too few delivered rows for max_rooms=18: {len(u3_rows)}/100")
        rooms_vals = [int(r["rooms"]) for r in u3_rows]
        over_18 = [r["seed"] for r in u3_rows if not (1 <= int(r["rooms"]) <= 18)]
        if over_18:
            u3_errs.append(f"{len(over_18)} rows outside 1..=18 rooms")
        above_15 = [v for v in rooms_vals if v > 15]
        if not above_15:
            u3_errs.append(
                f"max_rooms=18 delivered 0 plans with 16..=18 rooms (max observed rooms={max(rooms_vals) if rooms_vals else 0})"
            )
        bad_bt = [r["seed"] for r in u3_rows if r["building_type"] != "office"]
        if bad_bt:
            u3_errs.append(f"{len(bad_bt)} rows had building_type != office")
        bad_grid = [r["seed"] for r in u3_rows if r["gridlines"] != "off"]
        if bad_grid:
            u3_errs.append(f"{len(bad_grid)} rows had gridlines != off")
        u3_div = u3_reply.get("layout_diversity") or {}
        if isinstance(u3_div.get("duplicate_layout_rate"), (int, float)) and u3_div["duplicate_layout_rate"] > 0.05:
            u3_errs.append(f"duplicate_layout_rate={u3_div['duplicate_layout_rate']:.4f} > 0.05")
        u3_shapes = {r["shape"] for r in u3_rows}
        if len(u3_shapes) < 6:
            u3_errs.append(f"shapes starved under max_rooms=18: only {len(u3_shapes)}/9 shapes ({sorted(u3_shapes)})")
        if u3_errs:
            report("FAIL", "u3_max_rooms_18_override", "; ".join(u3_errs))
        else:
            report(
                "PASS",
                "u3_max_rooms_18_override",
                f"delivered={len(u3_rows)}/100, rooms={min(rooms_vals)}..{max(rooms_vals)} ({len(above_15)} plans in 16..18), shapes={len(u3_shapes)}/9, dup_rate={u3_div['duplicate_layout_rate']:.4f}",
            )

# 10. U3 invalid max_rooms refusals & empty_delivery contract
refusal_errs = []
for idx, bad_val in enumerate((0, 51, 15.5, "15", -3)):
    out_d = WORK / f"bad-max-{idx}"
    out_d.mkdir(parents=True, exist_ok=True)
    brief_bad = {
        "schema_version": 2,
        "batches": [{"first_seed": 1, "count": 2, "max_rooms": bad_val}],
    }
    p = deliver_run(brief_bad, f"badmax{idx}", out_d, jobs=1, rerun=0)
    if p.returncode == 0:
        refusal_errs.append(f"max_rooms={bad_val!r} unexpectedly succeeded")
        continue
    try:
        err_obj = json.loads(p.stderr.strip())
    except Exception:
        refusal_errs.append(f"max_rooms={bad_val!r} stderr not JSON: {p.stderr.strip()[:120]}")
        continue
    if err_obj.get("error") != "invalid_brief" or not err_obj.get("message"):
        refusal_errs.append(f"max_rooms={bad_val!r} wrong error JSON: {err_obj}")
    if any(out_d.iterdir()):
        refusal_errs.append(f"max_rooms={bad_val!r} wrote files on refusal")

empty_d = WORK / "empty-deliv"
empty_d.mkdir(parents=True, exist_ok=True)
empty_brief = {
    "schema_version": 1,
    "batches": [{"archetype": "house", "first_seed": 101, "count": 2, "rooms": [2, 2], "rooms_tol": 0}],
}
ep = deliver_run(empty_brief, "empty1", empty_d, jobs=1, rerun=0)
if ep.returncode == 0:
    refusal_errs.append("all-skipped brief unexpectedly succeeded")
else:
    try:
        err_obj = json.loads(ep.stderr.strip())
    except Exception:
        refusal_errs.append(f"empty_delivery stderr not JSON: {ep.stderr.strip()[:120]}")
    else:
        if err_obj.get("error") != "empty_delivery" or not err_obj.get("message"):
            refusal_errs.append(f"empty_delivery wrong error JSON: {err_obj}")
    if any(empty_d.iterdir()):
        refusal_errs.append("empty_delivery wrote files on refusal")

if refusal_errs:
    report("FAIL", "u3_invalid_briefs_and_empty_delivery", "; ".join(refusal_errs[:8]))
else:
    report("PASS", "u3_invalid_briefs_and_empty_delivery", "all invalid max_rooms refused as invalid_brief and all-skipped chunk refused as empty_delivery with no files written")

# 11. Preview rebuild & layout hash parity (>= 20 sampled seeds spanning types, shapes, and max_rooms=18)
if not bench_rows:
    report("SKIP", "preview_rebuild_and_layout_hash_parity", "no delivered rows to sample")
else:
    preview_samples = []
    used = set()
    seen_bts = set()
    seen_shapes = set()
    for r in bench_rows:
        if r["building_type"] not in seen_bts:
            preview_samples.append(("bench1000", r))
            used.add(("bench1000", r["seed"]))
            seen_bts.add(r["building_type"])
            seen_shapes.add(r["shape"])
    for r in bench_rows:
        if r["shape"] not in seen_shapes and ("bench1000", r["seed"]) not in used:
            preview_samples.append(("bench1000", r))
            used.add(("bench1000", r["seed"]))
            seen_shapes.add(r["shape"])
    for r in bench_rows:
        if len(preview_samples) >= 15:
            break
        if ("bench1000", r["seed"]) not in used:
            preview_samples.append(("bench1000", r))
            used.add(("bench1000", r["seed"]))

    u3_ordered = sorted(u3_rows, key=lambda r: (-int(r["rooms"]), int(r["seed"])))
    for r in u3_ordered[:5]:
        preview_samples.append(("u3max18", r))

    prev_errs = []
    for idx, (src, r) in enumerate(preview_samples):
        pdir = WORK / "previews" / f"p{idx:02d}-{src}-s{r['seed']}"
        gen = run_cmd(
            [
                str(BIN),
                "generate",
                "--archetype",
                r["archetype"],
                "--seed",
                r["seed"],
                "--rooms",
                r["rooms"],
                "--rooms-tol",
                "0",
                "--shape",
                r["shape"],
                "--interior",
                r["interior"],
                "--bumps",
                r["bumps"],
                "--gridlines",
                r["gridlines"],
                "--out",
                str(pdir),
            ],
            cwd=ROOT,
        )
        if gen.returncode != 0:
            prev_errs.append(f"{src} seed {r['seed']} generate failed: {gen.stderr.strip()[:120]}")
            continue
        mf_path = pdir / "manifest.json"
        script_path = pdir / "script.bimcraft.txt"
        if not mf_path.is_file() or not script_path.is_file():
            prev_errs.append(f"{src} seed {r['seed']} missing manifest.json or script.bimcraft.txt")
            continue
        mf = json.loads(mf_path.read_text(encoding="utf-8"))
        bhash = mf.get("building")
        if not isinstance(bhash, str) or not bhash:
            prev_errs.append(f"{src} seed {r['seed']} empty manifest.json building hash")
        elif bhash != r["layout"]:
            prev_errs.append(f"{src} seed {r['seed']} preview building={bhash!r} != manifest.csv layout={r['layout']!r}")

        png_path = pdir / "preview.png"
        rend = run_cmd(
            [str(BIN), "run", "--script", str(script_path), "--save", str(png_path)],
            cwd=ROOT,
        )
        if rend.returncode != 0 or not png_path.is_file():
            prev_errs.append(f"{src} seed {r['seed']} run --save PNG failed: {rend.stderr.strip()[:120]}")
            continue
        png_bytes = png_path.read_bytes()
        if not png_bytes.startswith(b"\x89PNG\r\n\x1a\n"):
            prev_errs.append(f"{src} seed {r['seed']} preview.png lacks PNG magic header")
        if len(png_bytes) < 10240:
            prev_errs.append(f"{src} seed {r['seed']} preview.png too small ({len(png_bytes)} < 10240 bytes)")

    if len(preview_samples) < 20:
        prev_errs.append(f"sampled only {len(preview_samples)} previews (< 20)")

    if prev_errs:
        report("FAIL", "preview_rebuild_and_layout_hash_parity", "; ".join(prev_errs[:8]))
    else:
        report(
            "PASS",
            "preview_rebuild_and_layout_hash_parity",
            f"{len(preview_samples)}/{len(preview_samples)} previews rebuilt as valid PNGs (>=10 KB) with exact manifest.json building == manifest.csv layout",
        )

finish()
PY
exit "$rc"
