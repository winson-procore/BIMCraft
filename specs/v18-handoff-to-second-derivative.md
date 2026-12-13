# V18 handoff to second-derivative

BIMCraft generator revision for the **17 December 2026** freeze. Look of the apartment family (including Hall, not Lobby) was approved 13 December 2026. This note is what you can build **today**, how to mix families and options, and what a **40% token-size reduction** actually unlocks.

Nothing here is copied from a dataset.

## 1. Git provenance

| | |
|---|---|
| Repo | BIMCraft (`main`) — this is the V18 generator, same content as the synthetic-generator checkout |
| Commit | `62ebd6de4e12ecbb4b0dbc5ff98ea62e2936a846` |
| Tip | `Rename the apartment circulation room from lobby to hall.` (on top of R6 merge `#66`) |
| Recommended `VERSION` | `dwg_generator-0.3.0+62ebd6de4e12` (`BIMCRAFT_GENERATOR_VERSION` at release build) |
| Archive SHA-256 | not precomputed here |

Build:

```bash
BIMCRAFT_GENERATOR_VERSION=dwg_generator-0.3.0+62ebd6de4e12 \
  cargo build --release --locked -p bimcraft-cli
```

## 2. What landed

| Item | Status |
|---|---|
| **U3** `max_rooms` on v2 briefs (default 15, optional `1..50`) | yes |
| **G4** layout hashes independent of seed/chunk/path; `layout_diversity` on `deliver` JSON | yes |
| **G1** area-driven v2 (`area_m2` or `min_area_m2`+`max_area_m2`) | yes |
| **G2** wider rooms; `failure_rate`, `skip_codes`, `failure_by_building_type`, `failure_by_shape` | yes |
| **G3** two new building types | yes — `commercial`, `dining` |
| **G5** variable exterior/interior wall thickness in `[50, 450]` mm | yes |
| Apartment family `residential-multifamily-low-rise` | yes — reviewed, `weight` 1 (~half of `residential`) |
| Apartment hall + hall bath + ensuite (R3) | yes |
| Apartment on `l_shape` (R4); living `spine_mm` 3800–5000 (R5) | yes |
| Apartment rule pack AP-001–013 | **ready, not switched on** (`pack_id` still null) |
| **G6** multi-storey | **no** — still one storey, `floor = "1"` |
| Arbitrary rotation / angled outlines | **no** — quarter turns and mirroring only |

Slice done-checks (G1–G5, R1–R6) passed, including the 1,000-seed unpinned benchmark, `max_rooms: 18` smoke, 100-seed determinism, and preview rebuilds. This SHA only renames the apartment circulation room; mix, options and hashes of other families are unchanged.

## 3. v2 brief fields and CLI

Receiver commands are unchanged:

```bash
bimcraft-cli deliver --brief brief.json --delivery-id chunk --rights emailed --out <work>/delivery --rerun 0 --jobs 1
bimcraft-cli generate --archetype <archetype> --seed <seed> --rooms <rooms> --rooms-tol 0 \
  --shape <shape> --interior <aligned|jogged> --bumps <on|off> --gridlines <on|off> --out <preview_dir>
bimcraft-cli run --script <preview_dir>/script.bimcraft.txt --save <preview.png>
```

**New / used v2 batch fields** (`schema_version: 2` only):

| Field | Type | Default |
|---|---|---|
| `first_seed`, `count` | required | |
| `building_types` | list of slugs | all seven types below |
| `max_rooms` | integer `1..50` | **15** |
| `area_m2` | whole m² | seed picks size |
| `min_area_m2` + `max_area_m2` | whole m² pair | seed picks size |
| `interior` | `aligned` \| `jogged` | ~50/50 by seed (`mixed` is invalid on v2) |
| `bumps` | `on` \| `off` | ~50/50 by seed |
| `gridlines` | `on` \| `off` | ~50/50 by seed |

Do **not** put `archetype`, `shape`, `rooms`, `rooms_tol`, `area` or `unreviewed` on a v2 batch (`invalid_brief`). Pin those by splitting batches (`building_types`, `max_rooms`, area, flags), not by naming a family in the brief.

