#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-g1-area-engine
# Spec: specs/v18-synthetic-drawing-handoff.md (Section 2 Universal Contract, Section 3 G1, Section 4 P0 Gates)
# Previous check: done/v18-g3-building-types.sh (must not be weakened)

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-g1-area-engine.XXXXXX")"
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

GV="dwg_generator-0.3.0+0123456789ab"

rc=0
python3 - "$ROOT" "$WORK" "$GV" <<'PY' || rc=$?
import bisect
import collections
import concurrent.futures
import csv
import hashlib
import json
import math
import os
import re
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(sys.argv[1])
WORK = Path(sys.argv[2])
GV = sys.argv[3]
BIN = ROOT / "target" / "release" / "bimcraft-cli"
PREV_CHECK = ROOT / "done" / "v18-g3-building-types.sh"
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
# Additive area property priority when reconstructing a plan from stamped DWGPROPS + seed.
TARGET_AREA_PROP_KEYS = ("target_area_m2", "area_m2", "requested_area_m2")
ANY_AREA_PROP_KEYS = ("target_area_m2", "area_m2", "requested_area_m2", "gross_area_m2")

SLUG_RE = re.compile(r"^[a-z][a-z-]*$")
POS_INT_RE = re.compile(r"^[1-9][0-9]*$")
DWG_VER_RE = re.compile(rb"^AC10(18|21|24|27|32)$")

