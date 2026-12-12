# V18 Residential Shape Generator

## Goal

Make the shape graph generator draw apartment plans: one dwelling to a plan, with a living room in the middle that the other rooms open onto, as the unit plans in residential plan datasets look. The work is for the V18 run (freeze: December 17, 2026), so everything in `specs/v18-synthetic-drawing-handoff.md` still holds.

Nothing is copied from a dataset. No dataset file, traced geometry, plan or number goes into the repo.

Rotation stays out. The engine keeps the quarter turns and mirroring it has; any other turning happens later, after tokenization, in the corpus build.

## What the generator already does

Tried by hand on December 11, 2026, with the release build of this code and no change to it: three family files, each on the nine outlines, 6 to 10 rooms. Of the trial's files only the last family file is in the repo, as `specs/v18-apartment-trial-family.json`; the recipe it holds is under R1. The measures are defined below.

| Family file | Built | Hub is a lived-in room | Hub reach, median | Hub side ratio, median and largest |
|---|---|---|---|---|
| A hall on the spine, as `house` has | 88 of 90 | 5% | 0.71 | 4.3 and 10.3 |
| The living room on the spine (3.2 m least side), no hall | 76 of 90 | 100% | 0.86 | 3.0 and 5.4 |
| The living room on a wider spine (4.2 m), no hall | 124 of 180 | 100% | 0.83 | 2.0 and 3.2 |

What this says:

- **The spine is the hub.** Every family today puts a corridor on the spine, so the most connected room of every plan is a corridor. With the living room there, the plan is a living room with the other rooms around it. A family file does this alone; no new layout code is needed.
- **The spine's least side sets the living room's proportions.** The engine draws the spine at its room type's least side. From 3.8 m up, 95% of hubs are under 3.5 to 1.
- **Five outlines suit it.** At 4.2 m, `bar`, `corner_notch`, `t_shape`, `side_nub` and `opposite_wings` built 99 of 100. `l_shape` built 13 of 20, `stepped` 8, `narrow_bar` 4, `court` none.
- **It has a largest size.** Asked for a gross area on those five outlines, it built 95 of 100 at 130 m², 45 of 50 at 180 m² with 10 rooms, and 5 of 100 at 230 m².

So the slices are the family (R1), then its delivery (R2), then balconies (R3). A hub layout of its own is not planned: see Later.

## Rules for every slice

1. **The receiver's contract holds.** Sections 2 and 4 of `specs/v18-synthetic-drawing-handoff.md` are true after every slice. The earlier V18 checks (`done/v18-g4-layout-gate.sh`, `done/v18-g2-failure-gate.sh`, `done/v18-g5-wall-thickness.sh`, `done/v18-g3-building-types.sh`, `done/v18-g1-area-engine.sh`) are never edited and still pass. Each slice's check runs the previous slice's check, so the whole chain is proven again. A slice that makes a check of an earlier slice untrue on purpose says so in its section, runs the check before that one, and repeats what is still true.
2. **No new flag, no new brief field.** The receiver's two fixed commands (handoff section 2) deliver an apartment and rebuild its preview. What makes a plan an apartment is in its family file.
3. **Nine outlines, nine properties.** `shape` stays one of the nine ids in `shapes.json`. No new DWG property or `manifest.csv` column is required: `archetype` already names the family. Nothing new is called `layout`; that column is the layout hash.
4. **Existing families do not change.** Two pins. Their hashes are recorded from the base branch when the check is written, and kept under `done/`, in the check or in a file beside it:
   - *Generate pin.* For each of the nine families that exist today, seeds 1, 2 and 3 at the fewest and at the most rooms it delivers (`deliver.rooms`), with `--rooms-tol 0` and no other flag: every file `generate` writes has the same SHA-256 as on base.
   - *Deliver pin.* Two `schema_version: 2` briefs, run with the receiver's `deliver` command (the check may give it more `--jobs`): 300 unpinned seeds; and seven area batches of 20 seeds, one for each building type, with the area ranges `done/v18-g1-area-engine.sh` uses. For each seed, `sha256`, `archetype`, `shape`, `rooms` and `layout` are the same as on base. In R1 that is every row. From R2 on it is every row that is not the new family's, and every base row of a building type other than `residential` is still there.
