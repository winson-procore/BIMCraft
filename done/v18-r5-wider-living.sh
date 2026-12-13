#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-r5-wider-living
# Spec: specs/v18-residential-generator.md (Rules for every slice, How the look is measured, R5 Wider Living Room)
# Previous check: done/v18-r4-apartment-l-shape.sh (must not be weakened; run last, full mode only, and only when every gate of
# this check passed). R4's check, and the chain below it, write their look reports into target/v18-residential-look/; this check
# puts R5's back after.
#
# As rule 10 asks, the gates say what is true of the apartment family (counts, kinds, links, measures, spine widths), never its
# exact file or the hashes of its drawings, so R6's check can run this one. The look measures, R3's link rules, R4's room ratio
# gate and the receiver's wall rules are R4's check's own code, copied as it is.
#
# `spine_mm` is checked from outside, through `generate --family-file` on copies of the apartment family whose two spine room types
# have `min_side_mm` 3800 and no `spine_mm` of their own:
# - copies with a right `spine_mm` are not refused as `invalid_family` (on base the field is unknown, so they are);
# - copies with a wrong one (on a room type not on the spine, most before least, not a multiple of 100, below a spine room type's
#   `min_side_mm`, above 12,000, not two whole numbers) are refused with `invalid_family`, never as an unknown field, and the
#   errors of the ones that are not about the JSON's types name `spine_mm`;
# - a copy whose `living` and `dining` both have `spine_mm` [4400, 4500] draws, on `bar` for seeds 1 to 20, living rooms of at most
#   two widths, 100 mm apart: the width is drawn from the range in 100 mm steps in place of today's 0 to 200 mm, not as well as it.
# A plan's spine width is the shorter side of the largest rectangle of its `living` space, as R5 says; every width of the sample is
# also a whole number of 100 mm steps from the others.
#
# The area gate's base counts are in done/v18-r5-base-area-counts.json (recorded on this slice's base, 690ab942) and repeated
# below; the file and the check must agree.
#
# ADLC_CHECK_MODE=fast runs this slice's gates on the sample, the field's checks, the generate pin, the area runs, 20 reruns, the
# look report, the Rust test and the repo's checks, and prints `SKIP <gate>: fast mode` for the 520-seed residential batch, the
# two reruns of 100 delivered seeds and the previous check. ADLC_CHECK_MODE=full (or unset) runs everything, with the same build
# command.

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"
MODE="${ADLC_CHECK_MODE:-full}"
if [ "$MODE" != "fast" ]; then
  MODE="full"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-r5-wider-living.XXXXXX")"
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

GV="dwg_generator-0.3.0+0123456789ab"

rc=0
python3 - "$ROOT" "$WORK" "$GV" "$MODE" <<'PY' || rc=$?
import bisect
import collections
import concurrent.futures
import copy
import csv
import hashlib
import html
import json
import math
import os
import re
import shutil
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(sys.argv[1])
WORK = Path(sys.argv[2])
GV = sys.argv[3]
MODE = sys.argv[4]
FAST = MODE == "fast"

BIN = ROOT / "target" / "release" / "bimcraft-cli"
SPEC_FILE = ROOT / "specs" / "v18-residential-generator.md"
PREV_CHECK = ROOT / "done" / "v18-r4-apartment-l-shape.sh"
R1_PINS_FILE = ROOT / "done" / "v18-r1-base-pins.json"
AREA_BASE_FILE = ROOT / "done" / "v18-r5-base-area-counts.json"
FAMILY_ID = "residential-multifamily-low-rise"
FAMILIES_DIR = ROOT / "crates" / "core" / "data" / "shape-families"
FAMILY_FILE = FAMILIES_DIR / f"{FAMILY_ID}.json"
SHAPES_FILE = FAMILIES_DIR / "shapes.json"
DOCS_FILE = ROOT / "docs" / "areas" / "graph-generator.md"
TESTDATA_DIR = ROOT / "crates" / "core" / "src" / "generate" / "testdata" / "shape-graph"
LOOK_DIR = ROOT / "target" / "v18-residential-look"


def keep_look_copy(look_dir):
    """Keep a second copy under ADLC_LOOK_DIR so deleting target/ does not lose the report."""
    extra = (os.environ.get("ADLC_LOOK_DIR") or "").strip()
    if not extra or not Path(look_dir).is_dir():
        return
    dest = Path(extra)
    dest.mkdir(parents=True, exist_ok=True)
    for child in Path(look_dir).iterdir():
        target = dest / child.name
        if child.is_dir():
            if target.exists():
                shutil.rmtree(target)
            shutil.copytree(child, target)
        else:
            shutil.copy2(child, target)


JOBS_INT = min(8, max(1, os.cpu_count() or 4))
JOBS = str(JOBS_INT)

SHAPES = [
    "bar",
    "narrow_bar",
    "l_shape",
    "corner_notch",
    "stepped",
    "t_shape",
    "side_nub",
    "opposite_wings",
    "court",
]
SIX = ["bar", "l_shape", "corner_notch", "t_shape", "side_nub", "opposite_wings"]
LEFT_OUT = {"narrow_bar", "stepped", "court"}

R5_APPROVAL_LINE = (
    "Approved for delivery: Winson Chu, December 12, 2026, from the trial; "
    "the final look report is looked at before the receiver gets it."
)

SPINE_RANGE = [3800, 5000]
SPINE_MIN_SIDE = 3800
SPINE_MM_MAX = 12000
WIDTH_LO, WIDTH_HI = 3800.0, 5600.0
WIDTH_SPREAD = 800.0
WIDE_AT, WIDE_SHARE = 4800.0, 0.25
HUB_SHARE_MAX = 0.45
AREA_LESS = 8
# The base counts of done/v18-r5-base-area-counts.json, built of 120 at each area on base 690ab942.
AREA_BASE = {60: 51, 120: 114, 180: 104}
AREA_ROOMS = {60: lambda s: 6 + s % 2, 120: lambda s: 6 + s % 5, 180: lambda s: 8 + s % 3}

KITCHEN_RATIO = 3.2

# R3's room types (kinds), which R4 and R5 keep: the rooms gate reads a plan's rooms against them.
EXPECTED_ROOMS = {
    "entry": {"kind": "entry"},
    "living": {"kind": "living"},
    "dining": {"kind": "dining"},
    "kitchen": {"kind": "kitchen"},
    "bedroom": {"kind": "bedroom"},
    "lobby": {"kind": "hall"},
    "bath": {"kind": "bath"},
    "ensuite": {"kind": "bath"},
    "storage": {"kind": "storage"},
    "laundry": {"kind": "laundry"},
}
OPTIONAL_TYPES = ("dining", "storage", "laundry", "ensuite")
SPINE_TYPES = {"living", "dining"}
LOBBY_TO_SPINE = {"cased", "single"}

EXPECTED_GEN_FILES = {
    "program-graph.json",
    "topology-graph.json",
    "building-ir.json",
    "script.bimcraft.txt",
    "report.json",
    "manifest.json",
}

REQUIRED_DWGPROPS = [
    "generator_version",
    "brief_schema",
    "building_type",
    "archetype",
    "shape",
    "rooms",
    "interior",
    "bumps",
    "gridlines",
]
SLUG_RE = re.compile(r"^[a-z][a-z-]*$")
DWG_VER_RE = re.compile(rb"^AC10(18|21|24|27|32)$")
UNPLACEABLE = ("unplaceable_shape", "unplaceable_graph")
WING_FILL_SHARE = 0.10
# Plans each optional room type must appear in: R3's 10 on the six outlines together, once on l_shape's 20 alone (R4's gates).
OPT_MIN_SIX = 10
OPT_MIN_L = 1

counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}


def report(status, check_id, detail):
    counts[status] += 1
    print(f"{status} {check_id}: {detail}", flush=True)


def finish():
    print(
        f"SUMMARY ({MODE}): {counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped",
        flush=True,
    )
    sys.exit(0 if counts["FAIL"] == 0 and counts["PASS"] > 0 else 1)


def skip_all(check_ids, reason):
    for cid in check_ids:
        report("SKIP", cid, reason)


def fast_skip(check_id):
    report("SKIP", check_id, "fast mode")