# 7-batch 1,000-seed area-driven v2 brief spanning all 7 active building types with feasible whole-integer m^2 ranges.
AREA_BENCH_BATCHES = [
    {"first_seed": 8200000, "count": 143, "building_types": ["clinic"], "min_area_m2": 200, "max_area_m2": 420},
    {"first_seed": 8200143, "count": 143, "building_types": ["commercial"], "min_area_m2": 300, "max_area_m2": 780},
    {"first_seed": 8200286, "count": 143, "building_types": ["dining"], "min_area_m2": 320, "max_area_m2": 780},
    {"first_seed": 8200429, "count": 143, "building_types": ["educational"], "min_area_m2": 400, "max_area_m2": 860},
    {"first_seed": 8200572, "count": 143, "building_types": ["hospital"], "min_area_m2": 260, "max_area_m2": 560},
    {"first_seed": 8200715, "count": 143, "building_types": ["office"], "min_area_m2": 300, "max_area_m2": 700},
    {"first_seed": 8200858, "count": 142, "building_types": ["residential"], "min_area_m2": 130, "max_area_m2": 230},
]
BENCH_BOUNDS_BY_BT = {
    b["building_types"][0]: (b["min_area_m2"], b["max_area_m2"]) for b in AREA_BENCH_BATCHES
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


def write_text(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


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


def deliver_run(brief_obj, delivery_id, out_dir, jobs=JOBS, rerun=0):
    brief_path = WORK / f"brief-{delivery_id}.json"
    write_json(brief_path, brief_obj)
    return deliver_raw(brief_path, delivery_id, out_dir, jobs=jobs, rerun=rerun)


def deliver_raw(brief_path, delivery_id, out_dir, jobs=JOBS, rerun=0):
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


def verify_partition(reply, rows, expected_seeds, label):
    errors = []
    if not isinstance(reply, dict):
        return [f"{label}: reply is not a JSON object"]
    expected_count = len(expected_seeds)
    req = reply.get("requested_seeds")
    deliv = reply.get("delivered_seeds")
    skp = reply.get("skipped_seeds")
    skipped_list = reply.get("skipped") or []
    if req != expected_count:
        errors.append(f"{label}: requested_seeds={req!r} != {expected_count}")
    if deliv != len(rows) or reply.get("files") != len(rows):
        errors.append(f"{label}: delivered_seeds={deliv!r} / files={reply.get('files')!r} != manifest rows {len(rows)}")
    if skp != len(skipped_list):
        errors.append(f"{label}: skipped_seeds={skp!r} != len(skipped)={len(skipped_list)}")
    if isinstance(deliv, int) and isinstance(skp, int) and deliv + skp != expected_count:
        errors.append(f"{label}: delivered({deliv}) + skipped({skp}) != {expected_count}")

    delivered_seeds = [int(r["seed"]) for r in rows]
    skipped_seeds = [int(s["seed"]) for s in skipped_list]
    if len(delivered_seeds) != len(set(delivered_seeds)):
        errors.append(f"{label}: duplicate seeds in manifest.csv")
    if set(delivered_seeds) & set(skipped_seeds):
        errors.append(f"{label}: overlap between delivered and skipped seeds")
    if (set(delivered_seeds) | set(skipped_seeds)) != expected_seeds:
        errors.append(f"{label}: delivered U skipped != requested seed set")

    frate = reply.get("failure_rate")
    exp_rate = (len(skipped_list) / expected_count) if expected_count else 0.0
    if not isinstance(frate, (int, float)) or abs(frate - exp_rate) > 0.0005:
        errors.append(f"{label}: failure_rate={frate!r} != {exp_rate:.6f}")
    return errors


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

    by_type_rows = collections.defaultdict(list)
    for r in rows:
        by_type_rows[r["building_type"]].append(r["layout"])
    by_type = diversity["by_building_type"]
    if not isinstance(by_type, dict) or set(by_type.keys()) != set(by_type_rows.keys()):
        errors.append(f"{label}: by_building_type keys mismatch")
    else:
        for bt, layouts in sorted(by_type_rows.items()):
            entry = by_type.get(bt) or {}
            n_bt = len(layouts)
            d_bt = len(set(layouts))
            rate_bt = (n_bt - d_bt) / n_bt if n_bt else 0.0
            if entry.get("delivered_rows") != n_bt or entry.get("distinct_layouts") != d_bt:
                errors.append(f"{label}: by_building_type[{bt}] counts {entry} != ({n_bt}, {d_bt})")
            if not isinstance(entry.get("duplicate_layout_rate"), (int, float)) or abs(entry["duplicate_layout_rate"] - rate_bt) > 0.001:
                errors.append(f"{label}: by_building_type[{bt}] rate {entry.get('duplicate_layout_rate')} != {rate_bt:.6f}")
    return errors


def parse_dxf_full(dxf_text):
    """Parse HEADER metadata, TABLES, BLOCKS, and ENTITIES from ASCII DXF."""
    lines = dxf_text.splitlines()
    i, n = 0, len(lines)
    insunits = None
    props = {}
    layers_table = set()
    entity_layers = set()
    blocks = {}
    entities = []

    section = None
    in_layer_table = False
    pending_prop_tag = None
    cur_block = None
    cur = None

    while i + 1 < n:
        c = lines[i].strip()
        v = lines[i + 1].strip()
        i += 2
        if c == "0" and v == "SECTION":
            if i + 1 < n and lines[i].strip() == "2":
                section = lines[i + 1].strip()
                i += 2
            continue
        if c == "0" and v == "ENDSEC":
            if cur is not None and section == "ENTITIES":
                entities.append(cur)
            cur = None
            cur_block = None
            section = None
            in_layer_table = False
            continue

        if section == "HEADER":
            if c == "9" and v == "$INSUNITS":
                if i + 1 < n and lines[i].strip() == "70":
                    insunits = lines[i + 1].strip()
                    i += 2
            elif c == "9" and v == "$CUSTOMPROPERTYTAG":
                if i + 1 < n and lines[i].strip() == "1":
                    pending_prop_tag = lines[i + 1].strip()
                    i += 2
            elif c == "9" and v == "$CUSTOMPROPERTY":
                if i + 1 < n and lines[i].strip() == "1":
                    prop_val = lines[i + 1].strip()
                    i += 2
                    if pending_prop_tag is not None:
                        props[pending_prop_tag] = prop_val
                        pending_prop_tag = None
        elif section == "TABLES":
            if c == "0" and v == "TABLE":
                if i + 1 < n and lines[i].strip() == "2":
                    in_layer_table = lines[i + 1].strip() == "LAYER"
                    i += 2
            elif c == "0" and v == "ENDTAB":
                in_layer_table = False
            elif in_layer_table and c == "2":
                layers_table.add(v)
        elif section == "BLOCKS":
            if c == "0":
                if cur is not None and cur_block is not None:
                    blocks.setdefault(cur_block, []).append(cur)
                cur = None
                if v == "BLOCK":
                    cur = {"type": "BLOCK", "pairs": []}
                elif v == "ENDBLK":
                    cur_block = None
                elif cur_block is not None:
                    cur = {"type": v, "pairs": []}
            elif cur is not None:
                cur["pairs"].append((c, v))
                if cur["type"] == "BLOCK" and c == "2":
                    cur_block = v
                    cur = None
        elif section == "ENTITIES":
            if c == "0":
                if cur is not None:
                    entities.append(cur)
                cur = {"type": v, "pairs": []}
            elif cur is not None:
                cur["pairs"].append((c, v))
                if c == "8":
                    entity_layers.add(v)

    return insunits, props, layers_table, entity_layers, blocks, entities


def lwpoly_pts_and_segs(pairs):
    xs, ys = [], []
    closed = 0
    layer = ""
    for c, v in pairs:
        if c == "10":
            xs.append(float(v))
        elif c == "20":
            ys.append(float(v))
        elif c == "70":
            closed = int(v)
        elif c == "8":
            layer = v
    pts = list(zip(xs, ys))
    segs = [(pts[k], pts[k + 1]) for k in range(len(pts) - 1)]
    if (closed & 1) and len(pts) >= 2:
        segs.append((pts[-1], pts[0]))
    return layer, closed, pts, segs


def poly_area_m2(pts):
    if len(pts) < 3:
        return 0.0
    s = 0.0
    n = len(pts)
    for k in range(n):
        x0, y0 = pts[k]
        x1, y1 = pts[(k + 1) % n]
        s += x0 * y1 - x1 * y0
    return abs(s) / 2_000_000.0


def dist_pt_to_seg(px, py, x0, y0, x1, y1):
    dx = x1 - x0
    dy = y1 - y0
    l2 = dx * dx + dy * dy
    if l2 == 0.0:
        return math.hypot(px - x0, py - y0)
    t = ((px - x0) * dx + (py - y0) * dy) / l2
    if t < 0.0:
        t = 0.0
    elif t > 1.0:
        t = 1.0
    return math.hypot(px - (x0 + t * dx), py - (y0 + t * dy))


def measure_wall_double_lines(wall_segs):
    total_len = sum(s[4] for s in wall_segs)
    if total_len <= 0.0:
        return 0.0, 0.0, {}, []

    horiz = []
    vert = []
    angled = []
    for idx, (x0, y0, x1, y1, length) in enumerate(wall_segs):
        ux = (x1 - x0) / length
        uy = (y1 - y0) / length
        if abs(uy) < 1e-3:
            lo, hi = (x0, x1) if x0 <= x1 else (x1, x0)
            horiz.append((0.5 * (y0 + y1), lo, hi, idx, length))
        elif abs(ux) < 1e-3:
            lo, hi = (y0, y1) if y0 <= y1 else (y1, y0)
            vert.append((0.5 * (x0 + x1), lo, hi, idx, length))
        else:
            angled.append((x0, y0, x1, y1, length, ux, uy, -uy, ux, idx))

    paired_in_band = 0.0
    hist = collections.Counter()

    def process_axis_group(items):
        nonlocal paired_in_band
        items.sort(key=lambda t: t[0])
        coords = [t[0] for t in items]
        m = len(items)
        for i in range(m):
            c_i, lo_i, hi_i, _, _ = items[i]
            j_lo = bisect.bisect_left(coords, c_i - 590.0)
            j_hi = bisect.bisect_right(coords, c_i + 590.0)
            best_d = None
            ivs = []
            for j in range(j_lo, j_hi):
                if i == j:
                    continue
                c_j, lo_j, hi_j, _, _ = items[j]
                dist = abs(c_j - c_i)
                if dist < 5.0 or dist > 590.0:
                    continue
                ov0 = lo_i if lo_i > lo_j else lo_j
                ov1 = hi_i if hi_i < hi_j else hi_j
                if ov1 - ov0 > 10.0:
                    if best_d is None or dist < best_d - 0.5:
                        best_d = dist
                        ivs = [(ov0, ov1)]
                    elif abs(dist - best_d) <= 0.5:
                        ivs.append((ov0, ov1))
            if best_d is not None and ivs:
                ivs.sort()
                merged = []
                for lo, hi in ivs:
                    if merged and lo <= merged[-1][1]:
                        merged[-1] = (merged[-1][0], max(merged[-1][1], hi))
                    else:
                        merged.append((lo, hi))
                cov = sum(hi - lo for lo, hi in merged)
                if 49.5 <= best_d <= 450.5:
                    paired_in_band += cov
                if cov >= max(300.0, best_d * 1.1):
                    hist[round(best_d)] += cov

    process_axis_group(horiz)
    process_axis_group(vert)

    for i, (ax0, ay0, ax1, ay1, aL, ux, uy, nx, ny, _) in enumerate(angled):
        best_d = None
        ivs = []
        for j, (bx0, by0, bx1, by1, _, vx, vy, _, _, _) in enumerate(angled):
            if i == j or abs(ux * vx + uy * vy) < 0.999:
                continue
            d0 = (bx0 - ax0) * nx + (by0 - ay0) * ny
            d1 = (bx1 - ax0) * nx + (by1 - ay0) * ny
            if abs(d0 - d1) > 1.0:
                continue
            dist = abs(0.5 * (d0 + d1))
            if dist < 5.0 or dist > 590.0:
                continue
            t0 = (bx0 - ax0) * ux + (by0 - ay0) * uy
            t1 = (bx1 - ax0) * ux + (by1 - ay0) * uy
            lo, hi = (t0, t1) if t0 <= t1 else (t1, t0)
            ov0 = max(0.0, lo)
            ov1 = min(aL, hi)
            if ov1 - ov0 > 10.0:
                if best_d is None or dist < best_d - 0.5:
                    best_d = dist
                    ivs = [(ov0, ov1)]
                elif abs(dist - best_d) <= 0.5:
                    ivs.append((ov0, ov1))
        if best_d is not None and ivs:
            ivs.sort()
            merged = []
            for lo, hi in ivs:
                if merged and lo <= merged[-1][1]:
                    merged[-1] = (merged[-1][0], max(merged[-1][1], hi))
                else:
                    merged.append((lo, hi))
            cov = sum(hi - lo for lo, hi in merged)
            if 49.5 <= best_d <= 450.5:
                paired_in_band += cov
            if cov >= max(300.0, best_d * 1.1):
                hist[round(best_d)] += cov

    return total_len, paired_in_band / total_len, dict(sorted(hist.items())), sorted(hist.keys())


def extract_stamped_area_prop(props):
    """Return (key, raw_str) for the preferred stamped area property used for preview rebuild."""
    for k in ANY_AREA_PROP_KEYS:
        val = props.get(k)
        if isinstance(val, str) and val.strip():
            return k, val.strip()
    return None, None


def analyze_dwg(row, dwg_path, label, expected_area_bounds=None, require_area_prop=True):
    tag = f"{label}:{row['archetype']}:s{row['seed']}"
    res = {
        "tag": tag,
        "label": label,
        "row": row,
        "hard_errors": [],
        "r12_errors": [],
        "area_errors": [],
        "props": {},
        "has_glaz_layer": False,
        "has_glaz_entity": False,
        "dxf_net_m2": 0.0,
        "gross_area_m2": None,
        "target_area_m2": None,
        "area_prop_key": None,
        "area_prop_val": None,
        "double_share": 0.0,
        "hosted_rate": 0.0,
    }

    if not dwg_path.is_file():
        res["hard_errors"].append(f"{tag}: missing DWG {dwg_path.name}")
        return res

    with dwg_path.open("rb") as f:
        hdr = f.read(6)
    if not DWG_VER_RE.match(hdr):
        res["hard_errors"].append(f"{tag}: bad DWG version header {hdr!r}")
    if sha256_file(dwg_path) != row["sha256"]:
        res["hard_errors"].append(f"{tag}: sha256 mismatch against manifest.csv")
    if (
        row["units"] != "mm"
        or row["wall_layers"] != "A-WALL"
        or row["door_layers"] != "A-DOOR"
        or row["window_layers"] != "A-GLAZ"
    ):
        res["hard_errors"].append(f"{tag}: manifest unit/layer metadata mismatch")

    dec = run_cmd([str(BIN), "--dwg-to-dxf", str(dwg_path)], cwd=ROOT)
    if dec.returncode != 0:
        res["hard_errors"].append(f"{tag}: --dwg-to-dxf failed: {dec.stderr.strip()[:160]}")
        return res

    insunits, props, layers_table, entity_layers, blocks, entities = parse_dxf_full(dec.stdout)
    res["props"] = props

    if insunits != "4":
        res["hard_errors"].append(f"{tag}: $INSUNITS={insunits!r} != '4' (mm)")
    if not SLUG_RE.match(props.get("building_type", "")):
        res["hard_errors"].append(f"{tag}: invalid DWGPROP building_type={props.get('building_type')!r}")

    expected_props = {
        "generator_version": row["generator_version"],
        "brief_schema": "2",
        "building_type": row["building_type"],
        "archetype": row["archetype"],
        "shape": row["shape"],
        "rooms": row["rooms"],
        "interior": row["interior"],
        "bumps": row["bumps"],
        "gridlines": row["gridlines"],
    }
    for k in REQUIRED_DWGPROPS:
        if props.get(k) != expected_props[k]:
            res["hard_errors"].append(f"{tag}: DWGPROP {k}={props.get(k)!r} != {expected_props[k]!r}")

    # Additive metadata parity if also present in manifest.csv
    for add_k in ("layout_engine", "gross_area_m2", "target_area_m2", "area_m2", "requested_area_m2"):
        if add_k in props and not props[add_k].strip():
            res["hard_errors"].append(f"{tag}: additive DWGPROP {add_k} is empty")
        if add_k in row and row[add_k].strip() and add_k in props and props[add_k].strip() != row[add_k].strip():
            res["hard_errors"].append(f"{tag}: manifest {add_k}={row[add_k]!r} != DWGPROP {props[add_k]!r}")

    # Measure room floor polygons (A-AREA-BNDY) and wall segments (A-WALL)
    wall_segs = []
    area_polys_m2 = []
    for e in entities:
        if e["type"] == "LWPOLYLINE":
            layer, _, pts, segs = lwpoly_pts_and_segs(e["pairs"])
            if layer == "A-WALL":
                for (x0, y0), (x1, y1) in segs:
                    L = math.hypot(x1 - x0, y1 - y0)
                    if L >= 1.0:
                        wall_segs.append((x0, y0, x1, y1, L))
            elif layer == "A-AREA-BNDY":
                a = poly_area_m2(pts)
                if a > 0.0:
                    area_polys_m2.append(a)
        elif e["type"] == "LINE":
            d = dict(e["pairs"])
            if d.get("8") == "A-WALL":
                x0, y0, x1, y1 = float(d["10"]), float(d["20"]), float(d["11"]), float(d["21"])
                L = math.hypot(x1 - x0, y1 - y0)
                if L >= 1.0:
                    wall_segs.append((x0, y0, x1, y1, L))

    dxf_net_m2 = sum(area_polys_m2)
    res["dxf_net_m2"] = dxf_net_m2
    if not area_polys_m2 or dxf_net_m2 <= 0.0:
        res["r12_errors"].append(f"{tag}: missing or zero-area A-AREA-BNDY room polygons")

    # Validate stamped additive area properties against actual DXF geometry and brief bounds
    ap_key, ap_val = extract_stamped_area_prop(props)
    res["area_prop_key"] = ap_key
    res["area_prop_val"] = ap_val

    if require_area_prop and ap_key is None:
        res["area_errors"].append(
            f"{tag}: missing additive area DWGPROP (need one of {ANY_AREA_PROP_KEYS} for area preview rebuild)"
        )

    for tk in TARGET_AREA_PROP_KEYS:
        if tk in props:
            raw = props[tk].strip()
            if not POS_INT_RE.match(raw):
                res["area_errors"].append(f"{tag}: DWGPROP {tk}={raw!r} must be a positive whole integer m^2 string")
            else:
                res["target_area_m2"] = int(raw)
                break

    if "gross_area_m2" in props:
        raw_g = props["gross_area_m2"].strip()
        try:
            gval = float(raw_g)
        except ValueError:
            res["area_errors"].append(f"{tag}: DWGPROP gross_area_m2={raw_g!r} is not numeric")
            gval = None
        if gval is not None:
            if not math.isfinite(gval) or gval <= 0.0:
                res["area_errors"].append(f"{tag}: DWGPROP gross_area_m2={gval!r} non-positive")
            else:
                res["gross_area_m2"] = gval
                if dxf_net_m2 > 0.0 and not (0.65 * gval <= dxf_net_m2 <= 1.05 * gval):
                    res["area_errors"].append(
                        f"{tag}: DWGPROP gross_area_m2={gval:.1f} inconsistent with DXF A-AREA-BNDY net area {dxf_net_m2:.1f}"
                    )

    if res["gross_area_m2"] is None and dxf_net_m2 > 0.0:
        # Estimate gross from DXF net if gross_area_m2 wasn't stamped explicitly
        res["gross_area_m2"] = dxf_net_m2 / 0.90

    if expected_area_bounds is not None:
        lo_a, hi_a = expected_area_bounds
        if res["target_area_m2"] is not None:
            if not (lo_a <= res["target_area_m2"] <= hi_a):
                res["area_errors"].append(
                    f"{tag}: stamped target area {res['target_area_m2']} outside requested [{lo_a}, {hi_a}]"
                )
        if res["gross_area_m2"] is not None:
            if not (lo_a * 0.75 <= res["gross_area_m2"] <= hi_a * 1.25):
                res["area_errors"].append(
                    f"{tag}: gross area {res['gross_area_m2']:.1f} outside ±25% of [{lo_a}, {hi_a}]"
                )

    res["has_glaz_entity"] = "A-GLAZ" in entity_layers
    res["has_glaz_layer"] = res["has_glaz_entity"] or ("A-GLAZ" in layers_table)

    if "A-WALL" not in entity_layers:
        res["r12_errors"].append(f"{tag}: missing A-WALL entities")
    if "A-DOOR" not in entity_layers:
        res["r12_errors"].append(f"{tag}: missing A-DOOR entities")

    if wall_segs:
        xs = [v for s in wall_segs for v in (s[0], s[2])]
        ys = [v for s in wall_segs for v in (s[1], s[3])]
        wx = max(xs) - min(xs)
        wy = max(ys) - min(ys)
        if not (3000.0 <= wx <= 2_000_000.0 and 3000.0 <= wy <= 2_000_000.0):
            res["r12_errors"].append(f"{tag}: wall bbox {wx:.0f}x{wy:.0f} mm outside [3000, 2000000]")

    total_len, double_share, wall_hist, observed_mm = measure_wall_double_lines(wall_segs)
    res["double_share"] = double_share

    if total_len <= 0.0 or not wall_hist:
        res["r12_errors"].append(f"{tag}: no double-line A-WALL pairs detected")
    else:
        modal_mm = max(wall_hist.items(), key=lambda kv: (kv[1], kv[0]))[0]
        out_of_bounds = [t for t in observed_mm if t < 50 or t > 450]
        if out_of_bounds:
            res["r12_errors"].append(f"{tag}: wall thickness(es) {out_of_bounds} mm outside [50, 450] mm")
        if modal_mm < 50 or modal_mm > 450:
            res["r12_errors"].append(f"{tag}: modal thickness {modal_mm} mm outside [50, 450] mm")
        if double_share < 0.50:
            res["r12_errors"].append(f"{tag}: double-line share {double_share:.3f} < 0.50")

    wall_boxes = [
        (min(x0, x1) - 5.0, max(x0, x1) + 5.0, min(y0, y1) - 5.0, max(y0, y1) + 5.0, x0, y0, x1, y1)
        for (x0, y0, x1, y1, _) in wall_segs
    ]

    def nearest_wall_face(px, py):
        best = 1e9
        for xlo, xhi, ylo, yhi, x0, y0, x1, y1 in wall_boxes:
            if px < xlo or px > xhi or py < ylo or py > yhi:
                continue
            d = dist_pt_to_seg(px, py, x0, y0, x1, y1)
            if d < best:
                best = d
        if best == 1e9:
            for _, _, _, _, x0, y0, x1, y1 in wall_boxes:
                d = dist_pt_to_seg(px, py, x0, y0, x1, y1)
                if d < best:
                    best = d
        return best

    doors_tot = 0
    wins_tot = 0
    hosted = 0

    for e in entities:
        if e["type"] != "INSERT":
            continue
        d = dict(e["pairs"])
        layer = d.get("8", "")
        if layer not in ("A-DOOR", "A-GLAZ"):
            continue
        if layer == "A-GLAZ":
            wins_tot += 1
        else:
            doors_tot += 1

        bname = d.get("2", "")
        ix = float(d.get("10", 0.0))
        iy = float(d.get("20", 0.0))
        rot = math.radians(float(d.get("50", 0.0)))
        sx = float(d.get("41", 1.0))
        sy = float(d.get("42", 1.0))
        ca, sa = math.cos(rot), math.sin(rot)

        def xform(x, y):
            lx = x * sx
            ly = y * sy
            return (ix + lx * ca - ly * sa, iy + lx * sa + ly * ca)

        cand = []
        for be in blocks.get(bname, []):
            if be["type"] == "LWPOLYLINE":
                _, closed, _, segs = lwpoly_pts_and_segs(be["pairs"])
                if (closed & 1) == 0 and len(segs) == 1:
                    (x0, y0), (x1, y1) = segs[0]
                    if abs(x1 - x0) < 1.0 and abs(y0 + y1) < 2.0 and abs(y1 - y0) >= 20.0:
                        cand.append((0.5 * (x0 + x1), (x0, y0), (x1, y1)))
        lefts = [c for c in cand if c[0] < -100.0]
        rights = [c for c in cand if c[0] > 100.0]
        jambs = []
        if lefts:
            _, p0, p1 = min(lefts, key=lambda c: c[0])
            jambs.append((xform(*p0), xform(*p1)))
        if rights:
            _, p0, p1 = max(rights, key=lambda c: c[0])
            jambs.append((xform(*p0), xform(*p1)))

        if len(jambs) != 2:
            res["r12_errors"].append(f"{tag}: {layer} block {bname!r} missing jamb pair")
            continue

        gaps = []
        j_lens = []
        for p0, p1 in jambs:
            j_lens.append(math.hypot(p1[0] - p0[0], p1[1] - p0[1]))
            gaps.append(nearest_wall_face(p0[0], p0[1]))
            gaps.append(nearest_wall_face(p1[0], p1[1]))

        if max(gaps) <= 1.0 and max(j_lens) <= 1000.0:
            hosted += 1
        else:
            res["r12_errors"].append(
                f"{tag}: {layer} {bname!r} jamb gap={max(gaps):.2f} mm or len={max(j_lens):.1f} mm"
            )

    tot_open = doors_tot + wins_tot
    res["hosted_rate"] = (hosted / tot_open) if tot_open else 0.0
    if doors_tot == 0:
        res["r12_errors"].append(f"{tag}: 0 A-DOOR blocks found")
    elif res["hosted_rate"] < 0.80:
        res["r12_errors"].append(f"{tag}: hosted share {res['hosted_rate']:.3f} < 0.80")

    return res


def check_walls_no_overlap(walls):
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
        if math.hypot(x1 - x0, y1 - y0) < 50.0:
            return f"wall[{idx}] degenerate length < 50 mm"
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
            if a_vert and b_vert and abs(ax0 - bx0) <= 1.0:
                alo, ahi = (ay0, ay1) if ay0 <= ay1 else (ay1, ay0)
                blo, bhi = (by0, by1) if by0 <= by1 else (by1, by0)
                if min(ahi, bhi) - max(alo, blo) > 1.0:
                    return f"vertical walls {i} & {j} overlap at x={ax0:.0f}"
            elif a_horiz and b_horiz and abs(ay0 - by0) <= 1.0:
                alo, ahi = (ax0, ax1) if ax0 <= ax1 else (ax1, ax0)
                blo, bhi = (bx0, bx1) if bx0 <= bx1 else (bx1, bx0)
                if min(ahi, bhi) - max(alo, blo) > 1.0:
                    return f"horizontal walls {i} & {j} overlap at y={ay0:.0f}"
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


def rebuild_preview_from_dwg(idx, item):
    """
    Rebuild a delivered DWG purely from its stamped DWGPROPS + seed via `bimcraft-cli generate` + `run --save`.
    For area-driven deliveries (`use_area=True`), passes `--area <stamped_area>` read strictly from DWGPROPS.
    For unpinned deliveries (`use_area=False`), runs the backward-compatible preview command without `--area`.
    """
    row = item["row"]
    props = item["props"]
    use_area = item["use_area"]
    tag = f"{item['src']}:{row['archetype']}:s{row['seed']}"
    pdir = WORK / "previews" / f"p{idx:02d}-{item['src']}-s{row['seed']}"

    cmd = [
        str(BIN),
        "generate",
        "--archetype",
        props.get("archetype", row["archetype"]),
        "--seed",
        str(row["seed"]),
        "--rooms",
        props.get("rooms", row["rooms"]),
        "--rooms-tol",
        "0",
        "--shape",
        props.get("shape", row["shape"]),
        "--interior",
        props.get("interior", row["interior"]),
        "--bumps",
        props.get("bumps", row["bumps"]),
        "--gridlines",
        props.get("gridlines", row["gridlines"]),
    ]

    if use_area:
        ap_key, ap_val = extract_stamped_area_prop(props)
        if not ap_val:
            return [f"{tag}: DWGPROPS lacks stamped area property ({ANY_AREA_PROP_KEYS}) needed for preview rebuild"]
        cmd.extend(["--area", ap_val])

    cmd.extend(["--out", str(pdir)])

    gen = run_cmd(cmd, cwd=ROOT)
    if gen.returncode != 0:
        return [f"{tag}: generate failed: {(gen.stderr or gen.stdout).strip()[:180]}"]

    errs = []
    try:
        mf = json.loads((pdir / "manifest.json").read_text(encoding="utf-8"))
        rep = json.loads((pdir / "report.json").read_text(encoding="utf-8"))
        bldg = json.loads((pdir / "building-ir.json").read_text(encoding="utf-8"))
        topo = json.loads((pdir / "topology-graph.json").read_text(encoding="utf-8"))
    except Exception as exc:
        return [f"{tag}: failed reading preview artifacts: {exc}"]

    bhash = mf.get("building")
    if not isinstance(bhash, str) or not bhash:
        errs.append(f"{tag}: empty manifest.json building hash")
    elif bhash != row["layout"]:
        errs.append(f"{tag}: preview manifest.building={bhash!r} != manifest.csv layout={row['layout']!r}")

    if (rep.get("summary") or {}).get("fail", -1) != 0:
        errs.append(f"{tag}: preview report.summary.fail={(rep.get('summary') or {}).get('fail')!r} != 0")

    fp = bldg.get("footprint") or {}
    fw, fd = fp.get("width"), fp.get("depth")
    if not (isinstance(fw, (int, float)) and isinstance(fd, (int, float)) and 3000 <= fw <= 2_000_000 and 3000 <= fd <= 2_000_000):
        errs.append(f"{tag}: preview footprint {fw}x{fd} mm outside [3000, 2000000]")

    walls = bldg.get("walls") or []
    if not walls:
        errs.append(f"{tag}: preview building-ir has no walls")
    else:
        werr = check_walls_no_overlap(walls)
        if werr:
            errs.append(f"{tag}: {werr}")

    nodes = topo.get("nodes") or []
    node_by_id = {n.get("id"): n for n in nodes if isinstance(n, dict)}
    all_rects = []
    for sp in bldg.get("spaces") or []:
        bounds = sp.get("bounds")
        src = sp.get("source_2d")
        role = (node_by_id.get(src) or {}).get("role", "")
        if not isinstance(bounds, list) or not bounds:
            errs.append(f"{tag}: space {src} empty bounds")
            continue
        for b in bounds:
            x, y, w, d = b.get("x"), b.get("y"), b.get("width"), b.get("depth")
            if not all(isinstance(v, (int, float)) and math.isfinite(v) for v in (x, y, w, d)):
                errs.append(f"{tag}: space {src} non-finite rect")
                continue
            if w <= 0 or d <= 0:
                errs.append(f"{tag}: space {src} non-positive rect {w}x{d}")
            elif (role != "circulation" or len(bounds) == 1) and (w < 600 or d < 600):
                errs.append(f"{tag}: space {src} sliver rect {w}x{d} mm")
            all_rects.append((src, x, y, w, d))

    for i in range(len(all_rects)):
        s1, x1, y1, w1, d1 = all_rects[i]
        for j in range(i + 1, len(all_rects)):
            s2, x2, y2, w2, d2 = all_rects[j]
            if x1 < x2 + w2 and x2 < x1 + w1 and y1 < y2 + d2 and y2 < y1 + d1:
                errs.append(f"{tag}: overlapping room rects {s1} & {s2}")
                break

    if "gross_area_m2" in props and isinstance(mf.get("gross_area_m2"), (int, float)):
        try:
            prop_g = float(props["gross_area_m2"])
            if abs(prop_g - float(mf["gross_area_m2"])) > max(2.0, 0.02 * prop_g):
                errs.append(
                    f"{tag}: DWGPROP gross_area_m2={prop_g} differs from preview manifest gross_area_m2={mf['gross_area_m2']}"
                )
        except ValueError:
            pass

    png_path = pdir / "preview.png"
    rend = run_cmd([str(BIN), "run", "--script", str(pdir / "script.bimcraft.txt"), "--save", str(png_path)], cwd=ROOT)
    if rend.returncode != 0 or not png_path.is_file():
        errs.append(f"{tag}: run --save PNG failed: {(rend.stderr or rend.stdout).strip()[:120]}")
    else:
        data = png_path.read_bytes()
        if not data.startswith(b"\x89PNG\r\n\x1a\n"):
            errs.append(f"{tag}: preview.png lacks PNG magic header")
        if len(data) < 10240:
            errs.append(f"{tag}: preview.png too small ({len(data)} < 10240 bytes)")
    return errs


def finish():
    print(
        f"SUMMARY: {counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped",
        flush=True,
    )
    sys.exit(0 if counts["FAIL"] == 0 and counts["PASS"] > 0 else 1)


# 1. Clean release build with BIMCRAFT_GENERATOR_VERSION
build = run_cmd(
    ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
    cwd=ROOT,
    env={"BIMCRAFT_GENERATOR_VERSION": GV},
)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    tail = (build.stderr or build.stdout or "").strip().splitlines()[-8:]
    report("FAIL", "release_build", f"cargo build --release --locked -p bimcraft-cli failed (rc={build.returncode}): {' | '.join(tail)}")
    for sid in (
        "g1_area_brief_validation_and_integer_contract",
        "g1_area_control_drives_layout_geometry",
        "g1_1000_seed_quality_diversity_and_dwgprops",
        "g1_backward_compat_and_max_rooms_composition",
        "g1_preview_rebuild_and_layout_hash_parity",
        "g1_cross_chunk_invariance_and_determinism",
        "previous_check_v18_g3_building_types",
    ):
        report("SKIP", sid, "release build failed")
    finish()
else:
    report("PASS", "release_build", f"built {BIN} with BIMCRAFT_GENERATOR_VERSION={GV}")

# 2. G1 schema_version: 2 area brief acceptance & strict whole-integer validation
val_errs = []

pos_specs = [
    (
        "pos-pin",
        {"schema_version": 2, "batches": [{"first_seed": 8000000, "count": 10, "building_types": ["office"], "area_m2": 450}]},
        set(range(8000000, 8000010)),
    ),
    (
        "pos-range",
        {
            "schema_version": 2,
            "batches": [{"first_seed": 8001000, "count": 10, "building_types": ["office"], "min_area_m2": 300, "max_area_m2": 650}],
        },
        set(range(8001000, 8001010)),
    ),
]
for did, brief_obj, exp_seeds in pos_specs:
    out_d = WORK / did
    p = deliver_run(brief_obj, did, out_d, jobs=JOBS, rerun=0)
    if p.returncode != 0:
        val_errs.append(f"{did} failed (rc={p.returncode}): {(p.stderr or p.stdout).strip()[:180]}")
        continue
    try:
        rep = json.loads(p.stdout)
        _, rows = read_manifest(out_d / GV / did / "manifest.csv")
    except Exception as exc:
        val_errs.append(f"{did} parse failed: {exc}")
        continue
    val_errs.extend(verify_partition(rep, rows, exp_seeds, did))
    if len(rows) < 8:
        val_errs.append(f"{did} delivered only {len(rows)}/10 seeds")

# Raw JSON texts to test float literals like 250.0 verbatim (must be rejected; whole integers only!)
invalid_raw_cases = [
    ("float-area-half", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 250.5}]}'),
    ("float-area-zero", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 250.0}]}'),
    ("float-min-half", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 150.5, "max_area_m2": 400}]}'),
    ("float-max-half", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 150, "max_area_m2": 400.5}]}'),
    ("float-min-zero", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 150.0, "max_area_m2": 400}]}'),
    ("str-area", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": "300"}]}'),
    ("str-min", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": "150", "max_area_m2": 400}]}'),
    ("bool-area", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": true}]}'),
    ("zero-area", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 0}]}'),
    ("neg-area", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": -200}]}'),
    ("zero-min", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 0, "max_area_m2": 400}]}'),
    ("neg-min", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": -50, "max_area_m2": 400}]}'),
    ("inverted-range", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 500, "max_area_m2": 300}]}'),
    ("conflict-both", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 350, "min_area_m2": 200, "max_area_m2": 500}]}'),
    ("conflict-min", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 350, "min_area_m2": 200}]}'),
    ("conflict-max", '{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 350, "max_area_m2": 500}]}'),
]
for cid, raw_json in invalid_raw_cases:
    bp = WORK / f"bad-{cid}.json"
    write_text(bp, raw_json + "\n")
    out_d = WORK / f"bad-out-{cid}"
    out_d.mkdir(parents=True, exist_ok=True)
    p = deliver_raw(bp, f"bad-{cid}", out_d, jobs=1, rerun=0)
    if p.returncode == 0:
        val_errs.append(f"invalid case {cid} unexpectedly succeeded")
        continue
    try:
        err_obj = json.loads(p.stderr.strip())
    except Exception:
        val_errs.append(f"invalid case {cid} stderr not JSON: {p.stderr.strip()[:120]}")
        continue
    if err_obj.get("error") != "invalid_brief" or not err_obj.get("message"):
        val_errs.append(f"invalid case {cid} wrong error JSON: {err_obj}")
    if any(out_d.iterdir()):
        val_errs.append(f"invalid case {cid} wrote files on refusal")