5. **Clean-room.** No file, number or geometry from a plan dataset. Counts, sizes and links are the project's own choices, and the family file's `review.note` says so.
6. **The engine names no room kind.** `the_engine_quotes_no_room_kind` stays green: what is special about a room is said in the family file.
7. **Never crash.** A plan that can't be made is refused with one of the codes the engine has today.
8. **Docs with the slice.** Its paragraph goes in `docs/areas/graph-generator.md` when it lands. `CLAUDE.md`'s map changes only for a new module.
9. **The shape of a done check.**
   - *The build.* It builds the CLI as the earlier checks do, `cargo build --release --locked -p bimcraft-cli` with `BIMCRAFT_GENERATOR_VERSION=dwg_generator-0.3.0+0123456789ab`, and runs `target/release/bimcraft-cli`. A drawing holds the version of the build that made it, so without that fixed version every recorded hash would change with the commit.
   - *The order.* Its own checks run first. The previous check runs last, and only when its own pass, so the proof that it fails on base is quick.
   - *The repo's own checks.* Before the previous check it runs `cargo fmt --check`; `cargo clippy --locked -p bimcraft-core -p bimcraft-cli --all-targets -- -D warnings`; the generator's unit tests, `cargo test --locked -p bimcraft-core --lib generate::`; and the CLI's tests, `cargo test --locked -p bimcraft-cli`. All four pass on base (December 12, 2026). No workflow runs on this repository's pull requests today, so nothing else stands between a slice and `main`.
   - *The output.* It prints `PASS`, `FAIL` and `SKIP` lines as the earlier checks do.

## How the look is measured

For one built plan, from the `topology-graph.json` and `building-ir.json` that `generate` writes:

- **Hub**: the room with the most links (doors and openings) to other rooms. The outside door does not count. A tie goes to the larger room.
- **Lived-in hub**: the hub's `role` is not `circulation`.
- **Hub reach**: the hub's links, divided by the number of other rooms.
- **Hub side ratio**: the longer side of the box around the hub's rectangles (`spaces[].bounds`), divided by the shorter.
- **Hub neighbours**: the rooms that share at least 600 mm of wall with the hub.
- **Hub outside wall**: the length of the hub's edge that no other room shares, in metres.
- **Net area**: the sum of the rooms' `area_m2`.

**The sample** is 180 runs of `generate`: each of the nine outlines (`--shape`) with seeds 1 to 20; `--rooms` is 6 plus the seed's remainder by 5; `--rooms-tol 0`; `--interior jogged` for an odd seed and `aligned` for an even one; `--bumps on` when 3 divides the seed, else `off`; `--gridlines off`.

## R1 Apartment Family

Slice `v18-r1-apartment-family`. Previous check: `done/v18-g1-area-engine.sh`. The rules for every slice and the measures above are part of this section.

Add one built-in family that draws apartments. It is not reviewed yet, so nothing delivered changes.

Requirements:

