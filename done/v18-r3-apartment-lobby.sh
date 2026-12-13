#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-r3-apartment-lobby
# Spec: specs/v18-residential-generator.md (Rules for every slice, How the look is measured, R3 Lobby; R2 and R1 as R3 repeats them)
# Previous check: done/v18-g1-area-engine.sh (must not be weakened; run last, full mode only).
# done/v18-r2-apartment-delivery.sh is not run: R3 makes some of its checks untrue on purpose (R1's room types exactly, and a
# median hub reach of 0.75). What is still true of R2 and R1 is repeated here as gates (rule 10): nothing here hashes the
# apartment family's own drawings or compares the engine with base, so R4's and R5's checks can run this one.
# The outlines come from the family file's `deliver.shapes` (which must hold the five), so R4 may add `l_shape`.
# Base hashes: done/v18-r1-base-pins.json (recorded by R1) and done/v18-r2-base-pins.json (recorded on R2's base).
#
# ADLC_CHECK_MODE=fast runs this slice's own gates on the sample, the deliveries under 200 seeds and the repo's checks, and
# prints `SKIP <gate>: fast mode` for the deliver pin, the 520-seed residential batch and the previews made from it, the reruns
# of 100, the 1,000-seed benchmark and the previous check. ADLC_CHECK_MODE=full (or unset) runs everything, with the same build.

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"
MODE="${ADLC_CHECK_MODE:-full}"
if [ "$MODE" != "fast" ]; then
  MODE="full"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-r3-apartment-lobby.XXXXXX")"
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
R1_PINS_FILE = ROOT / "done" / "v18-r1-base-pins.json"
R2_PINS_FILE = ROOT / "done" / "v18-r2-base-pins.json"
PREV_CHECK = ROOT / "done" / "v18-g1-area-engine.sh"
FAMILY_ID = "residential-multifamily-low-rise"
FAMILIES_DIR = ROOT / "crates" / "core" / "data" / "shape-families"
FAMILY_FILE = FAMILIES_DIR / f"{FAMILY_ID}.json"
SHAPES_FILE = FAMILIES_DIR / "shapes.json"
DOCS_FILE = ROOT / "docs" / "areas" / "graph-generator.md"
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
FIVE = {"bar", "corner_notch", "t_shape", "side_nub", "opposite_wings"}
AREA_HI = 180

R2_APPROVAL_LINE = "Approved for delivery: Winson Chu, December 12, 2026."
R3_APPROVAL_LINE = (
    "Approved for delivery: Winson Chu, December 12, 2026, from the trial; "
    "the final look report is looked at before the receiver gets it."
)

# R1's room types, changed as R3's table says.
EXPECTED_ROOMS = {
    "entry": {"kind": "entry", "role": "circulation", "place": "entry_end", "count": [1, 1]},
    "living": {"kind": "living", "role": "shared", "place": "spine", "count": [1, 1]},
    "dining": {"kind": "dining", "role": "shared", "place": "spine", "count": [0, 1]},
    "kitchen": {"kind": "kitchen", "role": "shared", "place": "off_spine", "count": [1, 1]},
    "bedroom": {"kind": "bedroom", "role": "private", "place": "off_spine", "count": [1, 3]},
    "lobby": {"kind": "hall", "role": "circulation", "place": "off_spine", "count": [1, 1]},
    "bath": {"kind": "bath", "role": "private", "place": "beside_parent", "count": [1, 1]},
    "ensuite": {
        "kind": "bath",
        "role": "private",
        "place": "beside_parent",
        "count": [0, 1],
        "per": {"room": "bedroom", "count": [0, 1]},
    },
    "storage": {
        "kind": "storage",
        "role": "support",
        "place": "beside_parent",
        "count": [0, 3],
        "per": {"room": "bedroom", "count": [0, 1]},
    },
    "laundry": {"kind": "laundry", "role": "service", "place": "off_spine", "count": [0, 1]},
}

# R1's links that R3 keeps (entry, living, dining, kitchen, storage, laundry, and bedroom off living), and R3's own.
REQUIRED_PARENT_LINKS = {
    ("entry", "living"),
    ("entry", "dining"),
    ("living", "dining"),
    ("dining", "living"),
    ("living", "kitchen"),
    ("living", "bedroom"),
    ("bedroom", "storage"),
    ("living", "laundry"),
    ("living", "lobby"),
    ("lobby", "bath"),
    ("bedroom", "ensuite"),
}
SPINE_TYPES = {"living", "dining"}
WET_TYPES = {"bath", "ensuite"}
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
PIN_COLS = ("sha256", "archetype", "shape", "rooms", "layout", "building_type")
UNPLACEABLE = ("unplaceable_shape", "unplaceable_graph")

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


def tree_file_hashes(path):
    return {str(p.relative_to(path)): sha256_file(p) for p in sorted(path.rglob("*")) if p.is_file()}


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


def read_family():
    try:
        d = json.loads(FAMILY_FILE.read_text(encoding="utf-8"))
    except Exception:
        return None
    return d if isinstance(d, dict) else None


def family_delivered_shapes(fam):
    """The outlines the family is delivered on: its `deliver.shapes` when that is a list of known ids, else the five."""
    try:
        shp = fam["deliver"]["shapes"]
    except Exception:
        return set(FIVE)
    if isinstance(shp, list) and shp and all(isinstance(s, str) and s in SHAPES for s in shp):
        return set(shp)
    return set(FIVE)


FAM_SHAPES = family_delivered_shapes(read_family())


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
        runs_json.append(entry)

    report_doc = {
        "family": FAMILY_ID,
        "slice": "v18-r3-apartment-lobby",
        "generator_version": GV,
        "summary": summary_obj,
        "area_runs": area_obj,
        "runs": runs_json,
    }
    (look_dir / "report.json").write_text(json.dumps(report_doc, indent=2) + "\n", encoding="utf-8")

    outline_rows = []
    for sh in SHAPES:
        cnt = len(built_by_shape.get(sh, []))
        mark = " (delivered)" if sh in FAM_SHAPES else ""
        outline_rows.append(f"<tr><td><code>{html.escape(sh)}</code>{mark}</td><td>{cnt} / 20</td></tr>")

    sections = []
    for sh in SHAPES:
        items = [r for r in results if r["shape"] == sh and r.get("png_rel")]
        if not items:
            continue
        cards = []
        for r in items:
            m = r["metrics"]
            png_rel = html.escape(r["png_rel"])
            caption = (
                f"seed {r['seed']} &middot; {r['rooms']} rooms &middot; {html.escape(r['interior'])} "
                f"&middot; bumps {html.escape(r['bumps'])}<br>"
                f"hub=<code>{html.escape(m['hub_id'])}</code> ({html.escape(m['hub_role'])}) &middot; "
                f"reach={m['hub_reach']:.2f} &middot; ratio={m['hub_side_ratio']:.2f} &middot; "
                f"neighbours={m['hub_neighbours']} &middot; outside={m['hub_outside_wall_m']:.2f} m &middot; "
                f"net={m['net_area_m2']:.1f} m&sup2;<br>"
                f"bath opens off: <code>{html.escape(', '.join(m['bath_opens_off']) or 'nothing')}</code> &middot; "
                f"circulation={m['circulation_share']*100:.1f}% of net"
            )
            cards.append(
                f"<figure class='card'><img src='{png_rel}' alt='{html.escape(sh)} seed {r['seed']}'/>"
                f"<figcaption>{caption}</figcaption></figure>"
            )
        sections.append(
            f"<section><h2><code>{html.escape(sh)}</code> ({len(built_by_shape.get(sh, []))}/20 built)</h2>"
            f"<div class='grid'>{''.join(cards)}</div></section>"
        )

    s = summary_obj
    a = area_obj
    html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>V18 R3 Look Report — {html.escape(FAMILY_ID)}</title>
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
<h1>V18 R3 Look Report: <code>{html.escape(FAMILY_ID)}</code> with a lobby</h1>
<p>Generator version: <code>{html.escape(GV)}</code> &middot; Sample: {s['built']}/{s['total']} built, {s['refused']} refused;
the five delivered outlines of R2: {s['five_built']}/100.</p>
<div class="tables">
  <table>
    <thead><tr><th>Metric</th><th>Value</th><th>Gate</th></tr></thead>
    <tbody>
      <tr><td>Outlines with &ge; 18/20 built</td><td>{s['outlines_ge_18']}</td><td>&ge; 5</td></tr>
      <tr><td>Five delivered outlines built</td><td>{s['five_built']} / 100</td><td>&ge; 95</td></tr>
      <tr><td>Lived-in hub</td><td>{s['lived_in_pct']:.1f}%</td><td>&ge; 95%</td></tr>
      <tr><td>Hub reach (median / &ge; 0.5)</td><td>{s['reach_median']:.3f} / {s['reach_ge_05_pct']:.1f}%</td><td>&ge; 0.70 / &ge; 95%</td></tr>
      <tr><td>Hub side ratio (median / &le; 3.5)</td><td>{s['ratio_median']:.3f} / {s['ratio_le_35_pct']:.1f}%</td><td>&le; 2.3 / &ge; 90%</td></tr>
      <tr><td>Hub neighbours &ge; 4</td><td>{s['neighbours_ge_4_pct']:.1f}%</td><td>&ge; 90%</td></tr>
      <tr><td>Hub outside wall &ge; 3.0 m</td><td>{s['outside_ge_3m_pct']:.1f}%</td><td>&ge; 95%</td></tr>
      <tr><td>Median net area</td><td>{s['net_area_median_m2']:.2f} m&sup2;</td><td>70 &ndash; 130 m&sup2;</td></tr>
      <tr><td>Circulation share of net (median / largest)</td><td>{s['circulation_median']:.3f} / {s['circulation_max']:.3f}</td><td>&le; 0.15 / &le; 0.25</td></tr>
      <tr><td>Optional types (dining / storage / laundry / ensuite)</td><td>{s['dining_plans']} / {s['storage_plans']} / {s['laundry_plans']} / {s['ensuite_plans']}</td><td>each &ge; 10 plans</td></tr>
      <tr><td>Plans with an en-suite as well as the bath</td><td>{s['ensuite_plans']}</td><td>&mdash;</td></tr>
      <tr><td><code>--area 130</code>, five outlines, seeds 1&ndash;20</td><td>{a.get('a130_built', 0)} / {a.get('a130_total', 0)}</td><td>&ge; 80 / 100</td></tr>
      <tr><td><code>--area 180 --rooms 10</code>, five outlines, seeds 1&ndash;10</td><td>{a.get('a180_built', 0)} / {a.get('a180_total', 0)}</td><td>&ge; 40 / 50</td></tr>
    </tbody>
  </table>
  <table>
    <thead><tr><th>Outline</th><th>Built</th></tr></thead>
    <tbody>{''.join(outline_rows)}</tbody>
  </table>