if val_errs:
    report("FAIL", "g1_area_brief_validation_and_integer_contract", "; ".join(val_errs[:6]))
    for sid in (
        "g1_area_control_drives_layout_geometry",
        "g1_1000_seed_quality_diversity_and_dwgprops",
        "g1_backward_compat_and_max_rooms_composition",
        "g1_preview_rebuild_and_layout_hash_parity",
        "g1_cross_chunk_invariance_and_determinism",
        "previous_check_v18_g3_building_types",
    ):
        report("SKIP", sid, "G1 area brief fields not yet accepted/validated")
    finish()
else:
    report(
        "PASS",
        "g1_area_brief_validation_and_integer_contract",
        f"whole-integer area_m2 and min_area_m2/max_area_m2 accepted; all {len(invalid_raw_cases)} float/invalid cases refused as invalid_brief with no files written",
    )

# 3. Black-box proof that area parameters actually drive layout geometry (paired small vs large + ranged spread)
ctrl_errs = []
ctrl_notes = []
paired_decoded = {}

paired_configs = [
    ("office", 8100000, 25, 300, 640),
    ("clinic", 8110000, 20, 200, 400),
]

for bt, first_seed, cnt, small_a, large_a in paired_configs:
    runs = {}
    for tag_sz, area_val in (("small", small_a), ("large", large_a)):
        did = f"g1pair-{bt}-{tag_sz}"
        out_d = WORK / did
        brief = {
            "schema_version": 2,
            "batches": [{"first_seed": first_seed, "count": cnt, "building_types": [bt], "area_m2": area_val}],
        }
        proc = deliver_run(brief, did, out_d, jobs=JOBS, rerun=0)
        ddir = out_d / GV / did
        if proc.returncode != 0:
            ctrl_errs.append(f"{did} exited {proc.returncode}: {(proc.stderr or proc.stdout).strip()[:160]}")
            continue
        try:
            rep = json.loads(proc.stdout)
            _, rows = read_manifest(ddir / "manifest.csv")
        except Exception as exc:
            ctrl_errs.append(f"{did} parse failed: {exc}")
            continue
        ctrl_errs.extend(verify_partition(rep, rows, set(range(first_seed, first_seed + cnt)), did))
        if len(rows) < int(cnt * 0.80):
            ctrl_errs.append(f"{did} delivered only {len(rows)}/{cnt} seeds (< 80%)")

        dec_map = {}
        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
            futs = [
                ex.submit(analyze_dwg, r, ddir / r["file"], did, (area_val, area_val), True)
                for r in rows
            ]
            for fut in concurrent.futures.as_completed(futs):
                d = fut.result()
                dec_map[int(d["row"]["seed"])] = d
                if d["hard_errors"]:
                    ctrl_errs.extend(d["hard_errors"][:2])
                if d["area_errors"]:
                    ctrl_errs.extend(d["area_errors"][:2])

        grosses = [d["gross_area_m2"] for d in dec_map.values() if d["gross_area_m2"] is not None]
        if grosses:
            med = statistics.median(grosses)
            if not (area_val * 0.85 <= med <= area_val * 1.15):
                ctrl_errs.append(
                    f"{did} median gross area {med:.1f} m^2 outside ±15% of requested area_m2={area_val}"
                )
        runs[tag_sz] = {"reply": rep, "rows": rows, "dir": ddir, "dec": dec_map}
        paired_decoded[(bt, tag_sz)] = list(dec_map.values())

    if "small" in runs and "large" in runs:
        common_seeds = sorted(set(runs["small"]["dec"].keys()) & set(runs["large"]["dec"].keys()))
        if len(common_seeds) < int(cnt * 0.70):
            ctrl_errs.append(f"{bt}: too few common delivered seeds ({len(common_seeds)}/{cnt}) between {small_a} and {large_a}")
        else:
            bigger_dxf = 0
            bigger_gross = 0
            diff_hash = 0
            ratios = []
            for s in common_seeds:
                ds = runs["small"]["dec"][s]
                dl = runs["large"]["dec"][s]
                if ds["dxf_net_m2"] > 0 and dl["dxf_net_m2"] >= ds["dxf_net_m2"] * 1.35:
                    bigger_dxf += 1
                    ratios.append(dl["dxf_net_m2"] / ds["dxf_net_m2"])
                if ds["gross_area_m2"] and dl["gross_area_m2"] and dl["gross_area_m2"] >= ds["gross_area_m2"] * 1.35:
                    bigger_gross += 1
                if ds["row"]["layout"] != dl["row"]["layout"]:
                    diff_hash += 1
            n_c = len(common_seeds)
            if bigger_dxf / n_c < 0.90:
                ctrl_errs.append(
                    f"{bt} ({small_a} vs {large_a}): DXF A-AREA-BNDY grew >=1.35x on only {bigger_dxf}/{n_c} paired seeds (< 90%)"
                )
            if bigger_gross / n_c < 0.90:
                ctrl_errs.append(
                    f"{bt} ({small_a} vs {large_a}): gross area grew >=1.35x on only {bigger_gross}/{n_c} paired seeds (< 90%)"
                )
            if diff_hash / n_c < 0.90:
                ctrl_errs.append(
                    f"{bt} ({small_a} vs {large_a}): layout hash changed on only {diff_hash}/{n_c} paired seeds (< 90%)"
                )
            med_ratio = statistics.median(ratios) if ratios else 0.0
            ctrl_notes.append(f"{bt}:{small_a}->{large_a}m2(medDXFRatio={med_ratio:.2f}x,diffHash={diff_hash}/{n_c})")

