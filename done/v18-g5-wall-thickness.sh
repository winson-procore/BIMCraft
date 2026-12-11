#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-g5-wall-thickness
# Spec: specs/v18-synthetic-drawing-handoff.md (Section 2 Universal Contract, Section 3 G5, Section 4 P0 Gates)
# Previous check: done/v18-g2-failure-gate.sh (must not be weakened)

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-g5-wall-thickness.XXXXXX")"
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
PREV_CHECK = ROOT / "done" / "v18-g2-failure-gate.sh"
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


def parse_dxf_full(dxf_text):
    """Parse HEADER metadata, BLOCKS definitions, and ENTITIES from ASCII DXF."""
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
    """
    Pure-geometry double-line wall analyzer on A-WALL segments.
    Returns (total_len, double_line_share_in_50_450, thickness_hist_mm, all_observed_mm).
    Uses axis-bucketed indexing for fast evaluation across hundreds of DWGs.
    """
    total_len = sum(s[4] for s in wall_segs)
    if total_len <= 0.0:
        return 0.0, 0.0, {}, []

    horiz = []  # (y, x_lo, x_hi, seg_idx, length)
    vert = []   # (x, y_lo, y_hi, seg_idx, length)
    angled = [] # (x0, y0, x1, y1, length, ux, uy, nx, ny, seg_idx)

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
            c_i, lo_i, hi_i, _, len_i = items[i]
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
        for j, (bx0, by0, bx1, by1, bL, vx, vy, _, _, _) in enumerate(angled):
            if i == j:
                continue
            if abs(ux * vx + uy * vy) < 0.999:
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


