#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-g3-building-types
# Spec: specs/v18-synthetic-drawing-handoff.md (Section 2 Universal Contract, Section 3 G3, Section 4 P0 Gates)
# Previous check: done/v18-g5-wall-thickness.sh (must not be weakened)

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-g3-building-types.XXXXXX")"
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
import subprocess
import sys
from pathlib import Path

ROOT = Path(sys.argv[1])
WORK = Path(sys.argv[2])
GV = sys.argv[3]
BIN = ROOT / "target" / "release" / "bimcraft-cli"
PREV_CHECK = ROOT / "done" / "v18-g5-wall-thickness.sh"
JOBS = str(min(8, max(1, os.cpu_count() or 4)))
JOBS_INT = int(JOBS)

BASELINE_BUILDING_TYPES = {
    "clinic",
    "educational",
    "hospital",
    "office",
    "residential",
}
BASELINE_ARCHETYPES = {
    "clinic",
    "hospital",
    "house",
    "medical-day",
    "office-pattern",
    "school",
    "studio-office",
}
OUT_OF_BOX_ACCEPTED_NEW_SLUGS = {
    "commercial",
    "mixed-use",
    "industrial",
    "dining",
    "assembly",
    "library",
    "research",
    "sports",
    "agricultural",
    "utility",
    "parking",
    "university",
    "healthcare",
}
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


def jaccard(a, b):
    union = a | b
    if not union:
        return 0.0
    return len(a & b) / len(union)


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


def verify_partition(reply, rows, first_seed, count, label):
    errors = []
    if not isinstance(reply, dict):
        return [f"{label}: reply is not a JSON object"]
    req = reply.get("requested_seeds")
    deliv = reply.get("delivered_seeds")
    skp = reply.get("skipped_seeds")
    skipped_list = reply.get("skipped") or []
    if req != count:
        errors.append(f"{label}: requested_seeds={req!r} != {count}")
    if deliv != len(rows) or reply.get("files") != len(rows):
        errors.append(f"{label}: delivered_seeds={deliv!r} / files={reply.get('files')!r} != manifest rows {len(rows)}")
    if skp != len(skipped_list):
        errors.append(f"{label}: skipped_seeds={skp!r} != len(skipped)={len(skipped_list)}")
    if isinstance(deliv, int) and isinstance(skp, int) and deliv + skp != count:
        errors.append(f"{label}: delivered({deliv}) + skipped({skp}) != {count}")

    delivered_seeds = [int(r["seed"]) for r in rows]
    skipped_seeds = [int(s["seed"]) for s in skipped_list]
    if len(delivered_seeds) != len(set(delivered_seeds)):
        errors.append(f"{label}: duplicate seeds in manifest.csv")
    if set(delivered_seeds) & set(skipped_seeds):
        errors.append(f"{label}: overlap between delivered and skipped seeds")
    expected_seeds = set(range(first_seed, first_seed + count))
    if (set(delivered_seeds) | set(skipped_seeds)) != expected_seeds:
        errors.append(f"{label}: delivered U skipped != requested seed range")

    frate = reply.get("failure_rate")
    exp_rate = (len(skipped_list) / count) if count else 0.0
    if not isinstance(frate, (int, float)) or abs(frate - exp_rate) > 0.0005:
        errors.append(f"{label}: failure_rate={frate!r} != {exp_rate:.6f}")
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


def lwpoly_segments(pairs):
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
    return layer, closed, segs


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