# Ranged area batch: verify seed picks varied whole-integer areas across [320, 720]
rng_out = WORK / "g1-ranged40"
rng_brief = {
    "schema_version": 2,
    "batches": [
        {
            "first_seed": 8120000,
            "count": 40,
            "building_types": ["office", "commercial", "dining"],
            "min_area_m2": 320,
            "max_area_m2": 720,
        }
    ],
}
rng_proc = deliver_run(rng_brief, "g1ranged40", rng_out, jobs=JOBS, rerun=0)
rng_dir = rng_out / GV / "g1ranged40"
if rng_proc.returncode != 0:
    ctrl_errs.append(f"g1ranged40 exited {rng_proc.returncode}: {(rng_proc.stderr or rng_proc.stdout).strip()[:160]}")
else:
    try:
        rng_rep = json.loads(rng_proc.stdout)
        _, rng_rows = read_manifest(rng_dir / "manifest.csv")
    except Exception as exc:
        ctrl_errs.append(f"g1ranged40 parse failed: {exc}")
    else:
        ctrl_errs.extend(verify_partition(rng_rep, rng_rows, set(range(8120000, 8120040)), "g1ranged40"))
        rng_dec = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
            futs = [ex.submit(analyze_dwg, r, rng_dir / r["file"], "g1ranged40", (320, 720), True) for r in rng_rows]
            for fut in concurrent.futures.as_completed(futs):
                rng_dec.append(fut.result())
        for d in rng_dec:
            if d["hard_errors"]:
                ctrl_errs.extend(d["hard_errors"][:2])
            if d["area_errors"]:
                ctrl_errs.extend(d["area_errors"][:2])
        g_vals = sorted(d["gross_area_m2"] for d in rng_dec if d["gross_area_m2"] is not None)
        if len(g_vals) < 30:
            ctrl_errs.append(f"g1ranged40 delivered only {len(g_vals)}/40 valid plans")
        else:
            spread = percentile(g_vals, 0.90) - percentile(g_vals, 0.10)
            if spread < 100.0:
                ctrl_errs.append(f"g1ranged40 area spread p90-p10={spread:.1f} m^2 < 100 m^2 (not varying across range)")
            ctrl_notes.append(f"ranged[320..720]:p10..p90={percentile(g_vals,0.10):.0f}..{percentile(g_vals,0.90):.0f}m2")