def analyze_dwg(row, dwg_path, batch_label):
    tag = f"{batch_label}:{row['archetype']}:s{row['seed']}"
    res = {
        "tag": tag,
        "row": row,
        "batch": batch_label,
        "error": None,
        "dwg_errors": [],
        "jamb_errors": [],
        "double_share": 0.0,
        "wall_hist": {},
        "modal_mm": None,
        "ext_mm": None,
        "int_mm_set": [],
        "doors_total": 0,
        "doors_hosted": 0,
        "windows_total": 0,
        "windows_hosted": 0,
        "max_jamb_gap": 0.0,
        "max_jamb_len": 0.0,
        "window_jamb_hist": {},
        "door_jamb_hist": {},
        "props": {},
    }

    if not dwg_path.is_file():
        res["error"] = f"{tag}: missing DWG {dwg_path.name}"
        return res

    with dwg_path.open("rb") as f:
        hdr = f.read(6)
    if not DWG_VER_RE.match(hdr):
        res["dwg_errors"].append(f"{tag}: bad DWG version header {hdr!r}")

    dec = run_cmd([str(BIN), "--dwg-to-dxf", str(dwg_path)], cwd=ROOT)
    if dec.returncode != 0:
        res["error"] = f"{tag}: --dwg-to-dxf failed: {dec.stderr.strip()[:160]}"
        return res

    insunits, props, layers_table, entity_layers, blocks, entities = parse_dxf_full(dec.stdout)
    res["props"] = props

    if insunits != "4":
        res["dwg_errors"].append(f"{tag}: $INSUNITS={insunits!r} != '4' (mm)")
    if "A-WALL" not in entity_layers:
        res["dwg_errors"].append(f"{tag}: missing A-WALL entities")
    if "A-DOOR" not in entity_layers:
        res["dwg_errors"].append(f"{tag}: missing A-DOOR entities")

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
            res["dwg_errors"].append(f"{tag}: DWGPROP {k}={props.get(k)!r} != {expected_props[k]!r}")

    # Extract A-WALL segments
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

    total_len, double_share, wall_hist, observed_mm = measure_wall_double_lines(wall_segs)
    res["double_share"] = double_share
    res["wall_hist"] = wall_hist

    if total_len <= 0.0 or not wall_hist:
        res["dwg_errors"].append(f"{tag}: no double-line A-WALL pairs detected")
    else:
        modal_mm = max(wall_hist.items(), key=lambda kv: (kv[1], kv[0]))[0]
        res["modal_mm"] = modal_mm
        out_of_bounds = [t for t in observed_mm if t < 50 or t > 450]
        if out_of_bounds:
            res["dwg_errors"].append(
                f"{tag}: double-line wall thickness(es) {out_of_bounds} mm outside hard [50, 450] mm gate"
            )
        if modal_mm < 50 or modal_mm > 450:
            res["dwg_errors"].append(f"{tag}: modal wall thickness {modal_mm} mm outside [50, 450] mm")
        if double_share < 0.50:
            res["dwg_errors"].append(f"{tag}: double-line wall share {double_share:.4f} < 0.50")

    # Precompute simple wall segment bboxes for fast nearest-wall-face distance queries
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

    win_jamb_hist = collections.Counter()
    door_jamb_hist = collections.Counter()

    for e in entities:
        if e["type"] != "INSERT":
            continue
        d = dict(e["pairs"])
        layer = d.get("8", "")
        if layer not in ("A-DOOR", "A-GLAZ"):
            continue
        is_window = layer == "A-GLAZ"
        if is_window:
            res["windows_total"] += 1
        else:
            res["doors_total"] += 1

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

        # Find outermost left & right perpendicular jamb segments symmetric around wall centerline (y=0)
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
            res["jamb_errors"].append(f"{tag}: {layer} block {bname!r} missing jamb pair (found {len(jambs)})")
            continue

        gaps = []
        j_lens = []
        for p0, p1 in jambs:
            jl = math.hypot(p1[0] - p0[0], p1[1] - p0[1])
            j_lens.append(jl)
            if jl > res["max_jamb_len"]:
                res["max_jamb_len"] = jl
            if is_window:
                win_jamb_hist[round(jl)] += 1
            else:
                door_jamb_hist[round(jl)] += 1
            gaps.append(nearest_wall_face(p0[0], p0[1]))
            gaps.append(nearest_wall_face(p1[0], p1[1]))

        worst_gap = max(gaps)
        if worst_gap > res["max_jamb_gap"]:
            res["max_jamb_gap"] = worst_gap
        if max(j_lens) > 1000.0:
            res["jamb_errors"].append(f"{tag}: {layer} jamb length {max(j_lens):.1f} mm > 1000 mm")
        if worst_gap <= 1.0 and max(j_lens) <= 1000.0:
            if is_window:
                res["windows_hosted"] += 1
            else:
                res["doors_hosted"] += 1
        else:
            res["jamb_errors"].append(
                f"{tag}: {layer} {bname!r} at ({ix:.0f},{iy:.0f}) jamb gap={worst_gap:.2f} mm (> 1.0 mm) or len={max(j_lens):.1f} mm"
            )

    res["window_jamb_hist"] = dict(sorted(win_jamb_hist.items()))
    res["door_jamb_hist"] = dict(sorted(door_jamb_hist.items()))

    # Identify exterior vs interior wall thicknesses purely from decoded DXF geometry
    if wall_hist:
        if win_jamb_hist:
            ext_mm = max(win_jamb_hist.items(), key=lambda kv: (kv[1], kv[0]))[0]
            # Verify exterior jamb thickness matches an A-WALL double-line thickness within 1 mm
            if not any(abs(ext_mm - t) <= 1 for t in wall_hist):
                res["jamb_errors"].append(
                    f"{tag}: window jamb thickness {ext_mm} mm matches no A-WALL thickness {sorted(wall_hist.keys())}"
                )
        else:
            ext_mm = max(wall_hist.keys())
        res["ext_mm"] = ext_mm

        int_cands = [t for t in wall_hist.keys() if abs(t - ext_mm) > 1]
        if int_cands:
            res["int_mm_set"] = sorted(int_cands)
        else:
            # All walls share one thickness (exterior == interior)
            res["int_mm_set"] = [ext_mm]

        # Check every door jamb matches some observed A-WALL thickness within 1 mm
        for dj in door_jamb_hist.keys():
            if not any(abs(dj - t) <= 1 for t in wall_hist):
                res["jamb_errors"].append(
                    f"{tag}: door jamb thickness {dj} mm matches no A-WALL thickness {sorted(wall_hist.keys())}"
                )

    # Check optional additive wall-thickness DWGPROPS if present
    for prop_key, expected_kind in (("exterior_wall_mm", "ext"), ("interior_wall_mm", "int")):
        if prop_key in props:
            raw = props[prop_key]
            if not isinstance(raw, str) or not raw.strip():
                res["dwg_errors"].append(f"{tag}: additive DWGPROP {prop_key} is empty")
                continue
            try:
                val = float(raw.strip())
            except ValueError:
                res["dwg_errors"].append(f"{tag}: additive DWGPROP {prop_key}={raw!r} is not numeric mm string")
                continue
            if not (50.0 <= val <= 450.0):
                res["dwg_errors"].append(f"{tag}: additive DWGPROP {prop_key}={val} outside [50, 450] mm")
            elif wall_hist and not any(abs(val - t) <= 1.0 for t in wall_hist):
                res["dwg_errors"].append(
                    f"{tag}: additive DWGPROP {prop_key}={val} does not match any DXF A-WALL thickness {sorted(wall_hist.keys())}"
                )
            elif expected_kind == "ext" and res["ext_mm"] is not None and abs(val - res["ext_mm"]) > 1.0:
                res["dwg_errors"].append(
                    f"{tag}: additive DWGPROP {prop_key}={val} != DXF exterior thickness {res['ext_mm']}"
                )
            elif expected_kind == "int" and res["int_mm_set"] and not any(abs(val - t) <= 1.0 for t in res["int_mm_set"]):
                res["dwg_errors"].append(
                    f"{tag}: additive DWGPROP {prop_key}={val} not in DXF interior thicknesses {res['int_mm_set']}"
                )

        # If manifest.csv also carries this additive column, check parity
        if prop_key in row and row[prop_key].strip():
            if prop_key in props and props[prop_key].strip() != row[prop_key].strip():
                res["dwg_errors"].append(
                    f"{tag}: manifest.csv {prop_key}={row[prop_key]!r} != DWGPROP {props[prop_key]!r}"
                )

    return res


