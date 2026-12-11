---
cursor:
  subagentId: "bc-ae55d528-7506-5d00-8219-e51d0c8d69f2"
---

# BIMCraft (`ToricLabs/synthetic-generator`) — V18 Synthetic Drawing Handoff Spec

You are working inside **`ToricLabs/synthetic-generator` (BIMCraft)** to prepare a candidate generator revision for the **`second-derivative` V18 data freeze**. Everything you need to implement, verify, and report back is specified below.

---

## 1. Context, Priority & Dec 17 V18 Freeze Scope

- **Hard deadline:** **December 17, 2026** (V18 data freeze). If all must-do P0 gates are not verified before Dec 17, `second-derivative` will keep its existing V17 pinned artifacts and roll new deliveries to V19.
- **Must-do for V18:**
  - **G4:** Per-delivery duplicate-layout rate reporting & deterministic cross-chunk layout hashes (hard P0 gate).
  - **U3 `max_rooms` v2 brief contract:** Default to `15` rooms when omitted; honor optional `max_rooms` integer (`1..50`) in `schema_version: 2` briefs.
- **Stretch for V18 (include only what cleanly passes every contract below before Dec 17):**
  - **G1:** Area-driven engine on `schema_version: 2` deliveries.
  - **G2:** Wider room sizes + structured layout failure-rate reporting.
  - **G3:** Two new building types.
  - **G5:** Variable wall thickness.
- **Explicitly Out of Scope for V18 (do NOT include):**
  - **G6 (multi-storey / `floor > 1`)** — deferred post-V18; intake hardcodes single-storey `floor = "1"`.
  - Customer-mined distributions, customer templates, or any customer drawings (hard rights invariant: 100% procedural/seed-driven, `NO_CUSTOMER_DRAWINGS = true`).
  - Structural grids/MEP/3D/IFC/drafting-imperfection pipelines (post-V18).

---

## 2. Universal CLI, DWG & Metadata Contract (Must Hold Across All Changes)

`second-derivative` builds `bimcraft-cli` with `cargo build --release --locked` and invokes it in chunked fleet runs (default 50 seeds/chunk) using these exact commands:

```bash
# Delivery invocation
bimcraft-cli deliver \
  --brief <brief.json> \
  --delivery-id chunk \
  --rights emailed \
  --out <work>/delivery \
  --rerun 0 \
  --jobs 1

# Preview rebuild invocation (per delivered seed, from DWG custom properties)
bimcraft-cli generate \
  --archetype <archetype> \
  --seed <seed> \
  --rooms <rooms> \
  --rooms-tol 0 \
  --shape <shape> \
  --interior <aligned|jogged> \
  --bumps <on|off> \
  --gridlines <on|off> \
  --out <preview_dir>

bimcraft-cli run --script <preview_dir>/script.bimcraft.txt --save <preview.png>
```

**Non-negotiable invariants:**
1. **DWG format & units:** Valid DWG release **`>= R2004 (AC1018)`** (baseline `AC1032 / R2018`; R2000 strips custom properties and is rejected). Units declared in **`mm`**.
2. **Layers:** Must include wall layer `A-WALL` (mandatory), door layer `A-DOOR`, and window layer `A-GLAZ`; keep `A-AREA-BNDY`, `A-AREA-IDEN`, `A-ANNO-SYMB` consistent with `0.2.1`. Preserve CAD blocks where used (block instancing saves ~13.5%–16.4% / 2,450–3,710 tokens per plan).
3. **Mandatory DWG custom properties (`DWGPROPS`):** All 9 properties below must be stamped into every DWG and match `<out>/<generator_version>/chunk/manifest.csv` and the brief pins exactly (additive string properties are allowed, but never rename, omit, or change types of these 9):

| Property | Format / Allowed Values |
|---|---|
| `generator_version` | `dwg_generator-<semver>+<12-hex>` (injected via `BIMCRAFT_GENERATOR_VERSION`) |
| `brief_schema` | `"2"` |
| `building_type` | Plain lowercase slug matching `^[a-z][a-z-]*$` (no spaces, underscores, or parentheticals) |
| `archetype` | Non-empty string |
| `shape` | Non-empty string |
| `rooms` | Positive integer string (`>= 1`) |
| `interior` | `"aligned"` \| `"jogged"` |
| `bumps` | `"on"` \| `"off"` |
| `gridlines` | `"on"` \| `"off"` |