if ctrl_errs:
    report("FAIL", "g1_area_control_drives_layout_geometry", "; ".join(ctrl_errs[:8]))
else:
    report("PASS", "g1_area_control_drives_layout_geometry", "; ".join(ctrl_notes))

# 4. 1,000-seed area-driven v2 delivery: >= 98% R1/R2 pass rate, <= 5% duplicate_layout_rate, <= 15% failure_rate, 9 DWGPROPS
bench_out = WORK / "g1-bench1000"
bench_brief = {"schema_version": 2, "batches": AREA_BENCH_BATCHES}
bench_proc = deliver_run(bench_brief, "g1bench1000", bench_out, jobs=JOBS, rerun=0)
bench_dir = bench_out / GV / "g1bench1000"
bench_reply = None
bench_rows = []
bench_decoded = []

bench_errs = []
if bench_proc.returncode != 0:
    bench_errs.append(f"g1bench1000 deliver exited {bench_proc.returncode}: {(bench_proc.stderr or bench_proc.stdout).strip()[:220]}")
else:
    try:
        bench_reply = json.loads(bench_proc.stdout)
        _, bench_rows = read_manifest(bench_dir / "manifest.csv")
    except Exception as exc:
        bench_errs.append(f"g1bench1000 parse failed: {exc}")
    else:
        bench_errs.extend(verify_partition(bench_reply, bench_rows, set(range(8200000, 8201000)), "g1bench1000"))
        bench_errs.extend(verify_diversity_against_rows(bench_reply.get("layout_diversity"), bench_rows, "g1bench1000"))

        # G2 failure-rate gates
        frate = bench_reply.get("failure_rate", 1.0)
        if frate > 0.15:
            bench_errs.append(f"overall failure_rate={frate:.4f} > 0.15")
        for bt, entry in sorted((bench_reply.get("failure_by_building_type") or {}).items()):
            if entry.get("failure_rate", 1.0) > 0.25:
                bench_errs.append(f"building_type={bt} failure_rate={entry['failure_rate']:.4f} > 0.25")
        fsh = bench_reply.get("failure_by_shape") or {}
        missing_fsh = sorted(BASELINE_SHAPES - set(fsh.keys()))
        if missing_fsh:
            bench_errs.append(f"failure_by_shape missing baseline shapes {missing_fsh}")
        for sh, entry in sorted(fsh.items()):
            if entry.get("failure_rate", 1.0) > 0.25:
                bench_errs.append(f"shape={sh} failure_rate={entry['failure_rate']:.4f} > 0.25")

        # G4 duplicate-layout hard gates
        n_rows = len(bench_rows)
        if n_rows == 0:
            bench_errs.append("g1bench1000 produced 0 rows")
        else:
            lcounts = collections.Counter(r["layout"] for r in bench_rows)
            dup_rate = (n_rows - len(lcounts)) / n_rows
            top10_share = sum(c for _, c in lcounts.most_common(10)) / n_rows
            max_copies = max(lcounts.values())
            max_copies_cap = max(10, int(0.005 * n_rows))
            if dup_rate > 0.05:
                bench_errs.append(f"overall duplicate_layout_rate={dup_rate:.4f} > 0.05")
            if top10_share > 0.05:
                bench_errs.append(f"top10_layout_share={top10_share:.4f} > 0.05")
            if max_copies > max_copies_cap:
                bench_errs.append(f"max_copies_per_layout={max_copies} > {max_copies_cap}")
            by_bt_l = collections.defaultdict(list)
            for r in bench_rows:
                by_bt_l[r["building_type"]].append(r["layout"])
            for bt, ls in sorted(by_bt_l.items()):
                bt_dup = (len(ls) - len(set(ls))) / len(ls)
                if bt_dup > 0.10:
                    bench_errs.append(f"building_type={bt} duplicate_layout_rate={bt_dup:.4f} > 0.10")
            # Cross-split overlap (even vs odd seeds across all 7 types)
            even_l = {r["layout"] for r in bench_rows if int(r["seed"]) % 2 == 0}
            odd_rows = [r["layout"] for r in bench_rows if int(r["seed"]) % 2 == 1]
            if even_l and odd_rows:
                ov_rate = sum(1 for l in odd_rows if l in even_l) / len(odd_rows)
                if ov_rate > 0.15:
                    bench_errs.append(f"cross-split layout overlap={ov_rate:.4f} > 0.15")

            # Room cap & shape distribution checks
            over_cap = [r["seed"] for r in bench_rows if not (1 <= int(r["rooms"]) <= 15)]
            if over_cap:
                bench_errs.append(f"{len(over_cap)} rows outside 1..=15 rooms")
            sh_counts = collections.Counter(r["shape"] for r in bench_rows)
            for sh in sorted(BASELINE_SHAPES):
                sh_share = sh_counts[sh] / n_rows
                if not (0.05 <= sh_share <= 0.20):
                    bench_errs.append(f"shape {sh} share={sh_share:.4f} outside 0.05..0.20")

            # Decode ALL delivered DWGs in parallel and enforce >= 98% R1/R2 pass rate + 100% hard DWGPROPS contract
            with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
                futs = [
                    ex.submit(
                        analyze_dwg,
                        r,
                        bench_dir / r["file"],
                        "g1bench",
                        BENCH_BOUNDS_BY_BT.get(r["building_type"]),
                        True,
                    )
                    for r in bench_rows
                ]
                for fut in concurrent.futures.as_completed(futs):
                    bench_decoded.append(fut.result())

            bench_decoded.sort(key=lambda d: int(d["row"]["seed"]))
            hard_bad = [e for d in bench_decoded for e in d["hard_errors"]]
            if hard_bad:
                bench_errs.extend(hard_bad[:4])
            area_bad = [e for d in bench_decoded for e in d["area_errors"]]
            area_pass_rate = sum(1 for d in bench_decoded if not d["area_errors"]) / len(bench_decoded)
            if area_pass_rate < 0.98:
                bench_errs.append(
                    f"area-bound/metadata pass rate {area_pass_rate*100:.2f}% < 98.0% (sample: {area_bad[:3]})"
                )
            r12_pass = sum(1 for d in bench_decoded if not d["hard_errors"] and not d["r12_errors"])
            r12_rate = r12_pass / len(bench_decoded)
            if r12_rate < 0.98:
                sample_r12 = [e for d in bench_decoded for e in d["r12_errors"]][:4]
                bench_errs.append(
                    f"R1/R2 pass rate {r12_pass}/{len(bench_decoded)} ({r12_rate*100:.2f}% < 98.0%): {sample_r12}"
                )
            glaz_layer_rate = sum(1 for d in bench_decoded if d["has_glaz_layer"]) / len(bench_decoded)
            glaz_ent_rate = sum(1 for d in bench_decoded if d["has_glaz_entity"]) / len(bench_decoded)
            if glaz_layer_rate < 0.98:
                bench_errs.append(f"A-GLAZ layer present on only {glaz_layer_rate*100:.1f}% (< 98%)")
            if glaz_ent_rate < 0.50:
                bench_errs.append(f"A-GLAZ window entities present on only {glaz_ent_rate*100:.1f}% (< 50%)")