</div>
{''.join(sections)}
</body>
</html>
"""
    (look_dir / "index.html").write_text(html_doc, encoding="utf-8")
    keep_look_copy(look_dir)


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
# Deliveries


def plain_bt(text):
    return text.split(" (", 1)[0] if isinstance(text, str) else None


def family_building_types():
    out = {}
    for p in sorted(FAMILIES_DIR.glob("*.json")):
        if p.name == "shapes.json":
            continue
        try:
            d = json.loads(p.read_text(encoding="utf-8"))
        except Exception:
            continue
        if isinstance(d, dict) and isinstance(d.get("family"), str):
            out[d["family"]] = plain_bt(d.get("building_type"))
    return out


FAMILY_BT = family_building_types()
R2_PINS = json.loads(R2_PINS_FILE.read_text(encoding="utf-8")) if R2_PINS_FILE.is_file() else None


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


def skipped_map(reply):
    return {str(s.get("seed")): s.get("error") for s in (reply.get("skipped") or [])}


def verify_reply_contract(d):
    """failure_by_family, reply keys and manifest columns: R2's reply contract on one delivery."""
    label, reply, rows = d["label"], d["reply"], d["rows"]
    errs = []
    if R2_PINS is not None:
        want_keys = set(R2_PINS["reply_keys"]) | {"failure_by_family"}
        if set(reply.keys()) != want_keys:
            errs.append(
                f"{label}: reply keys changed (missing={sorted(want_keys - set(reply.keys()))}, extra={sorted(set(reply.keys()) - want_keys)})"
            )
        if d["header"] != R2_PINS["manifest_header"]:
            errs.append(f"{label}: manifest.csv columns {d['header']} != base {R2_PINS['manifest_header']}")
    fbf = reply.get("failure_by_family")
    if not isinstance(fbf, dict):
        return errs + [f"{label}: reply has no `failure_by_family` object"]
    delivered_by_arch = collections.Counter(r["archetype"] for r in rows)
    sums = {"requested": 0, "delivered": 0, "skipped": 0}
    agg_bt = collections.defaultdict(lambda: {"requested": 0, "delivered": 0, "skipped": 0})
    for arch, e in sorted(fbf.items()):
        if not isinstance(e, dict) or set(e.keys()) != {"requested", "delivered", "skipped", "failure_rate"}:
            errs.append(f"{label}: failure_by_family[{arch}]={e!r} must hold requested, delivered, skipped, failure_rate")
            continue
        req, dlv, skp, fr = e["requested"], e["delivered"], e["skipped"], e["failure_rate"]
        if not all(isinstance(v, int) and not isinstance(v, bool) for v in (req, dlv, skp)):
            errs.append(f"{label}: failure_by_family[{arch}] counts are not whole numbers: {e}")
            continue
        if req < 1 or dlv < 0 or skp < 0 or dlv + skp != req:
            errs.append(f"{label}: failure_by_family[{arch}] inconsistent: {e}")
        exp_fr = (skp / req) if req else 0.0
        if not isinstance(fr, (int, float)) or abs(fr - exp_fr) > 0.0005:
            errs.append(f"{label}: failure_by_family[{arch}].failure_rate={fr!r} != {exp_fr:.4f}")
        if dlv != delivered_by_arch.get(arch, 0):
            errs.append(f"{label}: failure_by_family[{arch}].delivered={dlv} != manifest rows {delivered_by_arch.get(arch, 0)}")
        for k, v in (("requested", req), ("delivered", dlv), ("skipped", skp)):
            sums[k] += v
        bt = FAMILY_BT.get(arch)
        if bt is None:
            errs.append(f"{label}: failure_by_family names {arch!r}, which is no built-in family")
        else:
            for k, v in (("requested", req), ("delivered", dlv), ("skipped", skp)):
                agg_bt[bt][k] += v
    missing = sorted(set(delivered_by_arch) - set(fbf))
    if missing:
        errs.append(f"{label}: failure_by_family has no entry for delivered archetype(s) {missing}")
    for k, rk in (("requested", "requested_seeds"), ("delivered", "delivered_seeds"), ("skipped", "skipped_seeds")):
        if sums[k] != reply.get(rk):
            errs.append(f"{label}: failure_by_family {k} sums to {sums[k]} != reply {rk}={reply.get(rk)}")
    fbt = reply.get("failure_by_building_type") or {}
    for bt in sorted(set(fbt) | set(agg_bt)):
        got = {k: (fbt.get(bt) or {}).get(k) for k in ("requested", "delivered", "skipped")}
        if got != agg_bt.get(bt, {"requested": 0, "delivered": 0, "skipped": 0}):
            errs.append(f"{label}: failure_by_family summed for {bt} {dict(agg_bt.get(bt, {}))} != failure_by_building_type {got}")
    return errs


def family_rows(rows):
    return [r for r in rows if r.get("archetype") == FAMILY_ID]


def family_row_shape_errs(label, rows):
    errs = []
    for r in family_rows(rows):
        if r.get("shape") not in FAM_SHAPES:
            errs.append(f"{label}: {FAMILY_ID} s{r['seed']} delivered on shape {r.get('shape')!r}, not one of deliver.shapes {sorted(FAM_SHAPES)}")
        if r.get("building_type") != "residential":
            errs.append(f"{label}: {FAMILY_ID} s{r['seed']} building_type={r.get('building_type')!r} != 'residential'")
    return errs


def dwg_target_area(ddir, row):
    parsed, derr = decode_dwg(ddir / row["file"])
    if parsed is None:
        return None, f"s{row['seed']}: --dwg-to-dxf failed: {derr}"
    props = parsed[1]
    raw = props.get("target_area_m2")
    try:
        return int(raw), None
    except Exception:
        return None, f"s{row['seed']}: DWGPROP target_area_m2={raw!r} is not a whole number"


def check_against_base(label, d, base_rows, base_skipped, area_range=None):
    """The deliver pin in its R2 form: every row not the new family's is as on base; base rows of other types are still there;
    a new family row stands on a base residential seed; only the new family's seeds are newly refused."""
    errs = []
    got_by_seed = {r["seed"]: r for r in d["rows"]}
    got_skipped = skipped_map(d["reply"])
    drift = []
    for seed_s, got_r in got_by_seed.items():
        base_r = base_rows.get(seed_s)
        if got_r.get("archetype") == FAMILY_ID:
            if base_r is None or base_r.get("building_type") != "residential":
                drift.append(f"s{seed_s}: {FAMILY_ID} row on a seed that was not residential on base ({base_r and base_r.get('building_type')})")
            continue
        if base_r is None:
            drift.append(f"s{seed_s}: delivered now, refused on base ({base_skipped.get(seed_s)})")
            continue
        for col in PIN_COLS:
            if got_r.get(col) != base_r.get(col):
                drift.append(f"s{seed_s} {col}={got_r.get(col)!r} != base {base_r.get(col)!r}")
                break
        else:
            dwg_p = d["dir"] / got_r["file"]
            if not dwg_p.is_file() or sha256_file(dwg_p) != base_r["sha256"]:
                drift.append(f"s{seed_s}: DWG file sha256 differs from base")
    for seed_s, base_r in base_rows.items():
        if seed_s in got_by_seed:
            continue
        if base_r.get("building_type") != "residential":
            drift.append(f"s{seed_s}: base {base_r.get('building_type')} row is gone (now {got_skipped.get(seed_s, 'missing')})")
        elif seed_s not in got_skipped:
            drift.append(f"s{seed_s}: base residential row neither delivered nor refused")
    for seed_s, code in base_skipped.items():
        if got_skipped.get(seed_s) != code:
            drift.append(f"s{seed_s}: refused on base with {code}, now {got_skipped.get(seed_s, 'delivered')}")
    new_skips = sorted(s for s in got_skipped if s not in base_skipped)
    fam_skipped = ((d["reply"].get("failure_by_family") or {}).get(FAMILY_ID) or {}).get("skipped", 0)
    if len(new_skips) != fam_skipped:
        drift.append(f"{len(new_skips)} seed(s) newly refused but failure_by_family[{FAMILY_ID}].skipped={fam_skipped}: {new_skips[:4]}")
    if drift:
        errs.append(f"{label}: {len(drift)} difference(s) from base (first: {'; '.join(drift[:3])})")
    errs.extend(family_row_shape_errs(label, d["rows"]))
    if area_range is not None:
        lo, hi = area_range
        frs = family_rows(d["rows"])
        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
            got = list(ex.map(lambda r: (r, dwg_target_area(d["dir"], r)), frs))
        for r, (target, terr) in got:
            if terr:
                errs.append(f"{label}: {terr}")
            elif not (lo <= target <= hi):
                errs.append(f"{label}: {FAMILY_ID} s{r['seed']} delivered at target {target} m2, outside its range [{lo}, {hi}]")
    return errs