4. **Seed partition & determinism:** `delivered_seeds ∪ skipped_seeds == brief_seeds` with zero overlap/missing seeds. An all-skipped chunk must return JSON `{"error": "empty_delivery", "message": "..."}`. Identical `(brief, seed)` must produce bit-identical DWG SHA-256 (or identical skip `error` code) on rerun.
5. **Preview parity:** `bimcraft-cli generate` + `run --save` must output a valid PNG (`>= 10 KB`) and a non-empty deterministic layout hash in `<preview_dir>/manifest.json` (`"building"`). Numbered manifest building names (`b<9-digit seed>`) differing from `"building"` are already supported at intake.
6. **Licenses & rights:** Preserve license/NOTICE files (`LICENSE-APACHE`, `LICENSE-MIT`, `NOTICE`, `acadrust`, IBM Plex OFL) and zero customer drawings.

---

## 3. Deliverable Contracts: U3 `max_rooms` + G1–G5

### U3 — `max_rooms` Contract on `schema_version: 2` Briefs (**MUST-DO for V18**)
- **Default when omitted:** **`15` rooms** (matches `0.2.1`; across 158,835 V17 production buildings at cap 15, `4.25%` already exceed the 32,768-token context window, leaving `0.75 pp` headroom below the `5.0%` gate).
- **Optional `max_rooms` batch field:** Honor an optional whole integer **`max_rooms`** in **`1..50`** on each batch object in `schema_version: 2` briefs:
  ```json
  {
    "schema_version": 2,
    "batches": [
      {
        "first_seed": 1000000,
        "count": 50,
        "building_types": ["office"],
        "max_rooms": 18,
        "gridlines": "off"
      }
    ]
  }
  ```
- **Validation:** Reject non-integers or values outside `1..50` with a clear `invalid_brief` JSON error. Every delivered plan in the batch must satisfy `1 <= rooms <= max_rooms` (never silently exceeding `max_rooms`).
- **Context-window operational guidance (>15 rooms):** `gridlines: "on"` adds ~4,800–6,000 tokens/plan and causes ~48% variation region-count drift. Under the 32,768-token V18 window, **`18` rooms with `gridlines: "off"`** is the safe upper ceiling (`>= 20` with `gridlines: "on"` or `>= 24` with `gridlines: "off"` overflows). Ensure `max_rooms > 15` composes cleanly with `gridlines: "off"` without starving shapes or archetypes.

### G4 — Per-Delivery Duplicate-Layout Rate Reporting (**MUST-DO for V18**)
- **Canonical layout hash invariant:** Compute the layout hash (`manifest.json` `"building"` / `manifest.csv` `layout`) strictly from layout geometry/topology — **invariant to `seed`, `delivery_id`, chunk boundaries, and file paths** — so identical layouts across different seeds or chunks always hash identically.
- **Required JSON stdout field from `bimcraft-cli deliver`:**
  ```json
  "layout_diversity": {
    "delivered_rows": 50,
    "distinct_layouts": 49,
    "duplicate_rows": 1,
    "duplicate_layout_rate": 0.02,
    "max_copies_per_layout": 2,
    "top_layouts": [{"layout": "<hash>", "copies": 2}],
    "by_building_type": {
      "office": {"delivered_rows": 10, "distinct_layouts": 10, "duplicate_layout_rate": 0.0}
    }
  }
  ```
- **How `second-derivative` U5 verifies this:** After running all chunks, U5 aggregates the `layout` column across the full finalized `manifest.csv` (25k–100k seeds) and compares against previously accepted deliveries. BIMCraft's single-invocation G4 report must match U5's calculation on the same delivery within **`±0.1%`**.
- **Hard duplicate-rate targets (on `N >= 1,000` seeds):**
  - Overall `duplicate_layout_rate <= 5.0%` (warn `> 2.0%`)
  - Per-`building_type` duplicate rate `<= 10.0%` (warn `> 5.0%`)
  - Top-10 layout share `<= 5.0%` (warn `> 2.0%`)
  - Max copies of any single layout `<= max(10, 0.005 * N)` (warn `> max(5, 0.002 * N)`)
  - Cross-delivery overlap with prior accepted deliveries `<= 15.0%`

