#!/usr/bin/env bash
set -euo pipefail

# External done check for ADLC slice: v18-r1-apartment-family
# Spec: specs/v18-residential-generator.md (Rules for every slice, How the look is measured, R1 Apartment Family)
# Previous check: done/v18-g1-area-engine.sh (must not be weakened)

ROOT="${1:-$(pwd)}"
ROOT="$(cd "$ROOT" && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/v18-r1-apartment-family.XXXXXX")"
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

BIN = ROOT / "target" / "release" / "bimcraft-cli"
PINS_FILE = ROOT / "done" / "v18-r1-base-pins.json"
PREV_CHECK = ROOT / "done" / "v18-g1-area-engine.sh"
FAMILY_ID = "residential-multifamily-low-rise"
FAMILY_FILE = ROOT / "crates" / "core" / "data" / "shape-families" / f"{FAMILY_ID}.json"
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

EXPECTED_ROOMS = {
    "entry": {"kind": "entry", "role": "circulation", "place": "entry_end", "count": [1, 1]},
    "living": {"kind": "living", "role": "shared", "place": "spine", "count": [1, 1]},
    "dining": {"kind": "dining", "role": "shared", "place": "spine", "count": [0, 1]},
    "kitchen": {"kind": "kitchen", "role": "shared", "place": "off_spine", "count": [1, 1]},
    "bedroom": {"kind": "bedroom", "role": "private", "place": "off_spine", "count": [1, 3]},
    "bath": {"kind": "bath", "role": "private", "place": "off_spine", "count": [1, 2]},
    "storage": {
        "kind": "storage",
        "role": "support",
        "place": "beside_parent",
        "count": [0, 3],
        "per": {"room": "bedroom", "count": [0, 1]},
    },
    "laundry": {"kind": "laundry", "role": "service", "place": "off_spine", "count": [0, 1]},
}

REQUIRED_PARENT_LINKS = {
    ("entry", "living"),
    ("entry", "dining"),
    ("living", "dining"),
    ("dining", "living"),
    ("living", "kitchen"),
    ("living", "bedroom"),
    ("living", "bath"),
    ("bedroom", "bath"),
    ("bedroom", "storage"),
    ("living", "laundry"),
}

EXPECTED_GEN_FILES = {
    "program-graph.json",
    "topology-graph.json",
    "building-ir.json",
    "script.bimcraft.txt",
    "report.json",
    "manifest.json",
}

counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}


def report(status, check_id, detail):
    counts[status] += 1
    print(f"{status} {check_id}: {detail}", flush=True)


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
    for e in topo.get("edges") or []:
        if e.get("kind") in ("door", "open") and not e.get("exterior"):
            u, v = e.get("from"), e.get("to")
            if u in by_id and v in by_id and u != v:
                adj[u].add(v)
                adj[v].add(u)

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
    gross_area = mf.get("gross_area_m2")
    kinds = [n.get("kind", "") for n in nodes]
    summary_fail = (rep.get("summary") or {}).get("fail", -1)

    return {
        "node_count": len(nodes),
        "kinds": kinds,
        "hub_id": hub_id,
        "hub_kind": hub_node.get("kind", ""),
        "hub_role": hub_node.get("role", ""),
        "lived_in": lived_in,
        "hub_reach": reach,
        "hub_side_ratio": side_ratio,
        "hub_neighbours": neighbours,
        "hub_outside_wall_m": out_m,
        "net_area_m2": net_area,
        "gross_area_m2": gross_area,
        "report_fail": summary_fail,
    }