# =====================================================================================================================
# 1. Release build with the fixed generator version (the same command in both modes)
build = run_cmd(
    ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
    cwd=ROOT,
    env={"BIMCRAFT_GENERATOR_VERSION": GV},
)
ALL_LATER = [
    "r3_spec_approval",
    "r3_family_file_and_docs",
    "r2_family_file_shapes_and_area_validation",
    "r3_cli_delivered_outlines_and_no_new_flag",
    "r3_sample_builds",
    "r3_sample_rooms",
    "r3_sample_links",
    "r3_sample_look",
    "r3_area_runs",
    "r3_look_report",
    "r3_sample_determinism_20",
    "r3_rust_test_residential_multifamily",
    "r2_generate_pin",
    "r2_area_targets_move_to_another_family",
    "r2_deliver_pin",
    "r2_residential_floor_200",
    "r2_rerun_100_determinism",
    "r2_preview_rebuild_20",
    "r2_bench1000_with_family",
    "r2_failure_by_family_contract",
    "repo_cargo_fmt",
    "repo_cargo_clippy",
    "repo_test_generate",
    "repo_test_cli",
    "previous_check_v18_g1_area_engine",
]
FULL_ONLY = {
    "r2_deliver_pin",
    "r2_residential_floor_200",
    "r2_rerun_100_determinism",
    "r2_preview_rebuild_20",
    "r2_bench1000_with_family",
    "previous_check_v18_g1_area_engine",
}
print(f"MODE {MODE}: {'fast part; ' + ', '.join(sorted(FULL_ONLY)) + ' skipped' if FAST else 'everything'}", flush=True)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    tail = (build.stderr or build.stdout or "").strip().splitlines()[-8:]
    report("FAIL", "release_build", f"cargo build --release --locked -p bimcraft-cli failed (rc={build.returncode}): {' | '.join(tail)}")
    skip_all(ALL_LATER, "release build failed")
    finish()
report("PASS", "release_build", f"built {BIN} with BIMCRAFT_GENERATOR_VERSION={GV}")


def remaining(after):
    return ALL_LATER[ALL_LATER.index(after) + 1 :]


# 2. The approval lines: R2's in its section, R3's in its section
spec_errs = []
if not SPEC_FILE.is_file():
    spec_errs.append(f"missing {SPEC_FILE.relative_to(ROOT)}")
else:
    spec_text = SPEC_FILE.read_text(encoding="utf-8") + "\n## \n"
    for head, line in (("R2 Delivery", R2_APPROVAL_LINE), ("R3 Lobby", R3_APPROVAL_LINE)):
        m = re.search(rf"^## {re.escape(head)}\s*$(.*?)(?=^## )", spec_text, re.MULTILINE | re.DOTALL)
        if not m:
            spec_errs.append(f"spec has no `## {head}` section")
        elif line not in m.group(1):
            spec_errs.append(f"the `{head}` section lacks the approval line {line!r}")
if spec_errs:
    report("FAIL", "r3_spec_approval", "; ".join(spec_errs))
else:
    report("PASS", "r3_spec_approval", "R2's and R3's sections hold their approval lines")

# 3. The family file (R1's and R2's requirements as R3 changes them) and the docs
fam_errs = []
fam = None
fam_area = None
if not FAMILY_FILE.is_file():
    fam_errs.append(f"missing {FAMILY_FILE.relative_to(ROOT)}")
else:
    try:
        fam = json.loads(FAMILY_FILE.read_text(encoding="utf-8"))
    except Exception as exc:
        fam_errs.append(f"invalid JSON in {FAMILY_FILE.name}: {exc}")

if isinstance(fam, dict):
    if fam.get("family") != FAMILY_ID:
        fam_errs.append(f"family={fam.get('family')!r} != {FAMILY_ID!r}")
    if fam.get("building_type") != "residential (multifamily low-rise)":
        fam_errs.append(f"building_type={fam.get('building_type')!r} != 'residential (multifamily low-rise)'")
    if "pack_id" not in fam or fam.get("pack_id") is not None:
        fam_errs.append(f"pack_id={fam.get('pack_id')!r} != null")
    if "weight" in fam and fam.get("weight") != 1:
        fam_errs.append(f"weight={fam.get('weight')!r}: it stays 1")
    rev = fam.get("review")
    if not isinstance(rev, dict):
        fam_errs.append("missing review object")
    else:
        if rev.get("status") != "reviewed":
            fam_errs.append(f"review.status={rev.get('status')!r} != 'reviewed'")
        note = rev.get("note")
        low = note.lower() if isinstance(note, str) else ""
        if not low.strip():
            fam_errs.append("review.note missing")
        elif "own" not in low or not all(w in low for w in ("counts", "sizes", "links")):
            fam_errs.append("review.note does not say the counts, sizes and links are the project's own choices")

    dv = fam.get("deliver")
    known_shapes = shape_ids()
    if not isinstance(dv, dict):
        fam_errs.append("deliver must be an object")
    else:
        extra = sorted(set(dv) - {"rooms", "rooms_tol", "shapes", "area_m2"})
        if extra:
            fam_errs.append(f"deliver has keys the spec does not name: {extra}")
        if dv.get("rooms") != [6, 10] or dv.get("rooms_tol") != 0:
            fam_errs.append(f"deliver.rooms={dv.get('rooms')!r}, rooms_tol={dv.get('rooms_tol')!r} != [6, 10], 0")
        shp = dv.get("shapes")
        if (
            not isinstance(shp, list)
            or not all(isinstance(s, str) for s in shp)
            or len(shp) != len(set(shp))
            or not FIVE <= set(shp)
            or not set(shp) <= known_shapes
        ):
            fam_errs.append(f"deliver.shapes={shp!r} must hold {sorted(FIVE)}, ids of shapes.json, none twice")
        ar = dv.get("area_m2")
        if (
            not isinstance(ar, list)
            or len(ar) != 2
            or not all(isinstance(v, int) and not isinstance(v, bool) for v in ar)
            or not (1 <= ar[0] <= ar[1])
            or ar[1] != AREA_HI
        ):
            fam_errs.append(f"deliver.area_m2={ar!r} must be two whole square metres, least first, the most {AREA_HI}")
        else:
            fam_area = (ar[0], ar[1])

    entry = fam.get("entry")
    if not isinstance(entry, dict) or entry.get("rooms") != ["entry"] or entry.get("doors") != [1, 1]:
        fam_errs.append(f"entry={entry!r} must put 1 outside door on ['entry']")

    rooms_obj = fam.get("rooms")
    if not isinstance(rooms_obj, dict):
        fam_errs.append("rooms must be an object")
    else:
        got_keys = set(rooms_obj.keys())
        exp_keys = set(EXPECTED_ROOMS.keys())
        if got_keys != exp_keys:
            fam_errs.append(f"room types mismatch (missing={sorted(exp_keys - got_keys)}, extra={sorted(got_keys - exp_keys)})")
        for rname, exp in EXPECTED_ROOMS.items():
            rdef = rooms_obj.get(rname)
            if not isinstance(rdef, dict):
                continue
            for fk in ("kind", "role", "place", "count"):
                if rdef.get(fk) != exp[fk]:
                    fam_errs.append(f"rooms.{rname}.{fk}={rdef.get(fk)!r} != {exp[fk]!r}")
            if "per" in exp and rdef.get("per") != exp["per"]:
                fam_errs.append(f"rooms.{rname}.per={rdef.get('per')!r} != {exp['per']!r}")

    links = fam.get("links")
    if not isinstance(links, list):
        fam_errs.append("links must be a list")
    else:
        good_links = [l for l in links if isinstance(l, dict)]
        parent_pairs = {(l.get("from"), l.get("to")) for l in good_links if l.get("use") == "parent"}
        missing_links = sorted(REQUIRED_PARENT_LINKS - parent_pairs)
        if missing_links:
            fam_errs.append(f"missing parent links: {missing_links}")
        for l in good_links:
            a, b, use = l.get("from"), l.get("to"), l.get("use")
            pair = {a, b}
            if pair & SPINE_TYPES and pair & WET_TYPES:
                fam_errs.append(f"a {use} link joins {a} and {b}: no link joins living or dining to bath or ensuite")
            if "bath" in pair and pair != {"bath", "lobby"}:
                fam_errs.append(f"a {use} link joins {a} and {b}: the bath opens off the lobby only")
            if "ensuite" in pair and pair != {"ensuite", "bedroom"}:
                fam_errs.append(f"a {use} link joins {a} and {b}: an ensuite opens off its bedroom only")
            if "lobby" in pair and pair & SPINE_TYPES:
                types = l.get("types")
                if not isinstance(types, list) or not types or not set(types) <= LOBBY_TO_SPINE:
                    fam_errs.append(f"the {a} - {b} link has types {types!r}: the lobby opens off living by cased or single")

if not DOCS_FILE.is_file():
    fam_errs.append(f"missing {DOCS_FILE.relative_to(ROOT)}")
else:
    docs_text = DOCS_FILE.read_text(encoding="utf-8")
    docs_lines = docs_text.splitlines()

    def doc_names(key):
        if f"deliver.{key}" in docs_text:
            return True
        return any(f"`{key}`" in ln and "deliver" in ln for ln in docs_lines)

    if not doc_names("shapes"):
        fam_errs.append(f"{DOCS_FILE.relative_to(ROOT)} does not say what `deliver.shapes` does")
    if not doc_names("area_m2"):
        fam_errs.append(f"{DOCS_FILE.relative_to(ROOT)} does not say what `deliver.area_m2` does")
    if "failure_by_family" not in docs_text:
        fam_errs.append(f"{DOCS_FILE.relative_to(ROOT)} does not say what `failure_by_family` does")
    if not any(FAMILY_ID in ln and "archetype" in ln for ln in docs_lines):
        fam_errs.append(f"{DOCS_FILE.relative_to(ROOT)} does not name `{FAMILY_ID}` as the `archetype` the receiver will see")
    paras = re.split(r"\n\s*\n", docs_text)
    apt = [p for p in paras if "**The apartment family**" in p]
    if not apt:
        fam_errs.append(f"{DOCS_FILE.relative_to(ROOT)} has no `**The apartment family**` paragraph")
    else:
        ptext = " ".join(apt).lower()
        if "lobby" not in ptext:
            fam_errs.append("the apartment paragraph does not say what the lobby does")
        if "en-suite" not in ptext and "ensuite" not in ptext:
            fam_errs.append("the apartment paragraph does not say what the en-suite does")