def parse_script_wall_thicknesses(script_text):
    """Parse wall type names -> total thickness (mm) from script.bimcraft.txt."""
    wall_types = {}
    for line in script_text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 1)
        if len(parts) != 2 or parts[0] != "type":
            continue
        try:
            obj = json.loads(parts[1])
        except Exception:
            continue
        if obj.get("category") == "wall" and isinstance(obj.get("name"), str):
            layers = obj.get("layers") or []
            total_t = sum(float(l.get("thickness", 0.0)) for l in layers if isinstance(l, dict))
            wall_types[obj["name"]] = total_t
    return wall_types


def finish():
    print(
        f"SUMMARY: {counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped",
        flush=True,
    )
    sys.exit(0 if counts["FAIL"] == 0 and counts["PASS"] > 0 else 1)


# 1. Run previous check (done/v18-g2-failure-gate.sh, which also runs done/v18-g4-layout-gate.sh)
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", "previous_check_v18_g2_failure_gate", f"missing or not executable: {PREV_CHECK}")
else:
    prev = run_cmd([str(PREV_CHECK), str(ROOT)], cwd=ROOT)
    prev_lines = (prev.stdout or "").splitlines()
    prev_summary = next((l for l in reversed(prev_lines) if l.startswith("SUMMARY:")), "(no summary)")
    if prev.returncode != 0:
        prev_fails = [l for l in prev_lines if l.startswith("FAIL ")]
        detail = "; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]
        report("FAIL", "previous_check_v18_g2_failure_gate", f"exited {prev.returncode} ({prev_summary}): {detail}")
    else:
        report("PASS", "previous_check_v18_g2_failure_gate", prev_summary)

# Ensure release binary exists (fallback if previous check failed before building)
if not BIN.is_file() or not os.access(BIN, os.X_OK):
    build = run_cmd(
        ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
        cwd=ROOT,
        env={"BIMCRAFT_GENERATOR_VERSION": GV},
    )
    if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
        for sid in (
            "g5_hard_thickness_bounds_and_double_line_share",
            "g5_jamb_closure_and_hosted_openings",
            "g5_realistic_variation_across_functions_seeds_and_types",
            "g5_preview_rebuild_and_thickness_parity",
            "g5_determinism_across_reruns_and_jobs",
        ):
            report("SKIP", sid, "release binary unavailable")
        finish()

# 2. Deliver an independent 200-seed unpinned v2 batch + 50-seed max_rooms=18 batch
g5_out = WORK / "g5-s200"
g5_brief = {"schema_version": 2, "batches": [{"first_seed": 6000000, "count": 200}]}
g5_proc = deliver_run(g5_brief, "g5s200", g5_out, jobs=JOBS, rerun=0)
g5_dir = g5_out / GV / "g5s200"
g5_reply = None
g5_rows = []