def write_look_report(look_dir, results, built_by_shape, png_map, summary_obj):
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
                    "room_kinds": m["kinds"],
                    "png": r.get("png_rel"),
                }
            )
        runs_json.append(entry)

    report_doc = {
        "family": FAMILY_ID,
        "generator_version": GV,
        "summary": summary_obj,
        "runs": runs_json,
    }
    (look_dir / "report.json").write_text(json.dumps(report_doc, indent=2) + "\n", encoding="utf-8")

    outline_rows = []
    for sh in SHAPES:
        cnt = len(built_by_shape.get(sh, []))
        outline_rows.append(f"<tr><td><code>{html.escape(sh)}</code></td><td>{cnt} / 20</td></tr>")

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
                f"net={m['net_area_m2']:.1f} m&sup2;"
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
    html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>V18 R1 Look Report — {html.escape(FAMILY_ID)}</title>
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
<h1>V18 R1 Look Report: <code>{html.escape(FAMILY_ID)}</code></h1>
<p>Generator version: <code>{html.escape(GV)}</code> &middot; Sample: {s['built']}/{s['total']} built, {s['refused']} refused.</p>
<div class="tables">
  <table>
    <thead><tr><th>Metric</th><th>Value</th><th>Gate</th></tr></thead>
    <tbody>
      <tr><td>Outlines with &ge; 18/20 built</td><td>{s['outlines_ge_18']}</td><td>&ge; 5</td></tr>
      <tr><td>Lived-in hub</td><td>{s['lived_in_pct']:.1f}%</td><td>&ge; 95%</td></tr>
      <tr><td>Hub reach (median / &ge; 0.5)</td><td>{s['reach_median']:.3f} / {s['reach_ge_05_pct']:.1f}%</td><td>&ge; 0.75 / &ge; 95%</td></tr>
      <tr><td>Hub side ratio (median / &le; 3.5)</td><td>{s['ratio_median']:.3f} / {s['ratio_le_35_pct']:.1f}%</td><td>&le; 2.3 / &ge; 90%</td></tr>
      <tr><td>Hub neighbours &ge; 4</td><td>{s['neighbours_ge_4_pct']:.1f}%</td><td>&ge; 90%</td></tr>
      <tr><td>Hub outside wall &ge; 3.0 m</td><td>{s['outside_ge_3m_pct']:.1f}%</td><td>&ge; 95%</td></tr>
      <tr><td>Median net area</td><td>{s['net_area_median_m2']:.2f} m&sup2;</td><td>70 &ndash; 130 m&sup2;</td></tr>
      <tr><td>Optional kinds (dining / storage / laundry)</td><td>{s['dining_plans']} / {s['storage_plans']} / {s['laundry_plans']}</td><td>each &ge; 10 plans</td></tr>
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


def finish():
    print(
        f"SUMMARY: {counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped",
        flush=True,
    )
    sys.exit(0 if counts["FAIL"] == 0 and counts["PASS"] > 0 else 1)


def skip_all(check_ids, reason):
    for cid in check_ids:
        report("SKIP", cid, reason)


# 1. Build release CLI with fixed BIMCRAFT_GENERATOR_VERSION
build = run_cmd(
    ["cargo", "build", "--release", "--locked", "-p", "bimcraft-cli"],
    cwd=ROOT,
    env={"BIMCRAFT_GENERATOR_VERSION": GV},
)
if build.returncode != 0 or not BIN.is_file() or not os.access(BIN, os.X_OK):
    tail = (build.stderr or build.stdout or "").strip().splitlines()[-8:]
    report(
        "FAIL",
        "release_build",
        f"cargo build --release --locked -p bimcraft-cli failed (rc={build.returncode}): {' | '.join(tail)}",
    )
    skip_all(
        [
            "r1_family_file_and_docs",
            "r1_cli_unreviewed_contract_and_usage",
            "r1_sample_180_and_look_report",
            "r1_sample_determinism_20",
            "r1_base_pins_generate_and_deliver",
            "r1_rust_test_residential_multifamily",
            "repo_cargo_fmt",
            "repo_cargo_clippy",
            "repo_test_generate",
            "repo_test_cli",
            "previous_check_v18_g1_area_engine",
        ],
        "release build failed",
    )
    finish()
else:
    report("PASS", "release_build", f"built {BIN} with BIMCRAFT_GENERATOR_VERSION={GV}")

# 2. Check built-in family file schema & docs/areas/graph-generator.md
fam_errs = []
if not FAMILY_FILE.is_file():
    fam_errs.append(f"missing {FAMILY_FILE.relative_to(ROOT)}")