def run_cmd(cmd, cwd=None, env=None):
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=merged,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def sha256_file(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def dir_file_hashes(path):
    return {p.name: sha256_file(p) for p in sorted(path.iterdir()) if p.is_file()}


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


def err_code(proc):
    raw = (proc.stderr or proc.stdout or "").strip()
    try:
        obj = json.loads(raw)
    except Exception:
        lines = raw.splitlines()
        try:
            obj = json.loads(lines[-1]) if lines else None
        except Exception:
            return None, raw
    if not isinstance(obj, dict):
        return None, raw
    return obj.get("error"), str(obj.get("message") or "")


def shape_ids():
    try:
        d = json.loads(SHAPES_FILE.read_text(encoding="utf-8"))
    except Exception:
        return set(SHAPES)
    items = d.get("shapes") if isinstance(d, dict) else d
    ids = set()
    for it in items or []:
        if isinstance(it, dict) and isinstance(it.get("id"), str):
            ids.add(it["id"])
    return ids or set(SHAPES)


def gen_prefix():
    return [str(BIN), "generate", "--archetype", FAMILY_ID]


# ---------------------------------------------------------------------------------------------------------------------
# The look measures (as R1's check measures them), and what R3 adds: room types, links, circulation share


def shared_len_mm(a, b):
    ax, ay, aw, ah = a
    bx, by, bw, bh = b
    tot = 0.0
    if abs((ax + aw) - bx) <= 1e-6 or abs((bx + bw) - ax) <= 1e-6:
        lo, hi = max(ay, by), min(ay + ah, by + bh)
        if hi > lo:
            tot += hi - lo
    if abs((ay + ah) - by) <= 1e-6 or abs((by + bh) - ay) <= 1e-6:
        lo, hi = max(ax, bx), min(ax + aw, bx + bw)
        if hi > lo:
            tot += hi - lo
    return tot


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


def outside_len_mm(all_rects, target_rects):
    total = 0.0
    for tr in target_rects:
        x, y, w, h = tr
        sides = [
            (False, y, x, x + w),
            (False, y + h, x, x + w),
            (True, x, y, y + h),
            (True, x + w, y, y + h),
        ]
        for vert, at, slo, shi in sides:
            segs = [(slo, shi)]
            for r in all_rects:
                if r == tr:
                    continue
                rx, ry, rw, rh = r
                if vert:
                    if abs(rx - at) <= 1e-6 or abs((rx + rw) - at) <= 1e-6:
                        lo, hi = max(slo, ry), min(shi, ry + rh)
                        if hi > lo:
                            segs = subtract_intervals(segs, lo, hi)
                else:
                    if abs(ry - at) <= 1e-6 or abs((ry + rh) - at) <= 1e-6:
                        lo, hi = max(slo, rx), min(shi, rx + rw)
                        if hi > lo:
                            segs = subtract_intervals(segs, lo, hi)
            total += sum(b - a for a, b in segs)
    return total


def measure_plan(plan_dir):
    topo = json.loads((plan_dir / "topology-graph.json").read_text(encoding="utf-8"))
    bldg = json.loads((plan_dir / "building-ir.json").read_text(encoding="utf-8"))
    rep = json.loads((plan_dir / "report.json").read_text(encoding="utf-8"))
    mf = json.loads((plan_dir / "manifest.json").read_text(encoding="utf-8"))

    nodes = topo.get("nodes") or []
    by_id = {n["id"]: n for n in nodes}
    adj = {n["id"]: set() for n in nodes}
    conns = collections.defaultdict(set)
    for e in topo.get("edges") or []:
        if e.get("kind") in ("door", "open") and not e.get("exterior"):
            u, v = e.get("from"), e.get("to")
            if u in by_id and v in by_id and u != v:
                adj[u].add(v)
                adj[v].add(u)
                conns[frozenset((u, v))].add(str(e.get("connection")))

    if not nodes:
        raise ValueError("topology-graph.json has 0 nodes")

    hub_id = max(by_id.keys(), key=lambda nid: (len(adj[nid]), float(by_id[nid].get("area_m2", 0.0)), nid))
    hub_node = by_id[hub_id]
    lived_in = hub_node.get("role") != "circulation"
    reach = (len(adj[hub_id]) / (len(nodes) - 1)) if len(nodes) > 1 else 0.0

    rects_by_room = {}
    all_rects = []
    for sp in bldg.get("spaces") or []:
        sid = sp.get("source_2d")
        rs = [(float(b["x"]), float(b["y"]), float(b["width"]), float(b["depth"])) for b in (sp.get("bounds") or [])]
        rects_by_room[sid] = rs
        all_rects.extend(rs)

    hrects = rects_by_room.get(hub_id) or []
    if not hrects:
        raise ValueError(f"hub {hub_id!r} missing bounds in building-ir.json")

    min_x = min(r[0] for r in hrects)
    max_x = max(r[0] + r[2] for r in hrects)
    min_y = min(r[1] for r in hrects)
    max_y = max(r[1] + r[3] for r in hrects)
    bw = max_x - min_x
    bh = max_y - min_y
    if bw <= 0 or bh <= 0:
        raise ValueError(f"hub {hub_id!r} degenerate bounding box {bw}x{bh}")
    side_ratio = max(bw, bh) / min(bw, bh)

    neighbours = 0
    for rid, rrects in rects_by_room.items():
        if rid == hub_id:
            continue
        sh = sum(shared_len_mm(a, b) for a in hrects for b in rrects)
        if sh >= 600.0 - 1e-6:
            neighbours += 1

    out_m = outside_len_mm(all_rects, hrects) / 1000.0
    net_area = sum(float(n.get("area_m2", 0.0)) for n in nodes)
    circ_area = sum(float(n.get("area_m2", 0.0)) for n in nodes if n.get("role") == "circulation")
    gross_area = mf.get("gross_area_m2")
    kinds = [n.get("kind", "") for n in nodes]
    rtype = {nid: str(n.get("room_type", "")) for nid, n in by_id.items()}
    summary_fail = (rep.get("summary") or {}).get("fail", -1)
    bath_opens_off = sorted(rtype[x] for b in by_id if rtype[b] == "bath" for x in adj[b])

    return {
        "node_count": len(nodes),
        "kinds": kinds,
        "room_types": [rtype[n["id"]] for n in nodes],
        "kind_of": {nid: str(n.get("kind", "")) for nid, n in by_id.items()},
        "type_of": rtype,
        "adj": {k: sorted(v) for k, v in adj.items()},
        "conns": {tuple(sorted(k)): sorted(v) for k, v in conns.items()},
        "hub_id": hub_id,
        "hub_kind": hub_node.get("kind", ""),
        "hub_role": hub_node.get("role", ""),
        "lived_in": lived_in,
        "hub_reach": reach,
        "hub_side_ratio": side_ratio,
        "hub_neighbours": neighbours,
        "hub_outside_wall_m": out_m,
        "net_area_m2": net_area,
        "circulation_share": (circ_area / net_area) if net_area > 0 else 1.0,
        "bath_opens_off": bath_opens_off,
        "gross_area_m2": gross_area,
        "report_fail": summary_fail,
        "family_review": mf.get("family_review"),
    }


def plan_link_errors(tag, m):
    """R3's links in one built plan: no bath-kind room off a living or dining room; the bath off the lobby alone; an
    en-suite off its bedroom alone; the lobby off living or dining by a cased opening or a single door, and to the bath."""
    errs = []
    kind_of, type_of, adj, conns = m["kind_of"], m["type_of"], m["adj"], m["conns"]
    for (u, v), _ in conns.items():
        ku, kv = kind_of.get(u), kind_of.get(v)
        if (ku == "bath" and kv in ("living", "dining")) or (kv == "bath" and ku in ("living", "dining")):
            errs.append(f"{tag}: a bath-kind room links to {kv if ku == 'bath' else ku} ({u} - {v})")
    for nid, t in type_of.items():
        nb = adj.get(nid, [])
        if t == "bath":
            if [type_of.get(x) for x in nb] != ["lobby"]:
                errs.append(f"{tag}: bath {nid} links to {[type_of.get(x) for x in nb]}, not the lobby alone")
        elif t == "ensuite":
            if len(nb) != 1 or type_of.get(nb[0]) != "bedroom":
                errs.append(f"{tag}: ensuite {nid} links to {[type_of.get(x) for x in nb]}, not its bedroom alone")
        elif t == "bedroom":
            n_ens = sum(1 for x in nb if type_of.get(x) == "ensuite")
            if n_ens > 1:
                errs.append(f"{tag}: bedroom {nid} has {n_ens} en-suites")
        elif t == "lobby":
            to_spine = [x for x in nb if type_of.get(x) in SPINE_TYPES]
            if not to_spine:
                errs.append(f"{tag}: lobby {nid} links to no living or dining room ({[type_of.get(x) for x in nb]})")
            for x in to_spine:
                c = set(conns.get(tuple(sorted((nid, x)))) or [])
                if not c or not c <= LOBBY_TO_SPINE:
                    errs.append(f"{tag}: lobby {nid} - {x} by {sorted(c)}, not a cased opening or a single door")
            if not any(type_of.get(x) == "bath" for x in nb):
                errs.append(f"{tag}: lobby {nid} does not link to the bath")
    return errs


# ---------------------------------------------------------------------------------------------------------------------
# The receiver's wall rules (R1/R2), as done/v18-g3-building-types.sh measures them


def parse_dxf_full(dxf_text):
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


def decode_dwg(dwg_path):
    dec = run_cmd([str(BIN), "--dwg-to-dxf", str(dwg_path)], cwd=ROOT)
    if dec.returncode != 0:
        return None, dec.stderr.strip()[:160]
    return parse_dxf_full(dec.stdout), None


def analyze_dwg(row, dwg_path):
    tag = f"{row['archetype']}:s{row['seed']}"
    res = {"tag": tag, "row": row, "hard_errors": [], "r12_errors": [], "props": {}}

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

    parsed, derr = decode_dwg(dwg_path)
    if parsed is None:
        res["hard_errors"].append(f"{tag}: --dwg-to-dxf failed: {derr}")
        return res
    insunits, props, layers_table, entity_layers, blocks, entities = parsed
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
            gaps.append(nearest_wall_face(p0[0], p0[1]))
            gaps.append(nearest_wall_face(p1[0], p1[1]))

        if max(gaps) <= 1.0 and max(j_lens) <= 1000.0:
            hosted += 1
        else:
            res["r12_errors"].append(
                f"{tag}: {layer} {bname!r} jamb gap={max(gaps):.2f} mm or len={max(j_lens):.1f} mm"
            )

    tot_open = doors_tot + wins_tot
    hosted_rate = (hosted / tot_open) if tot_open else 0.0
    if doors_tot == 0:
        res["r12_errors"].append(f"{tag}: 0 A-DOOR blocks found")
    elif hosted_rate < 0.80:
        res["r12_errors"].append(f"{tag}: hosted share {hosted_rate:.3f} < 0.80")

    return res


# ---------------------------------------------------------------------------------------------------------------------
# R4's own measures: each room's largest rectangle against its type's ratio, and the room kinds that fill the L's wing


def point_in_poly(px, py, poly):
    inside = False
    n = len(poly)
    for k in range(n):
        x0, y0 = poly[k]
        x1, y1 = poly[(k + 1) % n]
        if (y0 > py) != (y1 > py):
            xc = x0 + (py - y0) * (x1 - x0) / (y1 - y0)
            if xc > px:
                inside = not inside
    return inside


def rect_overlap(a, b):
    ax0, ay0, ax1, ay1 = a
    bx0, by0, bx1, by1 = b
    w = min(ax1, bx1) - max(ax0, bx0)
    h = min(ay1, by1) - max(ay0, by0)
    return w * h if w > 0 and h > 0 else 0.0


def corner_notch(poly):
    """The largest empty rectangle at a corner of the outline's box: (x0, y0, x1, y1), the box, and which corner."""
    xs = sorted({float(p[0]) for p in poly})
    ys = sorted({float(p[1]) for p in poly})
    nx, ny = len(xs) - 1, len(ys) - 1
    if nx < 1 or ny < 1:
        return None
    occ = [
        [point_in_poly(0.5 * (xs[i] + xs[i + 1]), 0.5 * (ys[j] + ys[j + 1]), poly) for j in range(ny)] for i in range(nx)
    ]
    best = None
    for fx in (0, 1):
        for fy in (0, 1):
            cols = [nx - 1 - i if fx else i for i in range(nx)]
            heights = []
            for i in cols:
                h = 0
                for jj in range(ny):
                    j = ny - 1 - jj if fy else jj
                    if occ[i][j]:
                        break
                    h += 1
                heights.append(h)
            m = ny
            for k in range(1, nx + 1):
                m = min(m, heights[k - 1])
                if m == 0:
                    break
                ci = cols[:k]
                xa, xb = xs[min(ci)], xs[max(ci) + 1]
                rows = [ny - 1 - jj if fy else jj for jj in range(m)]
                ya, yb = ys[min(rows)], ys[max(rows) + 1]
                area = (xb - xa) * (yb - ya)
                if best is None or area > best[0]:
                    best = (area, (xa, ya, xb, yb), (fx, fy))
    if best is None:
        return None
    return best[1], (xs[0], ys[0], xs[-1], ys[-1]), best[2]


def plan_geometry(plan_dir):
    bldg = json.loads((plan_dir / "building-ir.json").read_text(encoding="utf-8"))
    topo = json.loads((plan_dir / "topology-graph.json").read_text(encoding="utf-8"))
    mf = json.loads((plan_dir / "manifest.json").read_text(encoding="utf-8"))
    by_id = {n["id"]: n for n in topo.get("nodes") or []}
    rects = {}
    for sp in bldg.get("spaces") or []:
        sid = sp.get("source_2d")
        rects[sid] = [
            (float(b["x"]), float(b["y"]), float(b["x"]) + float(b["width"]), float(b["y"]) + float(b["depth"]))
            for b in (sp.get("bounds") or [])
        ]
    outline = mf.get("base_outline") or (bldg.get("footprint") or {}).get("boundary") or []
    return by_id, rects, [(float(p[0]), float(p[1])) for p in outline]


def ratio_errors(tag, plan_dir, ratios):
    """No room's largest rectangle (`spaces[].bounds`) is longer than its room type's `max_side_ratio` allows."""
    by_id, rects, _ = plan_geometry(plan_dir)
    errs = []
    for rid, node in by_id.items():
        t = str(node.get("room_type", ""))
        rs = rects.get(rid) or []
        if not rs:
            errs.append(f"{tag}: room {rid} has no bounds")
            continue
        x0, y0, x1, y1 = max(rs, key=lambda r: (r[2] - r[0]) * (r[3] - r[1]))
        w, d = x1 - x0, y1 - y0
        if w <= 0 or d <= 0:
            errs.append(f"{tag}: room {rid} has a degenerate rectangle {w}x{d}")
            continue
        if t not in ratios:
            errs.append(f"{tag}: room {rid} is of type {t!r}, which the family file does not have")
            continue
        lim = ratios[t]
        if lim is not None and max(w, d) / min(w, d) > lim + 1e-9:
            errs.append(f"{tag}: {rid} ({t}) is {w:.0f} x {d:.0f} mm, {max(w, d) / min(w, d):.3f} to 1 > {lim}")
    return errs


def wing_of(plan_dir):
    """The L's raised wing and the rooms that fill it, or an error."""
    by_id, rects, outline = plan_geometry(plan_dir)
    if len(outline) < 4:
        return None, "no outline"
    found = corner_notch(outline)
    if found is None:
        return None, "no notch"
    (nx0, ny0, nx1, ny1), (bx0, by0, bx1, by1), (fx, fy) = found
    box_area = (bx1 - bx0) * (by1 - by0)
    if (nx1 - nx0) * (ny1 - ny0) < 0.08 * box_area:
        return None, f"no L: the largest corner notch is {(nx1 - nx0) * (ny1 - ny0) / box_area * 100:.1f}% of the box"
    ox = (bx0, nx0) if fx else (nx1, bx1)
    oy = (by0, ny0) if fy else (ny1, by1)
    beside_x = (ox[0], ny0, ox[1], ny1)
    beside_y = (nx0, oy[0], nx1, oy[1])
    living = [rid for rid, n in by_id.items() if n.get("room_type") == "living"]
    lrects = rects.get(living[0]) if living else None
    if lrects:
        lr = max(lrects, key=lambda r: (r[2] - r[0]) * (r[3] - r[1]))
        in_x, in_y = rect_overlap(lr, beside_x), rect_overlap(lr, beside_y)
    else:
        in_x = in_y = 0.0
    if in_x == in_y:
        area_x = (beside_x[2] - beside_x[0]) * (beside_x[3] - beside_x[1])
        area_y = (beside_y[2] - beside_y[0]) * (beside_y[3] - beside_y[1])
        wing = beside_x if area_x <= area_y else beside_y
    else:
        wing = beside_x if in_y > in_x else beside_y
    wing_area = (wing[2] - wing[0]) * (wing[3] - wing[1])
    if wing_area <= 0:
        return None, "degenerate wing"
    fill = []
    for rid, rs in rects.items():
        share = sum(rect_overlap(r, wing) for r in rs) / wing_area
        if share > 0:
            n = by_id.get(rid) or {}
            fill.append(
                {"room": rid, "room_type": n.get("room_type"), "kind": n.get("kind"), "share": round(share, 4)}
            )
    fill.sort(key=lambda f: -f["share"])
    kinds = sorted({f["kind"] for f in fill if f["share"] >= WING_FILL_SHARE})
    return {
        "wing_mm": [wing[0], wing[1], wing[2] - wing[0], wing[3] - wing[1]],
        "wing_m2": round(wing_area / 1e6, 3),
        "fill": fill,
        "kinds": kinds,
    }, None


# ---------------------------------------------------------------------------------------------------------------------
# Deliveries


def deliver(brief, label, jobs=JOBS):
    bp = WORK / f"brief-{label}.json"
    bp.write_text(json.dumps(brief, indent=2) + "\n", encoding="utf-8")
    out_d = WORK / f"deliver-{label}"
    p = run_cmd(
        [
            str(BIN),
            "deliver",
            "--brief",
            str(bp),
            "--delivery-id",
            "chunk",
            "--rights",
            "emailed",
            "--out",
            str(out_d),
            "--rerun",
            "0",
            "--jobs",
            str(jobs),
        ],
        cwd=ROOT,
    )
    res = {"label": label, "proc": p, "reply": None, "rows": [], "header": [], "dir": out_d / GV / "chunk", "error": None}
    if p.returncode != 0:
        res["error"] = f"{label}: deliver exited {p.returncode}: {(p.stderr or p.stdout).strip()[:200]}"
        return res
    try:
        res["reply"] = json.loads(p.stdout)
        with (res["dir"] / "manifest.csv").open("r", encoding="utf-8", newline="") as f:
            rd = csv.DictReader(f)
            res["header"] = list(rd.fieldnames or [])
            res["rows"] = list(rd)
    except Exception as exc:
        res["error"] = f"{label}: reply/manifest parse failed: {exc}"
    return res



def tree_file_hashes(path):
    return {str(p.relative_to(path)): sha256_file(p) for p in sorted(path.rglob("*")) if p.is_file()}


def skipped_map(reply):
    return {str(s.get("seed")): s.get("error") for s in (reply.get("skipped") or [])}


# ---------------------------------------------------------------------------------------------------------------------
# R5's own measures: the spine width and the hub's share of net area


def spine_and_share(plan_dir, m):
    """The spine width (the shorter side of the largest rectangle of the plan's `living` space, mm) and the hub's share of net
    area."""
    by_id, rects, _ = plan_geometry(plan_dir)
    living = [rid for rid, n in by_id.items() if n.get("room_type") == "living"]
    width = None
    if len(living) == 1 and rects.get(living[0]):
        x0, y0, x1, y1 = max(rects[living[0]], key=lambda r: (r[2] - r[0]) * (r[3] - r[1]))
        width = min(x1 - x0, y1 - y0)
    hub = by_id.get(m["hub_id"]) or {}
    share = float(hub.get("area_m2", 0.0)) / m["net_area_m2"] if m["net_area_m2"] > 0 else 1.0
    return width, share


def sample_params(seed):
    return 6 + (seed % 5), ("jogged" if seed % 2 == 1 else "aligned"), ("on" if seed % 3 == 0 else "off")


def plan_cmd(source, shape, seed, out_dir, rooms=None):
    r, interior, bumps = sample_params(seed)
    return [str(BIN), "generate"] + source + [
        "--seed",
        str(seed),
        "--rooms",
        str(rooms if rooms is not None else r),
        "--rooms-tol",
        "0",
        "--shape",
        shape,
        "--interior",
        interior,
        "--bumps",
        bumps,
        "--gridlines",
        "off",
        "--out",
        str(out_dir),
    ]


def sample_cmd(shape, seed, out_dir):
    return plan_cmd(["--archetype", FAMILY_ID], shape, seed, out_dir)


# ---------------------------------------------------------------------------------------------------------------------
# The look report: R4's form (every run of the sample, four PNGs of each outline that has them, eight of l_shape, the room kinds
# that fill the L's wing), with each plan's spine width and the hub's share of net area among its numbers


def write_look_report(look_dir, results, built_by_shape, png_map, summary_obj, area_obj):
    if look_dir.exists():
        shutil.rmtree(look_dir)
    (look_dir / "png").mkdir(parents=True, exist_ok=True)
    for rel_png, src_png in png_map.items():
        dst = look_dir / rel_png
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_png, dst)

    runs_json = []
    for r in results:
        entry = {
            "shape": r["shape"],
            "seed": r["seed"],
            "rooms": r["rooms"],
            "interior": r["interior"],
            "bumps": r["bumps"],
            "built": r["built"],
            "error": r["error"],
        }
        if r["built"]:
            m = r["metrics"]
            entry.update(
                {
                    "spine_width_mm": r["spine_width_mm"],
                    "hub_share": round(r["hub_share"], 4),
                    "hub_id": m["hub_id"],
                    "hub_kind": m["hub_kind"],
                    "hub_role": m["hub_role"],
                    "lived_in": m["lived_in"],
                    "hub_reach": round(m["hub_reach"], 4),
                    "hub_side_ratio": round(m["hub_side_ratio"], 4),
                    "hub_neighbours": m["hub_neighbours"],
                    "hub_outside_wall_m": round(m["hub_outside_wall_m"], 3),
                    "net_area_m2": round(m["net_area_m2"], 2),
                    "gross_area_m2": m["gross_area_m2"],
                    "circulation_share": round(m["circulation_share"], 4),
                    "bath_opens_off": m["bath_opens_off"],
                    "room_kinds": m["kinds"],
                    "room_types": m["room_types"],
                    "png": r.get("png_rel"),
                }
            )
            if r["shape"] == "l_shape":
                entry["wing"] = r.get("wing")
                entry["wing_kinds"] = (r.get("wing") or {}).get("kinds")
        runs_json.append(entry)

    report_doc = {
        "family": FAMILY_ID,
        "slice": "v18-r5-wider-living",
        "generator_version": GV,
        "delivered_outlines": SIX,
        "spine_mm": SPINE_RANGE,
        "summary": summary_obj,
        "area_runs": area_obj,
        "runs": runs_json,
    }
    (look_dir / "report.json").write_text(json.dumps(report_doc, indent=2) + "\n", encoding="utf-8")

    outline_rows = "".join(
        f"<tr><td><code>{html.escape(sh)}</code>{' (delivered)' if sh in SIX else ''}</td><td>{len(built_by_shape.get(sh, []))} / 20</td></tr>"
        for sh in SHAPES
    )
    width_rows = "".join(
        f"<tr><td>{int(w)} mm</td><td>{c}</td></tr>" for w, c in sorted(collections.Counter(summary_obj["widths_mm"]).items())
    )
    area_rows = "".join(
        f"<tr><td><code>--area {a}</code></td><td>{area_obj[str(a)]['built']} / {area_obj[str(a)]['total']}</td>"
        f"<td>{AREA_BASE[a]} on base; at least {AREA_BASE[a] - AREA_LESS}</td></tr>"
        for a in sorted(AREA_BASE)
        if str(a) in area_obj
    )

    def card(r):
        m = r["metrics"]
        w = "unmeasured" if r["spine_width_mm"] is None else f"{r['spine_width_mm']:.0f} mm"
        caption = (
            f"seed {r['seed']} &middot; {r['rooms']} rooms &middot; {html.escape(r['interior'])} &middot; bumps {html.escape(r['bumps'])}"
            f"<br><b>spine width {w}</b> &middot; hub share {r['hub_share']*100:.1f}% of net"
            f"<br>hub=<code>{html.escape(m['hub_id'])}</code> ({html.escape(m['hub_role'])}) &middot; "
            f"reach={m['hub_reach']:.2f} &middot; ratio={m['hub_side_ratio']:.2f} &middot; "
            f"neighbours={m['hub_neighbours']} &middot; outside={m['hub_outside_wall_m']:.2f} m &middot; "
            f"net={m['net_area_m2']:.1f} m&sup2;<br>"
            f"bath opens off: <code>{html.escape(', '.join(m['bath_opens_off']) or 'nothing')}</code> &middot; "
            f"circulation={m['circulation_share']*100:.1f}% of net"
        )
        if r["shape"] == "l_shape" and r.get("wing"):
            caption += f"<br>wing filled by: <code>{html.escape(', '.join(r['wing']['kinds']) or 'nothing')}</code>"
        return (
            f"<figure class='card'><img src='{html.escape(r['png_rel'])}' alt='{html.escape(r['shape'])} seed {r['seed']}'/>"
            f"<figcaption>{caption}</figcaption></figure>"
        )

    sections = []
    for sh in SHAPES:
        items = [r for r in results if r["shape"] == sh and r.get("png_rel")]
        if items:
            sections.append(
                f"<section><h2><code>{html.escape(sh)}</code> ({len(built_by_shape.get(sh, []))}/20 built)</h2>"
                f"<div class='grid'>{''.join(card(r) for r in items)}</div></section>"
            )

    s = summary_obj
    html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>V18 R5 Look Report: {html.escape(FAMILY_ID)}, a wider living room</title>