if bench_errs:
    report("FAIL", "g1_1000_seed_quality_diversity_and_dwgprops", "; ".join(bench_errs[:8]))
else:
    report(
        "PASS",
        "g1_1000_seed_quality_diversity_and_dwgprops",
        (
            f"delivered={len(bench_rows)}/1000 (skip={frate*100:.2f}%<=15%), "
            f"R1/R2={r12_pass}/{len(bench_decoded)} ({r12_rate*100:.2f}%>=98%), "
            f"dup_rate={dup_rate*100:.2f}%<=5%, top10={top10_share*100:.2f}%, max_copies={max_copies}, "
            f"all 7 types & 9 shapes verified with 9 mandatory DWGPROPS + additive area metadata"
        ),
    )

# 5. Backward compatibility (unpinned v2 brief without area fields) + max_rooms=18 + gridlines=off + area composition
compat_errs = []
unpin_decoded = []
max18_decoded = []

unpin_out = WORK / "g1-unpin100"
unpin_brief = {"schema_version": 2, "batches": [{"first_seed": 8300000, "count": 100}]}
unpin_proc = deliver_run(unpin_brief, "g1unpin100", unpin_out, jobs=JOBS, rerun=0)
unpin_dir = unpin_out / GV / "g1unpin100"
unpin_note = ""
if unpin_proc.returncode != 0:
    compat_errs.append(f"unpinned v2 brief exited {unpin_proc.returncode}: {(unpin_proc.stderr or unpin_proc.stdout).strip()[:180]}")