else:
    try:
        fam = json.loads(FAMILY_FILE.read_text(encoding="utf-8"))
    except Exception as exc:
        fam_errs.append(f"invalid JSON in {FAMILY_FILE.name}: {exc}")
        fam = None

    if isinstance(fam, dict):
        if fam.get("family") != FAMILY_ID:
            fam_errs.append(f"family={fam.get('family')!r} != {FAMILY_ID!r}")
        if fam.get("building_type") != "residential (multifamily low-rise)":
            fam_errs.append(f"building_type={fam.get('building_type')!r} != 'residential (multifamily low-rise)'")
        if "pack_id" not in fam or fam.get("pack_id") is not None:
            fam_errs.append(f"pack_id={fam.get('pack_id')!r} != null")
        rev = fam.get("review")
        if not isinstance(rev, dict):
            fam_errs.append("missing review object")
        else:
            if rev.get("status") != "unreviewed":
                fam_errs.append(f"review.status={rev.get('status')!r} != 'unreviewed'")
            note = rev.get("note")
            if not isinstance(note, str) or len(note.strip()) < 10:
                fam_errs.append("review.note missing or too short")
            elif not any(tok in note.lower() for tok in ("own", "choice", "clean-room", "clean room")):
                fam_errs.append("review.note does not state that values are the project's own choices")
        if fam.get("deliver") != {"rooms": [6, 10], "rooms_tol": 0}:
            fam_errs.append(f"deliver={fam.get('deliver')!r} != {{'rooms': [6, 10], 'rooms_tol': 0}}")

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
                extra = sorted(got_keys - exp_keys)
                missing = sorted(exp_keys - got_keys)
                fam_errs.append(f"rooms keys mismatch (missing={missing}, extra={extra})")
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
            parent_pairs = {
                (l.get("from"), l.get("to"))
                for l in links
                if isinstance(l, dict) and l.get("use") == "parent"
            }
            missing_links = sorted(REQUIRED_PARENT_LINKS - parent_pairs)
            if missing_links:
                fam_errs.append(f"missing required parent links: {missing_links}")

if not DOCS_FILE.is_file():
    fam_errs.append(f"missing {DOCS_FILE.relative_to(ROOT)}")
else:
    docs_text = DOCS_FILE.read_text(encoding="utf-8")
    if FAMILY_ID not in docs_text:
        fam_errs.append(f"{DOCS_FILE.relative_to(ROOT)} does not document `{FAMILY_ID}`")

if fam_errs:
    report("FAIL", "r1_family_file_and_docs", "; ".join(fam_errs[:6]))
else:
    report(
        "PASS",
        "r1_family_file_and_docs",
        f"{FAMILY_FILE.relative_to(ROOT)} matches R1 metadata, room table, links and clean-room note; {DOCS_FILE.relative_to(ROOT)} updated",
    )

# 3. CLI unreviewed refusal, --unreviewed allow build, and CLI usage text
cli_errs = []
family_builds_via_archetype = False

help_p = run_cmd([str(BIN), "--help"], cwd=ROOT)
help_text = (help_p.stdout or "") + "\n" + (help_p.stderr or "")
arch_lines = [ln for ln in help_text.splitlines() if "--archetype" in ln and "--rooms" in ln]
if not any(FAMILY_ID in ln for ln in arch_lines):
    cli_errs.append(f"CLI usage text does not list `{FAMILY_ID}` on the shape-graph generate --archetype line")

ref_dir = WORK / "cli-unreviewed-refuse"
ref_dir.mkdir(parents=True, exist_ok=True)
ref_p = run_cmd(
    [
        str(BIN),
        "generate",
        "--archetype",
        FAMILY_ID,
        "--seed",
        "1",
        "--rooms",
        "7",
        "--rooms-tol",
        "0",
        "--out",
        str(ref_dir),
    ],
    cwd=ROOT,
)
if ref_p.returncode == 0:
    cli_errs.append("generate without --unreviewed unexpectedly succeeded")
else:
    raw_err = (ref_p.stderr or ref_p.stdout).strip()
    try:
        err_obj = json.loads(raw_err)
    except Exception:
        cli_errs.append(f"refusal stderr is not JSON: {raw_err[:140]}")
    else:
        if err_obj.get("error") != "unreviewed_family":
            cli_errs.append(f"expected error='unreviewed_family', got {err_obj.get('error')!r}")
        if not err_obj.get("message"):
            cli_errs.append("refusal JSON missing message")
    if any(ref_dir.iterdir()):
        cli_errs.append("generate wrote files when refusing unreviewed_family")