<style>
  body {{ font-family: system-ui, -apple-system, sans-serif; margin: 24px; color: #1b1f23; background: #fafbfc; }}
  h1, h2 {{ margin: 0 0 12px 0; }}
  table {{ border-collapse: collapse; margin: 12px 0 24px 0; background: #fff; }}
  th, td {{ border: 1px solid #d0d7de; padding: 6px 10px; text-align: left; font-size: 14px; }}
  th {{ background: #f3f4f6; }}
  .tables {{ display: flex; gap: 28px; flex-wrap: wrap; align-items: flex-start; }}
  .grid {{ display: grid; grid-template-columns: repeat(auto-fill, minmax(380px, 1fr)); gap: 16px; margin-bottom: 28px; }}
  .card {{ margin: 0; background: #fff; border: 1px solid #d0d7de; border-radius: 6px; padding: 10px; }}
  .card img {{ width: 100%; height: auto; display: block; border: 1px solid #eaecef; }}
  .card figcaption {{ margin-top: 8px; font-size: 12.5px; line-height: 1.45; color: #24292f; }}
</style>
</head>
<body>
<h1>V18 R5 Look Report: <code>{html.escape(FAMILY_ID)}</code>, <code>living</code> <code>spine_mm</code> {SPINE_RANGE[0]} to {SPINE_RANGE[1]}</h1>
<p>Generator version: <code>{html.escape(GV)}</code> &middot; Sample: {s['built']}/{s['total']} built, {s['refused']} refused;
the six delivered outlines: {s['six_built']}/120.</p>
<div class="tables">
  <table>
    <thead><tr><th>Measure (the sample's built plans)</th><th>Value</th><th>Gate</th></tr></thead>
    <tbody>
      <tr><td>Spine width, least / most</td><td>{s['width_min']:.0f} / {s['width_max']:.0f} mm</td><td>{WIDTH_LO:.0f} to {WIDTH_HI:.0f} mm</td></tr>
      <tr><td>Spine width, 10th to 90th percentile</td><td>{s['width_p10']:.0f} to {s['width_p90']:.0f} mm</td><td>&ge; {WIDTH_SPREAD:.0f} mm apart</td></tr>
      <tr><td>Spine width &ge; {WIDE_AT:.0f} mm</td><td>{s['wide_pct']:.1f}%</td><td>&ge; {WIDE_SHARE*100:.0f}%</td></tr>
      <tr><td>Hub's share of net area, median</td><td>{s['hub_share_median']:.3f}</td><td>&le; {HUB_SHARE_MAX}</td></tr>
      <tr><td>Hub side ratio, median / largest (six outlines)</td><td>{s['six']['ratio_median']:.3f} / {s['six']['ratio_max']:.3f}</td><td>&le; 2.3 median</td></tr>
      <tr><td>Lived-in hub (six outlines)</td><td>{s['six']['lived_in_pct']:.1f}%</td><td>&ge; 95%</td></tr>
      <tr><td>Hub reach, median (six outlines)</td><td>{s['six']['reach_median']:.3f}</td><td>&ge; 0.70</td></tr>
      <tr><td>Median net area (six outlines)</td><td>{s['six']['net_area_median_m2']:.1f} m&sup2;</td><td>70 &ndash; 130 m&sup2;</td></tr>
    </tbody>
  </table>
  <table>
    <thead><tr><th>Spine width</th><th>Plans</th></tr></thead>
    <tbody>{width_rows}</tbody>
  </table>
  <table>
    <thead><tr><th>Outline</th><th>Sample</th></tr></thead>
    <tbody>{outline_rows}</tbody>
  </table>
  <table>
    <thead><tr><th>Six outlines, seeds 1&ndash;20</th><th>Built</th><th>Gate</th></tr></thead>
    <tbody>{area_rows}</tbody>
  </table>
</div>
{''.join(sections)}
</body>
</html>
"""
    (look_dir / "index.html").write_text(html_doc, encoding="utf-8")
    keep_look_copy(look_dir)


# =====================================================================================================================
# 1. Release build with the fixed generator version (the same command in both modes)
build = run_cmd(
    ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
    cwd=ROOT,
    env={"BIMCRAFT_GENERATOR_VERSION": GV},
)
ALL_LATER = [
    "r5_spec_approval",
    "r5_family_file",
    "r5_no_other_family_has_spine_mm",
    "r5_docs",
    "r5_spine_mm_accepted",
    "r5_spine_mm_refused_when_wrong",
    "r5_spine_mm_draws_in_100mm_steps",
    "r5_generate_pin",
    "r5_sample_builds",
    "r5_sample_rooms",
    "r5_sample_links",
    "r5_sample_look",
    "r5_room_side_ratio",
    "r5_spine_spread",
    "r5_hub_share",
    "r5_area_runs",
    "r5_sample_determinism_20",
    "r5_look_report",
    "r5_rust_test_spine_mm",
    "r5_residential_floor_200",
    "r5_rerun_100_determinism",
    "repo_cargo_fmt",
    "repo_cargo_clippy",
    "repo_test_generate",
    "repo_test_cli",
    "previous_check_v18_r4_apartment_l_shape",
]
FULL_ONLY = {"r5_residential_floor_200", "r5_rerun_100_determinism", "previous_check_v18_r4_apartment_l_shape"}
print(f"MODE {MODE}: {'fast part; ' + ', '.join(sorted(FULL_ONLY)) + ' skipped' if FAST else 'everything'}", flush=True)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    tail = (build.stderr or build.stdout or "").strip().splitlines()[-8:]
    report("FAIL", "release_build", f"cargo build --release --locked -p bimcraft-cli failed (rc={build.returncode}): {' | '.join(tail)}")
    skip_all(ALL_LATER, "release build failed")
    finish()
report("PASS", "release_build", f"built {BIN} with BIMCRAFT_GENERATOR_VERSION={GV}")

# 2. R5's approval line in its section
spec_errs = []
if not SPEC_FILE.is_file():
    spec_errs.append(f"missing {SPEC_FILE.relative_to(ROOT)}")
else:
    spec_text = SPEC_FILE.read_text(encoding="utf-8") + "\n## \n"
    m = re.search(r"^## R5 Wider Living Room\s*$(.*?)(?=^## )", spec_text, re.MULTILINE | re.DOTALL)
    if not m:
        spec_errs.append("spec has no `## R5 Wider Living Room` section")
    elif R5_APPROVAL_LINE not in m.group(1):
        spec_errs.append(f"the `R5 Wider Living Room` section lacks the approval line {R5_APPROVAL_LINE!r}")
if spec_errs:
    report("FAIL", "r5_spec_approval", "; ".join(spec_errs))
else:
    report("PASS", "r5_spec_approval", "the R5 section holds its approval line")


def is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


# 3. The family file: `living` has spine_mm [3800, 5000], both spine room types a least side of 3800, the field only on the spine,
# R4's room types, ratios and outlines kept, and a note that says the widths are the project's own
R3_RATIOS = {
    "entry": 3.0,
    "living": None,
    "dining": None,
    "kitchen": 2.5,
    "bedroom": 1.8,
    "lobby": 4.0,
    "bath": 3.0,
    "ensuite": 3.0,
    "storage": 6.0,
    "laundry": 3.2,
}
fam_errs = []
fam = None
RATIOS = dict(R3_RATIOS)
if not FAMILY_FILE.is_file():
    fam_errs.append(f"missing {FAMILY_FILE.relative_to(ROOT)}")
else:
    try:
        fam = json.loads(FAMILY_FILE.read_text(encoding="utf-8"))
    except Exception as exc:
        fam_errs.append(f"invalid JSON in {FAMILY_FILE.name}: {exc}")
if isinstance(fam, dict) and not isinstance(fam.get("rooms"), dict):
    fam_errs.append("rooms must be an object")
    fam = None
if isinstance(fam, dict):
    rooms_obj = fam["rooms"]
    if set(rooms_obj) != set(EXPECTED_ROOMS):
        fam_errs.append(
            f"room types changed (missing={sorted(set(EXPECTED_ROOMS) - set(rooms_obj))}, extra={sorted(set(rooms_obj) - set(EXPECTED_ROOMS))})"
        )
    for t, rdef in sorted(rooms_obj.items()):
        if not isinstance(rdef, dict):
            fam_errs.append(f"rooms.{t} is not an object")
            continue
        if t in EXPECTED_ROOMS and rdef.get("kind") != EXPECTED_ROOMS[t]["kind"]:
            fam_errs.append(f"rooms.{t}.kind={rdef.get('kind')!r} != {EXPECTED_ROOMS[t]['kind']!r}")
        if "spine_mm" in rdef and rdef.get("place") != "spine":
            fam_errs.append(f"rooms.{t} has spine_mm but its place is {rdef.get('place')!r}, not spine")
        r = rdef.get("max_side_ratio")
        RATIOS[t] = r if is_num(r) else None
        was = R3_RATIOS.get(t)
        if t == "kitchen":
            if not is_num(r) or abs(r - KITCHEN_RATIO) > 1e-9:
                fam_errs.append(f"rooms.kitchen.max_side_ratio={r!r} != {KITCHEN_RATIO}")
        elif r is None:
            if was is not None:
                fam_errs.append(f"rooms.{t}.max_side_ratio is null: only the spine's types may have no limit")
        elif not is_num(r):
            fam_errs.append(f"rooms.{t}.max_side_ratio={r!r} is not a number")
        elif r > 3.5 + 1e-9 and (was is None or r > was + 1e-9):
            fam_errs.append(f"rooms.{t}.max_side_ratio={r} > 3.5 (R3 had {was}), against R4's ratio rule")
    liv = rooms_obj.get("living") if isinstance(rooms_obj.get("living"), dict) else {}
    din = rooms_obj.get("dining") if isinstance(rooms_obj.get("dining"), dict) else {}
    if liv.get("place") != "spine" or din.get("place") != "spine":
        fam_errs.append(f"living and dining must stay on the spine (places {liv.get('place')!r}, {din.get('place')!r})")
    sm = liv.get("spine_mm")
    if not (isinstance(sm, list) and len(sm) == 2 and all(isinstance(v, int) and not isinstance(v, bool) for v in sm) and sm == SPINE_RANGE):
        fam_errs.append(f"rooms.living.spine_mm={sm!r} != {SPINE_RANGE}")
    for t, rdef in (("living", liv), ("dining", din)):
        if rdef.get("min_side_mm") != SPINE_MIN_SIDE:
            fam_errs.append(f"rooms.{t}.min_side_mm={rdef.get('min_side_mm')!r} != {SPINE_MIN_SIDE}")
    dv = fam.get("deliver") if isinstance(fam.get("deliver"), dict) else {}
    shp = dv.get("shapes")
    if not isinstance(shp, list) or len(shp) != len(set(map(str, shp))) or set(shp) != set(SIX):
        fam_errs.append(f"deliver.shapes={shp!r} must be the six outlines {SIX}, none twice")
    if dv.get("rooms") != [6, 10]:
        fam_errs.append(f"deliver.rooms={dv.get('rooms')!r} != [6, 10]")
    rev = fam.get("review") if isinstance(fam.get("review"), dict) else {}
    if rev.get("status") != "reviewed":
        fam_errs.append(f"review.status={rev.get('status')!r} != 'reviewed'")
    note = rev.get("note") if isinstance(rev.get("note"), str) else ""
    sentences = re.split(r"(?<=[.;:])\s+", note.lower())
    if not any(re.search(r"\bwid(th|e|er|ths)\b", s_) and "own" in s_ for s_ in sentences):
        fam_errs.append("review.note does not say (in one sentence) that the widths are the project's own choice")
if fam_errs:
    report("FAIL", "r5_family_file", "; ".join(fam_errs[:8]))
else:
    report(
        "PASS",
        "r5_family_file",
        f"living spine_mm {SPINE_RANGE}, living and dining min_side_mm {SPINE_MIN_SIDE}, spine_mm only on the spine; "
        f"R4's room types, kitchen {KITCHEN_RATIO} and ratios kept, deliver.shapes the six; the note says the widths are the project's own",
    )

# 4. No built-in family but the apartment family has spine_mm
other_errs = []
others = sorted(p for p in FAMILIES_DIR.glob("*.json") if p.name not in (FAMILY_FILE.name, SHAPES_FILE.name))
for p in others:
    if '"spine_mm"' in p.read_text(encoding="utf-8"):
        other_errs.append(f"{p.name} has spine_mm")
if len(others) < 9:
    other_errs.append(f"only {len(others)} other built-in family files in {FAMILIES_DIR.relative_to(ROOT)} (the nine before R1 are expected)")
if other_errs:
    report("FAIL", "r5_no_other_family_has_spine_mm", "; ".join(other_errs[:6]))
else:
    report("PASS", "r5_no_other_family_has_spine_mm", f"none of the {len(others)} other built-in families has spine_mm")

# 5. The docs: what spine_mm does, and the apartment paragraph gives the range in place of the 4.2 m least side
doc_errs = []
if not DOCS_FILE.is_file():
    doc_errs.append(f"missing {DOCS_FILE.relative_to(ROOT)}")
else:
    paras = re.split(r"\n\s*\n", DOCS_FILE.read_text(encoding="utf-8"))
    field = [p for p in paras if "`spine_mm`" in p]
    if not field:
        doc_errs.append("no paragraph names `spine_mm`")
    elif not any("attempt" in p.lower() and re.search(r"\bwid(th|e|er|ths)\b", p.lower()) for p in field):
        doc_errs.append("no paragraph naming `spine_mm` says it gives the spine's widths and each attempt draws one")
    apt = " ".join(p for p in paras if "**The apartment family**" in p)
    if not apt:
        doc_errs.append("no `**The apartment family**` paragraph")
    else:
        if re.search(r"4[.,]2\s*m\s+least side", apt):
            doc_errs.append("the apartment paragraph still gives the spine's 4.2 m least side")
        if not any(a in apt and b in apt for a, b in (("3.8", "5.0"), ("3,800", "5,000"), ("3800", "5000"))):
            doc_errs.append("the apartment paragraph does not give the living room's range (3.8 to 5.0 m)")
if doc_errs:
    report("FAIL", "r5_docs", "; ".join(doc_errs))
else:
    report("PASS", "r5_docs", f"{DOCS_FILE.relative_to(ROOT)} says what spine_mm does, and the apartment paragraph gives the range")

# 6 to 8. spine_mm from outside, through --family-file on copies of the apartment family
fam_dir = WORK / "families"
fam_dir.mkdir(parents=True, exist_ok=True)


def family_copy(mutate):
    d = copy.deepcopy(fam)
    for rdef in d["rooms"].values():
        if isinstance(rdef, dict):
            rdef.pop("spine_mm", None)
            if rdef.get("place") == "spine":
                rdef["min_side_mm"] = SPINE_MIN_SIDE
    mutate(d)
    return d


def set_on(t, v):
    def f(d):
        d["rooms"][t]["spine_mm"] = v

    return f


def set_min(t, v):
    def f(d):
        d["rooms"][t]["min_side_mm"] = v

    return f


def both(*fs):
    def f(d):
        for g in fs:
            g(d)

    return f


def write_copy(name, mutate):
    (fam_dir / f"{name}.json").write_text(json.dumps(family_copy(mutate), indent=1) + "\n", encoding="utf-8")


def run_copy(name, shape="bar", seed=1, rooms=8):
    fp = fam_dir / f"{name}.json"
    out = WORK / "family-runs" / f"{name}-{shape}-s{seed:02d}"
    p = run_cmd(plan_cmd(["--family-file", str(fp)], shape, seed, out, rooms=rooms), cwd=ROOT)
    return p, out


GOOD = [
    ("good-living-3800-5000", set_on("living", [3800, 5000])),
    ("good-living-3800-12000", set_on("living", [3800, 12000])),
    ("good-living-and-dining", both(set_on("living", [3800, 5000]), set_on("dining", [3800, 4600]))),
]
BAD_NAMED = [
    ("bad-on-kitchen", set_on("kitchen", [3800, 5000])),
    ("bad-on-entry", set_on("entry", [3800, 5000])),
    ("bad-most-before-least", set_on("living", [5000, 3800])),
    ("bad-least-not-100", set_on("living", [3850, 5000])),
    ("bad-most-not-100", set_on("living", [3800, 4950])),
    ("bad-below-own-min-side", set_on("living", [3700, 5000])),
    ("bad-below-dining-min-side", both(set_min("dining", 4000), set_on("living", [3800, 5000]))),
    ("bad-above-12000", set_on("living", [3800, 12100])),
]
BAD_TYPED = [
    ("bad-one-number", set_on("living", [3800])),
    ("bad-three-numbers", set_on("living", [3800, 4400, 5000])),
    ("bad-strings", set_on("living", ["3800", "5000"])),
    ("bad-fraction", set_on("living", [3800.5, 5000])),
    ("bad-not-a-list", set_on("living", 4400)),
    ("bad-negative", set_on("living", [-100, 5000])),
]
FIELD_GATES = ["r5_spine_mm_accepted", "r5_spine_mm_refused_when_wrong", "r5_spine_mm_draws_in_100mm_steps"]
PROBE = ("probe-4400-4500", both(set_on("living", [4400, 4500]), set_on("dining", [4400, 4500])))
if not isinstance(fam, dict):
    skip_all(FIELD_GATES, "no readable family file to copy")
else:
    for name, mut in GOOD + BAD_NAMED + BAD_TYPED + [PROBE]:
        write_copy(name, mut)

    # 6. Right spine_mm: not refused as invalid_family (built, or refused as unplaceable), seeds 1 to 3
    good_tasks = [(name, seed) for name, _ in GOOD for seed in (1, 2, 3)]

    def run_good(task):
        name, seed = task
        p, out = run_copy(name, seed=seed)
        if p.returncode == 0:
            files = {q.name for q in out.iterdir() if q.is_file()} if out.is_dir() else set()
            return None if files == EXPECTED_GEN_FILES else f"{name}/s{seed}: built but wrote {sorted(files)}"
        code, msg = err_code(p)
        return None if code in UNPLACEABLE else f"{name}/s{seed}: refused {code} ({msg[:140]})"

    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        good_errs = [e for e in ex.map(run_good, good_tasks) if e]
    if good_errs:
        report("FAIL", "r5_spine_mm_accepted", f"{len(good_errs)} of {len(good_tasks)} runs: " + "; ".join(good_errs[:4]))
    else:
        report("PASS", "r5_spine_mm_accepted", f"{', '.join(n for n, _ in GOOD)}: built or refused as unplaceable on seeds 1 to 3, never invalid_family")

    # 7. Wrong spine_mm: refused with invalid_family when the family is read, not as an unknown field, and naming spine_mm
    def run_bad(task):
        name, named = task
        p, out = run_copy(name)
        if p.returncode == 0:
            return f"{name}: built"
        code, msg = err_code(p)
        errs = []
        if code != "invalid_family":
            errs.append(f"{name}: refused {code!r}, not invalid_family ({msg[:100]})")
        elif "unknown field" in msg:
            errs.append(f"{name}: refused as an unknown field ({msg[:100]})")
        elif named and "spine_mm" not in msg:
            errs.append(f"{name}: the error does not name spine_mm ({msg[:120]})")
        if out.exists() and any(out.iterdir()):
            errs.append(f"{name}: wrote files though refused")
        return "; ".join(errs) or None

    bad_tasks = [(n, True) for n, _ in BAD_NAMED] + [(n, False) for n, _ in BAD_TYPED]
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        bad_errs = [e for e in ex.map(run_bad, bad_tasks) if e]
    if bad_errs:
        report("FAIL", "r5_spine_mm_refused_when_wrong", f"{len(bad_errs)} of {len(bad_tasks)}: " + "; ".join(bad_errs[:4]))
    else:
        report("PASS", "r5_spine_mm_refused_when_wrong", f"{len(bad_tasks)} wrong copies refused with invalid_family, the {len(BAD_NAMED)} not about types naming spine_mm")

    # 8. spine_mm [4400, 4500] on both spine room types: on bar, seeds 1 to 20, at most two living widths, 100 mm apart
    def run_probe(seed):
        p, out = run_copy(PROBE[0], seed=seed, rooms=None)
        if p.returncode != 0:
            code, msg = err_code(p)
            return seed, None, (None if code in UNPLACEABLE else f"s{seed}: refused {code} ({msg[:100]})")
        try:
            m = measure_plan(out)
            w, _ = spine_and_share(out, m)
        except Exception as exc:
            return seed, None, f"s{seed}: failed measuring: {exc}"
        return seed, w, (None if w is not None else f"s{seed}: no living room to measure")

    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        probe_res = list(ex.map(run_probe, range(1, 21)))
    pr_errs = [e for _, _, e in probe_res if e]
    pw = sorted({round(w) for _, w, _ in probe_res if w is not None})
    n_pb = sum(1 for _, w, _ in probe_res if w is not None)
    if n_pb < 15:
        pr_errs.append(f"only {n_pb}/20 built")
    if len(pw) > 2 or (len(pw) == 2 and pw[1] - pw[0] != 100):
        pr_errs.append(f"living widths {pw} mm: a range of two 100 mm steps draws at most two widths, 100 mm apart")
    if pr_errs:
        report("FAIL", "r5_spine_mm_draws_in_100mm_steps", "; ".join(pr_errs[:4]))
    else:
        report("PASS", "r5_spine_mm_draws_in_100mm_steps", f"spine_mm [4400, 4500] on bar: {n_pb}/20 built, living widths {pw} mm")

# 9. The generate pin of rule 4 (the nine families before R1, R1's hashes)
gen_errs = []
pins = None
if not R1_PINS_FILE.is_file():
    gen_errs.append(f"missing base pins file {R1_PINS_FILE.relative_to(ROOT)}")
else:
    pins = json.loads(R1_PINS_FILE.read_text(encoding="utf-8"))
    if pins.get("generator_version") != GV:
        gen_errs.append(f"pins generator_version={pins.get('generator_version')!r} != {GV!r}")
    gen_fams = sorted({e["archetype"] for e in pins["generate"]})
    if FAMILY_ID in gen_fams or len(gen_fams) != 9:
        gen_errs.append(f"generate pin must cover the nine families before R1, got {gen_fams}")
    gen_pin_root = WORK / "pin-generate"
    gen_pin_root.mkdir(parents=True, exist_ok=True)

    def check_gen_pin(entry):
        fam_n, rooms, seed = entry["archetype"], entry["rooms"], entry["seed"]
        out_d = gen_pin_root / f"{fam_n}-r{rooms}-s{seed}"
        p = run_cmd(
            [str(BIN), "generate", "--archetype", fam_n, "--seed", str(seed), "--rooms", str(rooms), "--rooms-tol", "0", "--out", str(out_d)],
            cwd=ROOT,
        )
        if entry["status"] == "ok":
            if p.returncode != 0:
                return f"gen-pin {fam_n}/r{rooms}/s{seed}: exited {p.returncode} (base was ok)"
            got = dir_file_hashes(out_d)
            if got != entry["files"]:
                return f"gen-pin {fam_n}/r{rooms}/s{seed}: SHA-256 drift on {sorted(k for k in set(got) | set(entry['files']) if got.get(k) != entry['files'].get(k))}"
        elif p.returncode == 0:
            return f"gen-pin {fam_n}/r{rooms}/s{seed}: succeeded (base refused {entry['error']})"
        return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        gen_errs.extend(e for e in ex.map(check_gen_pin, pins["generate"]) if e)
if gen_errs:
    report("FAIL", "r5_generate_pin", "; ".join(gen_errs[:6]))
else:
    report("PASS", "r5_generate_pin", f"all {len(pins['generate'])} generate pins of the nine families before R1 match base")

# 10. The sample (180 runs) without --unreviewed
sample_root = WORK / "sample"
sample_root.mkdir(parents=True, exist_ok=True)


def run_sample_one(task):
    shape, seed = task
    rooms, interior, bumps = sample_params(seed)
    out_dir = sample_root / f"{shape}-s{seed:02d}"
    p = run_cmd(sample_cmd(shape, seed, out_dir), cwd=ROOT)
    rec = {
        "shape": shape,
        "seed": seed,
        "rooms": rooms,
        "interior": interior,
        "bumps": bumps,
        "out_dir": out_dir,
        "built": False,
        "error": None,
        "hard_error": None,
        "metrics": None,
        "ratio_errors": [],
        "spine_width_mm": None,
        "hub_share": None,
        "wing": None,
    }
    if p.returncode != 0:
        code, raw = err_code(p)
        rec["error"] = code
        if code not in UNPLACEABLE:
            rec["hard_error"] = f"{shape}/s{seed}: unexpected refusal code {code!r} ({raw[:100]})"
        if out_dir.exists() and any(out_dir.iterdir()):
            rec["hard_error"] = f"{shape}/s{seed}: wrote files despite refusal"
        return rec
    try:
        got_files = {fp.name for fp in out_dir.iterdir() if fp.is_file()}
        if got_files != EXPECTED_GEN_FILES:
            rec["hard_error"] = f"{shape}/s{seed}: missing expected files {sorted(EXPECTED_GEN_FILES - got_files)}"
            return rec
        m = measure_plan(out_dir)
        if m["report_fail"] != 0:
            rec["hard_error"] = f"{shape}/s{seed}: report.json summary.fail={m['report_fail']}"
            return rec
        if m["family_review"] != "reviewed":
            rec["hard_error"] = f"{shape}/s{seed}: manifest family_review={m['family_review']!r} != 'reviewed'"
            return rec
        rec["built"] = True
        rec["metrics"] = m
        rec["spine_width_mm"], rec["hub_share"] = spine_and_share(out_dir, m)
        rec["ratio_errors"] = ratio_errors(f"{shape}/s{seed}", out_dir, RATIOS)
        if shape == "l_shape":
            rec["wing"], _ = wing_of(out_dir)
    except Exception as exc:
        rec["hard_error"] = f"{shape}/s{seed}: failed measuring output: {exc}"
    return rec


with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
    sample_results = list(ex.map(run_sample_one, [(sh, s) for sh in SHAPES for s in range(1, 21)]))

built_runs = [r for r in sample_results if r["built"]]
refused_runs = [r for r in sample_results if not r["built"]]
built_by_shape = collections.defaultdict(list)
for r in built_runs:
    built_by_shape[r["shape"]].append(r)
n_built = len(built_runs)
six_runs = [r for r in built_runs if r["shape"] in SIX]
l_runs = built_by_shape["l_shape"]
per_sh = ", ".join(f"{sh}:{len(built_by_shape[sh])}" for sh in SHAPES)

# 10a. Every run built or refused as unplaceable; each of the six outlines at 18 or more of its 20
build_errs = [r["hard_error"] for r in sample_results if r["hard_error"]][:4]
thin = [f"{sh}:{len(built_by_shape[sh])}" for sh in SIX if len(built_by_shape[sh]) < 18]
if thin:
    build_errs.append(f"delivered outline(s) under 18/20: {thin} ({per_sh})")
if build_errs:
    report("FAIL", "r5_sample_builds", "; ".join(build_errs[:6]))
else:
    codes = collections.Counter(r["error"] for r in refused_runs)
    report("PASS", "r5_sample_builds", f"built {n_built}/180, refusals {dict(codes)}; the six outlines {len(six_runs)}/120, each >= 18 ({per_sh})")


# 10b to 10e. R4's gates on rooms, kinds, links, looks and room ratios: on the six outlines together and on l_shape alone
def rooms_gate(runs, opt_min):
    errs = []
    opt = collections.Counter()
    for r in runs:
        m = r["metrics"]
        tag = f"{r['shape']}/s{r['seed']}"
        if m["node_count"] != r["rooms"]:
            errs.append(f"{tag}: got {m['node_count']} rooms != requested {r['rooms']}")
        tc = collections.Counter(m["room_types"])
        kc = collections.Counter(m["kinds"])
        if any(tc[t] != 1 for t in ("entry", "living", "kitchen", "lobby", "bath")) or tc["bedroom"] < 1:
            errs.append(f"{tag}: bad room types {dict(tc)}")
        unknown = sorted(set(tc) - set(EXPECTED_ROOMS))
        if unknown:
            errs.append(f"{tag}: room types the family does not have {unknown}")
        for t in tc:
            exp = EXPECTED_ROOMS.get(t)
            if exp and any(m["kind_of"][nid] != exp["kind"] for nid, tt in m["type_of"].items() if tt == t):
                errs.append(f"{tag}: a {t} room is not of kind {exp['kind']}")
        if kc["corridor"] > 0 or kc["balcony"] > 0:
            errs.append(f"{tag}: unexpected corridor/balcony {dict(kc)}")
        for t in OPTIONAL_TYPES:
            opt[t] += tc[t] > 0
    for t in OPTIONAL_TYPES:
        if opt[t] < opt_min:
            errs.append(f"{t} appeared in only {opt[t]} built plans (< {opt_min})")
    if not runs:
        errs.append("no built plans")
    return errs, opt


def look_gate(runs):
    errs = []
    s = {
        "plans": len(runs),
        "lived_in_pct": 0.0,
        "reach_median": 0.0,
        "reach_ge_05_pct": 0.0,
        "ratio_median": 0.0,
        "ratio_max": 0.0,
        "ratio_le_35_pct": 0.0,
        "neighbours_ge_4_pct": 0.0,
        "outside_ge_3m_pct": 0.0,
        "net_area_median_m2": 0.0,
        "circulation_median": 0.0,
        "circulation_max": 0.0,
    }
    n = len(runs)
    if n == 0:
        return ["no built plans"], s
    ms = [r["metrics"] for r in runs]
    lived = sum(1 for m in ms if m["lived_in"]) / n
    reaches = [m["hub_reach"] for m in ms]
    reach_med = statistics.median(reaches)
    reach_ge_05 = sum(1 for x in reaches if x >= 0.5 - 1e-9) / n
    ratios = [m["hub_side_ratio"] for m in ms]
    ratio_med = statistics.median(ratios)
    ratio_le_35 = sum(1 for x in ratios if x <= 3.5 + 1e-9) / n
    nbs = sum(1 for m in ms if m["hub_neighbours"] >= 4) / n
    out3 = sum(1 for m in ms if m["hub_outside_wall_m"] >= 3.0 - 1e-9) / n
    net_med = statistics.median(m["net_area_m2"] for m in ms)
    circs = [m["circulation_share"] for m in ms]
    circ_med = statistics.median(circs)
    circ_max = max(circs)
    if lived < 0.95:
        errs.append(f"lived-in hub={lived*100:.1f}% < 95%")
    if reach_med < 0.70 - 1e-9:
        errs.append(f"median hub reach={reach_med:.3f} < 0.70")
    if reach_ge_05 < 0.95:
        errs.append(f"hub reach >= 0.5 on {reach_ge_05*100:.1f}% < 95%")
    if ratio_med > 2.3:
        errs.append(f"median hub side ratio={ratio_med:.3f} > 2.3")
    if ratio_le_35 < 0.90:
        errs.append(f"hub side ratio <= 3.5 on {ratio_le_35*100:.1f}% < 90%")
    if nbs < 0.90:
        errs.append(f"hub neighbours >= 4 on {nbs*100:.1f}% < 90%")
    if out3 < 0.95:
        errs.append(f"hub outside wall >= 3 m on {out3*100:.1f}% < 95%")
    if not (70.0 <= net_med <= 130.0):
        errs.append(f"median net area={net_med:.2f} m2 outside [70, 130]")
    if circ_med > 0.15 + 1e-9:
        errs.append(f"median circulation share={circ_med:.3f} > 0.15")
    if circ_max > 0.25 + 1e-9:
        worst = max(runs, key=lambda r: r["metrics"]["circulation_share"])
        errs.append(f"circulation share {circ_max:.3f} > 0.25 ({worst['shape']}/s{worst['seed']})")
    s.update(
        {
            "lived_in_pct": round(lived * 100.0, 2),
            "reach_median": round(reach_med, 4),
            "reach_ge_05_pct": round(reach_ge_05 * 100.0, 2),
            "ratio_median": round(ratio_med, 4),
            "ratio_max": round(max(ratios), 4),
            "ratio_le_35_pct": round(ratio_le_35 * 100.0, 2),
            "neighbours_ge_4_pct": round(nbs * 100.0, 2),
            "outside_ge_3m_pct": round(out3 * 100.0, 2),
            "net_area_median_m2": round(net_med, 2),
            "circulation_median": round(circ_med, 4),
            "circulation_max": round(circ_max, 4),
        }
    )
    return errs, s


SUBSETS = (("six outlines", six_runs, OPT_MIN_SIX), ("l_shape", l_runs, OPT_MIN_L))

room_errs = []
room_notes = []
for label, runs, opt_min in SUBSETS:
    e, opt = rooms_gate(runs, opt_min)
    room_errs.extend(f"{label}: {x}" for x in e)
    room_notes.append(f"{label} ({len(runs)} plans): " + ", ".join(f"{t} {opt[t]}" for t in OPTIONAL_TYPES))
if room_errs:
    report("FAIL", "r5_sample_rooms", "; ".join(room_errs[:6]))
else:
    report(
        "PASS",
        "r5_sample_rooms",
        "rooms as asked, one entry/living/kitchen/lobby/bath, a bedroom, kinds as R3's; plans with each optional type: " + "; ".join(room_notes),
    )

link_errs = []
for r in six_runs:
    link_errs.extend(plan_link_errors(f"{r['shape']}/s{r['seed']}", r["metrics"]))
if not six_runs:
    link_errs.append("no built plans on the six outlines")
if not l_runs:
    link_errs.append("no built l_shape plans")
if link_errs:
    report("FAIL", "r5_sample_links", f"{len(link_errs)} link error(s): " + "; ".join(link_errs[:5]))
else:
    report(
        "PASS",
        "r5_sample_links",
        f"{len(six_runs)} plans on the six outlines ({len(l_runs)} on l_shape): no bath-kind room off living or dining; the bath off the lobby "
        "alone, each ensuite off one bedroom; the lobby off living or dining by cased or single, and to the bath",
    )

summary_obj = {
    "total": len(sample_results),
    "built": n_built,
    "refused": len(refused_runs),
    "built_by_shape": {sh: len(built_by_shape[sh]) for sh in SHAPES},
    "six_built": len(six_runs),
}
look_errs = []
for key, (label, runs, _) in zip(("six", "l_shape"), SUBSETS):
    e, s = look_gate(runs)
    summary_obj[key] = s
    look_errs.extend(f"{label}: {x}" for x in e)
if look_errs:
    report("FAIL", "r5_sample_look", "; ".join(look_errs[:6]))
else:
    report(
        "PASS",
        "r5_sample_look",
        "; ".join(
            f"{lab}: lived_in={s['lived_in_pct']:.1f}%, reach_med={s['reach_median']:.3f} (>=0.5 on {s['reach_ge_05_pct']:.1f}%), "
            f"ratio_med={s['ratio_median']:.3f} (<=3.5 on {s['ratio_le_35_pct']:.1f}%), nb>=4={s['neighbours_ge_4_pct']:.1f}%, "
            f"out>=3m={s['outside_ge_3m_pct']:.1f}%, net_med={s['net_area_median_m2']:.1f} m2, circ med={s['circulation_median']:.3f} max={s['circulation_max']:.3f}"
            for lab, s in (("six outlines", summary_obj["six"]), ("l_shape", summary_obj["l_shape"]))
        ),
    )

rat_errs = [e for r in built_runs for e in r["ratio_errors"]]
if not built_runs:
    rat_errs.append("no built plans")
if rat_errs:
    report("FAIL", "r5_room_side_ratio", f"{len(rat_errs)} room(s) too long: " + "; ".join(rat_errs[:5]))
else:
    report("PASS", "r5_room_side_ratio", f"{n_built} built plans: every room's largest rectangle within its type's max_side_ratio")

# 11. The spread: every spine width from 3,800 to 5,600 mm, the 10th to 90th percentile 800 mm or more apart, 25% at 4,800 or more
sp_errs = []
widths = sorted(r["spine_width_mm"] for r in built_runs if r["spine_width_mm"] is not None)
no_w = [f"{r['shape']}/s{r['seed']}" for r in built_runs if r["spine_width_mm"] is None]
if no_w:
    sp_errs.append(f"{len(no_w)} built plan(s) without one living space to measure: {no_w[:4]}")
p10 = percentile(widths, 0.10)
p90 = percentile(widths, 0.90)
wide = (sum(1 for w in widths if w >= WIDE_AT - 1e-6) / len(widths)) if widths else 0.0
summary_obj.update(
    {
        "widths_mm": widths,
        "width_min": widths[0] if widths else 0.0,
        "width_max": widths[-1] if widths else 0.0,
        "width_p10": p10,
        "width_p90": p90,
        "wide_pct": round(wide * 100.0, 2),
    }
)
if not widths:
    sp_errs.append("no built plans")
else:
    out_of = [
        f"{r['shape']}/s{r['seed']}:{r['spine_width_mm']:.0f}"
        for r in built_runs
        if r["spine_width_mm"] is not None and not (WIDTH_LO - 1e-6 <= r["spine_width_mm"] <= WIDTH_HI + 1e-6)
    ]
    if out_of:
        sp_errs.append(f"{len(out_of)} spine width(s) outside {WIDTH_LO:.0f} to {WIDTH_HI:.0f} mm: {out_of[:5]}")
    if p90 - p10 < WIDTH_SPREAD - 1e-6:
        sp_errs.append(f"10th to 90th percentile {p10:.0f} to {p90:.0f} mm, {p90 - p10:.0f} mm apart (< {WIDTH_SPREAD:.0f})")
    if wide < WIDE_SHARE:
        sp_errs.append(f"{wide*100:.1f}% of spine widths at {WIDE_AT:.0f} mm or more (< {WIDE_SHARE*100:.0f}%)")
    steps = sorted({round(w) % 100 for w in widths})
    if len(steps) > 1:
        sp_errs.append(f"spine widths are not whole 100 mm steps from one another (remainders by 100 mm: {steps})")
if sp_errs:
    report("FAIL", "r5_spine_spread", "; ".join(sp_errs[:6]))
else:
    report(
        "PASS",
        "r5_spine_spread",
        f"{len(widths)} plans: {widths[0]:.0f} to {widths[-1]:.0f} mm, p10 {p10:.0f} to p90 {p90:.0f}, {wide*100:.1f}% at {WIDE_AT:.0f} or more; "
        f"{dict(sorted(collections.Counter(round(w) for w in widths).items()))}",
    )

# 12. The hub's median share of net area is at most 0.45
shares = sorted(r["hub_share"] for r in built_runs if r["hub_share"] is not None)
share_med = statistics.median(shares) if shares else 1.0
summary_obj["hub_share_median"] = round(share_med, 4)
if not shares:
    report("FAIL", "r5_hub_share", "no built plans")
elif share_med > HUB_SHARE_MAX + 1e-9:
    report("FAIL", "r5_hub_share", f"the hub's median share of net area is {share_med:.3f} > {HUB_SHARE_MAX}")
else:
    report("PASS", "r5_hub_share", f"the hub's median share of net area is {share_med:.3f} (<= {HUB_SHARE_MAX}) over {len(shares)} plans")

# 13. --area 60, 120 and 180 on the six outlines, seeds 1 to 20: no fewer built than on base less 8 of each 120
area_root = WORK / "area-runs"
area_root.mkdir(parents=True, exist_ok=True)
area_errs = []
base_doc = None
try:
    base_doc = json.loads(AREA_BASE_FILE.read_text(encoding="utf-8"))
    for a, n in AREA_BASE.items():
        got = ((base_doc.get("counts") or {}).get(str(a)) or {}).get("built")
        if got != n:
            area_errs.append(f"{AREA_BASE_FILE.name}: --area {a} base count {got!r} != the {n} recorded on base")
except Exception as exc:
    area_errs.append(f"{AREA_BASE_FILE.relative_to(ROOT)} unreadable: {exc}")


def run_area_one(task):
    area, shape, seed = task
    out_dir = area_root / f"a{area}-{shape}-s{seed:02d}"
    p = run_cmd(
        gen_prefix()
        + ["--seed", str(seed), "--rooms", str(AREA_ROOMS[area](seed)), "--rooms-tol", "0", "--area", str(area), "--shape", shape, "--gridlines", "off", "--out", str(out_dir)],
        cwd=ROOT,
    )
    if p.returncode == 0:
        files = {fp.name for fp in out_dir.iterdir() if fp.is_file()} if out_dir.is_dir() else set()
        if files != EXPECTED_GEN_FILES:
            return task, "built_without_files", f"a{area} {shape}/s{seed}: built but wrote {sorted(files)}"
        return task, "built", None
    code, raw = err_code(p)
    return task, code, (None if code in UNPLACEABLE else f"a{area} {shape}/s{seed}: unexpected refusal {code!r} ({raw[:100]})")


with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
    area_results = list(ex.map(run_area_one, [(a, sh, s) for a in sorted(AREA_BASE) for sh in SIX for s in range(1, 21)]))
area_errs.extend(h for _, _, h in area_results if h)
area_obj = {}
for a in sorted(AREA_BASE):
    res = [(t, o) for t, o, _ in area_results if t[0] == a]
    built = sum(1 for _, o in res if o == "built")
    area_obj[str(a)] = {
        "total": len(res),
        "built": built,
        "base": AREA_BASE[a],
        "outcomes": dict(collections.Counter(o for _, o in res)),
        "built_by_shape": {sh: sum(1 for t, o in res if t[1] == sh and o == "built") for sh in SIX},
    }
    if built < AREA_BASE[a] - AREA_LESS:
        area_errs.append(f"--area {a} built {built}/120 < base {AREA_BASE[a]} less {AREA_LESS} ({area_obj[str(a)]['built_by_shape']})")
if area_errs:
    report("FAIL", "r5_area_runs", "; ".join(area_errs[:6]))
else:
    report(
        "PASS",
        "r5_area_runs",
        "; ".join(f"--area {a}: {area_obj[str(a)]['built']}/120 (base {AREA_BASE[a]})" for a in sorted(AREA_BASE)),
    )

# 14. 20 built plans of the sample, run again, write the same files
det_errs = []
if len(built_runs) < 20:
    det_errs.append(f"only {len(built_runs)} built plans (< 20) to rerun")
else:
    picked = []
    buckets = [list(built_by_shape[sh]) for sh in SHAPES if built_by_shape[sh]]
    while len(picked) < 20 and any(buckets):
        for b in buckets:
            if b and len(picked) < 20:
                picked.append(b.pop(0))
    rerun_root = WORK / "sample-rerun-20"
    rerun_root.mkdir(parents=True, exist_ok=True)

    def rerun_one(r):
        out2 = rerun_root / f"{r['shape']}-s{r['seed']:02d}"
        p = run_cmd(sample_cmd(r["shape"], r["seed"], out2), cwd=ROOT)
        if p.returncode != 0:
            return f"{r['shape']}/s{r['seed']}: rerun exited {p.returncode}"
        h1, h2 = dir_file_hashes(r["out_dir"]), dir_file_hashes(out2)
        if h1 != h2:
            return f"{r['shape']}/s{r['seed']}: file hash mismatch on {sorted(k for k in set(h1) | set(h2) if h1.get(k) != h2.get(k))}"
        return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        det_errs.extend(e for e in ex.map(rerun_one, picked) if e)
if det_errs:
    report("FAIL", "r5_sample_determinism_20", "; ".join(det_errs[:6]))
else:
    report("PASS", "r5_sample_determinism_20", "20/20 built plans reran with identical SHA-256 on every file")

# 15. The look report: R4's form, with each plan's spine width and the hub's share among its numbers
lr_errs = []
png_tasks = []
for sh in SHAPES:
    sh_built = built_by_shape.get(sh, [])
    want = 8 if sh == "l_shape" else 4
    if len(sh_built) >= 4:
        chosen = []
        for idx in [int(round(k * (len(sh_built) - 1) / (want - 1))) for k in range(want)]:
            if sh_built[idx] not in chosen:
                chosen.append(sh_built[idx])
        for r in sh_built:
            if len(chosen) >= want:
                break
            if r not in chosen:
                chosen.append(r)
        png_tasks.extend(chosen[:want])

png_work = WORK / "look-pngs"
png_work.mkdir(parents=True, exist_ok=True)


def render_png(r):
    name = f"{r['shape']}-s{r['seed']:02d}.png"
    dst = png_work / name
    p = run_cmd([str(BIN), "run", "--script", str(r["out_dir"] / "script.bimcraft.txt"), "--save", str(dst)], cwd=ROOT)
    if p.returncode != 0 or not dst.is_file():
        return r, f"png/{name}", None, f"PNG render failed for {r['shape']}/s{r['seed']}: {(p.stderr or p.stdout).strip()[:120]}"
    data = dst.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n") or len(data) < 10240:
        return r, f"png/{name}", None, f"PNG invalid/small for {r['shape']}/s{r['seed']} ({len(data)} bytes)"
    return r, f"png/{name}", dst, None


png_map = {}
with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
    for r, rel, dst, err in ex.map(render_png, png_tasks):
        if err:
            lr_errs.append(err)
        else:
            r["png_rel"] = rel
            png_map[rel] = dst
try:
    write_look_report(LOOK_DIR, sample_results, built_by_shape, png_map, summary_obj, area_obj)
except Exception as exc:
    lr_errs.append(f"writing the look report failed: {exc}")
if not (LOOK_DIR / "report.json").is_file() or not (LOOK_DIR / "index.html").is_file():
    lr_errs.append(f"failed writing look report in {LOOK_DIR.relative_to(ROOT)}")
else:
    try:
        doc = json.loads((LOOK_DIR / "report.json").read_text(encoding="utf-8"))
        runs = doc.get("runs") or []
        if len(runs) != 180:
            lr_errs.append(f"report.json holds {len(runs)} runs, not 180")
        if any(x.get("built") and not is_num(x.get("spine_width_mm")) for x in runs):
            lr_errs.append("report.json lacks the spine width of a built plan")
        if any(x.get("built") and ("bath_opens_off" not in x or "circulation_share" not in x or "hub_share" not in x) for x in runs):
            lr_errs.append("report.json lacks bath_opens_off, circulation_share or hub_share for a built plan")
        if any(not x.get("built") and not x.get("error") for x in runs):
            lr_errs.append("report.json has a refused run without its refusal code")
    except Exception as exc:
        lr_errs.append(f"report.json unreadable: {exc}")
    if "spine width" not in (LOOK_DIR / "index.html").read_text(encoding="utf-8"):
        lr_errs.append("index.html does not give the plans' spine widths")
    for sh in SHAPES:
        want = 8 if sh == "l_shape" else 4
        have = sum(1 for k in png_map if k.startswith(f"png/{sh}-"))
        if len(built_by_shape.get(sh, [])) >= want and have < want:
            lr_errs.append(f"{have} PNGs of {sh} (< {want})")
if lr_errs:
    report("FAIL", "r5_look_report", "; ".join(lr_errs[:6]))
else:
    report("PASS", "r5_look_report", f"{len(png_map)} PNGs + report.json (180 runs, each built plan's spine width) + index.html in {LOOK_DIR.relative_to(ROOT)}/")
LOOK_BACKUP = WORK / "look-report-r5"
if LOOK_DIR.is_dir():
    shutil.copytree(LOOK_DIR, LOOK_BACKUP)

# 16. The Rust test whose name holds `spine_mm`: passes, and its file reads two toy families of testdata/shape-graph/, one with
# the field on a spine room type and one without
rt_p = run_cmd(["cargo", "test", "--locked", "-p", "bimcraft-core", "spine_mm"], cwd=ROOT)
rt_out = (rt_p.stdout or "") + "\n" + (rt_p.stderr or "")
matched_tests = re.findall(r"^test\s+(\S*spine_mm\S*)\s+\.\.\.\s+ok$", rt_out, re.MULTILINE)
ok_names = {t.rsplit("::", 1)[-1] for t in matched_tests}
toy = {}
for p in sorted(TESTDATA_DIR.glob("*.json")) if TESTDATA_DIR.is_dir() else []:
    try:
        d = json.loads(p.read_text(encoding="utf-8"))
        rooms_d = d.get("rooms") if isinstance(d, dict) else None
        if not isinstance(rooms_d, dict):
            continue
        with_f = any(isinstance(v, dict) and v.get("place") == "spine" and "spine_mm" in v for v in rooms_d.values())
        any_f = any(isinstance(v, dict) and "spine_mm" in v for v in rooms_d.values())
        toy[p.name] = "with" if with_f else ("without" if not any_f else "other")
    except Exception:
        continue
reads = collections.defaultdict(set)
for path in sorted((ROOT / "crates" / "core" / "src").rglob("*.rs")):
    try:
        text = path.read_text(encoding="utf-8")
    except Exception:
        continue
    names = set(re.findall(r"^\s*(?:pub\s+)?fn\s+(\w*spine_mm\w*)\s*\(", text, re.MULTILINE))
    named = {n for n in toy if n in text}
    for n in names & ok_names:
        reads[n] |= named
good_tests = sorted(n for n, fs in reads.items() if any(toy[f] == "with" for f in fs) and any(toy[f] == "without" for f in fs))
if rt_p.returncode != 0 or not matched_tests:
    tail = rt_out.strip().splitlines()[-6:]
    report("FAIL", "r5_rust_test_spine_mm", f"rc={rt_p.returncode}, matched={matched_tests}: {' | '.join(tail)}")
elif not good_tests:
    report(
        "FAIL",
        "r5_rust_test_spine_mm",
        f"no passing *spine_mm* test's file names a toy family of {TESTDATA_DIR.relative_to(ROOT)} with spine_mm on a spine room type "
        f"and one without; passing: {sorted(ok_names)}, toy families: {toy}",
    )
else:
    report("PASS", "r5_rust_test_spine_mm", f"{len(matched_tests)} *spine_mm* test(s) passed; reading toy families with and without the field: {', '.join(good_tests)}")

# 17. The G3 floor for the family, in a residential batch holding >= 200 of its seeds (full mode)
if FAST:
    fast_skip("r5_residential_floor_200")
else:
    b_errs = []
    b_note = ""
    BATCH = deliver({"schema_version": 2, "batches": [{"first_seed": 9800000, "count": 520, "building_types": ["residential"]}]}, "r5-residential-520")
    if BATCH["error"]:
        b_errs.append(BATCH["error"])
    else:
        fbf = BATCH["reply"].get("failure_by_family")
        fe = fbf.get(FAMILY_ID) if isinstance(fbf, dict) else None
        rows = [r for r in BATCH["rows"] if r.get("archetype") == FAMILY_ID]
        n = len(rows)
        if not isinstance(fe, dict):
            b_errs.append(f"the reply's failure_by_family has no entry for {FAMILY_ID}")
        else:
            req, skp, fr = fe.get("requested", 0), fe.get("skipped", 0), fe.get("failure_rate", 1.0)
            if not isinstance(req, int) or req < 200:
                b_errs.append(f"the batch holds {req} {FAMILY_ID} seeds (< 200)")
            elif skp / req > 0.15 or fr > 0.15:
                b_errs.append(f"{FAMILY_ID} refused on {skp}/{req} ({fr}) > 15% by failure_by_family")
            if fe.get("delivered") != n:
                b_errs.append(f"failure_by_family delivered={fe.get('delivered')} != {n} manifest rows")
        sh_counts = collections.Counter(r.get("shape") for r in rows)
        bad = {sh: c for sh, c in sh_counts.items() if sh not in SIX}
        if bad:
            b_errs.append(f"{FAMILY_ID} rows outside the six outlines: {bad}")
        if n:
            dup = (n - len({r["layout"] for r in rows})) / n
            if dup > 0.05:
                b_errs.append(f"{FAMILY_ID} rows repeat a layout at {dup*100:.2f}% > 5%")
            rooms_vals = sorted(int(r["rooms"]) for r in rows)
            spread = percentile(rooms_vals, 0.90) - percentile(rooms_vals, 0.10)
            if spread < 2.0:
                b_errs.append(f"{FAMILY_ID} rooms p90-p10={spread:.2f} < 2")
            with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
                decoded = list(ex.map(lambda r: analyze_dwg(r, BATCH["dir"] / r["file"]), rows))
            hard = [e for dres in decoded for e in dres["hard_errors"]]
            if hard:
                b_errs.extend(hard[:3])
            ok = sum(1 for dres in decoded if not dres["hard_errors"] and not dres["r12_errors"])
            if ok / n < 0.98:
                b_errs.append(f"{FAMILY_ID} wall rules pass on {ok}/{n} ({ok/n*100:.2f}% < 98%): {[e for dres in decoded for e in dres['r12_errors']][:3]}")
            b_note = (
                f"{FAMILY_ID}: {fe and fe.get('requested')} seeds of 520, delivered {n}, refused {fe and fe.get('skipped')} "
                f"({fe and fe.get('failure_rate')}), dup={dup*100:.2f}%, wall rules {ok}/{n}, rooms p90-p10={spread:.1f}, "
                f"shapes {dict(sorted(sh_counts.items()))}"
            )
        else:
            b_errs.append(f"0 {FAMILY_ID} rows in a 520-seed residential batch")
    if b_errs:
        report("FAIL", "r5_residential_floor_200", "; ".join(b_errs[:6]))
    else:
        report("PASS", "r5_residential_floor_200", b_note)

# 18. Two reruns of 100 delivered seeds (--jobs 1, then more jobs): the same SHA-256 for every file, the same refusals (full mode)
if FAST:
    fast_skip("r5_rerun_100_determinism")
else:
    rr_errs = []
    rr_brief = {"schema_version": 2, "batches": [{"first_seed": 9850000, "count": 100, "building_types": ["residential"]}]}
    rr1 = deliver(rr_brief, "r5-rerun-a", jobs=1)
    rr2 = deliver(rr_brief, "r5-rerun-b", jobs=JOBS)
    for d in (rr1, rr2):
        if d["error"]:
            rr_errs.append(d["error"])
    h1 = {}
    n_fam = 0
    if not rr_errs:
        h1, h2 = tree_file_hashes(rr1["dir"]), tree_file_hashes(rr2["dir"])
        if not h1:
            rr_errs.append("the first rerun wrote no files")
        if h1 != h2:
            diff = sorted(k for k in set(h1) | set(h2) if h1.get(k) != h2.get(k))
            rr_errs.append(f"{len(diff)} file(s) differ between reruns: {diff[:4]}")
        if skipped_map(rr1["reply"]) != skipped_map(rr2["reply"]):
            rr_errs.append("refusal codes differ between reruns")
        n_fam = sum(1 for r in rr1["rows"] if r.get("archetype") == FAMILY_ID)
        if n_fam < 10:
            rr_errs.append(f"only {n_fam} {FAMILY_ID} rows in the 100 reran seeds (< 10)")
    if rr_errs:
        report("FAIL", "r5_rerun_100_determinism", "; ".join(rr_errs[:6]))
    else:
        report("PASS", "r5_rerun_100_determinism", f"--jobs 1 and --jobs {JOBS}: {len(h1)} files identical, same refusal codes; {n_fam} {FAMILY_ID} rows")

# Repo checks and the previous check run only when every gate of this slice passed
if counts["FAIL"] > 0:
    skip_all(["repo_cargo_fmt", "repo_cargo_clippy", "repo_test_generate", "repo_test_cli"], "earlier R5 check failed")
    if FAST:
        fast_skip("previous_check_v18_r4_apartment_l_shape")
    else:
        report("SKIP", "previous_check_v18_r4_apartment_l_shape", "earlier R5 check failed")
    finish()

repo_steps = [
    ("repo_cargo_fmt", ["cargo", "fmt", "--check"]),
    ("repo_cargo_clippy", ["cargo", "clippy", "--locked", "-p", "bimcraft-core", "-p", "bimcraft-cli", "--all-targets", "--", "-D", "warnings"]),
    ("repo_test_generate", ["cargo", "test", "--locked", "-p", "bimcraft-core", "--lib", "generate::"]),
    ("repo_test_cli", ["cargo", "test", "--locked", "-p", "bimcraft-cli"]),
]
for cid, cmd in repo_steps:
    p = run_cmd(cmd, cwd=ROOT)
    if p.returncode != 0:
        tail = ((p.stderr or "") + "\n" + (p.stdout or "")).strip().splitlines()[-6:]
        report("FAIL", cid, f"exited {p.returncode}: {' | '.join(tail)}")
    else:
        report("PASS", cid, " ".join(cmd))

# 19. The previous check (done/v18-r4-apartment-l-shape.sh, which runs done/v18-r3-apartment-lobby.sh and the chain before it),
# full mode only; R5's look report is put back afterwards
if FAST:
    fast_skip("previous_check_v18_r4_apartment_l_shape")
    finish()
if counts["FAIL"] > 0:
    report("SKIP", "previous_check_v18_r4_apartment_l_shape", "earlier repo check failed")
    finish()
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", "previous_check_v18_r4_apartment_l_shape", f"missing or not executable: {PREV_CHECK}")
else:
    prev_env = dict(os.environ)
    prev_env["ADLC_CHECK_MODE"] = "full"
    prev = subprocess.run([str(PREV_CHECK), str(ROOT)], cwd=str(ROOT), env=prev_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if LOOK_BACKUP.is_dir():
        if LOOK_DIR.exists():
            shutil.rmtree(LOOK_DIR)
        shutil.copytree(LOOK_BACKUP, LOOK_DIR)
        keep_look_copy(LOOK_DIR)
    prev_lines = (prev.stdout or "").splitlines()
    prev_summary = next((ln for ln in reversed(prev_lines) if ln.startswith("SUMMARY")), "(no summary)")
    if prev.returncode != 0:
        prev_fails = [ln for ln in prev_lines if ln.startswith("FAIL ")]
        detail = "; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]
        report("FAIL", "previous_check_v18_r4_apartment_l_shape", f"exited {prev.returncode} ({prev_summary}): {detail}")
    else:
        report("PASS", "previous_check_v18_r4_apartment_l_shape", prev_summary)

finish()
PY
exit "$rc"