**Additive DWGPROPS** (the nine required properties are unchanged): `exterior_wall_mm`, `interior_wall_mm`; when area-driven also `layout_engine=shape-graph-area`, `target_area_m2`, `gross_area_m2`. Manifest v2 still has `building_type`, `archetype`, `shape`, `rooms`, `interior`, `bumps`, `gridlines`, `layout`. `deliver` JSON also has `layout_diversity`, G2 failure fields, and `failure_by_family`.

Preview rebuild: **no new generate flag**. Stamp + seed + the command above is enough. Optional generate pins: `--ext-pen`, `--ext-light`, `--int-pen`, `--int-light` (G5 look); do not use them in fleet deliver.

## 4. G3 slugs (U4)

Stamped `building_type` values:

`office`, `residential`, `clinic`, `hospital`, `educational`, **`commercial`**, **`dining`**.

**No `retail`.** `commercial` and `dining` are already on the intake allow-list (`commercial, mixed-use, industrial, dining, …`). No U4 merge is required for these slugs.

## 5. What we can build (decision table)

v2 `deliver` only uses **reviewed** families. All ten below are reviewed. Unpinned, each **building type** is drawn equally often (then a family of that type by `weight`; every family is `weight` 1). Expected unpinned type share is about **1/7 ≈ 14%** each (gate 5%–35%).

Within `residential`, house and apartment are equal → about **7% of the whole delivery** each. Within `office`, `office-pattern` and `studio-office` split. Within `hospital`, `hospital` and `medical-day` split.

| `building_type` | `archetype` (family) | Spine / look | Default rooms (`deliver.rooms`) | Family can hold (count limits) | Outlines | Area pin | Notes |
|---|---|---|---|---|---|---|---|
| `office` | `office-pattern` | corridor, optional 45° shell chamfers on this family only | 10–15 | 7–59 | all nine | any | lifts with `max_rooms` > 15 |
| `office` | `studio-office` | reception + corridor + studio | 7–15 | 7–16 | all nine | any | lifts only to **16** |
| `residential` | `house` | lived-in rooms, hall as in a house | 8–12 | 5–30 | all nine | any | **does not lift** until `deliver.rooms` is raised (hi is 12 < 15) |
| `residential` | `residential-multifamily-low-rise` | **living-room hub**, Hall, hall bath, ensuite | **6–10** | 6–14 | **six:** bar, l_shape, corner_notch, t_shape, side_nub, opposite_wings | **50–180 m²** only | **does not lift** (hi 10). Not on court / stepped / narrow_bar |
| `clinic` | `clinic` | clinic programme | 10–14 | 8–25 | all nine | any | **does not lift** (hi 14) |
| `hospital` | `hospital` | hospital programme | **15 only** | 15–85 | all nine | any | lifts with `max_rooms` (pack may refuse some large graphs) |
| `hospital` | `medical-day` | day department, **no exterior door** | 10–15 | 10–69 | all nine | any | lifts with `max_rooms` |
| `educational` | `school` | school | 10–13 | 10–30 | all nine | any | **does not lift** (hi 13) |
| `commercial` | `commercial-retail` | sales aisle, sales floor, bays, stock | 9–15 | 9–32 | all nine | any | lifts with `max_rooms`; G3 |
| `dining` | `dining-restaurant` | service aisle, main dining, kitchen | 9–15 | 9–30 | all nine | any | lifts with `max_rooms`; G3 |

**How `max_rooms` really works:** if omitted, every plan has `rooms ≤ 15`. If you set `max_rooms` to 18 (or 24, …):

- a family whose reviewed most is **already 15** is raised to `min(max_rooms, family limit)`;
- a family whose reviewed most is **below 15** keeps that range (apartment stays 6–10, house 8–12, clinic 10–14, school 10–13).

So a 40% smaller tokenizer does **not** make apartments or houses bigger by itself. Raising those needs a family-file change (`deliver.rooms`) and a look yes.

Shapes (all families except the apartment): `bar`, `narrow_bar`, `l_shape`, `corner_notch`, `stepped`, `t_shape`, `side_nub`, `opposite_wings`, `court`. All axis-aligned. Apartment skips the three that refused often.