ok_dir = WORK / "cli-unreviewed-allow"
ok_p = run_cmd(
    [
        str(BIN),
        "generate",
        "--archetype",
        FAMILY_ID,
        "--unreviewed",
        "allow",
        "--seed",
        "1",
        "--rooms",
        "7",
        "--rooms-tol",
        "0",
        "--out",
        str(ok_dir),
    ],
    cwd=ROOT,
)
if ok_p.returncode != 0:
    cli_errs.append(
        f"generate --archetype {FAMILY_ID} --unreviewed allow failed (rc={ok_p.returncode}): {(ok_p.stderr or ok_p.stdout).strip()[:160]}"
    )
else:
    try:
        ok_rep = json.loads(ok_p.stdout)
    except Exception as exc:
        cli_errs.append(f"generate stdout not JSON: {exc}")
    else:
        if ok_rep.get("archetype") != FAMILY_ID:
            cli_errs.append(f"generate reply archetype={ok_rep.get('archetype')!r} != {FAMILY_ID!r}")
        got_files = {p.name for p in ok_dir.iterdir() if p.is_file()}
        if got_files != EXPECTED_GEN_FILES:
            cli_errs.append(f"generate wrote files {sorted(got_files)} != {sorted(EXPECTED_GEN_FILES)}")
        else:
            family_builds_via_archetype = True

if cli_errs:
    report("FAIL", "r1_cli_unreviewed_contract_and_usage", "; ".join(cli_errs[:6]))
else:
    report(
        "PASS",
        "r1_cli_unreviewed_contract_and_usage",
        f"`{FAMILY_ID}` refused with unreviewed_family without flag (0 files), built with --unreviewed allow, and listed in CLI usage",
    )

if not family_builds_via_archetype:
    skip_all(
        [
            "r1_sample_180_and_look_report",
            "r1_sample_determinism_20",
            "r1_base_pins_generate_and_deliver",
            "r1_rust_test_residential_multifamily",
            "repo_cargo_fmt",
            "repo_cargo_clippy",
            "repo_test_generate",
            "repo_test_cli",
            "previous_check_v18_g1_area_engine",
        ],
        f"`{FAMILY_ID}` is not yet registered/buildable via --archetype",
    )
    finish()

# 4. 180-run sample + all look gates + target/v18-residential-look/ report
sample_root = WORK / "sample-180"
sample_root.mkdir(parents=True, exist_ok=True)


def run_sample_one(task):
    shape, seed = task
    rooms = 6 + (seed % 5)
    interior = "jogged" if (seed % 2 == 1) else "aligned"
    bumps = "on" if (seed % 3 == 0) else "off"
    out_dir = sample_root / f"{shape}-s{seed:02d}"
    p = run_cmd(
        [
            str(BIN),
            "generate",
            "--archetype",
            FAMILY_ID,
            "--unreviewed",
            "allow",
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
        ],
        cwd=ROOT,
    )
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
        raw = (p.stderr or p.stdout).strip()
        try:
            err_obj = json.loads(raw)
            code = err_obj.get("error")
        except Exception:
            code = None
        rec["error"] = code
        if code not in ("unplaceable_shape", "unplaceable_graph"):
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
        rec["built"] = True
        rec["metrics"] = m
    except Exception as exc:
        rec["hard_error"] = f"{shape}/s{seed}: failed measuring output: {exc}"
    return rec


sample_tasks = [(sh, s) for sh in SHAPES for s in range(1, 21)]
with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
    sample_results = list(ex.map(run_sample_one, sample_tasks))

sample_errs = []
hard_errs = [r["hard_error"] for r in sample_results if r["hard_error"]]
if hard_errs:
    sample_errs.extend(hard_errs[:4])

built_runs = [r for r in sample_results if r["built"]]
refused_runs = [r for r in sample_results if not r["built"]]
built_by_shape = collections.defaultdict(list)
for r in built_runs:
    built_by_shape[r["shape"]].append(r)