if fam_errs:
    report("FAIL", "r3_family_file_and_docs", "; ".join(fam_errs[:8]))
else:
    report(
        "PASS",
        "r3_family_file_and_docs",
        f"{FAMILY_FILE.relative_to(ROOT)} reviewed, weight 1, R3's room types and links (lobby, bath off it only, ensuite off a bedroom only, "
        f"nothing wet off living or dining), deliver.shapes {sorted(FAM_SHAPES)}, deliver.area_m2 {list(fam_area)}; docs name "
        "deliver.shapes, deliver.area_m2, failure_by_family, the archetype, the lobby and the en-suite",
    )

# 4. deliver.shapes / deliver.area_m2 as a family file reads them (--family-file, refused as invalid_family when wrong)
val_errs = []
base_fam = read_family()
if base_fam is None:
    val_errs.append(f"cannot read {FAMILY_FILE.name}")
else:
    vdir = WORK / "family-file-validation"
    vdir.mkdir(parents=True, exist_ok=True)

    def with_deliver(**kv):
        d = json.loads(json.dumps(base_fam))
        dv = dict(d.get("deliver") or {})
        dv.pop("shapes", None)
        dv.pop("area_m2", None)
        dv.update({"rooms": [6, 10], "rooms_tol": 0})
        for k, v in kv.items():
            dv[k] = v
        d["deliver"] = dv
        return d

    def gen_family_file(name, doc):
        fpath = vdir / f"{name}.json"
        fpath.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
        out = vdir / f"out-{name}"
        p = run_cmd(
            [
                str(BIN),
                "generate",
                "--family-file",
                str(fpath),
                "--unreviewed",
                "allow",
                "--seed",
                "3",
                "--rooms",
                "8",
                "--rooms-tol",
                "0",
                "--shape",
                "bar",
                "--out",
                str(out),
            ],
            cwd=ROOT,
        )
        return p, out

    good = [
        ("good-shapes-two", with_deliver(shapes=["t_shape", "bar"])),
        ("good-shapes-five", with_deliver(shapes=sorted(FIVE))),
        ("good-area", with_deliver(area_m2=[60, 180])),
        ("good-both", with_deliver(shapes=["bar", "side_nub"], area_m2=[90, 150])),
    ]
    for name, doc in good:
        p, out = gen_family_file(name, doc)
        if p.returncode != 0:
            code, msg = err_code(p)
            if code not in UNPLACEABLE:
                val_errs.append(f"{name}: a valid deliver {doc['deliver']} was refused ({code}: {msg[:120]})")
        elif not out.is_dir() or {q.name for q in out.iterdir() if q.is_file()} != EXPECTED_GEN_FILES:
            val_errs.append(f"{name}: generate succeeded but did not write the six plan files")

    bad = [
        ("bad-shapes-twice", with_deliver(shapes=["bar", "t_shape", "bar"]), "shapes", None),
        ("bad-shapes-unknown", with_deliver(shapes=["bar", "hexagon_x"]), "shapes", "hexagon_x"),
        ("bad-shapes-empty", with_deliver(shapes=[]), "shapes", None),
        ("bad-shapes-not-list", with_deliver(shapes="bar"), "shapes", None),
        ("bad-area-reversed", with_deliver(area_m2=[200, 100]), "area_m2", None),
        ("bad-area-fraction", with_deliver(area_m2=[100.5, 180]), "area_m2", None),
        ("bad-area-one", with_deliver(area_m2=[180]), "area_m2", None),
    ]
    for name, doc, key, must_name in bad:
        p, out = gen_family_file(name, doc)
        if p.returncode == 0:
            val_errs.append(f"{name}: deliver {doc['deliver']} was accepted")
            continue
        code, msg = err_code(p)
        if code != "invalid_family":
            val_errs.append(f"{name}: refused with {code!r}, not 'invalid_family' ({msg[:100]})")
        elif key not in msg:
            val_errs.append(f"{name}: the error does not name `{key}`: {msg[:120]}")
        elif must_name and must_name not in msg:
            val_errs.append(f"{name}: the error does not name the bad id {must_name!r}: {msg[:120]}")
        if out.exists() and any(out.iterdir()):
            val_errs.append(f"{name}: wrote files although refused")

if val_errs:
    report("FAIL", "r2_family_file_shapes_and_area_validation", "; ".join(val_errs[:6]))
else:
    report(
        "PASS",
        "r2_family_file_shapes_and_area_validation",
        "valid deliver.shapes/area_m2 read and built; repeated, unknown, empty and non-list shapes and reversed, fractional and one-number areas refused as invalid_family naming the key",
    )

# 5. generate builds the family without --unreviewed on each delivered outline; usage names it; no new flag
cli_errs = []
help_p = run_cmd([str(BIN), "--help"], cwd=ROOT)
help_text = (help_p.stdout or "") + "\n" + (help_p.stderr or "")
gen_lines = [ln for ln in help_text.splitlines() if "bimcraft-cli generate" in ln and "--rooms" in ln]
dl_lines = [ln for ln in help_text.splitlines() if "bimcraft-cli deliver" in ln]
R2_PINS = json.loads(R2_PINS_FILE.read_text(encoding="utf-8")) if R2_PINS_FILE.is_file() else None
if not any(FAMILY_ID in ln for ln in gen_lines):
    cli_errs.append(f"CLI usage text does not list `{FAMILY_ID}` on the shape-graph generate line")
if R2_PINS is None:
    cli_errs.append(f"missing {R2_PINS_FILE.relative_to(ROOT)}")
else:
    flags = lambda ln: sorted(set(re.findall(r"--[a-z][a-z0-9-]*", ln)))
    want = R2_PINS["usage_flags"]
    if len(gen_lines) != 1 or flags(gen_lines[0]) != want["generate_shape_graph"]:
        cli_errs.append(f"generate's flags changed: {[flags(l) for l in gen_lines]} != base {want['generate_shape_graph']}")
    if len(dl_lines) != 1 or flags(dl_lines[0]) != want["deliver"]:
        cli_errs.append(f"deliver's flags changed: {[flags(l) for l in dl_lines]} != base {want['deliver']}")

family_builds = True
for i, sh in enumerate(sorted(FAM_SHAPES)):
    p = out = None
    refusals = []
    for seed in range(11 + 5 * i, 16 + 5 * i):
        out = WORK / f"cli-reviewed-{sh}-s{seed}"
        p = run_cmd(
            [
                str(BIN),
                "generate",
                "--archetype",
                FAMILY_ID,
                "--seed",
                str(seed),
                "--rooms",
                str(6 + seed % 5),
                "--rooms-tol",
                "0",
                "--shape",
                sh,
                "--out",
                str(out),
            ],
            cwd=ROOT,
        )
        if p.returncode == 0:
            break
        code, msg = err_code(p)
        refusals.append(f"s{seed}:{code}")
        if code not in UNPLACEABLE:
            break
    if p.returncode != 0:
        cli_errs.append(f"generate --archetype {FAMILY_ID} --shape {sh} without --unreviewed never built: {refusals}")
        family_builds = family_builds and not any(x.endswith(":unreviewed_family") for x in refusals)
        continue
    try:
        rep = json.loads(p.stdout)
        mf = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
    except Exception as exc:
        cli_errs.append(f"{sh}: output unreadable: {exc}")
        continue
    if rep.get("archetype") != FAMILY_ID:
        cli_errs.append(f"{sh}: reply archetype={rep.get('archetype')!r}")
    if {q.name for q in out.iterdir() if q.is_file()} != EXPECTED_GEN_FILES:
        cli_errs.append(f"{sh}: did not write the six plan files")
    if mf.get("shape") != sh:
        cli_errs.append(f"{sh}: manifest shape={mf.get('shape')!r}")
    if mf.get("family_review") != "reviewed":
        cli_errs.append(f"{sh}: manifest family_review={mf.get('family_review')!r} != 'reviewed'")

if cli_errs:
    report("FAIL", "r3_cli_delivered_outlines_and_no_new_flag", "; ".join(cli_errs[:6]))
else:
    report(
        "PASS",
        "r3_cli_delivered_outlines_and_no_new_flag",
        f"`{FAMILY_ID}` builds without --unreviewed on {sorted(FAM_SHAPES)}, reviewed in its manifest; usage lists it; generate/deliver flags as on base",
    )

if not family_builds:
    skip_all(remaining("r3_cli_delivered_outlines_and_no_new_flag"), f"`{FAMILY_ID}` does not build without --unreviewed")
    finish()

# 6. The sample (180 runs) without --unreviewed: builds, rooms, links, looks, and the look report
sample_root = WORK / "sample-180"
sample_root.mkdir(parents=True, exist_ok=True)