u3_out = WORK / "g5-max18"
u3_brief = {
    "schema_version": 2,
    "batches": [
        {
            "first_seed": 6100000,
            "count": 50,
            "max_rooms": 18,
            "gridlines": "off",
        }
    ],
}
u3_proc = deliver_run(u3_brief, "g5max18", u3_out, jobs=JOBS, rerun=0)
u3_dir = u3_out / GV / "g5max18"
u3_rows = []

deliver_errs = []
if g5_proc.returncode != 0:
    deliver_errs.append(f"g5s200 deliver exited {g5_proc.returncode}: {(g5_proc.stderr or g5_proc.stdout).strip()[:200]}")
else:
    try:
        g5_reply = json.loads(g5_proc.stdout)
        _, g5_rows = read_manifest(g5_dir / "manifest.csv")
    except Exception as exc:
        deliver_errs.append(f"g5s200 output parse failed: {exc}")

if u3_proc.returncode != 0:
    deliver_errs.append(f"g5max18 deliver exited {u3_proc.returncode}: {(u3_proc.stderr or u3_proc.stdout).strip()[:200]}")
else:
    try:
        _, u3_rows = read_manifest(u3_dir / "manifest.csv")
    except Exception as exc:
        deliver_errs.append(f"g5max18 output parse failed: {exc}")

if deliver_errs or not g5_rows:
    msg = "; ".join(deliver_errs) if deliver_errs else "no rows delivered"
    report("FAIL", "g5_hard_thickness_bounds_and_double_line_share", msg)
    for sid in (
        "g5_jamb_closure_and_hosted_openings",
        "g5_realistic_variation_across_functions_seeds_and_types",
        "g5_preview_rebuild_and_thickness_parity",
        "g5_determinism_across_reruns_and_jobs",
    ):
        report("SKIP", sid, "g5 delivery batch failed")
    finish()

# Decode ALL g5s200 DWGs + up to 20 max_rooms=18 DWGs (prioritizing 16..18 rooms) in parallel
u3_sample = sorted(u3_rows, key=lambda r: (-int(r["rooms"]), int(r["seed"])))[:20]
decode_jobs = [(r, g5_dir / r["file"], "g5s200") for r in g5_rows] + [
    (r, u3_dir / r["file"], "g5max18") for r in u3_sample
]

decoded = []
with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
    futs = [ex.submit(analyze_dwg, row, path, label) for (row, path, label) in decode_jobs]
    for fut in concurrent.futures.as_completed(futs):
        decoded.append(fut.result())

decoded.sort(key=lambda item: (item["batch"], int(item["row"]["seed"])))
decoded_s200 = [d for d in decoded if d["batch"] == "g5s200"]
decoded_max18 = [d for d in decoded if d["batch"] == "g5max18"]
decoded_by_key = {(d["batch"], d["row"]["seed"]): d for d in decoded}

# Check 2: Hard thickness bounds [50, 450] mm, double-line share >= 50%, and DWG/DWGPROPS contract
hard_errs = []
if len(g5_rows) < 170:
    hard_errs.append(f"g5s200 delivered only {len(g5_rows)}/200 seeds (need >= 170, failure_rate <= 15%)")
if len(u3_rows) < 35:
    hard_errs.append(f"g5max18 delivered only {len(u3_rows)}/50 seeds (need >= 35)")
min_double_share = 1.0
all_obs_mm = set()
for d in decoded:
    if d["error"]:
        hard_errs.append(d["error"])
        continue
    hard_errs.extend(d["dwg_errors"])
    min_double_share = min(min_double_share, d["double_share"])
    all_obs_mm.update(d["wall_hist"].keys())

if hard_errs:
    report("FAIL", "g5_hard_thickness_bounds_and_double_line_share", "; ".join(hard_errs[:8]))
else:
    report(
        "PASS",
        "g5_hard_thickness_bounds_and_double_line_share",
        (
            f"all {len(decoded)} decoded DWGs ({len(decoded_s200)} unpinned + {len(decoded_max18)} max_rooms=18) "
            f"strictly inside [50, 450] mm (observed={min(all_obs_mm)}..{max(all_obs_mm)} mm), "
            f"min_double_line_share={min_double_share*100:.1f}% >= 50%, 9 mandatory DWGPROPS + additive checks clean"
        ),
    )