outlines_ge_18 = sum(1 for sh in SHAPES if len(built_by_shape[sh]) >= 18)
if outlines_ge_18 < 5:
    per_sh = ", ".join(f"{sh}:{len(built_by_shape[sh])}" for sh in SHAPES)
    sample_errs.append(f"only {outlines_ge_18} outlines built >=18/20 (< 5): {per_sh}")

room_errs = []
dining_plans = 0
storage_plans = 0
laundry_plans = 0
for r in built_runs:
    m = r["metrics"]
    if m["node_count"] != r["rooms"]:
        room_errs.append(f"{r['shape']}/s{r['seed']}: got {m['node_count']} rooms != requested {r['rooms']}")
    kc = collections.Counter(m["kinds"])
    if kc["entry"] != 1 or kc["living"] != 1 or kc["kitchen"] != 1 or kc["bedroom"] < 1 or kc["bath"] < 1:
        room_errs.append(f"{r['shape']}/s{r['seed']}: bad room kinds {dict(kc)}")
    if kc["corridor"] > 0 or kc["balcony"] > 0:
        room_errs.append(f"{r['shape']}/s{r['seed']}: unexpected corridor/balcony {dict(kc)}")
    if kc["dining"] > 0:
        dining_plans += 1
    if kc["storage"] > 0:
        storage_plans += 1
    if kc["laundry"] > 0:
        laundry_plans += 1

if room_errs:
    sample_errs.extend(room_errs[:4])
if dining_plans < 10:
    sample_errs.append(f"dining appeared in only {dining_plans} built plans (< 10)")
if storage_plans < 10:
    sample_errs.append(f"storage appeared in only {storage_plans} built plans (< 10)")
if laundry_plans < 10:
    sample_errs.append(f"laundry appeared in only {laundry_plans} built plans (< 10)")

n_built = len(built_runs)
if n_built == 0:
    sample_errs.append("0 built plans in 180-run sample")
    summary_obj = {
        "total": len(sample_results),
        "built": 0,
        "refused": len(refused_runs),
        "outlines_ge_18": 0,
        "lived_in_pct": 0.0,
        "reach_median": 0.0,
        "reach_ge_05_pct": 0.0,
        "ratio_median": 0.0,
        "ratio_le_35_pct": 0.0,
        "neighbours_ge_4_pct": 0.0,
        "outside_ge_3m_pct": 0.0,
        "net_area_median_m2": 0.0,
        "dining_plans": 0,
        "storage_plans": 0,
        "laundry_plans": 0,
    }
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

    if lived_in_rate < 0.95:
        sample_errs.append(f"lived-in hub={lived_in_rate*100:.1f}% < 95%")
    if reach_med < 0.75:
        sample_errs.append(f"median hub reach={reach_med:.3f} < 0.75")
    if reach_ge_05 < 0.95:
        sample_errs.append(f"hub reach >=0.5 on {reach_ge_05*100:.1f}% < 95%")
    if ratio_med > 2.3:
        sample_errs.append(f"median hub side ratio={ratio_med:.3f} > 2.3")
    if ratio_le_35 < 0.90:
        sample_errs.append(f"hub side ratio <=3.5 on {ratio_le_35*100:.1f}% < 90%")
    if nbs_ge_4 < 0.90:
        sample_errs.append(f"hub neighbours >=4 on {nbs_ge_4*100:.1f}% < 90%")
    if out_ge_3m < 0.95:
        sample_errs.append(f"hub outside wall >=3m on {out_ge_3m*100:.1f}% < 95%")
    if not (70.0 <= net_med <= 130.0):
        sample_errs.append(f"median net area={net_med:.2f} m2 outside [70, 130]")

    summary_obj = {
        "total": len(sample_results),
        "built": n_built,
        "refused": len(refused_runs),
        "outlines_ge_18": outlines_ge_18,
        "lived_in_pct": round(lived_in_rate * 100.0, 2),
        "reach_median": round(reach_med, 4),
        "reach_ge_05_pct": round(reach_ge_05 * 100.0, 2),
        "ratio_median": round(ratio_med, 4),
        "ratio_le_35_pct": round(ratio_le_35 * 100.0, 2),
        "neighbours_ge_4_pct": round(nbs_ge_4 * 100.0, 2),
        "outside_ge_3m_pct": round(out_ge_3m * 100.0, 2),
        "net_area_median_m2": round(net_med, 2),
        "dining_plans": dining_plans,
        "storage_plans": storage_plans,
        "laundry_plans": laundry_plans,
    }