def analyze_dwg(row, dwg_path, bt_label):
    tag = f"{bt_label}:{row['archetype']}:s{row['seed']}"
    res = {
        "tag": tag,
        "bt": bt_label,
        "row": row,
        "hard_errors": [],
        "r12_errors": [],
        "has_glaz_layer": False,
        "has_glaz_entity": False,
        "ext_mm": None,
        "int_mm": None,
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

    res["has_glaz_entity"] = "A-GLAZ" in entity_layers
    res["has_glaz_layer"] = res["has_glaz_entity"] or ("A-GLAZ" in layers_table)

    if "A-WALL" not in entity_layers:
        res["r12_errors"].append(f"{tag}: missing A-WALL entities")
    if "A-DOOR" not in entity_layers:
        res["r12_errors"].append(f"{tag}: missing A-DOOR entities")

    wall_segs = []
    for e in entities:
        if e["type"] == "LWPOLYLINE":
            layer, _, segs = lwpoly_segments(e["pairs"])
            if layer == "A-WALL":
                for (x0, y0), (x1, y1) in segs:
                    L = math.hypot(x1 - x0, y1 - y0)
                    if L >= 1.0:
                        wall_segs.append((x0, y0, x1, y1, L))
        elif e["type"] == "LINE":
            d = dict(e["pairs"])
            if d.get("8") == "A-WALL":
                x0, y0, x1, y1 = float(d["10"]), float(d["20"]), float(d["11"]), float(d["21"])
                L = math.hypot(x1 - x0, y1 - y0)
                if L >= 1.0:
                    wall_segs.append((x0, y0, x1, y1, L))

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
    win_jamb_hist = collections.Counter()

    for e in entities:
        if e["type"] != "INSERT":
            continue
        d = dict(e["pairs"])
        layer = d.get("8", "")
        if layer not in ("A-DOOR", "A-GLAZ"):
            continue
        is_window = layer == "A-GLAZ"
        if is_window:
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
                _, closed, segs = lwpoly_segments(be["pairs"])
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
            jl = math.hypot(p1[0] - p0[0], p1[1] - p0[1])
            j_lens.append(jl)
            if is_window:
                win_jamb_hist[round(jl)] += 1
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

    if wall_hist:
        ext_mm = max(win_jamb_hist.items(), key=lambda kv: (kv[1], kv[0]))[0] if win_jamb_hist else max(wall_hist.keys())
        int_cands = [t for t in wall_hist.keys() if abs(t - ext_mm) > 1]
        int_mm = max(int_cands, key=lambda t: (wall_hist.get(t, 0.0), -t)) if int_cands else ext_mm
        res["ext_mm"] = ext_mm
        res["int_mm"] = int_mm

        for prop_key, expected_val in (("exterior_wall_mm", ext_mm), ("interior_wall_mm", int_mm)):
            if prop_key in props:
                try:
                    val = float(props[prop_key].strip())
                except Exception:
                    res["r12_errors"].append(f"{tag}: non-numeric additive DWGPROP {prop_key}={props[prop_key]!r}")
                    continue
                if not (50.0 <= val <= 450.0):
                    res["r12_errors"].append(f"{tag}: additive {prop_key}={val} outside [50, 450]")
                elif not any(abs(val - t) <= 1.0 for t in wall_hist):
                    res["r12_errors"].append(f"{tag}: additive {prop_key}={val} absent from DXF {sorted(wall_hist.keys())}")
                if prop_key in row and row[prop_key].strip() and props[prop_key].strip() != row[prop_key].strip():
                    res["hard_errors"].append(f"{tag}: manifest {prop_key} != DWGPROP {prop_key}")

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


def parse_script_building_type(script_text):
    for line in script_text.splitlines():
        line = line.strip()
        if not line.startswith("drawing_property "):
            continue
        try:
            obj = json.loads(line.split(None, 1)[1])
        except Exception:
            continue
        if obj.get("name") == "building_type" and isinstance(obj.get("value"), str):
            return obj["value"]
    return None


def generate_and_inspect(idx, row, group_label, strict_checks):
    pdir = WORK / "plans" / f"{group_label}-{idx:03d}-{row['archetype']}-s{row['seed']}"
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
    tag = f"{row['building_type']}/{row['archetype']}:s{row['seed']}"
    if gen.returncode != 0:
        return {
            "tag": tag,
            "row": row,
            "pdir": pdir,
            "error": f"{tag}: generate failed (must be reviewed without --unreviewed allow): {(gen.stderr or gen.stdout).strip()[:180]}",
        }

    try:
        topo = json.loads((pdir / "topology-graph.json").read_text(encoding="utf-8"))
        prog = json.loads((pdir / "program-graph.json").read_text(encoding="utf-8"))
        bldg = json.loads((pdir / "building-ir.json").read_text(encoding="utf-8"))
        rep = json.loads((pdir / "report.json").read_text(encoding="utf-8"))
        mf = json.loads((pdir / "manifest.json").read_text(encoding="utf-8"))
        script_text = (pdir / "script.bimcraft.txt").read_text(encoding="utf-8")
    except Exception as exc:
        return {"tag": tag, "row": row, "pdir": pdir, "error": f"{tag}: artifact read failed: {exc}"}

    nodes = topo.get("nodes") or []
    edges = topo.get("edges") or []
    node_by_id = {n.get("id"): n for n in nodes if isinstance(n, dict) and n.get("id") is not None}
    kinds = {n["kind"] for n in nodes if isinstance(n.get("kind"), str) and n["kind"]}
    room_types = {n["room_type"] for n in nodes if isinstance(n.get("room_type"), str) and n["room_type"]}
    roles = {n["role"] for n in nodes if isinstance(n.get("role"), str) and n["role"]}

    adj_pairs = set()
    conn_types = set()
    adj = collections.defaultdict(set)
    exterior_from = set()

    for e in edges:
        ekind = e.get("kind")
        if ekind not in ("door", "open"):
            continue
        u = e.get("from")
        v = e.get("to")
        if isinstance(e.get("connection"), str) and e["connection"]:
            conn_types.add(e["connection"])
        if e.get("exterior") or v == "exterior" or u == "exterior":
            if u in node_by_id:
                exterior_from.add(u)
            if v in node_by_id:
                exterior_from.add(v)
            continue
        if u in node_by_id and v in node_by_id:
            adj[u].add(v)
            adj[v].add(u)
            ka = node_by_id[u].get("kind")
            kb = node_by_id[v].get("kind")
            if ka and kb:
                adj_pairs.add(tuple(sorted((ka, kb))))

    for lk in prog.get("links") or []:
        c = lk.get("connection")
        if isinstance(c, str) and c:
            conn_types.add(c)

    errs = []
    if strict_checks:
        if mf.get("family_review") != "reviewed":
            errs.append(f"{tag}: manifest.family_review={mf.get('family_review')!r} != 'reviewed'")
        if mf.get("building") != row["layout"]:
            errs.append(f"{tag}: preview manifest.building={mf.get('building')!r} != manifest.csv layout={row['layout']!r}")
        if (rep.get("summary") or {}).get("fail", -1) != 0:
            errs.append(f"{tag}: report.summary.fail={(rep.get('summary') or {}).get('fail')!r} != 0")
        failed_rules = [r.get("id") for r in (rep.get("rules") or []) if r.get("status") == "FAIL"]
        if failed_rules:
            errs.append(f"{tag}: failed pack rules {failed_rules}")

        sbt = parse_script_building_type(script_text)
        if not sbt or sbt.split(" (", 1)[0] != row["building_type"]:
            errs.append(f"{tag}: script building_type={sbt!r} base != {row['building_type']!r}")

        if len(nodes) != int(row["rooms"]):
            errs.append(f"{tag}: topology node count {len(nodes)} != manifest rooms {row['rooms']}")

        entry = topo.get("entry")
        if isinstance(entry, dict):
            entry = entry.get("room")
        if not isinstance(entry, str) or entry not in node_by_id:
            errs.append(f"{tag}: missing or invalid entry node {entry!r}")
        else:
            if entry not in exterior_from:
                errs.append(f"{tag}: entry {entry!r} has no exterior door")
            visited = set()
            q = collections.deque([entry])
            visited.add(entry)
            while q:
                cur = q.popleft()
                for nxt in adj.get(cur, ()):
                    if nxt not in visited:
                        visited.add(nxt)
                        q.append(nxt)
            if len(visited) != len(node_by_id):
                errs.append(f"{tag}: disconnected topology ({len(visited)}/{len(node_by_id)} nodes reachable from entry)")

        for nid in node_by_id:
            if nid in adj.get(nid, set()):
                errs.append(f"{tag}: self-loop on node {nid}")
            if not adj.get(nid) and nid not in exterior_from:
                errs.append(f"{tag}: isolated node {nid}")

        fp = bldg.get("footprint") or {}
        fw, fd = fp.get("width"), fp.get("depth")
        if not (isinstance(fw, (int, float)) and isinstance(fd, (int, float)) and 3000 <= fw <= 2_000_000 and 3000 <= fd <= 2_000_000):
            errs.append(f"{tag}: footprint {fw}x{fd} mm outside [3000, 2000000]")

        walls = bldg.get("walls") or []
        if not walls:
            errs.append(f"{tag}: building-ir has no walls")
        else:
            werr = check_walls_no_overlap(walls)
            if werr:
                errs.append(f"{tag}: {werr}")
            else:
                xs = [p[0] for w in walls for p in (w["start"], w["end"])]
                ys = [p[1] for w in walls for p in (w["start"], w["end"])]
                wx, wy = max(xs) - min(xs), max(ys) - min(ys)
                if not (3000 <= wx <= 2_000_000 and 3000 <= wy <= 2_000_000):
                    errs.append(f"{tag}: wall bbox {wx}x{wy} mm outside [3000, 2000000]")

        for n in nodes:
            area = n.get("area_m2")
            if not isinstance(area, (int, float)) or not math.isfinite(area) or area < 0.5:
                errs.append(f"{tag}: node {n.get('id')} degenerate area_m2={area!r}")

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
                    errs.append(f"{tag}: space {src} sliver rect {w}x{d} mm (< 600 mm)")
                all_rects.append((src, x, y, w, d))
            if role != "circulation" and len(bounds) == 1:
                w, d = bounds[0].get("width"), bounds[0].get("depth")
                if isinstance(w, (int, float)) and isinstance(d, (int, float)) and min(w, d) > 0:
                    if max(w, d) / min(w, d) > 7.0:
                        errs.append(f"{tag}: space {src} sliver aspect ratio {max(w, d)/min(w, d):.2f} > 7.0")

        for i in range(len(all_rects)):
            s1, x1, y1, w1, d1 = all_rects[i]
            for j in range(i + 1, len(all_rects)):
                s2, x2, y2, w2, d2 = all_rects[j]
                if x1 < x2 + w2 and x2 < x1 + w1 and y1 < y2 + d2 and y2 < y1 + d1:
                    errs.append(f"{tag}: overlapping room rects {s1} & {s2}")
                    break

    return {
        "tag": tag,
        "row": row,
        "pdir": pdir,
        "error": None,
        "errors": errs,
        "kinds": kinds,
        "room_types": room_types,
        "roles": roles,
        "adj_pairs": adj_pairs,
        "conn_types": conn_types,
        "building_hash": mf.get("building"),
    }


def render_preview_png(plan_res):
    tag = plan_res["tag"]
    pdir = plan_res["pdir"]
    row = plan_res["row"]
    errs = []
    if not isinstance(plan_res.get("building_hash"), str) or not plan_res["building_hash"]:
        errs.append(f"{tag}: empty manifest.json building hash")
    elif plan_res["building_hash"] != row["layout"]:
        errs.append(f"{tag}: preview building={plan_res['building_hash']!r} != layout={row['layout']!r}")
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


# 1. Build release binary with BIMCRAFT_GENERATOR_VERSION
build = run_cmd(
    ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
    cwd=ROOT,
    env={"BIMCRAFT_GENERATOR_VERSION": GV},
)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    tail = (build.stderr or build.stdout or "").strip().splitlines()[-8:]
    report("FAIL", "release_build", f"cargo build --release --locked -p bimcraft-cli failed (rc={build.returncode}): {' | '.join(tail)}")
    for sid in (
        "g3_two_new_building_types_active_and_valid_slugs",
        "g3_smoke_200_seeds_per_new_type",
        "g3_dwg_r1_r2_quality_and_dwgprops",
        "g3_distinct_room_taxonomies_and_adjacency_rules",
        "g3_preview_rebuild_and_layout_hash_parity",
        "g3_max_rooms_and_determinism",
        "previous_check_v18_g5_wall_thickness",
    ):
        report("SKIP", sid, "release build failed")
    finish()
else:
    report("PASS", "release_build", f"built {BIN} with BIMCRAFT_GENERATOR_VERSION={GV}")

# 2. Discover active building types via unpinned v2 delivery and verify 2 new valid slugs
disc_out = WORK / "g3-disc"
disc_brief = {"schema_version": 2, "batches": [{"first_seed": 7000000, "count": 280}]}
disc_proc = deliver_run(disc_brief, "g3disc", disc_out, jobs=JOBS, rerun=0)
disc_dir = disc_out / GV / "g3disc"
disc_rows = []
new_types = []
disc_errs = []

if disc_proc.returncode != 0:
    disc_errs.append(f"unpinned discovery deliver exited {disc_proc.returncode}: {(disc_proc.stderr or disc_proc.stdout).strip()[:220]}")
else:
    try:
        disc_reply = json.loads(disc_proc.stdout)
        _, disc_rows = read_manifest(disc_dir / "manifest.csv")
    except Exception as exc:
        disc_errs.append(f"failed to parse discovery output: {exc}")
    else:
        disc_errs.extend(verify_partition(disc_reply, disc_rows, 7000000, 280, "g3disc"))
        active_types = {r["building_type"] for r in disc_rows}
        bad_slugs = sorted(bt for bt in active_types if not SLUG_RE.match(bt))
        if bad_slugs:
            disc_errs.append(f"invalid building_type slugs (must match ^[a-z][a-z-]*$): {bad_slugs}")
        missing_base = sorted(BASELINE_BUILDING_TYPES - active_types)
        if missing_base:
            disc_errs.append(f"baseline building types missing from unpinned v2 delivery: {missing_base}")
        new_types = sorted(active_types - BASELINE_BUILDING_TYPES)
        if len(new_types) != 2:
            disc_errs.append(
                f"found {len(new_types)} new building type(s) {new_types} "
                f"(need exactly 2 beyond baseline {sorted(BASELINE_BUILDING_TYPES)})"
            )
        else:
            bt_counts = collections.Counter(r["building_type"] for r in disc_rows)
            n_disc = len(disc_rows)
            for bt, cnt in sorted(bt_counts.items()):
                sh = cnt / n_disc if n_disc else 0.0
                if not (0.05 <= sh <= 0.35):
                    disc_errs.append(f"unpinned share for {bt}={sh:.4f} outside 0.05..0.35")
            for bt in new_types:
                archs = sorted({r["archetype"] for r in disc_rows if r["building_type"] == bt})
                reused = [a for a in archs if a in BASELINE_ARCHETYPES]
                if reused:
                    disc_errs.append(f"new building_type {bt!r} reuses baseline archetype(s) {reused}")

if disc_errs:
    report("FAIL", "g3_two_new_building_types_active_and_valid_slugs", "; ".join(disc_errs[:6]))
    for sid in (
        "g3_smoke_200_seeds_per_new_type",
        "g3_dwg_r1_r2_quality_and_dwgprops",
        "g3_distinct_room_taxonomies_and_adjacency_rules",
        "g3_preview_rebuild_and_layout_hash_parity",
        "g3_max_rooms_and_determinism",
        "previous_check_v18_g5_wall_thickness",
    ):
        report("SKIP", sid, "2 new G3 building types not active yet")
    finish()
else:
    arch_by_new = {
        bt: sorted({r["archetype"] for r in disc_rows if r["building_type"] == bt})
        for bt in new_types
    }
    intake_notes = [
        f"{bt}({','.join(arch_by_new[bt])}; {'out-of-box' if bt in OUT_OF_BOX_ACCEPTED_NEW_SLUGS else 'needs-U4-flag'})"
        for bt in new_types
    ]
    report(
        "PASS",
        "g3_two_new_building_types_active_and_valid_slugs",
        f"2 new valid building types active alongside all 5 baseline types: " + "; ".join(intake_notes),
    )

# 3. 200-seed smoke floor per new building type + 200-seed combined pinned batch
smoke_data = {}
smoke_errs = []
smoke_notes = []

for idx, bt in enumerate(new_types):
    first_seed = 7100000 + idx * 10000
    did = f"g3smoke{idx}"
    out_d = WORK / did
    brief = {
        "schema_version": 2,
        "batches": [{"first_seed": first_seed, "count": 200, "building_types": [bt]}],
    }
    proc = deliver_run(brief, did, out_d, jobs=JOBS, rerun=0)
    ddir = out_d / GV / did
    if proc.returncode != 0:
        smoke_errs.append(f"{bt}: deliver exited {proc.returncode}: {(proc.stderr or proc.stdout).strip()[:180]}")
        continue
    try:
        reply = json.loads(proc.stdout)
        _, rows = read_manifest(ddir / "manifest.csv")
    except Exception as exc:
        smoke_errs.append(f"{bt}: parse failed: {exc}")
        continue

    smoke_data[bt] = {"first_seed": first_seed, "reply": reply, "rows": rows, "dir": ddir}
    smoke_errs.extend(verify_partition(reply, rows, first_seed, 200, bt))
    smoke_errs.extend(verify_diversity_against_rows(reply.get("layout_diversity"), rows, bt))

    frate = reply.get("failure_rate", 1.0)
    if frate > 0.15:
        smoke_errs.append(f"{bt}: failure_rate={frate:.4f} > 0.15")

    fbt = reply.get("failure_by_building_type") or {}
    if set(fbt.keys()) != {bt}:
        smoke_errs.append(f"{bt}: failure_by_building_type keys {sorted(fbt.keys())} != [{bt!r}]")
    elif fbt[bt].get("failure_rate", 1.0) > 0.15:
        smoke_errs.append(f"{bt}: per-type failure_rate={fbt[bt]['failure_rate']:.4f} > 0.15")

    div = reply.get("layout_diversity") or {}
    drate = div.get("duplicate_layout_rate", 1.0)
    if drate > 0.05:
        smoke_errs.append(f"{bt}: duplicate_layout_rate={drate:.4f} > 0.05")

    wrong_bt = [r["seed"] for r in rows if r["building_type"] != bt]
    if wrong_bt:
        smoke_errs.append(f"{bt}: {len(wrong_bt)} rows had wrong building_type")
    reused_arch = sorted({r["archetype"] for r in rows if r["archetype"] in BASELINE_ARCHETYPES})
    if reused_arch:
        smoke_errs.append(f"{bt}: reused baseline archetype(s) {reused_arch}")

    rooms_vals = sorted(int(r["rooms"]) for r in rows)
    out_cap = [v for v in rooms_vals if not (1 <= v <= 15)]
    if out_cap:
        smoke_errs.append(f"{bt}: {len(out_cap)} rows outside 1..=15 rooms")
    spread = percentile(rooms_vals, 0.90) - percentile(rooms_vals, 0.10)
    if spread < 2.0:
        smoke_errs.append(f"{bt}: rooms p90-p10={spread:.2f} < 2.0")

    shape_counts = collections.Counter(r["shape"] for r in rows)
    missing_sh = sorted(BASELINE_SHAPES - set(shape_counts.keys()))
    if missing_sh:
        smoke_errs.append(f"{bt}: missing baseline shapes {missing_sh}")
    fsh = reply.get("failure_by_shape") or {}
    for sh in sorted(BASELINE_SHAPES):
        if shape_counts[sh] < 5:
            smoke_errs.append(f"{bt}: shape {sh} delivered only {shape_counts[sh]} plans (< 5)")
        if sh in fsh and fsh[sh].get("failure_rate", 1.0) > 0.25:
            smoke_errs.append(f"{bt}: shape {sh} failure_rate={fsh[sh]['failure_rate']:.4f} > 0.25")

    rooms_range = f"{rooms_vals[0]}..{rooms_vals[-1]}" if rooms_vals else "none"
    smoke_notes.append(
        f"{bt}:deliv={len(rows)}/200(skip={frate*100:.1f}%,dup={drate*100:.2f}%,shapes={len(shape_counts)}/9,rooms={rooms_range})"
    )

# Combined pinned batch with both new types
comb_out = WORK / "g3-comb200"
comb_brief = {
    "schema_version": 2,
    "batches": [{"first_seed": 7150000, "count": 200, "building_types": new_types}],
}
comb_proc = deliver_run(comb_brief, "g3comb200", comb_out, jobs=JOBS, rerun=0)
if comb_proc.returncode != 0:
    smoke_errs.append(f"combined pinned 200-seed batch exited {comb_proc.returncode}")
else:
    try:
        comb_reply = json.loads(comb_proc.stdout)
        _, comb_rows = read_manifest(comb_out / GV / "g3comb200" / "manifest.csv")
    except Exception as exc:
        smoke_errs.append(f"combined pinned batch parse failed: {exc}")
    else:
        smoke_errs.extend(verify_partition(comb_reply, comb_rows, 7150000, 200, "g3comb200"))
        if comb_reply.get("failure_rate", 1.0) > 0.15:
            smoke_errs.append(f"combined pinned failure_rate={comb_reply['failure_rate']:.4f} > 0.15")
        cdiv = comb_reply.get("layout_diversity") or {}
        if cdiv.get("duplicate_layout_rate", 1.0) > 0.05:
            smoke_errs.append(f"combined pinned duplicate_layout_rate={cdiv['duplicate_layout_rate']:.4f} > 0.05")
        cfbt = comb_reply.get("failure_by_building_type") or {}
        if set(cfbt.keys()) != set(new_types):
            smoke_errs.append(f"combined pinned types {sorted(cfbt.keys())} != {new_types}")
        for bt in new_types:
            sh = sum(1 for r in comb_rows if r["building_type"] == bt) / max(1, len(comb_rows))
            if not (0.38 <= sh <= 0.62):
                smoke_errs.append(f"combined pinned {bt} share={sh:.4f} outside 0.38..0.62")

if smoke_errs:
    report("FAIL", "g3_smoke_200_seeds_per_new_type", "; ".join(smoke_errs[:8]))
else:
    report("PASS", "g3_smoke_200_seeds_per_new_type", "; ".join(smoke_notes) + "; combined 200-seed pinned split balanced")

# 4. Full DWG decode of all 200-seed smoke DWGs for both new types: DWGPROPS, R1/R2 >= 98%, G5 wall thicknesses
decode_jobs = []
for bt in new_types:
    info = smoke_data.get(bt)
    if info:
        for r in info["rows"]:
            decode_jobs.append((r, info["dir"] / r["file"], bt))

if not decode_jobs:
    report("SKIP", "g3_dwg_r1_r2_quality_and_dwgprops", "no smoke DWGs produced")
else:
    decoded = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        futs = [ex.submit(analyze_dwg, r, path, bt) for (r, path, bt) in decode_jobs]
        for fut in concurrent.futures.as_completed(futs):
            decoded.append(fut.result())

    dwg_errs = []
    dwg_notes = []
    by_bt_dec = collections.defaultdict(list)
    for d in decoded:
        by_bt_dec[d["bt"]].append(d)

    for bt in new_types:
        items = by_bt_dec.get(bt, [])
        if not items:
            dwg_errs.append(f"{bt}: 0 DWGs decoded")
            continue
        hard_bad = [e for d in items for e in d["hard_errors"]]
        if hard_bad:
            dwg_errs.extend(hard_bad[:4])

        r12_pass = sum(1 for d in items if not d["hard_errors"] and not d["r12_errors"])
        r12_rate = r12_pass / len(items)
        if r12_rate < 0.98:
            sample_r12 = [e for d in items for e in d["r12_errors"]][:3]
            dwg_errs.append(f"{bt}: R1/R2 pass rate {r12_pass}/{len(items)} ({r12_rate*100:.2f}% < 98.0%): {sample_r12}")

        glaz_layer_rate = sum(1 for d in items if d["has_glaz_layer"]) / len(items)
        glaz_ent_rate = sum(1 for d in items if d["has_glaz_entity"]) / len(items)
        if glaz_layer_rate < 0.98:
            dwg_errs.append(f"{bt}: A-GLAZ layer present on only {glaz_layer_rate*100:.1f}% (< 98%)")
        if glaz_ent_rate < 0.50:
            dwg_errs.append(f"{bt}: A-GLAZ window entities present on only {glaz_ent_rate*100:.1f}% (< 50%)")

        valid_wt = [d for d in items if d["ext_mm"] is not None and d["int_mm"] is not None]
        if valid_wt:
            n_wt = len(valid_wt)
            ext_set = sorted({d["ext_mm"] for d in valid_wt})
            int_set = sorted({d["int_mm"] for d in valid_wt})
            ext_gt = sum(1 for d in valid_wt if d["ext_mm"] > d["int_mm"]) / n_wt
            ext_band = sum(1 for d in valid_wt if 200 <= d["ext_mm"] <= 400) / n_wt
            int_band = sum(1 for d in valid_wt if 100 <= d["int_mm"] <= 200) / n_wt
            if ext_gt < 0.90:
                dwg_errs.append(f"{bt}: exterior > interior on only {ext_gt*100:.1f}% (< 90%)")
            if ext_band < 0.80:
                dwg_errs.append(f"{bt}: exterior in 200..400mm on only {ext_band*100:.1f}% (< 80%)")
            if int_band < 0.80:
                dwg_errs.append(f"{bt}: interior in 100..200mm on only {int_band*100:.1f}% (< 80%)")
            if len(ext_set) < 2 or len(int_set) < 2:
                dwg_errs.append(f"{bt}: constant wall thickness ext={ext_set}, int={int_set} (need >=2 each)")
            dwg_notes.append(
                f"{bt}:R1/R2={r12_pass}/{len(items)}({r12_rate*100:.1f}%),glaz={glaz_ent_rate*100:.0f}%,ext={ext_set[0]}..{ext_set[-1]},int={int_set[0]}..{int_set[-1]}"
            )

    if dwg_errs:
        report("FAIL", "g3_dwg_r1_r2_quality_and_dwgprops", "; ".join(dwg_errs[:8]))
    else:
        report(
            "PASS",
            "g3_dwg_r1_r2_quality_and_dwgprops",
            f"all {len(decoded)} DWGs verified (AC1018+, mm, sha256, 9 DWGPROPS): " + "; ".join(dwg_notes),
        )

# 5. Distinct room taxonomies, authentic adjacency rules, reviewed status & geometry quality
new_plan_jobs = []
for bt in new_types:
    rows = (smoke_data.get(bt) or {}).get("rows") or []
    picked = []
    used_s = set()
    seen_sh = set()
    seen_arch = set()
    for r in rows:
        if r["archetype"] not in seen_arch:
            picked.append(r)
            used_s.add(r["seed"])
            seen_arch.add(r["archetype"])
            seen_sh.add(r["shape"])
    for r in rows:
        if r["shape"] not in seen_sh and r["seed"] not in used_s:
            picked.append(r)
            used_s.add(r["seed"])
            seen_sh.add(r["shape"])
    for r in rows:
        if len(picked) >= 30:
            break
        if r["seed"] not in used_s:
            picked.append(r)
            used_s.add(r["seed"])
    for idx, r in enumerate(picked):
        new_plan_jobs.append((idx, r, f"new-{bt}", True))

# Baseline archetype sampling from discovery batch for black-box taxonomy comparison
base_rows_by_arch = collections.defaultdict(list)
for r in disc_rows:
    if r["archetype"] in BASELINE_ARCHETYPES:
        base_rows_by_arch[r["archetype"]].append(r)

base_plan_jobs = []
for arch in sorted(BASELINE_ARCHETYPES):
    for idx, r in enumerate(base_rows_by_arch[arch][:12]):
        base_plan_jobs.append((idx, r, f"base-{arch}", False))

if not new_plan_jobs:
    report("SKIP", "g3_distinct_room_taxonomies_and_adjacency_rules", "no smoke rows to sample")
    report("SKIP", "g3_preview_rebuild_and_layout_hash_parity", "no smoke rows to sample")
else:
    all_plan_res = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        futs = [
            ex.submit(generate_and_inspect, idx, r, glabel, strict)
            for (idx, r, glabel, strict) in (new_plan_jobs + base_plan_jobs)
        ]
        for fut in concurrent.futures.as_completed(futs):
            all_plan_res.append(fut.result())

    new_res_by_bt = collections.defaultdict(list)
    base_kinds_by_arch = collections.defaultdict(set)
    base_rts_by_arch = collections.defaultdict(set)
    tax_errs = []

    for res in all_plan_res:
        bt = res["row"]["building_type"]
        arch = res["row"]["archetype"]
        if bt in new_types:
            new_res_by_bt[bt].append(res)
            if res["error"]:
                tax_errs.append(res["error"])
            else:
                tax_errs.extend(res["errors"])
        elif arch in BASELINE_ARCHETYPES and not res["error"]:
            base_kinds_by_arch[arch].update(res["kinds"])
            base_rts_by_arch[arch].update(res["room_types"])

    base_all_kinds = set().union(*base_kinds_by_arch.values()) if base_kinds_by_arch else set()
    new_kinds = {}
    new_rts = {}
    tax_notes = []

    for bt in new_types:
        items = [r for r in new_res_by_bt[bt] if not r["error"]]
        if len(items) < 20:
            tax_errs.append(f"{bt}: only {len(items)} plans generated cleanly (need >= 20)")
            continue
        ks = set().union(*(r["kinds"] for r in items))
        rts = set().union(*(r["room_types"] for r in items))
        roles = set().union(*(r["roles"] for r in items))
        pairs = set().union(*(r["adj_pairs"] for r in items))
        conns = set().union(*(r["conn_types"] for r in items))
        new_kinds[bt] = ks
        new_rts[bt] = rts

        if len(rts) < 6:
            tax_errs.append(f"{bt}: only {len(rts)} distinct room_types {sorted(rts)} (need >= 6)")
        if len(ks) < 5:
            tax_errs.append(f"{bt}: only {len(ks)} distinct room kinds {sorted(ks)} (need >= 5)")
        if len(roles) < 3:
            tax_errs.append(f"{bt}: only {len(roles)} distinct roles {sorted(roles)} (need >= 3)")
        if len(pairs) < 5:
            tax_errs.append(f"{bt}: only {len(pairs)} distinct (kind, kind) adjacency pairs (need >= 5)")
        if len(conns) < 2:
            tax_errs.append(f"{bt}: only {len(conns)} connection type(s) {sorted(conns)} (need >= 2)")

        novel_ks = sorted(ks - base_all_kinds)
        if len(novel_ks) < 2:
            tax_errs.append(
                f"{bt}: only {len(novel_ks)} novel room kind(s) {novel_ks} outside baseline archetypes (need >= 2)"
            )

        max_jk = (0.0, "")
        for barch, bks in sorted(base_kinds_by_arch.items()):
            jk = jaccard(ks, bks)
            jr = jaccard(rts, base_rts_by_arch[barch])
            if jk > max_jk[0]:
                max_jk = (jk, barch)
            if jk > 0.40:
                tax_errs.append(
                    f"{bt}: kind Jaccard vs baseline {barch} is {jk:.3f} > 0.40 (overlap={sorted(ks & bks)})"
                )
            if jr > 0.40:
                tax_errs.append(
                    f"{bt}: room_type Jaccard vs baseline {barch} is {jr:.3f} > 0.40 (overlap={sorted(rts & base_rts_by_arch[barch])})"
                )

        tax_notes.append(
            f"{bt}:{len(rts)}rts/{len(ks)}kinds({len(novel_ks)} novel)/{len(roles)}roles/{len(pairs)}adj-pairs/{len(conns)}conns(maxBaseJ={max_jk[0]:.2f})"
        )

    if len(new_types) == 2 and all(bt in new_kinds for bt in new_types):
        t1, t2 = new_types[0], new_types[1]
        jk_pair = jaccard(new_kinds[t1], new_kinds[t2])
        jr_pair = jaccard(new_rts[t1], new_rts[t2])
        if jk_pair > 0.40:
            tax_errs.append(f"{t1} vs {t2}: kind Jaccard={jk_pair:.3f} > 0.40 (too similar to each other)")
        if jr_pair > 0.40:
            tax_errs.append(f"{t1} vs {t2}: room_type Jaccard={jr_pair:.3f} > 0.40 (too similar to each other)")
        if len(new_kinds[t1] - new_kinds[t2]) < 3 or len(new_kinds[t2] - new_kinds[t1]) < 3:
            tax_errs.append(f"{t1} vs {t2}: insufficient unique kinds between the two new types")

    if tax_errs:
        report("FAIL", "g3_distinct_room_taxonomies_and_adjacency_rules", "; ".join(tax_errs[:8]))
    else:
        report(
            "PASS",
            "g3_distinct_room_taxonomies_and_adjacency_rules",
            "all reviewed, connected, 0 geometry/rule errors; " + "; ".join(tax_notes),
        )

    # 6. Preview rebuild & layout hash parity (10 previews per new type = 20 total, covering all 9 shapes each)
    preview_targets = []
    for bt in new_types:
        valid = [r for r in new_res_by_bt[bt] if not r["error"]]
        valid.sort(key=lambda r: int(r["row"]["seed"]))
        chosen = []
        used_p = set()
        seen_sh = set()
        for r in valid:
            sh = r["row"]["shape"]
            if sh not in seen_sh:
                chosen.append(r)
                used_p.add(r["row"]["seed"])
                seen_sh.add(sh)
        for r in valid:
            if len(chosen) >= 10:
                break
            if r["row"]["seed"] not in used_p:
                chosen.append(r)
                used_p.add(r["row"]["seed"])
        preview_targets.extend(chosen)

    prev_errs = []
    if len(preview_targets) < 20:
        prev_errs.append(f"sampled only {len(preview_targets)} previews (< 20)")
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
            futs = [ex.submit(render_preview_png, item) for item in preview_targets]
            for fut in concurrent.futures.as_completed(futs):
                prev_errs.extend(fut.result())

    if prev_errs:
        report("FAIL", "g3_preview_rebuild_and_layout_hash_parity", "; ".join(prev_errs[:8]))
    else:
        report(
            "PASS",
            "g3_preview_rebuild_and_layout_hash_parity",
            f"{len(preview_targets)}/{len(preview_targets)} previews rebuilt as valid PNGs (>=10 KB) with exact manifest.json building == manifest.csv layout across all 9 shapes",
        )

# 7. max_rooms=18 + gridlines=off composition & determinism across reruns / --jobs 1 vs --jobs N
det_errs = []
max18_out = WORK / "g3-max18"
max18_brief = {
    "schema_version": 2,
    "batches": [
        {
            "first_seed": 7200000,
            "count": 60,
            "building_types": new_types,
            "max_rooms": 18,
            "gridlines": "off",
        }
    ],
}
max18_proc = deliver_run(max18_brief, "g3max18", max18_out, jobs=JOBS, rerun=0)
max18_note = ""
if max18_proc.returncode != 0:
    det_errs.append(f"max_rooms=18 batch exited {max18_proc.returncode}: {(max18_proc.stderr or max18_proc.stdout).strip()[:180]}")
else:
    try:
        m18_reply = json.loads(max18_proc.stdout)
        _, m18_rows = read_manifest(max18_out / GV / "g3max18" / "manifest.csv")
    except Exception as exc:
        det_errs.append(f"max_rooms=18 parse failed: {exc}")
    else:
        det_errs.extend(verify_partition(m18_reply, m18_rows, 7200000, 60, "g3max18"))
        det_errs.extend(verify_diversity_against_rows(m18_reply.get("layout_diversity"), m18_rows, "g3max18"))
        if m18_reply.get("failure_rate", 1.0) > 0.15:
            det_errs.append(f"max_rooms=18 failure_rate={m18_reply['failure_rate']:.4f} > 0.15")
        bad_r = [r["seed"] for r in m18_rows if not (1 <= int(r["rooms"]) <= 18)]
        if bad_r:
            det_errs.append(f"max_rooms=18 had {len(bad_r)} rows outside 1..=18 rooms")
        bad_g = [r["seed"] for r in m18_rows if r["gridlines"] != "off"]
        if bad_g:
            det_errs.append(f"max_rooms=18 had {len(bad_g)} rows with gridlines != off")
        bt_m18 = collections.Counter(r["building_type"] for r in m18_rows)
        for bt in new_types:
            if bt_m18[bt] < 15:
                det_errs.append(f"max_rooms=18 starved {bt} (only {bt_m18[bt]} rows)")
        max18_note = f"max_rooms=18 delivered {len(m18_rows)}/60 ({dict(bt_m18)})"

for idx, bt in enumerate(new_types):
    info = smoke_data.get(bt)
    if not info:
        det_errs.append(f"{bt}: missing smoke run for determinism comparison")
        continue
    first_seed = info["first_seed"]
    det_id = f"g3det{idx}"
    det_out = WORK / det_id
    det_brief = {
        "schema_version": 2,
        "batches": [{"first_seed": first_seed, "count": 25, "building_types": [bt]}],
    }
    dp = deliver_run(det_brief, det_id, det_out, jobs=1, rerun=0)
    ddir = det_out / GV / det_id
    if dp.returncode != 0:
        det_errs.append(f"{bt} determinism rerun exited {dp.returncode}")
        continue
    try:
        dreply = json.loads(dp.stdout)
        _, drows = read_manifest(ddir / "manifest.csv")
    except Exception as exc:
        det_errs.append(f"{bt} determinism parse failed: {exc}")
        continue

    orig_25 = {int(r["seed"]): r for r in info["rows"] if first_seed <= int(r["seed"]) < first_seed + 25}
    det_25 = {int(r["seed"]): r for r in drows}
    if set(orig_25.keys()) != set(det_25.keys()):
        det_errs.append(f"{bt}: delivered seed set differed on --jobs 1 rerun")
    orig_sk = sorted(
        (int(s["seed"]), s.get("error"))
        for s in (info["reply"].get("skipped") or [])
        if first_seed <= int(s["seed"]) < first_seed + 25
    )
    det_sk = sorted((int(s["seed"]), s.get("error")) for s in (dreply.get("skipped") or []))
    if orig_sk != det_sk:
        det_errs.append(f"{bt}: skipped seeds/codes differed on --jobs 1 rerun")
    sha_bad = 0
    lay_bad = 0
    meta_bad = 0
    for s, orow in orig_25.items():
        drow = det_25.get(s)
        if drow is None:
            continue
        if orow["sha256"] != drow["sha256"] or sha256_file(ddir / drow["file"]) != orow["sha256"]:
            sha_bad += 1
        if orow["layout"] != drow["layout"]:
            lay_bad += 1
        for k in ("building_type", "archetype", "shape", "rooms", "interior", "bumps", "gridlines"):
            if orow[k] != drow[k]:
                meta_bad += 1
                break
    if sha_bad or lay_bad or meta_bad:
        det_errs.append(f"{bt}: determinism mismatches (sha={sha_bad}, layout={lay_bad}, meta={meta_bad})")

if det_errs:
    report("FAIL", "g3_max_rooms_and_determinism", "; ".join(det_errs[:8]))
else:
    report(
        "PASS",
        "g3_max_rooms_and_determinism",
        f"{max18_note}; 2x25-seed --jobs 1 reruns matched with 0 sha256, 0 layout, 0 metadata, and 0 skip mismatches",
    )

# 8. Previous check regression gate (done/v18-g5-wall-thickness.sh -> v18-g2-failure-gate.sh -> v18-g4-layout-gate.sh)
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", "previous_check_v18_g5_wall_thickness", f"missing or not executable: {PREV_CHECK}")
else:
    prev = run_cmd([str(PREV_CHECK), str(ROOT)], cwd=ROOT)
    prev_lines = (prev.stdout or "").splitlines()
    prev_summary = next((l for l in reversed(prev_lines) if l.startswith("SUMMARY:")), "(no summary)")
    if prev.returncode != 0:
        prev_fails = [l for l in prev_lines if l.startswith("FAIL ")]
        detail = "; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]
        report("FAIL", "previous_check_v18_g5_wall_thickness", f"exited {prev.returncode} ({prev_summary}): {detail}")
    else:
        report("PASS", "previous_check_v18_g5_wall_thickness", prev_summary)

finish()
PY
exit "$rc"