else:
    try:
        u_rep = json.loads(unpin_proc.stdout)
        _, u_rows = read_manifest(unpin_dir / "manifest.csv")
    except Exception as exc:
        compat_errs.append(f"unpinned v2 parse failed: {exc}")
    else:
        compat_errs.extend(verify_partition(u_rep, u_rows, set(range(8300000, 8300100)), "g1unpin100"))
        compat_errs.extend(verify_diversity_against_rows(u_rep.get("layout_diversity"), u_rows, "g1unpin100"))
        if u_rep.get("failure_rate", 1.0) > 0.15:
            compat_errs.append(f"unpinned failure_rate={u_rep['failure_rate']:.4f} > 0.15")
        udiv = u_rep.get("layout_diversity") or {}
        if udiv.get("duplicate_layout_rate", 1.0) > 0.05:
            compat_errs.append(f"unpinned duplicate_layout_rate={udiv['duplicate_layout_rate']:.4f} > 0.05")
        u_bts = {r["building_type"] for r in u_rows}
        if len(u_bts) < 7:
            compat_errs.append(f"unpinned v2 brief covered only {len(u_bts)} building types {sorted(u_bts)} (expected all 7)")
        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
            futs = [ex.submit(analyze_dwg, r, unpin_dir / r["file"], "g1unpin", None, False) for r in u_rows[:20]]
            for fut in concurrent.futures.as_completed(futs):
                d = fut.result()
                unpin_decoded.append(d)
                if d["hard_errors"]:
                    compat_errs.extend(d["hard_errors"][:2])
                if d["r12_errors"]:
                    compat_errs.extend(d["r12_errors"][:2])
        unpin_decoded.sort(key=lambda d: int(d["row"]["seed"]))
        unpin_note = f"unpinned={len(u_rows)}/100({len(u_bts)} types)"

m18_out = WORK / "g1-max18"
m18_brief = {
    "schema_version": 2,
    "batches": [
        {
            "first_seed": 8350000,
            "count": 60,
            "building_types": ["office", "commercial", "dining"],
            "max_rooms": 18,
            "gridlines": "off",
            "min_area_m2": 400,
            "max_area_m2": 820,
        }
    ],
}
m18_proc = deliver_run(m18_brief, "g1max18", m18_out, jobs=JOBS, rerun=0)
m18_dir = m18_out / GV / "g1max18"
m18_note = ""
if m18_proc.returncode != 0:
    compat_errs.append(f"max_rooms=18+area batch exited {m18_proc.returncode}: {(m18_proc.stderr or m18_proc.stdout).strip()[:180]}")
else:
    try:
        m_rep = json.loads(m18_proc.stdout)
        _, m_rows = read_manifest(m18_dir / "manifest.csv")
    except Exception as exc:
        compat_errs.append(f"max_rooms=18+area parse failed: {exc}")
    else:
        compat_errs.extend(verify_partition(m_rep, m_rows, set(range(8350000, 8350060)), "g1max18"))
        compat_errs.extend(verify_diversity_against_rows(m_rep.get("layout_diversity"), m_rows, "g1max18"))
        if m_rep.get("failure_rate", 1.0) > 0.15:
            compat_errs.append(f"max_rooms=18+area failure_rate={m_rep['failure_rate']:.4f} > 0.15")
        mdiv = m_rep.get("layout_diversity") or {}
        if mdiv.get("duplicate_layout_rate", 1.0) > 0.05:
            compat_errs.append(f"max_rooms=18+area duplicate_layout_rate={mdiv['duplicate_layout_rate']:.4f} > 0.05")
        over_18 = [r["seed"] for r in m_rows if not (1 <= int(r["rooms"]) <= 18)]
        if over_18:
            compat_errs.append(f"max_rooms=18+area had {len(over_18)} rows outside 1..=18 rooms")
        above_15 = [r["seed"] for r in m_rows if int(r["rooms"]) > 15]
        if not above_15:
            compat_errs.append("max_rooms=18+area delivered 0 plans with 16..=18 rooms")
        bad_g = [r["seed"] for r in m_rows if r["gridlines"] != "off"]
        if bad_g:
            compat_errs.append(f"max_rooms=18+area had {len(bad_g)} rows with gridlines != off")
        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
            futs = [ex.submit(analyze_dwg, r, m18_dir / r["file"], "g1max18", (400, 820), True) for r in m_rows]
            for fut in concurrent.futures.as_completed(futs):
                d = fut.result()
                max18_decoded.append(d)
                if d["hard_errors"]:
                    compat_errs.extend(d["hard_errors"][:2])
                if d["area_errors"]:
                    compat_errs.extend(d["area_errors"][:2])
        max18_decoded.sort(key=lambda d: (-int(d["row"]["rooms"]), int(d["row"]["seed"])))
        m18_note = f"max_rooms=18+area[400..820]={len(m_rows)}/60({len(above_15)} plans in 16..18 rooms)"

if compat_errs:
    report("FAIL", "g1_backward_compat_and_max_rooms_composition", "; ".join(compat_errs[:8]))
else:
    report("PASS", "g1_backward_compat_and_max_rooms_composition", f"{unpin_note}; {m18_note}")

# 6. Preview rebuild & exact layout hash parity (>= 24 previews spanning unpinned, pinned area_m2, ranged, max_rooms=18, all 7 types & 9 shapes)
preview_items = []
used_preview = set()


def add_prev(src, d_item, use_area):
    key = (src, d_item["row"]["seed"])
    if key not in used_preview and not d_item["hard_errors"]:
        used_preview.add(key)
        preview_items.append({"src": src, "row": d_item["row"], "props": d_item["props"], "use_area": use_area})


# Group A: 8 unpinned v2 seeds rebuilt WITHOUT --area
seen_u_bt = set()
for d in unpin_decoded:
    if d["row"]["building_type"] not in seen_u_bt:
        add_prev("unpin", d, False)
        seen_u_bt.add(d["row"]["building_type"])