# Render >= 4 PNGs per outline that has >= 4 built plans into target/v18-residential-look/
png_tasks = []
for sh in SHAPES:
    sh_built = built_by_shape.get(sh, [])
    if len(sh_built) >= 4:
        idxs = [int(round(k * (len(sh_built) - 1) / 3)) for k in range(4)]
        # Ensure 4 distinct indices
        chosen = []
        seen_idx = set()
        for idx in idxs:
            if idx not in seen_idx:
                seen_idx.add(idx)
                chosen.append(sh_built[idx])
        for r in sh_built:
            if len(chosen) >= 4:
                break
            if r not in chosen:
                chosen.append(r)
        for r in chosen[:4]:
            png_tasks.append(r)

png_work = WORK / "look-pngs"
png_work.mkdir(parents=True, exist_ok=True)


def render_png(r):
    rel = f"png/{r['shape']}-s{r['seed']:02d}.png"
    dst = png_work / f"{r['shape']}-s{r['seed']:02d}.png"
    p = run_cmd(
        [str(BIN), "run", "--script", str(r["out_dir"] / "script.bimcraft.txt"), "--save", str(dst)],
        cwd=ROOT,
    )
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
            sample_errs.append(err)
        else:
            r["png_rel"] = rel
            png_map[rel] = dst

write_look_report(LOOK_DIR, sample_results, built_by_shape, png_map, summary_obj)
if not (LOOK_DIR / "report.json").is_file() or not (LOOK_DIR / "index.html").is_file():
    sample_errs.append(f"failed writing look report in {LOOK_DIR.relative_to(ROOT)}")

if sample_errs:
    report("FAIL", "r1_sample_180_and_look_report", "; ".join(sample_errs[:6]))
else:
    report(
        "PASS",
        "r1_sample_180_and_look_report",
        (
            f"built={n_built}/180 ({outlines_ge_18} outlines>=18/20), "
            f"lived_in={summary_obj['lived_in_pct']:.1f}%, reach_med={summary_obj['reach_median']:.3f}, "
            f"ratio_med={summary_obj['ratio_median']:.3f}, nb>=4={summary_obj['neighbours_ge_4_pct']:.1f}%, "
            f"out>=3m={summary_obj['outside_ge_3m_pct']:.1f}%, net_med={summary_obj['net_area_median_m2']:.1f}m2, "
            f"{len(png_map)} PNGs + report.json + index.html in target/v18-residential-look/"
        ),
    )

# 5. Determinism of 20 built plans (rerun gives identical SHA-256 for every file)
det_errs = []
if len(built_runs) < 20:
    det_errs.append(f"only {len(built_runs)} built plans (< 20) to rerun")
else:
    # Spread 20 picks across outlines round-robin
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
        p = run_cmd(
            [
                str(BIN),
                "generate",
                "--archetype",
                FAMILY_ID,
                "--unreviewed",
                "allow",
                "--seed",
                str(r["seed"]),
                "--rooms",
                str(r["rooms"]),
                "--rooms-tol",
                "0",
                "--shape",
                r["shape"],
                "--interior",
                r["interior"],
                "--bumps",
                r["bumps"],
                "--gridlines",
                "off",
                "--out",
                str(out2),
            ],
            cwd=ROOT,
        )
        if p.returncode != 0:
            return f"{r['shape']}/s{r['seed']}: rerun exited {p.returncode}"
        h1 = dir_file_hashes(r["out_dir"])
        h2 = dir_file_hashes(out2)
        if h1 != h2:
            diff_files = sorted(k for k in set(h1) | set(h2) if h1.get(k) != h2.get(k))
            return f"{r['shape']}/s{r['seed']}: file hash mismatch on {diff_files}"
        return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        for err in ex.map(rerun_one, picked):
            if err:
                det_errs.append(err)

if det_errs:
    report("FAIL", "r1_sample_determinism_20", "; ".join(det_errs[:6]))