- The file is `crates/core/data/shape-families/residential-multifamily-low-rise.json`, with `family` `residential-multifamily-low-rise`; `building_type` `residential (multifamily low-rise)`, so a drawing's `building_type` stays `residential`; `pack_id` null, as `school`, `commercial-retail` and `dining-restaurant` have; `review.status` `unreviewed`; and `deliver` `{"rooms": [6, 10], "rooms_tol": 0}`.
- The living room is on the spine and there is no corridor. The recipe the trial used:

  | Room type | `kind` | `role` | `place` | `count` | Opens off |
  |---|---|---|---|---|---|
  | `entry` | `entry` | `circulation` | `entry_end` | 1 | the outside door |
  | `living` | `living` | `shared` | `spine` | 1 | `entry`, `dining` |
  | `dining` | `dining` | `shared` | `spine` | 0 to 1 | `entry`, `living` |
  | `kitchen` | `kitchen` | `shared` | `off_spine` | 1 | `living` |
  | `bedroom` | `bedroom` | `private` | `off_spine` | 1 to 3 | `living` |
  | `bath` | `bath` | `private` | `off_spine` | 1 to 2 | `living`, `bedroom` |
  | `storage` | `storage` | `support` | `beside_parent` | 0 to 3, at most 1 for each bedroom | `bedroom` |
  | `laundry` | `laundry` | `service` | `off_spine` | 0 to 1 | `living` |

  The kinds, roles, places and counts are as the table says. The trial's file is `specs/v18-apartment-trial-family.json`: on the base code it passes every gate under "Done when" that is measured on the sample (tried again on December 12, 2026). The built-in file can be that file as it is. Its sizes, link types and contents are the builder's to change, inside the gates. In the trial a least side of 3.8 to 4.4 m for the two spine rooms passed every gate. Two spine room types need a `parent` link each way between them, and one from `entry` to each.
- There is no balcony room type yet. Until R3 draws a balcony outside the outline, one would come out as an ordinary walled room in the middle of the plan.
- `generate --archetype residential-multifamily-low-rise` is refused with `unreviewed_family`, and builds with `--unreviewed allow`. The CLI's usage text names the family.
- A Rust test whose name holds `residential_multifamily` builds the family for 20 seeds, sees the refusal without `unreviewed`, and sees one seed write the same files twice.

Done when, on the sample run with `--unreviewed allow`:

- Every run ends as a built plan, or as a refusal with `unplaceable_shape` or `unplaceable_graph`.
- At least five outlines build 18 or more of their 20 runs.
- Every built plan has the number of rooms asked for, with one `entry`, one `living`, one `kitchen`, at least one `bedroom` and at least one `bath`. `dining`, `storage` and `laundry` each appear in at least 10 built plans.
- Of the built plans:
  - the hub is lived-in in at least 95%;
  - the median hub reach is at least 0.75, and the reach is at least 0.5 in at least 95%;
  - the median hub side ratio is at most 2.3, and the ratio is at most 3.5 in at least 90%;
  - the hub has four or more neighbours in at least 90%;
  - the hub has 3 m or more of outside wall in at least 95%;
  - the median net area is from 70 to 130 m².
- 20 built plans, run again, write the same files.
- Nothing delivered changes: both pins of rule 4 hold for every row, and no delivery holds a row of the new family.
- The check leaves a look report in `target/v18-residential-look/` for the person who decides R2: `report.json` (for every run, whether it built or its refusal code, and its measures), a PNG of at least four built plans of each outline that has that many (`run --script … --save`), and an `index.html` that shows them with their numbers.

## R2 Delivery

Slice `v18-r2-apartment-delivery`. Previous check: `done/v18-g1-area-engine.sh`.

`done/v18-r1-apartment-family.sh` is not run by this slice's check, because R2 makes two of its checks untrue on purpose: it requires the family to be unreviewed, and no delivery to hold its rows. This check repeats what is still true of R1 instead: R1's family file requirements other than `review.status`, every gate of its sample run (with no `--unreviewed`), the 20 reruns, its Rust test and the look report.

Approved for delivery: Winson Chu, December 12, 2026. The look report of R1, made by its check on `main` after PR #61, was looked at and approved as it is. The check fails without this line.

Settled with the approval:

- **The share.** The family's `weight` stays 1, so it takes about half of the `residential` seeds, about 7% of an unpinned delivery.
- **The outlines.** Delivery gives every family each of the nine outlines equally often, and this family is refused on about 30% of its seeds that way. So a family file may name the outlines it is delivered on, and a seed of that family picks among those. This family names `bar`, `corner_notch`, `t_shape`, `side_nub` and `opposite_wings`.
- **Area-driven seeds.** `done/v18-g1-area-engine.sh` asks `residential` for 130 to 230 m², and this family rarely builds past 180 m². So a family file may give the gross areas it is delivered at, and an area-driven seed whose target is outside them goes to another family of its building type. This family is delivered at targets up to 180 m².
- **Counting refusals by family.** `deliver`'s reply gains `failure_by_family`, and the floor below is measured on the family itself.