def sample_cmd(shape, seed, rooms, interior, bumps, out_dir):
    return [
        str(BIN),
        "generate",
        "--archetype",
        FAMILY_ID,
        "--seed",
        str(seed),
        "--rooms",
        str(rooms),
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


def run_sample_one(task):
    shape, seed = task
    rooms = 6 + (seed % 5)
    interior = "jogged" if (seed % 2 == 1) else "aligned"
    bumps = "on" if (seed % 3 == 0) else "off"
    out_dir = sample_root / f"{shape}-s{seed:02d}"
    p = run_cmd(sample_cmd(shape, seed, rooms, interior, bumps, out_dir), cwd=ROOT)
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
    except Exception as exc:
        rec["hard_error"] = f"{shape}/s{seed}: failed measuring output: {exc}"
    return rec


sample_tasks = [(sh, s) for sh in SHAPES for s in range(1, 21)]
with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
    sample_results = list(ex.map(run_sample_one, sample_tasks))

built_runs = [r for r in sample_results if r["built"]]
refused_runs = [r for r in sample_results if not r["built"]]
built_by_shape = collections.defaultdict(list)
for r in built_runs:
    built_by_shape[r["shape"]].append(r)
n_built = len(built_runs)
outlines_ge_18 = sum(1 for sh in SHAPES if len(built_by_shape[sh]) >= 18)
five_built = sum(len(built_by_shape[sh]) for sh in FIVE)
per_sh = ", ".join(f"{sh}:{len(built_by_shape[sh])}" for sh in SHAPES)

# 6a. Every run built or refused as unplaceable; five outlines at 18+; the five delivered outlines at 95 of 100
build_errs = [r["hard_error"] for r in sample_results if r["hard_error"]][:4]
if outlines_ge_18 < 5:
    build_errs.append(f"only {outlines_ge_18} outlines built >= 18/20 (< 5): {per_sh}")
if five_built < 95:
    build_errs.append(f"the five delivered outlines built {five_built}/100 (< 95): {per_sh}")
if n_built == 0:
    build_errs.append("0 built plans in the 180-run sample")
if build_errs:
    report("FAIL", "r3_sample_builds", "; ".join(build_errs[:6]))
else:
    codes = collections.Counter(r["error"] for r in refused_runs)
    report(
        "PASS",
        "r3_sample_builds",
        f"no --unreviewed: built {n_built}/180, refusals {dict(codes)}; {outlines_ge_18} outlines >= 18/20; five delivered outlines {five_built}/100 ({per_sh})",
    )

# 6b. Rooms: the number asked for; one each of entry, living, kitchen, lobby and bath; a bedroom; the optional types seen
room_errs = []
opt_plans = collections.Counter()
for r in built_runs:
    m = r["metrics"]
    tag = f"{r['shape']}/s{r['seed']}"
    if m["node_count"] != r["rooms"]:
        room_errs.append(f"{tag}: got {m['node_count']} rooms != requested {r['rooms']}")
    tc = collections.Counter(m["room_types"])
    kc = collections.Counter(m["kinds"])
    if any(tc[t] != 1 for t in ("entry", "living", "kitchen", "lobby", "bath")) or tc["bedroom"] < 1:
        room_errs.append(f"{tag}: bad room types {dict(tc)}")
    unknown = sorted(set(tc) - set(EXPECTED_ROOMS))
    if unknown:
        room_errs.append(f"{tag}: room types the family does not have {unknown}")
    for t in tc:
        exp = EXPECTED_ROOMS.get(t)
        if exp and any(m["kind_of"][nid] != exp["kind"] for nid, tt in m["type_of"].items() if tt == t):
            room_errs.append(f"{tag}: a {t} room is not of kind {exp['kind']}")
    if kc["corridor"] > 0 or kc["balcony"] > 0:
        room_errs.append(f"{tag}: unexpected corridor/balcony {dict(kc)}")
    for t in ("dining", "storage", "laundry", "ensuite"):
        opt_plans[t] += tc[t] > 0
for t in ("dining", "storage", "laundry", "ensuite"):
    if opt_plans[t] < 10:
        room_errs.append(f"{t} appeared in only {opt_plans[t]} built plans (< 10)")
if not built_runs:
    room_errs.append("no built plans")
if room_errs:
    report("FAIL", "r3_sample_rooms", "; ".join(room_errs[:6]))
else:
    report(
        "PASS",
        "r3_sample_rooms",
        f"{n_built} built plans: rooms as asked, one entry/living/kitchen/lobby/bath, a bedroom; plans with dining {opt_plans['dining']}, "
        f"storage {opt_plans['storage']}, laundry {opt_plans['laundry']}, ensuite {opt_plans['ensuite']}",
    )

# 6c. Links: nothing wet off living or dining; the bath off the lobby alone; an ensuite off its bedroom alone; the lobby off
# living or dining by cased or single, and to the bath
link_errs = []
for r in built_runs:
    link_errs.extend(plan_link_errors(f"{r['shape']}/s{r['seed']}", r["metrics"]))
if not built_runs:
    link_errs.append("no built plans")
if link_errs:
    report("FAIL", "r3_sample_links", f"{len(link_errs)} link error(s): " + "; ".join(link_errs[:5]))
else:
    report(
        "PASS",
        "r3_sample_links",
        f"{n_built} built plans: no bath-kind room links to living or dining; the bath links to the lobby alone, each ensuite to one bedroom; "
        "the lobby opens off living or dining by cased or single and to the bath",
    )

# 6d. Looks: R1's gates, the hub reach at 0.70, and the circulation share
summary_obj = {
    "total": len(sample_results),
    "built": n_built,
    "refused": len(refused_runs),
    "outlines_ge_18": outlines_ge_18,
    "five_built": five_built,
    "lived_in_pct": 0.0,
    "reach_median": 0.0,
    "reach_ge_05_pct": 0.0,
    "ratio_median": 0.0,
    "ratio_le_35_pct": 0.0,
    "neighbours_ge_4_pct": 0.0,
    "outside_ge_3m_pct": 0.0,
    "net_area_median_m2": 0.0,
    "circulation_median": 0.0,
    "circulation_max": 0.0,
    "dining_plans": opt_plans["dining"],
    "storage_plans": opt_plans["storage"],
    "laundry_plans": opt_plans["laundry"],
    "ensuite_plans": opt_plans["ensuite"],
}
look_errs = []
if n_built == 0:
    look_errs.append("0 built plans in the 180-run sample")
else:
    lived_in_rate = sum(1 for r in built_runs if r["metrics"]["lived_in"]) / n_built
    reaches = [r["metrics"]["hub_reach"] for r in built_runs]
    reach_med = statistics.median(reaches)
    reach_ge_05 = sum(1 for x in reaches if x >= 0.5 - 1e-9) / n_built
    ratios = [r["metrics"]["hub_side_ratio"] for r in built_runs]
    ratio_med = statistics.median(ratios)
    ratio_le_35 = sum(1 for x in ratios if x <= 3.5 + 1e-9) / n_built
    nbs_ge_4 = sum(1 for r in built_runs if r["metrics"]["hub_neighbours"] >= 4) / n_built
    out_ge_3m = sum(1 for r in built_runs if r["metrics"]["hub_outside_wall_m"] >= 3.0 - 1e-9) / n_built
    net_med = statistics.median(r["metrics"]["net_area_m2"] for r in built_runs)
    circs = [r["metrics"]["circulation_share"] for r in built_runs]
    circ_med = statistics.median(circs)
    circ_max = max(circs)

    if lived_in_rate < 0.95:
        look_errs.append(f"lived-in hub={lived_in_rate*100:.1f}% < 95%")
    if reach_med < 0.70 - 1e-9:
        look_errs.append(f"median hub reach={reach_med:.3f} < 0.70")
    if reach_ge_05 < 0.95:
        look_errs.append(f"hub reach >= 0.5 on {reach_ge_05*100:.1f}% < 95%")
    if ratio_med > 2.3:
        look_errs.append(f"median hub side ratio={ratio_med:.3f} > 2.3")
    if ratio_le_35 < 0.90:
        look_errs.append(f"hub side ratio <= 3.5 on {ratio_le_35*100:.1f}% < 90%")
    if nbs_ge_4 < 0.90:
        look_errs.append(f"hub neighbours >= 4 on {nbs_ge_4*100:.1f}% < 90%")
    if out_ge_3m < 0.95:
        look_errs.append(f"hub outside wall >= 3 m on {out_ge_3m*100:.1f}% < 95%")
    if not (70.0 <= net_med <= 130.0):
        look_errs.append(f"median net area={net_med:.2f} m2 outside [70, 130]")
    if circ_med > 0.15 + 1e-9:
        look_errs.append(f"median circulation share={circ_med:.3f} > 0.15")
    if circ_max > 0.25 + 1e-9:
        worst = max(built_runs, key=lambda r: r["metrics"]["circulation_share"])
        look_errs.append(f"circulation share {circ_max:.3f} > 0.25 ({worst['shape']}/s{worst['seed']})")
    summary_obj.update(
        {
            "lived_in_pct": round(lived_in_rate * 100.0, 2),
            "reach_median": round(reach_med, 4),
            "reach_ge_05_pct": round(reach_ge_05 * 100.0, 2),
            "ratio_median": round(ratio_med, 4),
            "ratio_max": round(max(ratios), 4),
            "ratio_le_35_pct": round(ratio_le_35 * 100.0, 2),
            "neighbours_ge_4_pct": round(nbs_ge_4 * 100.0, 2),
            "outside_ge_3m_pct": round(out_ge_3m * 100.0, 2),
            "net_area_median_m2": round(net_med, 2),
            "circulation_median": round(circ_med, 4),
            "circulation_max": round(circ_max, 4),
        }
    )
if look_errs:
    report("FAIL", "r3_sample_look", "; ".join(look_errs[:6]))
else:
    s = summary_obj
    report(
        "PASS",
        "r3_sample_look",
        (
            f"lived_in={s['lived_in_pct']:.1f}%, reach_med={s['reach_median']:.3f} (>=0.5 on {s['reach_ge_05_pct']:.1f}%), "
            f"ratio_med={s['ratio_median']:.3f} (<=3.5 on {s['ratio_le_35_pct']:.1f}%), nb>=4={s['neighbours_ge_4_pct']:.1f}%, "
            f"out>=3m={s['outside_ge_3m_pct']:.1f}%, net_med={s['net_area_median_m2']:.1f} m2, "
            f"circulation med={s['circulation_median']:.3f} max={s['circulation_max']:.3f}"
        ),
    )

# 7. Area-driven runs on the five outlines: --area 130 (seeds 1 to 20) and --area 180 --rooms 10 (seeds 1 to 10)
area_root = WORK / "area-runs"
area_root.mkdir(parents=True, exist_ok=True)


def run_area_one(task):
    shape, seed, area, rooms = task
    out_dir = area_root / f"a{area}-{shape}-s{seed:02d}"
    p = run_cmd(
        [
            str(BIN),
            "generate",
            "--archetype",
            FAMILY_ID,
            "--seed",
            str(seed),
            "--rooms",
            str(rooms),
            "--rooms-tol",
            "0",
            "--area",
            str(area),
            "--shape",
            shape,
            "--gridlines",
            "off",
            "--out",
            str(out_dir),
        ],
        cwd=ROOT,
    )
    if p.returncode == 0:
        files = {fp.name for fp in out_dir.iterdir() if fp.is_file()} if out_dir.is_dir() else set()
        if files != EXPECTED_GEN_FILES:
            return (task, "built_without_files", f"a{area} {shape}/s{seed}: built but wrote {sorted(files)}")
        return (task, "built", None)
    code, raw = err_code(p)
    hard = None if code in UNPLACEABLE else f"a{area} {shape}/s{seed}: unexpected refusal {code!r} ({raw[:100]})"
    return (task, code, hard)


area_tasks = [(sh, s, 130, 6 + s % 5) for sh in sorted(FIVE) for s in range(1, 21)]
area_tasks += [(sh, s, 180, 10) for sh in sorted(FIVE) for s in range(1, 11)]
with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
    area_results = list(ex.map(run_area_one, area_tasks))
area_errs = [h for _, _, h in area_results if h][:4]
a130 = [res for (t, res, _) in area_results if t[2] == 130]
a180 = [res for (t, res, _) in area_results if t[2] == 180]
area_obj = {
    "a130_built": sum(1 for x in a130 if x == "built"),
    "a130_total": len(a130),
    "a130_outcomes": dict(collections.Counter(a130)),
    "a180_built": sum(1 for x in a180 if x == "built"),
    "a180_total": len(a180),
    "a180_outcomes": dict(collections.Counter(a180)),
}
if area_obj["a130_built"] < 80:
    area_errs.append(f"--area 130 built {area_obj['a130_built']}/100 (< 80): {area_obj['a130_outcomes']}")
if area_obj["a180_built"] < 40:
    area_errs.append(f"--area 180 --rooms 10 built {area_obj['a180_built']}/50 (< 40): {area_obj['a180_outcomes']}")
if area_errs:
    report("FAIL", "r3_area_runs", "; ".join(area_errs[:6]))
else:
    report(
        "PASS",
        "r3_area_runs",
        f"five outlines: --area 130 built {area_obj['a130_built']}/100, --area 180 --rooms 10 built {area_obj['a180_built']}/50",
    )

# 6e. The look report: R1's form, plus what the bath opens off and the circulation share of each plan
lr_errs = []
png_tasks = []
for sh in SHAPES:
    sh_built = built_by_shape.get(sh, [])
    if len(sh_built) >= 4:
        chosen = []
        for idx in [int(round(k * (len(sh_built) - 1) / 3)) for k in range(4)]:
            if sh_built[idx] not in chosen:
                chosen.append(sh_built[idx])
        for r in sh_built:
            if len(chosen) >= 4:
                break
            if r not in chosen:
                chosen.append(r)
        png_tasks.extend(chosen[:4])

png_work = WORK / "look-pngs"
png_work.mkdir(parents=True, exist_ok=True)


def render_png(r):
    rel = f"png/{r['shape']}-s{r['seed']:02d}.png"
    dst = png_work / f"{r['shape']}-s{r['seed']:02d}.png"
    p = run_cmd([str(BIN), "run", "--script", str(r["out_dir"] / "script.bimcraft.txt"), "--save", str(dst)], cwd=ROOT)
    if p.returncode != 0 or not dst.is_file():
        return (r, rel, None, f"PNG render failed for {r['shape']}/s{r['seed']}: {(p.stderr or p.stdout).strip()[:120]}")
    data = dst.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n") or len(data) < 10240:
        return (r, rel, None, f"PNG invalid/small for {r['shape']}/s{r['seed']} ({len(data)} bytes)")
    return (r, rel, dst, None)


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
        if any(x.get("built") and ("bath_opens_off" not in x or "circulation_share" not in x) for x in runs):
            lr_errs.append("report.json lacks bath_opens_off or circulation_share for a built plan")
        if any(not x.get("built") and not x.get("error") for x in runs):
            lr_errs.append("report.json has a refused run without its refusal code")
    except Exception as exc:
        lr_errs.append(f"report.json unreadable: {exc}")
    for sh in SHAPES:
        if len(built_by_shape.get(sh, [])) >= 4 and sum(1 for k in png_map if k.startswith(f"png/{sh}-")) < 4:
            lr_errs.append(f"fewer than four PNGs of {sh}")
if lr_errs:
    report("FAIL", "r3_look_report", "; ".join(lr_errs[:6]))
else:
    report(
        "PASS",
        "r3_look_report",
        f"{len(png_map)} PNGs + report.json (180 runs, with what the bath opens off and the circulation share) + index.html in {LOOK_DIR.relative_to(ROOT)}/",
    )

# 8. 20 built plans run again write the same files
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
        p = run_cmd(sample_cmd(r["shape"], r["seed"], r["rooms"], r["interior"], r["bumps"], out2), cwd=ROOT)
        if p.returncode != 0:
            return f"{r['shape']}/s{r['seed']}: rerun exited {p.returncode}"
        h1 = dir_file_hashes(r["out_dir"])
        h2 = dir_file_hashes(out2)
        if h1 != h2:
            return f"{r['shape']}/s{r['seed']}: file hash mismatch on {sorted(k for k in set(h1) | set(h2) if h1.get(k) != h2.get(k))}"
        return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        det_errs.extend(e for e in ex.map(rerun_one, picked) if e)

if det_errs:
    report("FAIL", "r3_sample_determinism_20", "; ".join(det_errs[:6]))
else:
    report("PASS", "r3_sample_determinism_20", "20/20 built plans reran with identical SHA-256 on every file")

# 9. The Rust test (name holds `residential_multifamily`): passes, and one of them looks at the spine


def rust_test_bodies():
    bodies = {}
    for path in sorted((ROOT / "crates").rglob("*.rs")):
        try:
            text = path.read_text(encoding="utf-8")
        except Exception:
            continue
        if "residential_multifamily" not in text:
            continue
        for m in re.finditer(r"^\s*(?:pub\s+)?fn\s+(\w*residential_multifamily\w*)\s*\(", text, re.MULTILINE):
            rest = text[m.start() :]
            nxt = re.search(r"\n(?:#\[|(?:pub\s+)?fn\s|mod\s|\}\s*$)", rest[1:], re.MULTILINE)
            bodies[m.group(1)] = rest[: (nxt.start() + 1) if nxt else len(rest)]
    return bodies


rt_p = run_cmd(["cargo", "test", "--locked", "-p", "bimcraft-core", "-p", "bimcraft-cli", "residential_multifamily"], cwd=ROOT)
rt_out = (rt_p.stdout or "") + "\n" + (rt_p.stderr or "")
matched_tests = re.findall(r"^test\s+(\S*residential_multifamily\S*)\s+\.\.\.\s+ok$", rt_out, re.MULTILINE)
passed_total = sum(int(m) for m in re.findall(r"test result: ok\.\s+(\d+)\s+passed;\s+0\s+failed", rt_out))
bodies = rust_test_bodies()
ok_names = {t.rsplit("::", 1)[-1] for t in matched_tests}
spine_tests = sorted(n for n, b in bodies.items() if n in ok_names and "spine" in b.lower())
if rt_p.returncode != 0 or passed_total < 1 or not matched_tests:
    tail = rt_out.strip().splitlines()[-6:]
    report("FAIL", "r3_rust_test_residential_multifamily", f"rc={rt_p.returncode}, passed={passed_total}, matched={matched_tests}: {' | '.join(tail)}")
elif not spine_tests:
    report(
        "FAIL",
        "r3_rust_test_residential_multifamily",
        f"no passing test named *residential_multifamily* looks at the spine (finds no link between a bath-kind room and a spine room); passing: {sorted(ok_names)}",
    )
else:
    report("PASS", "r3_rust_test_residential_multifamily", f"{len(matched_tests)} matching Rust test(s) passed; on the spine: {', '.join(spine_tests)}")

# 10. Rule 4 in R2's form: the generate pin (the nine families before R1)
DELIVERIES = []
pins = None
gen_errs = []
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
    report("FAIL", "r2_generate_pin", "; ".join(gen_errs[:6]))
else:
    report("PASS", "r2_generate_pin", f"all {len(pins['generate'])} generate pins of the nine families before R1 match base")

# 11. Area-driven seeds: outside the family's range they go to another residential family, drawn exactly as on base
mv_errs = []
mv_notes = []
if R2_PINS is None:
    mv_errs.append(f"missing {R2_PINS_FILE.relative_to(ROOT)}")
elif fam_area is None:
    mv_errs.append("the family file gives no valid deliver.area_m2")
else:
    spec = R2_PINS["residential_area"]
    d = deliver(spec["brief"], "r2-residential-area")
    if d["error"]:
        mv_errs.append(d["error"])
    else:
        DELIVERIES.append(d)
        mv_errs.extend(check_against_base("r2-residential-area", d, spec["rows"], spec["skipped"], area_range=fam_area))
        b_above, b_within = spec["brief"]["batches"]
        above = range(b_above["first_seed"], b_above["first_seed"] + b_above["count"])
        within = range(b_within["first_seed"], b_within["first_seed"] + b_within["count"])
        fr = family_rows(d["rows"])
        fam_above = [r["seed"] for r in fr if int(r["seed"]) in above]
        fam_within = [r for r in fr if int(r["seed"]) in within]
        if fam_above:
            mv_errs.append(f"{len(fam_above)} seed(s) with targets {b_above['min_area_m2']}..{b_above['max_area_m2']} m2 delivered as {FAMILY_ID}: {fam_above[:4]}")
        above_rows = [r for r in d["rows"] if int(r["seed"]) in above]
        if len(above_rows) != b_above["count"]:
            mv_errs.append(f"targets above {AREA_HI} m2: {len(above_rows)}/{b_above['count']} delivered (base delivered all, as house)")
        if len(fam_within) < 5:
            mv_errs.append(f"only {len(fam_within)} {FAMILY_ID} rows of {b_within['count']} seeds at {b_within['min_area_m2']}..{b_within['max_area_m2']} m2 (< 5)")
        mv_notes.append(
            f"{b_above['count']} seeds at {b_above['min_area_m2']}..{b_above['max_area_m2']} m2 all drawn as on base; "
            f"{len(fam_within)} {FAMILY_ID} rows at {b_within['min_area_m2']}..{b_within['max_area_m2']} m2 within {list(fam_area)}, the rest as on base"
        )

    d2 = deliver(
        {"schema_version": 2, "batches": [{"first_seed": 9320000, "count": 40, "building_types": ["residential"], "area_m2": AREA_HI + 15}]},
        "r2-residential-above-pinned",
    )
    if d2["error"]:
        mv_errs.append(d2["error"])
    else:
        DELIVERIES.append(d2)
        fbf = d2["reply"].get("failure_by_family") or {}
        if family_rows(d2["rows"]) or FAMILY_ID in fbf:
            mv_errs.append(f"area_m2={AREA_HI + 15}: {FAMILY_ID} delivered or counted ({fbf.get(FAMILY_ID)}); a moved seed counts under the family it was given")
        if not fbf:
            mv_errs.append(f"area_m2={AREA_HI + 15}: reply has no failure_by_family entries")
        mv_notes.append(f"area_m2={AREA_HI + 15}: failure_by_family keys {sorted(fbf)}")

if mv_errs:
    report("FAIL", "r2_area_targets_move_to_another_family", "; ".join(mv_errs[:6]))
else:
    report("PASS", "r2_area_targets_move_to_another_family", "; ".join(mv_notes))

# 12. Rule 4 in R2's form: the deliver pin (R1's hashes), 300 unpinned seeds and seven area batches of 20
FLOOR = None
floor_rows = []
if FAST:
    fast_skip("r2_deliver_pin")
else:
    dp_errs = []
    dp_notes = []
    if pins is None:
        dp_errs.append(f"missing base pins file {R1_PINS_FILE.relative_to(ROOT)}")
    else:
        for label, key in (("pin-unpinned-300", "deliver_unpinned"), ("pin-area-7x20", "deliver_area")):
            spec = pins[key]
            d = deliver(spec["brief"], label)
            if d["error"]:
                dp_errs.append(d["error"])
                continue
            DELIVERIES.append(d)
            area = fam_area if key == "deliver_area" else None
            if key == "deliver_area" and fam_area is None:
                dp_errs.append(f"{label}: the family file gives no valid deliver.area_m2 to check targets against")
            dp_errs.extend(check_against_base(label, d, spec["rows"], spec["skipped"], area_range=area))
            n_fam = len(family_rows(d["rows"]))
            dp_notes.append(f"{label}: {n_fam} {FAMILY_ID} rows")
            if key == "deliver_unpinned" and n_fam < 5:
                dp_errs.append(f"{label}: only {n_fam} {FAMILY_ID} rows in 300 unpinned seeds (< 5): is it drawn for residential?")
    if dp_errs:
        report("FAIL", "r2_deliver_pin", "; ".join(dp_errs[:6]))
    else:
        report(
            "PASS",
            "r2_deliver_pin",
            f"every row not of {FAMILY_ID} matches base, base rows of other types all there; " + "; ".join(dp_notes),
        )

# 13. The new building type floor (G3) on the family, in a residential batch holding >= 200 of its seeds
if FAST:
    fast_skip("r2_residential_floor_200")
else:
    floor_errs = []
    floor_note = ""
    FLOOR = deliver({"schema_version": 2, "batches": [{"first_seed": 9400000, "count": 520, "building_types": ["residential"]}]}, "r2-floor-520")
    if FLOOR["error"]:
        floor_errs.append(FLOOR["error"])
    else:
        DELIVERIES.append(FLOOR)
        fbf = FLOOR["reply"].get("failure_by_family") or {}
        fe = fbf.get(FAMILY_ID) or {}
        req = fe.get("requested", 0) if isinstance(fe, dict) else 0
        floor_rows = family_rows(FLOOR["rows"])
        if not isinstance(req, int) or req < 200:
            floor_errs.append(f"the batch holds {req} {FAMILY_ID} seeds (< 200): weight 1 should give about half of 520")
        else:
            share = req / 520
            if not (0.35 <= share <= 0.65):
                floor_errs.append(f"{FAMILY_ID} took {share*100:.1f}% of residential seeds; weight 1 beside house gives about half")
            fr_rate = fe.get("failure_rate", 1.0)
            if fe.get("skipped", req) / req > 0.15 or fr_rate > 0.15:
                floor_errs.append(f"{FAMILY_ID} refused on {fe.get('skipped')}/{req} ({fr_rate}) > 15% by failure_by_family")
        if floor_rows:
            n = len(floor_rows)
            dup = (n - len({r["layout"] for r in floor_rows})) / n
            if dup > 0.05:
                floor_errs.append(f"{FAMILY_ID} rows repeat a layout at {dup*100:.2f}% > 5%")
            rooms_vals = sorted(int(r["rooms"]) for r in floor_rows)
            spread = percentile(rooms_vals, 0.90) - percentile(rooms_vals, 0.10)
            if spread < 2.0:
                floor_errs.append(f"{FAMILY_ID} rooms p90-p10={spread:.2f} < 2")
            out_rooms = [v for v in rooms_vals if not (6 <= v <= 10)]
            if out_rooms:
                floor_errs.append(f"{len(out_rooms)} {FAMILY_ID} rows outside deliver.rooms 6..10")
            floor_errs.extend(family_row_shape_errs("r2-floor-520", FLOOR["rows"])[:3])
            sh_counts = collections.Counter(r["shape"] for r in floor_rows)
            thin = sorted(sh for sh in FAM_SHAPES if sh_counts[sh] / n < 0.08)
            if thin:
                floor_errs.append(f"{FAMILY_ID} rows by shape {dict(sh_counts)}: {thin} under 8% of its rows")

            with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
                decoded = list(ex.map(lambda r: analyze_dwg(r, FLOOR["dir"] / r["file"]), floor_rows))
            hard = [e for dres in decoded for e in dres["hard_errors"]]
            if hard:
                floor_errs.extend(hard[:3])
            ok = sum(1 for dres in decoded if not dres["hard_errors"] and not dres["r12_errors"])
            rate = ok / n
            if rate < 0.98:
                floor_errs.append(f"{FAMILY_ID} wall rules pass on {ok}/{n} ({rate*100:.2f}% < 98%): {[e for dres in decoded for e in dres['r12_errors']][:3]}")
            floor_note = (
                f"{FAMILY_ID}: {req} seeds of 520, delivered {n}, refused {fe.get('skipped')} ({fe.get('failure_rate')}), "
                f"dup={dup*100:.2f}%, wall rules {ok}/{n}, rooms p90-p10={spread:.1f}, shapes {dict(sorted(sh_counts.items()))}"
            )
        else:
            floor_errs.append(f"0 {FAMILY_ID} rows in a 520-seed residential batch")

    if floor_errs:
        report("FAIL", "r2_residential_floor_200", "; ".join(floor_errs[:6]))
    else:
        report("PASS", "r2_residential_floor_200", floor_note)

# 14. Two reruns of 100 seeds (the receiver's --jobs 1, then more jobs): same SHA-256 for every file, same refusal codes
if FAST:
    fast_skip("r2_rerun_100_determinism")
else:
    rr_errs = []
    rr_brief = {
        "schema_version": 2,
        "batches": [
            {"first_seed": 9500000, "count": 50, "building_types": ["residential"]},
            {"first_seed": 9500050, "count": 50, "building_types": ["residential"], "min_area_m2": 130, "max_area_m2": 230},
        ],
    }
    rr1 = deliver(rr_brief, "r2-rerun-a", jobs=1)
    rr2 = deliver(rr_brief, "r2-rerun-b", jobs=JOBS)
    for d in (rr1, rr2):
        if d["error"]:
            rr_errs.append(d["error"])
    h1 = {}
    n_fam = fam_skip = 0
    if not rr_errs:
        DELIVERIES.append(rr1)
        h1, h2 = tree_file_hashes(rr1["dir"]), tree_file_hashes(rr2["dir"])
        if h1 != h2:
            diff = sorted(k for k in set(h1) | set(h2) if h1.get(k) != h2.get(k))
            rr_errs.append(f"{len(diff)} file(s) differ between reruns: {diff[:4]}")
        if skipped_map(rr1["reply"]) != skipped_map(rr2["reply"]):
            rr_errs.append("refusal codes differ between reruns")
        if rr1["reply"].get("failure_by_family") != rr2["reply"].get("failure_by_family"):
            rr_errs.append("failure_by_family differs between reruns")
        n_fam = len(family_rows(rr1["rows"]))
        if n_fam < 10:
            rr_errs.append(f"only {n_fam} {FAMILY_ID} rows in the 100 reran seeds (< 10)")
        fam_skip = ((rr1["reply"].get("failure_by_family") or {}).get(FAMILY_ID) or {}).get("skipped", 0)
    if rr_errs:
        report("FAIL", "r2_rerun_100_determinism", "; ".join(rr_errs[:6]))
    else:
        report(
            "PASS",
            "r2_rerun_100_determinism",
            f"--jobs 1 and --jobs {JOBS}: {len(h1)} files identical, same refusal codes; {n_fam} {FAMILY_ID} rows, {fam_skip} of its seeds refused",
        )

# 15. 20 delivered seeds of the family (from the 520-seed batch) rebuild with the receiver's preview command
if FAST:
    fast_skip("r2_preview_rebuild_20")
else:
    prev_errs = []
    if len(floor_rows) < 20:
        prev_errs.append(f"only {len(floor_rows)} delivered {FAMILY_ID} rows (< 20) to rebuild")
    else:
        by_sh = collections.defaultdict(list)
        for r in floor_rows:
            by_sh[r["shape"]].append(r)
        picks = []
        buckets = [by_sh[sh] for sh in sorted(by_sh)]
        while len(picks) < 20 and any(buckets):
            for b in buckets:
                if b and len(picks) < 20:
                    picks.append(b.pop(0))

        def preview(row):
            tag = f"s{row['seed']}"
            pdir = WORK / "preview" / f"{row['archetype']}-s{row['seed']}"
            g = run_cmd(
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
            if g.returncode != 0:
                return [f"{tag}: preview generate failed: {(g.stderr or g.stdout).strip()[:140]}"]
            errs = []
            try:
                mf = json.loads((pdir / "manifest.json").read_text(encoding="utf-8"))
            except Exception as exc:
                return [f"{tag}: manifest.json unreadable: {exc}"]
            if not mf.get("building") or mf.get("building") != row["layout"]:
                errs.append(f"{tag}: preview building={mf.get('building')!r} != layout={row['layout']!r}")
            png = pdir / "preview.png"
            rnd = run_cmd([str(BIN), "run", "--script", str(pdir / "script.bimcraft.txt"), "--save", str(png)], cwd=ROOT)
            if rnd.returncode != 0 or not png.is_file():
                errs.append(f"{tag}: run --save failed: {(rnd.stderr or rnd.stdout).strip()[:120]}")
            else:
                data = png.read_bytes()
                if not data.startswith(b"\x89PNG\r\n\x1a\n") or len(data) < 10240:
                    errs.append(f"{tag}: preview PNG invalid or small ({len(data)} bytes)")
            return errs

        with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
            for e in ex.map(preview, picks):
                prev_errs.extend(e)
    if prev_errs:
        report("FAIL", "r2_preview_rebuild_20", "; ".join(prev_errs[:6]))
    else:
        report("PASS", "r2_preview_rebuild_20", f"20 delivered {FAMILY_ID} seeds rebuilt: PNG >= 10 KB and building == layout")

# 16. The handoff's 1,000-seed benchmark (section 4) with the family in
if FAST:
    fast_skip("r2_bench1000_with_family")
else:
    bench_errs = []
    bench_note = ""
    BENCH = deliver({"schema_version": 2, "batches": [{"first_seed": 1000000, "count": 1000}]}, "r2-bench1000")
    if BENCH["error"]:
        bench_errs.append(BENCH["error"])
    else:
        DELIVERIES.append(BENCH)
        reply, rows = BENCH["reply"], BENCH["rows"]
        n_rows = len(rows)
        delivered = {int(r["seed"]) for r in rows}
        skipped = {int(s) for s in skipped_map(reply)}
        if delivered & skipped or (delivered | skipped) != set(range(1000000, 1001000)) or len(delivered) != n_rows:
            bench_errs.append("seed partition is not exact")
        if reply.get("failure_rate", 1.0) > 0.15:
            bench_errs.append(f"failure_rate={reply.get('failure_rate')} > 0.15")
        for grp in ("failure_by_building_type", "failure_by_shape"):
            for k, e in (reply.get(grp) or {}).items():
                if e.get("failure_rate", 1.0) > 0.25:
                    bench_errs.append(f"{grp}[{k}] failure_rate={e.get('failure_rate')} > 0.25")
        if n_rows:
            lc = collections.Counter(r["layout"] for r in rows)
            dup = (n_rows - len(lc)) / n_rows
            top10 = sum(c for _, c in lc.most_common(10)) / n_rows
            if dup > 0.05:
                bench_errs.append(f"duplicate_layout_rate={dup:.4f} > 0.05")
            if top10 > 0.05:
                bench_errs.append(f"top10 layout share={top10:.4f} > 0.05")
            if max(lc.values()) > 10:
                bench_errs.append(f"max copies of a layout={max(lc.values())} > 10")
            by_bt = collections.defaultdict(list)
            for r in rows:
                by_bt[r["building_type"]].append(r)
            for bt, brs in sorted(by_bt.items()):
                lay = [r["layout"] for r in brs]
                if (len(lay) - len(set(lay))) / len(lay) > 0.10:
                    bench_errs.append(f"{bt} duplicate rate > 0.10")
                if not (0.05 <= len(brs) / n_rows <= 0.35):
                    bench_errs.append(f"{bt} share={len(brs)/n_rows:.4f} outside 0.05..0.35")
                vals = sorted(int(r["rooms"]) for r in brs)
                if percentile(vals, 0.9) - percentile(vals, 0.1) < 2:
                    bench_errs.append(f"{bt} rooms p90-p10 < 2")
            if any(not (1 <= int(r["rooms"]) <= 15) for r in rows):
                bench_errs.append("rows outside 1..15 rooms")
            shc = collections.Counter(r["shape"] for r in rows)
            for sh in SHAPES:
                if not (0.05 <= shc[sh] / n_rows <= 0.20):
                    bench_errs.append(f"shape {sh} share={shc[sh]/n_rows:.4f} outside 0.05..0.20")
            for flag, val in (("interior", "jogged"), ("bumps", "on"), ("gridlines", "on")):
                sh_ = sum(1 for r in rows if r[flag] == val) / n_rows
                if not (0.45 <= sh_ <= 0.55):
                    bench_errs.append(f"{flag}={val} share={sh_:.4f} outside 0.45..0.55")
            if any(not SLUG_RE.match(r["building_type"]) for r in rows):
                bench_errs.append("a building_type is not a slug")
            fr = family_rows(rows)
            bench_errs.extend(family_row_shape_errs("r2-bench1000", rows)[:3])
            if len(fr) < 20:
                bench_errs.append(f"only {len(fr)} {FAMILY_ID} rows in 1,000 unpinned seeds (< 20; about 7% expected)")
            else:
                fv = sorted(int(r["rooms"]) for r in fr)
                if percentile(fv, 0.9) - percentile(fv, 0.1) < 2:
                    bench_errs.append(f"{FAMILY_ID} rooms p90-p10 < 2")
            bench_note = (
                f"delivered={n_rows}, failure={reply.get('failure_rate')}, dup={dup:.4f}, top10={top10:.4f}, "
                f"{len(fr)} {FAMILY_ID} rows ({len(fr)/max(1, n_rows)*100:.1f}%) on {sorted({r['shape'] for r in fr})}"
            )
    if bench_errs:
        report("FAIL", "r2_bench1000_with_family", "; ".join(bench_errs[:6]))
    else:
        report("PASS", "r2_bench1000_with_family", bench_note)

# 17. failure_by_family on every delivery this check made (and reply keys, manifest columns as on base)
fbf_errs = []
for d in DELIVERIES:
    fbf_errs.extend(verify_reply_contract(d))
if not DELIVERIES:
    fbf_errs.append("no delivery to check")
if fbf_errs:
    report("FAIL", "r2_failure_by_family_contract", "; ".join(fbf_errs[:6]))
else:
    report(
        "PASS",
        "r2_failure_by_family_contract",
        f"{len(DELIVERIES)} deliveries: failure_by_family matches manifest rows and refusals, sums to failure_by_building_type, nothing else in the reply or manifest columns changed",
    )

# Repo checks and the previous check run only when every check of this slice passed
if counts["FAIL"] > 0:
    skip_all(["repo_cargo_fmt", "repo_cargo_clippy", "repo_test_generate", "repo_test_cli"], "earlier R3 check failed")
    if FAST:
        fast_skip("previous_check_v18_g1_area_engine")
    else:
        report("SKIP", "previous_check_v18_g1_area_engine", "earlier R3 check failed")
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

# 18. Previous check (done/v18-g1-area-engine.sh -> v18-g3 -> v18-g5 -> v18-g2 -> v18-g4), full mode only
if FAST:
    fast_skip("previous_check_v18_g1_area_engine")
    finish()
if counts["FAIL"] > 0:
    report("SKIP", "previous_check_v18_g1_area_engine", "earlier repo check failed")
    finish()
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", "previous_check_v18_g1_area_engine", f"missing or not executable: {PREV_CHECK}")
else:
    prev_env = dict(os.environ)
    prev_env.pop("ADLC_CHECK_MODE", None)
    prev = subprocess.run([str(PREV_CHECK), str(ROOT)], cwd=str(ROOT), env=prev_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    prev_lines = (prev.stdout or "").splitlines()
    prev_summary = next((ln for ln in reversed(prev_lines) if ln.startswith("SUMMARY")), "(no summary)")
    if prev.returncode != 0:
        prev_fails = [ln for ln in prev_lines if ln.startswith("FAIL ")]
        detail = "; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]
        report("FAIL", "previous_check_v18_g1_area_engine", f"exited {prev.returncode} ({prev_summary}): {detail}")
    else:
        report("PASS", "previous_check_v18_g1_area_engine", prev_summary)

finish()
PY
exit "$rc"