else:
    report("PASS", "r1_sample_determinism_20", "20/20 built plans reran with identical SHA-256 on every file")

# 6. Base pins (Rule 4: generate pin + deliver pins; nothing delivered changes, no row of new family)
pin_errs = []
if not PINS_FILE.is_file():
    pin_errs.append(f"missing base pins file {PINS_FILE.relative_to(ROOT)}")
else:
    pins = json.loads(PINS_FILE.read_text(encoding="utf-8"))
    if pins.get("generator_version") != GV:
        pin_errs.append(f"pins generator_version={pins.get('generator_version')!r} != {GV!r}")

    # 6a. Generate pin: all 9 existing families, seeds 1..3 at min & max deliver.rooms, --rooms-tol 0
    gen_pin_root = WORK / "pin-generate"
    gen_pin_root.mkdir(parents=True, exist_ok=True)

    def check_gen_pin(entry):
        fam = entry["archetype"]
        rooms = entry["rooms"]
        seed = entry["seed"]
        out_d = gen_pin_root / f"{fam}-r{rooms}-s{seed}"
        p = run_cmd(
            [
                str(BIN),
                "generate",
                "--archetype",
                fam,
                "--seed",
                str(seed),
                "--rooms",
                str(rooms),
                "--rooms-tol",
                "0",
                "--out",
                str(out_d),
            ],
            cwd=ROOT,
        )
        if entry["status"] == "ok":
            if p.returncode != 0:
                return f"gen-pin {fam}/r{rooms}/s{seed}: exited {p.returncode} (base was ok)"
            got = dir_file_hashes(out_d)
            if got != entry["files"]:
                diff = sorted(k for k in set(got) | set(entry["files"]) if got.get(k) != entry["files"].get(k))
                return f"gen-pin {fam}/r{rooms}/s{seed}: SHA-256 drift on {diff}"
        else:
            if p.returncode == 0:
                return f"gen-pin {fam}/r{rooms}/s{seed}: succeeded (base refused {entry['error']})"
        return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS_INT) as ex:
        for err in ex.map(check_gen_pin, pins["generate"]):
            if err:
                pin_errs.append(err)

    # 6b. Deliver pins: 300 unpinned seeds + 7x20 area batches
    for label, key in (("unpinned-300", "deliver_unpinned"), ("area-7x20", "deliver_area")):
        spec = pins[key]
        bp = WORK / f"pin-brief-{label}.json"
        bp.write_text(json.dumps(spec["brief"], indent=2) + "\n", encoding="utf-8")
        out_d = WORK / f"pin-deliver-{label}"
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
                JOBS,
            ],
            cwd=ROOT,
        )
        if p.returncode != 0:
            pin_errs.append(f"deliver-pin {label} exited {p.returncode}: {(p.stderr or p.stdout).strip()[:160]}")
            continue
        try:
            rep = json.loads(p.stdout)
            ddir = out_d / GV / "chunk"
            with (ddir / "manifest.csv").open("r", encoding="utf-8", newline="") as f:
                got_rows = list(csv.DictReader(f))
        except Exception as exc:
            pin_errs.append(f"deliver-pin {label} parse failed: {exc}")
            continue

        new_fam_rows = [r["seed"] for r in got_rows if r.get("archetype") == FAMILY_ID]
        if new_fam_rows:
            pin_errs.append(f"deliver-pin {label} delivered {len(new_fam_rows)} rows of unreviewed `{FAMILY_ID}`")

        got_by_seed = {r["seed"]: r for r in got_rows}
        base_rows = spec["rows"]
        if set(got_by_seed.keys()) != set(base_rows.keys()):
            missing_s = sorted(set(base_rows) - set(got_by_seed))[:5]
            extra_s = sorted(set(got_by_seed) - set(base_rows))[:5]
            pin_errs.append(f"deliver-pin {label} seed set changed (missing={missing_s}, extra={extra_s})")

        got_skipped = {str(s["seed"]): s.get("error") for s in (rep.get("skipped") or [])}
        if got_skipped != spec["skipped"]:
            pin_errs.append(f"deliver-pin {label} skipped set/codes changed")

        drift = 0
        first_drift = None
        for seed_s, base_r in base_rows.items():
            got_r = got_by_seed.get(seed_s)
            if not got_r:
                continue
            for col in ("sha256", "archetype", "shape", "rooms", "layout", "building_type"):
                if got_r.get(col) != base_r.get(col):
                    drift += 1
                    if first_drift is None:
                        first_drift = f"{label}/s{seed_s} {col}={got_r.get(col)!r} != base {base_r.get(col)!r}"
                    break
            else:
                dwg_p = ddir / got_r["file"]
                if not dwg_p.is_file() or sha256_file(dwg_p) != base_r["sha256"]:
                    drift += 1
                    if first_drift is None:
                        first_drift = f"{label}/s{seed_s} DWG file sha256 mismatch"
        if drift:
            pin_errs.append(f"deliver-pin {label}: {drift} row(s) drifted from base (first: {first_drift})")