Requirements:

- The family is `reviewed`, and `schema_version: 2` deliveries draw it for `residential`, with `weight` 1.
- **Outlines.** The family file's `deliver` may hold `shapes`, a list of ids from `shapes.json`, none twice. A seed of a family that has it picks its shape among those, with the same salt as today. A family without it keeps all nine, and its bytes. A bad list is refused when the family is read, with an error that says what to fix. The apartment family names the five outlines above, and none of its delivered rows has another.
- **Areas.** The family file's `deliver` may hold `area_m2`, the least and the most gross area it is delivered at, in whole square metres. An area-driven seed whose family has a range that does not hold its target is given another family of the same building type whose range holds it, or that has no range, as today's weighted pick would choose among those. Such a seed is drawn exactly as on base: same `sha256`, `archetype`, `shape`, `rooms` and `layout`. A seed with no area target is not moved. The apartment family's range ends at 180 m².
- **Refusals by family.** `deliver`'s reply has `failure_by_family`: for each `archetype` delivered or refused, `requested`, `delivered`, `skipped` and `failure_rate`, as `failure_by_building_type` has them. A seed counts under the family it was finally given. Nothing else in the reply changes.
- **The new building type floor (G3) holds for the family.** In a `residential` batch that holds at least 200 of its seeds:
  - at most 15% of them are refused, by `failure_by_family`;
  - at most 5% of its rows repeat a layout;
  - at least 98% pass the receiver's wall rules, as the earlier checks measure them;
  - its rooms spread by at least 2 between the 10th and the 90th percentile.
- The handoff's 1,000-seed benchmark (section 4) passes with the family in.
- 20 delivered seeds of the family rebuild with the receiver's preview command as it stands, into a PNG of at least 10 KB and a `building` hash equal to `layout`.
- Two reruns of 100 seeds give the same SHA-256 for every file, and the same refusal codes.
- The deliver pin of rule 4 holds in its R2 form, with the hashes R1 recorded (`done/v18-r1-base-pins.json`). The generate pin holds for the nine families that were there before R1.
- `generate --archetype residential-multifamily-low-rise` builds without `--unreviewed`, on each of its five outlines.
- `docs/areas/graph-generator.md` says what `deliver.shapes`, `deliver.area_m2` and `failure_by_family` do, and names the new `archetype` value the receiver will see.

## R3 Balconies

Slice `v18-r3-balconies`, **not queued**, and most likely after the freeze. Previous check: `done/v18-r2-apartment-delivery.sh`.

A family file can mark a room type as outdoor. What is drawn then:

- The room stands against the outside of the enclosed plan, beside the room that opens onto it.
- The wall between the two is an exterior wall, with the door in it.
- Its other edges are a parapet: a wall type from 50 to 450 mm thick, with no window.
- It keeps its boundary, its tag, and its node and link in the topology graph. Whether gross area counts it is settled before the slice is queued.
- The receiver's wall rules still pass at 98%, and double-line walls stay at least half of the wall length.
- A plan with no outdoor room keeps its bytes.

The apartment family then gains a `balcony`. Its drawings change, so it needs a new yes.

## Later, not sliced

- A lobby between the living room and the baths, so that a bath does not open onto the living room.
- A spine drawn wider than its least side, from a range in the family file.
- A hub layout of its own: a squarer hub with rooms on all four sides. Only if the look report shows the lived-in spine is not enough.
- A graph rule pack for apartments.
- Two dwellings either side of a stair and landing.

## Out Of Scope

- Rotation inside BIMCraft beyond the engine's quarter turns and mirroring.
- Skewed exterior walls or angled wings.
- Importing or copying dataset plans.