# Check 3: Jamb closure <= 1.0 mm, max jamb <= 1,000 mm, and door/window hosted share >= 80%
jamb_errs = []
tot_doors = sum(d["doors_total"] for d in decoded if not d["error"])
tot_doors_hosted = sum(d["doors_hosted"] for d in decoded if not d["error"])
tot_wins = sum(d["windows_total"] for d in decoded if not d["error"])
tot_wins_hosted = sum(d["windows_hosted"] for d in decoded if not d["error"])
tot_openings = tot_doors + tot_wins
tot_hosted = tot_doors_hosted + tot_wins_hosted
worst_gap = 0.0
worst_jamb_len = 0.0
plans_below_80 = []

for d in decoded:
    if d["error"]:
        jamb_errs.append(d["error"])
        continue
    worst_gap = max(worst_gap, d["max_jamb_gap"])
    worst_jamb_len = max(worst_jamb_len, d["max_jamb_len"])
    jamb_errs.extend(d["jamb_errors"])
    plan_tot = d["doors_total"] + d["windows_total"]
    plan_host = d["doors_hosted"] + d["windows_hosted"]
    if plan_tot == 0:
        jamb_errs.append(f"{d['tag']}: 0 door/window INSERT blocks found")
    elif plan_host / plan_tot < 0.80:
        plans_below_80.append(f"{d['tag']}({plan_host}/{plan_tot})")

overall_hosted = (tot_hosted / tot_openings) if tot_openings else 0.0
door_hosted_rate = (tot_doors_hosted / tot_doors) if tot_doors else 0.0
win_hosted_rate = (tot_wins_hosted / tot_wins) if tot_wins else 0.0

if tot_doors == 0 or tot_wins == 0:
    jamb_errs.append(f"missing opening blocks (doors={tot_doors}, windows={tot_wins})")
if overall_hosted < 0.80:
    jamb_errs.append(f"overall hosted share {overall_hosted:.4f} < 0.80")
if door_hosted_rate < 0.80:
    jamb_errs.append(f"door hosted share {door_hosted_rate:.4f} < 0.80")
if win_hosted_rate < 0.80:
    jamb_errs.append(f"window hosted share {win_hosted_rate:.4f} < 0.80")
if worst_jamb_len > 1000.0:
    jamb_errs.append(f"max jamb length {worst_jamb_len:.1f} mm > 1000.0 mm")
if plans_below_80:
    jamb_errs.append(f"{len(plans_below_80)} plans below 80% hosted share: {plans_below_80[:5]}")

if jamb_errs:
    report("FAIL", "g5_jamb_closure_and_hosted_openings", "; ".join(jamb_errs[:8]))
else:
    report(
        "PASS",
        "g5_jamb_closure_and_hosted_openings",
        (
            f"hosted={tot_hosted}/{tot_openings} ({overall_hosted*100:.2f}% >= 80%; "
            f"doors={door_hosted_rate*100:.2f}%, windows={win_hosted_rate*100:.2f}%), "
            f"max_jamb_gap={worst_gap:.3f} mm <= 1.0 mm, max_jamb_len={worst_jamb_len:.1f} mm <= 1000 mm"
        ),
    )

# Check 4: Realistic variation across wall functions, seeds, and building types
var_errs = []
valid_s200 = [d for d in decoded_s200 if not d["error"] and d["ext_mm"] is not None and d["int_mm_set"]]
if len(valid_s200) < 150:
    var_errs.append(f"too few valid s200 plans decoded ({len(valid_s200)} < 150)")