### G1 — Area-Driven Engine on `schema_version: 2` Deliveries (*Stretch for V18*)
- Run the area-driven layout engine through `bimcraft-cli deliver` for `schema_version: 2` briefs while keeping all 9 mandatory `DWGPROPS` unchanged (additive metadata like `layout_engine` or `gross_area_m2` is fine).
- **Backward compatibility & area brief fields:** Existing v2 briefs without area fields must still work (seed picks area). Any optional area parameter on a batch (e.g., `area_m2` or `min_area_m2` / `max_area_m2`) must use **whole integers (m²)** — never floats — so canonical plan hashes stay deterministic across Go and Python.
- **Preview parity:** `bimcraft-cli generate` must rebuild the exact same area-driven layout and layout hash from stamped properties + seed. If a new CLI flag is needed for preview rebuild, document it explicitly in the handoff output.
- **Quality floor:** `>= 98%` R1/R2 pass rate on a 1,000-seed sample and `duplicate_layout_rate <= 5.0%`.

### G2 — Wider Room Sizes & Layout Failure-Rate Reporting (*Stretch for V18*)
- Widen room size distributions across archetypes without producing sliver/degenerate rooms, overlapping walls, or plan extents outside `[3,000, 2,000,000]` mm.
- **Required failure-rate fields in `bimcraft-cli deliver` JSON stdout:**
  - `requested_seeds`, `delivered_seeds`, `skipped_seeds`, `failure_rate` (`skipped_seeds / requested_seeds`)
  - `skip_codes`: `{code: count}` map for every skipped seed
  - `failure_by_building_type` and `failure_by_shape`: `{requested, delivered, skipped, failure_rate}` per type and per shape
- **Thresholds** (baseline `0.2.1` skip rate is `~0.19%–0.22%` across 100k seeds):
  - Overall `failure_rate <= 15.0%` (target `<= 5.0%`)
  - Per-`building_type` and per-`shape` `failure_rate <= 25.0%` (no shape or type silently starved below 5% share)
  - Deterministic skip codes; never crash non-zero on normal unplaceable seeds.

### G3 — Two New Building Types (*Stretch for V18*)
- Add two genuinely distinct building types with authentic room taxonomies, adjacency rules, and reviewed archetypes (not re-skinned copies of `office`, `residential`, `clinic`, `hospital`, `educational`).
- **Slug format:** Must match `^[a-z][a-z-]*$` (never `commercial (retail)` or underscores).
- **`commercial` vs. `retail` intake contract (CRITICAL):**
  - **`commercial`** is **already accepted** out-of-the-box at `second-derivative` intake (as are `mixed-use`, `industrial`, `dining`, `assembly`, `library`, `research`, `sports`, `agricultural`, `utility`, `parking`, `university`).
  - **`retail`** is **currently REJECTED** at `second-derivative` intake (raises an unrecognized-type error). **If you choose `retail` (or any other slug outside the list above, e.g., `hotel`, `warehouse`, `multifamily`), flag it explicitly in your handoff output** so `second-derivative` lands its intake update (U4) before building the image or ingesting deliveries.
- **Smoke floor per new type:** 200 seeds across all shapes with `<= 15%` skip rate, `<= 5%` duplicate-layout rate, and `>= 98%` R1/R2 pass rate.

### G5 — Variable Wall Thickness (*Stretch for V18*)
- Vary double-line wall thicknesses realistically across wall functions (exterior/structural vs. interior partitions) and across seeds/building types.
- **Hard intake geometry constraints:**
  - Every double-line wall face-to-face thickness MUST stay within **`[50, 450]` mm** (hard R1.5 gate; modal thickness outside `[50, 450]` mm drops the entire plan to R0).
  - Recommended bands: **`100–200` mm** interior partitions, **`200–400` mm** exterior/structural walls.
  - Double-line wall share remains **`>= 50%`** of total wall length.
  - Jamb lines across varied wall thicknesses must close cleanly within **`1.0` mm** (`<= 1,000` mm max jamb), preserving door/window hosted share **`>= 80%`** with no R1/R2 regression on a 1,000-seed sample.
  - Any wall-thickness DWG properties (e.g., `exterior_wall_mm`, `interior_wall_mm`) are additive strings only.

---

## 4. P0 Acceptance Gates & Pre-Handoff Verification Checklist

Before declaring a candidate revision ready, run and pass all checks below:

- [ ] **Clean release build:** `cargo build --release --locked` succeeds with `BIMCRAFT_GENERATOR_VERSION` embedded cleanly (`dwg_generator-<semver>+<12-hex>`).
- [ ] **1,000-seed unpinned benchmark (`max_rooms` omitted → default `15`):**
  - [ ] Every delivered DWG is `>= R2004` (`AC1032`), `mm` units, has `A-WALL`/`A-DOOR`/`A-GLAZ`, and stamps all 9 required `DWGPROPS` matching `manifest.csv`.
  - [ ] All delivered rows satisfy `1 <= rooms <= 15` and `p90 - p10 >= 2` rooms per archetype.
  - [ ] All 9 baseline footprint shapes (`bar`, `corner_notch`, `court`, `l_shape`, `narrow_bar`, `opposite_wings`, `side_nub`, `stepped`, `t_shape`) appear, each within **5%–20%** share.
  - [ ] Every active building type has **5%–35%** share (unpinned) and matches pinned weights within **±2.0 pp** (weighted/pinned test).
  - [ ] Unpinned binary flags (`interior`, `bumps`, `gridlines`) each land within **45%–55%**.
  - [ ] **G4 duplicate-layout gate:** `duplicate_layout_rate <= 5.0%`, per-type `<= 10.0%`, `top10_layout_share <= 5.0%`, `max_copies <= 10`, and layout hashes match identically when re-run in 50-seed chunks vs. one 1,000-seed batch.
  - [ ] **G2 failure-rate gate:** Overall `failure_rate <= 15.0%`, per-type and per-shape `<= 25.0%`, `delivered + skipped == 1,000`.
- [ ] **U3 `max_rooms` override smoke:**
  - [ ] Batch with `"max_rooms": 18, "gridlines": "off"` delivers plans up to 18 rooms (`1 <= rooms <= 18`), zero plans `> 18`, and `duplicate_layout_rate <= 5.0%`.
  - [ ] Invalid `max_rooms` (`0`, `51`, `15.5`, `"15"`) returns structured `invalid_brief` error.
- [ ] **Determinism check:** Re-running at least 2 chunks (100 seeds) produces **0** SHA-256 or skip-code mismatches.
- [ ] **Preview rebuild check:** At least 20 sampled seeds (spanning all building types, shapes, G1/G5 variants, and `max_rooms: 18`) rebuild via `bimcraft-cli generate` + `run --save` into valid PNGs (`>= 10 KB`) with non-empty `manifest.json` `"building"` hashes matching `manifest.csv` `layout`.
- [ ] **G3 / G5 targeted checks (if included):** 200-seed smoke per new G3 building type; verify G5 wall thicknesses stay strictly inside `[50, 450]` mm with `>= 50%` double-line share and clean `1.0` mm jamb closure.
- [ ] **Rights & licenses:** Confirm zero customer drawings/templates and intact license/NOTICE files.

---

## 5. Requested Handoff Output Back to `second-derivative`

Return a concise handoff summary containing:

1. **Git provenance:** Full 40-char commit SHA (and tag if created) on `ToricLabs/synthetic-generator`, archive tarball SHA-256 (if precomputed), and recommended `VERSION` semver bump (e.g., `dwg_generator-0.3.0+<12-hex>`).
2. **Included deliverables:** Exact checklist of which items landed (**U3 `max_rooms`**, **G4**, and any of **G1 / G2 / G3 / G5**).
3. **Updated `schema_version: 2` brief schema & CLI changes:** Exact field names/types added to batch objects (`max_rooms`, any G1 area keys), any new additive `DWGPROPS` / `manifest.csv` columns, and any new `bimcraft-cli generate` flags needed for preview rebuild.
4. **G3 building-type slugs (if G3 landed):** Exact `building_type` slugs stamped, explicitly flagging **`retail`** or any slug outside `{commercial, mixed-use, industrial, dining, assembly, library, research, sports, agricultural, utility, parking, university}` so `second-derivative` merges its intake update (U4) first.
5. **1,000-seed verification metrics table:**
   - `requested_seeds`, `delivered_seeds`, `skipped_seeds`, `failure_rate`, top `skip_codes`, worst per-type/per-shape failure rate
   - `distinct_layouts`, `duplicate_layout_rate`, `top10_layout_share`, `max_copies_per_layout`, worst per-type duplicate rate, cross-chunk hash agreement (`pass/fail`)
   - Distribution summary: building-type shares, shape min/max shares, room `min/p50/p90/max`, flag splits (`interior`, `bumps`, `gridlines`)
   - U3 `max_rooms: 18` + `gridlines: "off"` smoke metrics (room range, failure rate, duplicate rate)
   - Determinism mismatches (`0` required) & preview rebuild pass count (`20/20` required)