if pin_errs:
    report("FAIL", "r1_base_pins_generate_and_deliver", "; ".join(pin_errs[:6]))
else:
    report(
        "PASS",
        "r1_base_pins_generate_and_deliver",
        f"all {len(pins['generate'])} generate pins, 300 unpinned deliver seeds, and 140 area deliver seeds match base bit-for-bit with 0 `{FAMILY_ID}` rows",
    )

# 7. Rust test whose name holds `residential_multifamily`
rt_p = run_cmd(
    ["cargo", "test", "--locked", "-p", "bimcraft-core", "-p", "bimcraft-cli", "residential_multifamily"],
    cwd=ROOT,
)
rt_out = (rt_p.stdout or "") + "\n" + (rt_p.stderr or "")
matched_tests = re.findall(r"^test\s+(\S*residential_multifamily\S*)\s+\.\.\.\s+ok$", rt_out, re.MULTILINE)
passed_total = sum(int(m) for m in re.findall(r"test result: ok\.\s+(\d+)\s+passed;\s+0\s+failed", rt_out))
if rt_p.returncode != 0 or passed_total < 1 or not matched_tests:
    tail = rt_out.strip().splitlines()[-6:]
    report(
        "FAIL",
        "r1_rust_test_residential_multifamily",
        f"rc={rt_p.returncode}, passed={passed_total}, matched={matched_tests}: {' | '.join(tail)}",
    )
else:
    report(
        "PASS",
        "r1_rust_test_residential_multifamily",
        f"{len(matched_tests)} matching Rust test(s) passed: {', '.join(matched_tests[:4])}",
    )

# Gate: run repo's own checks and previous check only when all R1 checks passed
if counts["FAIL"] > 0:
    skip_all(
        [
            "repo_cargo_fmt",
            "repo_cargo_clippy",
            "repo_test_generate",
            "repo_test_cli",
            "previous_check_v18_g1_area_engine",
        ],
        "earlier R1 check failed",
    )
    finish()

# 8. Repo's own checks (Rule 9)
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

if counts["FAIL"] > 0:
    report("SKIP", "previous_check_v18_g1_area_engine", "earlier repo check failed")
    finish()

# 9. Previous check (done/v18-g1-area-engine.sh -> v18-g3 -> v18-g5 -> v18-g2 -> v18-g4)
if not PREV_CHECK.is_file() or not os.access(PREV_CHECK, os.X_OK):
    report("FAIL", "previous_check_v18_g1_area_engine", f"missing or not executable: {PREV_CHECK}")
else:
    prev = run_cmd([str(PREV_CHECK), str(ROOT)], cwd=ROOT)
    prev_lines = (prev.stdout or "").splitlines()
    prev_summary = next((ln for ln in reversed(prev_lines) if ln.startswith("SUMMARY:")), "(no summary)")
    if prev.returncode != 0:
        prev_fails = [ln for ln in prev_lines if ln.startswith("FAIL ")]
        detail = "; ".join(prev_fails[:4]) if prev_fails else (prev.stderr or prev.stdout).strip()[:240]
        report("FAIL", "previous_check_v18_g1_area_engine", f"exited {prev.returncode} ({prev_summary}): {detail}")
    else:
        report("PASS", "previous_check_v18_g1_area_engine", prev_summary)

finish()
PY
exit "$rc"