else:
    ext_vals = []
    int_vals = []
    pair_counts = collections.Counter()
    ext_by_bt = collections.defaultdict(list)
    int_by_bt = collections.defaultdict(list)
    ext_thicker_strict = 0
    ext_thinner_bad = []
    ext_in_band = 0
    int_in_band = 0

    for d in valid_s200:
        ext_t = d["ext_mm"]
        # Use modal interior wall thickness (by face length) when multiple interior types exist
        int_t = max(d["int_mm_set"], key=lambda t: (d["wall_hist"].get(t, 0.0), -t))
        bt = d["row"]["building_type"]
        ext_vals.append(ext_t)
        int_vals.append(int_t)
        pair_counts[(ext_t, int_t)] += 1
        ext_by_bt[bt].append(ext_t)
        int_by_bt[bt].append(int_t)

        if ext_t < int_t:
            ext_thinner_bad.append(f"{d['tag']}(ext={ext_t}<int={int_t})")
        if ext_t > int_t:
            ext_thicker_strict += 1
        if 200 <= ext_t <= 400:
            ext_in_band += 1
        if 100 <= int_t <= 200:
            int_in_band += 1

    n_valid = len(valid_s200)
    ext_counts = collections.Counter(ext_vals)
    int_counts = collections.Counter(int_vals)
    ext_distinct = sorted(ext_counts.keys())
    int_distinct = sorted(int_counts.keys())
    ext_dom_share = max(ext_counts.values()) / n_valid
    int_dom_share = max(int_counts.values()) / n_valid

    if ext_thinner_bad:
        var_errs.append(f"{len(ext_thinner_bad)} plans have exterior thinner than interior: {ext_thinner_bad[:4]}")
    if ext_thicker_strict / n_valid < 0.90:
        var_errs.append(
            f"exterior strictly thicker than interior on only {ext_thicker_strict}/{n_valid} ({ext_thicker_strict/n_valid*100:.1f}% < 90%)"
        )
    if ext_in_band / n_valid < 0.80:
        var_errs.append(
            f"exterior walls in recommended 200..400 mm band on only {ext_in_band}/{n_valid} ({ext_in_band/n_valid*100:.1f}% < 80%)"
        )
    if int_in_band / n_valid < 0.80:
        var_errs.append(
            f"interior walls in recommended 100..200 mm band on only {int_in_band}/{n_valid} ({int_in_band/n_valid*100:.1f}% < 80%)"
        )

    # Variation across seeds
    if len(ext_distinct) < 3:
        var_errs.append(f"exterior thickness has only {len(ext_distinct)} distinct value(s) {ext_distinct} (need >= 3)")
    elif ext_distinct[-1] - ext_distinct[0] < 50:
        var_errs.append(
            f"exterior thickness spread {ext_distinct[0]}..{ext_distinct[-1]} ({ext_distinct[-1]-ext_distinct[0]} mm < 50 mm)"
        )
    if ext_dom_share > 0.70:
        var_errs.append(f"exterior thickness overly concentrated: dominant value share={ext_dom_share*100:.1f}% > 70% ({dict(ext_counts)})")

    if len(int_distinct) < 3:
        var_errs.append(f"interior thickness has only {len(int_distinct)} distinct value(s) {int_distinct} (need >= 3)")
    elif int_distinct[-1] - int_distinct[0] < 30:
        var_errs.append(
            f"interior thickness spread {int_distinct[0]}..{int_distinct[-1]} ({int_distinct[-1]-int_distinct[0]} mm < 30 mm)"
        )
    if int_dom_share > 0.70:
        var_errs.append(f"interior thickness overly concentrated: dominant value share={int_dom_share*100:.1f}% > 70% ({dict(int_counts)})")

    if len(pair_counts) < 5:
        var_errs.append(f"only {len(pair_counts)} distinct (exterior, interior) thickness pairs observed (need >= 5)")

    # Variation within each active building type
    bt_summaries = []
    for bt in sorted(ext_by_bt.keys()):
        eb = ext_by_bt[bt]
        ib = int_by_bt[bt]
        e_set = sorted(set(eb))
        i_set = sorted(set(ib))
        bt_summaries.append(f"{bt}:ext={e_set[0]}..{e_set[-1]}({len(e_set)}),int={i_set[0]}..{i_set[-1]}({len(i_set)})")
        if len(eb) >= 10:
            if len(e_set) < 2:
                var_errs.append(f"building_type={bt} has constant exterior thickness {e_set} across {len(eb)} seeds")
            if len(i_set) < 2:
                var_errs.append(f"building_type={bt} has constant interior thickness {i_set} across {len(ib)} seeds")

if var_errs:
    report("FAIL", "g5_realistic_variation_across_functions_seeds_and_types", "; ".join(var_errs[:8]))
else:
    report(
        "PASS",
        "g5_realistic_variation_across_functions_seeds_and_types",
        (
            f"ext={ext_distinct} ({ext_in_band}/{n_valid} in 200..400mm), "
            f"int={int_distinct} ({int_in_band}/{n_valid} in 100..200mm), "
            f"{len(pair_counts)} distinct (ext,int) pairs, ext>int on {ext_thicker_strict}/{n_valid}; "
            + "; ".join(bt_summaries)
        ),
    )