G5 walls (seed + type, even mm): residential ~200–280 ext / 100–140 int; office ~200–300 / 100–150; commercial ~220–320 / 100–150; dining ~220–320 / 110–150; clinic/hospital/school a little heavier. Always in `[50, 450]`.

## 6. Options to use (fleet)

**Unpinned (simplest):** one batch, no `building_types`. Mix ≈ seven types, flags ≈ 50/50, rooms from the table, `max_rooms` 15. Good default if the 40% win is only headroom.

**Control mix:** split batches, e.g. 40% residential / 20% office / 10% each of the rest. You cannot name a family in a v2 brief; to prefer apartments over houses, either accept the 50/50 split inside `residential` or raise apartment `weight` in a follow-up (not in this SHA).

**Bigger / more complex plans (token cut):**

1. First lever: **`gridlines: "off"`**. Gridlines were ~4.8–6k tokens/plan and ~48% region-count drift. With a 40% smaller encoding, **keep them off** until you measure; they are the expensive option, not the complexity option.
2. Second lever: **`max_rooms`: 18** on batches of families that lift: `office`, `hospital`, `commercial`, `dining`. Spec’s safe ceiling under the old 32k window was **18 rooms + gridlines off**. After a 40% cut, **20–24 rooms + gridlines off** is the thing to **smoke**, not to assume: hospital/medical-day/office-pattern/retail/dining can ask for those counts; packs and `unplaceable_*` will skip some; apartment/house/clinic/school will **not** grow.
3. Third lever: **area-driven** batches (`min_area_m2` / `max_area_m2`). Apartments only take **50–180 m²** (larger residential targets go to `house`). Office/hospital/school/etc. take the brief’s area. Use this for “bigger footprint”, not more rooms.
4. Fourth lever: **`interior`: `jogged`** and **`bumps`: `on`** for more outline noise (same room count, more wall jogs). Pin them on if you want complexity without more tokens from extra rooms.
5. Do **not** turn the apartment pack on in this freeze (`pack_id` null). Switching it on discards attempts and needs its own yes.

Suggested first V18 mix if you want both coverage and some larger plans:

```json
{
  "schema_version": 2,
  "batches": [
    {
      "first_seed": 1000000,
      "count": 400,
      "building_types": ["residential", "clinic", "educational"],
      "max_rooms": 15,
      "gridlines": "off"
    },
    {
      "first_seed": 2000000,
      "count": 400,
      "building_types": ["office", "hospital", "commercial", "dining"],
      "max_rooms": 18,
      "gridlines": "off"
    }
  ]
}
```

Measure token p90 on that, then a 40-seed smoke of `max_rooms: 24` on `office`+`commercial`+`dining` only before widening the fleet.

## 7. 1,000-seed verification

Done-checks on the merged G/R slices ran the section-4 checklist (unpinned 1,000, G4 duplicate ≤ 5%, G2 failure ≤ 15%, `max_rooms` 18 smoke, 100-seed bit-identical reruns, 20 preview PNGs, G3 200-seed per new type, G5 thickness/jamb). **Re-run the 1,000-seed unpinned brief on `62ebd6de4e12` with `BIMCRAFT_GENERATOR_VERSION=dwg_generator-0.3.0+62ebd6de4e12`** if you need the numeric table in the image notes; apartment room **names** changed (Hall), so apartment DWG bytes and some layout hashes for that family differ from R6.

U3 invalid `max_rooms` (`0`, `51`, `15.5`, `"15"`) → `invalid_brief` (tested).

## 8. Rights

Clean-room: no customer drawings, no Autodesk families. Licenses/NOTICE unchanged. Apartment counts/sizes/links are the project’s own choices.

## 9. Ask back

1. Unpinned seven-type mix vs pinned shares (especially **apartment vs house** inside `residential`).
2. Whether to **raise `deliver.rooms`** on apartment / house / clinic / school to use the token headroom, or only lift the families that already sit at 15.
3. Fleet `max_rooms` (15 vs 18 vs a measured 20–24) and **`gridlines` off** vs 50/50.
4. Area bands per type (apartment hard-stops at 180 m²).
5. Confirm U4 is a no-op for `commercial` and `dining`.