for d in unpin_decoded:
    if sum(1 for x in preview_items if x["src"] == "unpin") >= 8:
        break
    add_prev("unpin", d, False)

# Group B1: 4 pinned area_m2 seeds (small & large for office and clinic) rebuilt WITH --area from DWGPROPS
for bt in ("office", "clinic"):
    for sz in ("small", "large"):
        cands = sorted(paired_decoded.get((bt, sz)) or [], key=lambda d: int(d["row"]["seed"]))
        if cands:
            add_prev(f"pin-{bt}-{sz}", cands[0], True)

# Group B2: >= 10 ranged seeds from the 1,000-seed batch spanning all 7 building types & all 9 shapes
seen_b_bt = set()
seen_b_sh = set()
for d in bench_decoded:
    if d["row"]["building_type"] not in seen_b_bt:
        add_prev("bench1000", d, True)
        seen_b_bt.add(d["row"]["building_type"])
        seen_b_sh.add(d["row"]["shape"])
for d in bench_decoded:
    if d["row"]["shape"] not in seen_b_sh:
        add_prev("bench1000", d, True)
        seen_b_sh.add(d["row"]["shape"])
for d in bench_decoded:
    if sum(1 for x in preview_items if x["src"] == "bench1000") >= 10:
        break
    add_prev("bench1000", d, True)

# Group B3: 3 max_rooms=18 + area seeds (prioritizing 16..=18 rooms)
for d in max18_decoded[:3]:
    add_prev("max18", d, True)

prev_errs = []
if len(preview_items) < 20:
    prev_errs.append(f"sampled only {len(preview_items)} previews (< 20)")
else:
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        futs = [ex.submit(rebuild_preview_from_dwg, idx, item) for idx, item in enumerate(preview_items)]
        for fut in concurrent.futures.as_completed(futs):
            prev_errs.extend(fut.result())

if prev_errs:
    report("FAIL", "g1_preview_rebuild_and_layout_hash_parity", "; ".join(prev_errs[:8]))
else:
    n_area = sum(1 for x in preview_items if x["use_area"])
    n_unpin = sum(1 for x in preview_items if not x["use_area"])
    report(
        "PASS",
        "g1_preview_rebuild_and_layout_hash_parity",
        f"{len(preview_items)}/{len(preview_items)} previews rebuilt ({n_area} area-driven via DWGPROPS --area + {n_unpin} unpinned) as valid PNGs (>=10 KB) with exact layout hash parity",
    )

# 7. Cross-chunk invariance & determinism on area-driven v2 briefs (50-seed split chunks + 25-seed pinned rerun)
det_errs = []

# 7a. 50-seed ranged batch (--jobs N) vs two 25-seed chunks (--jobs 1, distinct ids & out dirs)
full50_out = WORK / "g1-det50-full"
full50_brief = {
    "schema_version": 2,
    "batches": [
        {
            "first_seed": 8400000,
            "count": 50,
            "building_types": ["office", "clinic", "commercial"],
            "min_area_m2": 260,
            "max_area_m2": 620,
        }
    ],
}
p50 = deliver_run(full50_brief, "g1det50", full50_out, jobs=JOBS, rerun=0)
if p50.returncode != 0:
    det_errs.append(f"g1det50 exited {p50.returncode}: {(p50.stderr or p50.stdout).strip()[:160]}")
else:
    try:
        r50 = json.loads(p50.stdout)
        _, rows50 = read_manifest(full50_out / GV / "g1det50" / "manifest.csv")
    except Exception as exc:
        det_errs.append(f"g1det50 parse failed: {exc}")
    else:
        det_errs.extend(verify_diversity_against_rows(r50.get("layout_diversity"), rows50, "g1det50"))
        chunk_rows = {}
        chunk_sk = {}
        for cid, fs in (("g1ch-a", 8400000), ("g1ch-b", 8400025)):
            co = WORK / cid
            cb = {
                "schema_version": 2,
                "batches": [
                    {
                        "first_seed": fs,
                        "count": 25,
                        "building_types": ["office", "clinic", "commercial"],
                        "min_area_m2": 260,
                        "max_area_m2": 620,
                    }
                ],
            }
            cp = deliver_run(cb, cid, co, jobs=1, rerun=0)
            if cp.returncode != 0:
                det_errs.append(f"{cid} exited {cp.returncode}")
                continue
            try:
                cr = json.loads(cp.stdout)
                _, crows = read_manifest(co / GV / cid / "manifest.csv")
            except Exception as exc:
                det_errs.append(f"{cid} parse failed: {exc}")
                continue
            det_errs.extend(verify_diversity_against_rows(cr.get("layout_diversity"), crows, cid))
            for r in crows:
                chunk_rows[int(r["seed"])] = (r, co / GV / cid / r["file"])
            for s in cr.get("skipped") or []:
                chunk_sk[int(s["seed"])] = s.get("error")

        orig_map = {int(r["seed"]): r for r in rows50}
        orig_sk = {int(s["seed"]): s.get("error") for s in (r50.get("skipped") or [])}
        if set(orig_map.keys()) != set(chunk_rows.keys()):
            det_errs.append("50-seed split chunks delivered different seed set than single batch")
        if orig_sk != chunk_sk:
            det_errs.append(f"50-seed split chunks skipped codes differed: {orig_sk} vs {chunk_sk}")
        sha_bad = lay_bad = meta_bad = 0
        for s, orow in orig_map.items():
            if s not in chunk_rows:
                continue
            crow, cpath = chunk_rows[s]
            if orow["sha256"] != crow["sha256"] or sha256_file(cpath) != orow["sha256"]:
                sha_bad += 1
            if orow["layout"] != crow["layout"]:
                lay_bad += 1
            for k in ("building_type", "archetype", "shape", "rooms", "interior", "bumps", "gridlines"):
                if orow[k] != crow[k]:
                    meta_bad += 1
                    break
        if sha_bad or lay_bad or meta_bad:
            det_errs.append(f"50-seed split chunk mismatches (sha={sha_bad}, layout={lay_bad}, meta={meta_bad})")

# 7b. Pinned area_m2 rerun (--jobs 1 vs earlier office small 300 m^2 batch)
pin_det_out = WORK / "g1-pindet25"
pin_det_brief = {
    "schema_version": 2,
    "batches": [{"first_seed": 8100000, "count": 25, "building_types": ["office"], "area_m2": 300}],
}
pdet = deliver_run(pin_det_brief, "g1pindet25", pin_det_out, jobs=1, rerun=0)
if pdet.returncode != 0:
    det_errs.append(f"g1pindet25 exited {pdet.returncode}")
else:
    try:
        _, pd_rows = read_manifest(pin_det_out / GV / "g1pindet25" / "manifest.csv")
    except Exception as exc:
        det_errs.append(f"g1pindet25 parse failed: {exc}")
    else:
        orig_pin = {int(d["row"]["seed"]): d["row"] for d in (paired_decoded.get(("office", "small")) or [])}
        det_pin = {int(r["seed"]): r for r in pd_rows}
        if set(orig_pin.keys()) != set(det_pin.keys()):
            det_errs.append("pinned area_m2=300 rerun delivered different seed set")
        else:
            p_sha = sum(1 for s, r in orig_pin.items() if r["sha256"] != det_pin[s]["sha256"])
            p_lay = sum(1 for s, r in orig_pin.items() if r["layout"] != det_pin[s]["layout"])
            if p_sha or p_lay:
                det_errs.append(f"pinned area_m2=300 rerun mismatches (sha={p_sha}, layout={p_lay})")

if det_errs:
    report("FAIL", "g1_cross_chunk_invariance_and_determinism", "; ".join(det_errs[:8]))
else:
    report(
        "PASS",
        "g1_cross_chunk_invariance_and_determinism",
        "50-seed ranged split chunks (2x25 --jobs 1 vs 1x50 --jobs N) and 25-seed pinned area_m2 rerun matched with 0 sha256, 0 layout hash, 0 metadata, and 0 skip mismatches",
    )

# 8. Previous check regression gate (done/v18-g3-building-types.sh -> v18-g5 -> v18-g2 -> v18-g4)
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", "previous_check_v18_g3_building_types", f"missing or not executable: {PREV_CHECK}")
else:
    prev = run_cmd([str(PREV_CHECK), str(ROOT)], cwd=ROOT)
    prev_lines = (prev.stdout or "").splitlines()
    prev_summary = next((l for l in reversed(prev_lines) if l.startswith("SUMMARY:")), "(no summary)")
    if prev.returncode != 0:
        prev_fails = [l for l in prev_lines if l.startswith("FAIL ")]
        detail = "; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]
        report("FAIL", "previous_check_v18_g3_building_types", f"exited {prev.returncode} ({prev_summary}): {detail}")
    else:
        report("PASS", "previous_check_v18_g3_building_types", prev_summary)

finish()
PY
exit "$rc"