# Check 5: Preview rebuild & DXF-to-script wall-thickness parity (>= 20 seeds spanning types, shapes, G5 variants, max_rooms=18)
preview_samples = []
used_keys = set()


def add_sample(d_item):
    key = (d_item["batch"], d_item["row"]["seed"])
    if key not in used_keys:
        used_keys.add(key)
        preview_samples.append(d_item)


# Cover every building type, every shape, and extreme/varied wall thickness pairs
seen_bts = set()
seen_shapes = set()
seen_pairs = set()
for d in valid_s200:
    bt = d["row"]["building_type"]
    sh = d["row"]["shape"]
    if bt not in seen_bts:
        add_sample(d)
        seen_bts.add(bt)
        seen_shapes.add(sh)
for d in valid_s200:
    sh = d["row"]["shape"]
    if sh not in seen_shapes:
        add_sample(d)
        seen_shapes.add(sh)
if valid_s200:
    add_sample(min(valid_s200, key=lambda d: (d["ext_mm"], int(d["row"]["seed"]))))
    add_sample(max(valid_s200, key=lambda d: (d["ext_mm"], -int(d["row"]["seed"]))))
    add_sample(min(valid_s200, key=lambda d: (min(d["int_mm_set"]), int(d["row"]["seed"]))))
    add_sample(max(valid_s200, key=lambda d: (max(d["int_mm_set"]), -int(d["row"]["seed"]))))
for d in valid_s200:
    if len(preview_samples) >= 18:
        break
    pair = (d["ext_mm"], min(d["int_mm_set"]))
    if pair not in seen_pairs:
        add_sample(d)
        seen_pairs.add(pair)
for d in valid_s200:
    if len(preview_samples) >= 18:
        break
    add_sample(d)
for d in decoded_max18:
    if not d["error"] and len(preview_samples) < 23:
        add_sample(d)


def run_preview_check(idx, d_item):
    row = d_item["row"]
    tag = d_item["tag"]
    pdir = WORK / "g5_previews" / f"p{idx:02d}-{d_item['batch']}-s{row['seed']}"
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
    errs = []
    if gen.returncode != 0:
        return [f"{tag}: generate failed: {(gen.stderr or gen.stdout).strip()[:160]}"]

    try:
        mf = json.loads((pdir / "manifest.json").read_text(encoding="utf-8"))
        rep = json.loads((pdir / "report.json").read_text(encoding="utf-8"))
        bldg = json.loads((pdir / "building-ir.json").read_text(encoding="utf-8"))
        script_text = (pdir / "script.bimcraft.txt").read_text(encoding="utf-8")
    except Exception as exc:
        return [f"{tag}: failed reading preview artifacts: {exc}"]

    if mf.get("building") != row["layout"]:
        errs.append(f"{tag}: preview manifest.json building={mf.get('building')!r} != manifest.csv layout={row['layout']!r}")
    if (rep.get("summary") or {}).get("fail", -1) != 0:
        errs.append(f"{tag}: preview report.summary.fail={(rep.get('summary') or {}).get('fail')!r} != 0")

    # Cross-check script wall type thicknesses against delivered DWG DXF thicknesses
    wall_types = parse_script_wall_thicknesses(script_text)
    if not wall_types:
        errs.append(f"{tag}: no wall types parsed from script.bimcraft.txt")
    else:
        used_ext = set()
        used_int = set()
        for w in bldg.get("walls") or []:
            wty = w.get("type")
            if wty not in wall_types:
                errs.append(f"{tag}: wall type {wty!r} missing from script.bimcraft.txt")
                break
            t_mm = round(wall_types[wty])
            if t_mm < 50 or t_mm > 450:
                errs.append(f"{tag}: script wall type {wty!r} thickness {t_mm} mm outside [50, 450] mm")
            if w.get("kind") == "exterior":
                used_ext.add(t_mm)
            else:
                used_int.add(t_mm)
        script_all = used_ext | used_int
        dxf_all = set(d_item["wall_hist"].keys())
        for st in script_all:
            if not any(abs(st - dt) <= 1 for dt in dxf_all):
                errs.append(f"{tag}: script wall thickness {st} mm absent from delivered DWG DXF {sorted(dxf_all)}")
        if used_ext and d_item["ext_mm"] is not None:
            if not any(abs(d_item["ext_mm"] - et) <= 1 for et in used_ext):
                errs.append(f"{tag}: DXF exterior thickness {d_item['ext_mm']} mm != script exterior {sorted(used_ext)}")

    png_path = pdir / "preview.png"
    rend = run_cmd([str(BIN), "run", "--script", str(pdir / "script.bimcraft.txt"), "--save", str(png_path)], cwd=ROOT)
    if rend.returncode != 0 or not png_path.is_file():
        errs.append(f"{tag}: run --save PNG failed: {(rend.stderr or rend.stdout).strip()[:120]}")
    else:
        png_bytes = png_path.read_bytes()
        if not png_bytes.startswith(b"\x89PNG\r\n\x1a\n"):
            errs.append(f"{tag}: preview.png lacks PNG magic header")
        if len(png_bytes) < 10240:
            errs.append(f"{tag}: preview.png too small ({len(png_bytes)} < 10240 bytes)")
    return errs


prev_errs = []
if len(preview_samples) < 20:
    prev_errs.append(f"sampled only {len(preview_samples)} previews (< 20)")
else:
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        futs = [ex.submit(run_preview_check, idx, d_item) for idx, d_item in enumerate(preview_samples)]
        for fut in concurrent.futures.as_completed(futs):
            prev_errs.extend(fut.result())

if prev_errs:
    report("FAIL", "g5_preview_rebuild_and_thickness_parity", "; ".join(prev_errs[:8]))
else:
    report(
        "PASS",
        "g5_preview_rebuild_and_thickness_parity",
        (
            f"{len(preview_samples)}/{len(preview_samples)} previews rebuilt (valid PNG >=10 KB, "
            f"exact layout hash parity, and 100% script-to-DWG wall-thickness parity across all types/shapes/max_rooms=18)"
        ),
    )

# Check 6: Determinism across reruns and --jobs 1 vs --jobs N (0 SHA-256 or wall-thickness mismatches)
det_errs = []
det_out = WORK / "g5-det25"
det_brief = {"schema_version": 2, "batches": [{"first_seed": 6000000, "count": 25}]}
det_proc = deliver_run(det_brief, "g5det25", det_out, jobs=1, rerun=0)
det_dir = det_out / GV / "g5det25"

if det_proc.returncode != 0:
    det_errs.append(f"g5det25 deliver exited {det_proc.returncode}: {(det_proc.stderr or det_proc.stdout).strip()[:160]}")
else:
    try:
        det_reply = json.loads(det_proc.stdout)
        _, det_rows = read_manifest(det_dir / "manifest.csv")
    except Exception as exc:
        det_errs.append(f"g5det25 parse failed: {exc}")
    else:
        orig_25 = {int(r["seed"]): r for r in g5_rows if 6000000 <= int(r["seed"]) < 6000025}
        det_25 = {int(r["seed"]): r for r in det_rows}
        if set(orig_25.keys()) != set(det_25.keys()):
            det_errs.append("delivered seed set differed between --jobs N and --jobs 1 rerun")
        orig_sk = sorted(
            (int(s["seed"]), s.get("error"))
            for s in ((g5_reply or {}).get("skipped") or [])
            if 6000000 <= int(s["seed"]) < 6000025
        )
        det_sk = sorted((int(s["seed"]), s.get("error")) for s in (det_reply.get("skipped") or []))
        if orig_sk != det_sk:
            det_errs.append(f"skipped seeds/codes differed: {orig_sk} vs {det_sk}")
        sha_bad = 0
        layout_bad = 0
        for seed, orow in orig_25.items():
            drow = det_25.get(seed)
            if drow is None:
                continue
            if orow["sha256"] != drow["sha256"] or sha256_file(det_dir / drow["file"]) != orow["sha256"]:
                sha_bad += 1
            if orow["layout"] != drow["layout"]:
                layout_bad += 1
        if sha_bad:
            det_errs.append(f"{sha_bad} DWG sha256 determinism mismatches")
        if layout_bad:
            det_errs.append(f"{layout_bad} layout hash determinism mismatches")

if det_errs:
    report("FAIL", "g5_determinism_across_reruns_and_jobs", "; ".join(det_errs[:8]))
else:
    report(
        "PASS",
        "g5_determinism_across_reruns_and_jobs",
        f"25-seed --jobs 1 rerun matched 200-seed batch with 0 sha256, 0 layout hash, and 0 skip mismatches",
    )

finish()
PY
exit "$rc"
