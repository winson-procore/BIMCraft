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

So the slices are the family (R1), then its delivery (R2). Then, tried by hand on December 12, 2026: a lobby before the bath (R3), the family on `l_shape` too (R4), a living room of more than one width (R5), and a rule pack that judges apartments (R6). Balconies were dropped on December 12. A hub layout of its own is not planned: see Later.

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
   - *A fast part* (from R3 on). With `ADLC_CHECK_MODE=fast` the check runs its own gates on the sample and the tests of what the slice changes, and prints `SKIP <gate>: fast mode` for the rest: the previous check, the 1,000-seed benchmark, the reruns of 100 and the batches of 200 or more seeds. With `ADLC_CHECK_MODE=full`, or none, it runs everything. A gate that fails fast fails full.
10. **Checks a later slice can run** (from R3 on). R3, R4 and R5 change the apartment family's drawings, each on purpose. So their checks state what is true of the family as gates (counts, kinds, links, measures, outlines it includes), never as the exact file, hashes of its drawings or its rows in a pin, and never compare the engine's code with base. Then each slice's check runs the one before it, as rule 1 says. What a slice must not change in the engine is for its reviewer, not its check.

**Approval of R3 to R5.** Winson Chu, December 12, 2026: the look of R3, R4 and R5 is approved from the plans of their trials, held by the gates of each check, and the look report of the last of them is looked at before the receiver gets any of R1 to R6. Each of those sections holds the line `Approved for delivery: Winson Chu, December 12, 2026, from the trial; the final look report is looked at before the receiver gets it.`, and its check fails without it.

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

## R3 Lobby

Slice `v18-r3-apartment-lobby`. Previous check: `done/v18-g1-area-engine.sh`.

The apartment family gains a lobby: a small hall off the living room that the hall bath opens off, so no bath opens onto the living room. A family file does it; no engine code changes. Tried by hand on December 12, 2026, with the release build of `main`: on the sample, 149 of 180 runs built (123 before), 98 of 100 on the five delivered outlines, no bath linked to the living or dining room, the hub lived-in in all of them, the median hub reach 0.75, the hub side ratio 1.63 at the median and 2.96 at most, circulation 12% of net area. Fewer plans have two baths: 38%, against 68%.

`done/v18-r2-apartment-delivery.sh` is not run by this slice's check, because R3 makes some of its checks untrue on purpose: it requires R1's room types exactly (a `bath` placed `off_spine`, 1 to 2 of them, opening off `living`) and a median hub reach of 0.75. This check repeats what is still true of R2, and of R1 as R2 repeats it, as gates (rule 10): `review.status` `reviewed` and `weight` 1; `deliver.rooms` `[6, 10]`; `deliver.shapes` holds `bar`, `corner_notch`, `t_shape`, `side_nub` and `opposite_wings` and no outline outside `deliver.shapes` is delivered; `deliver.area_m2` ends at 180 m² and a bad `shapes` or `area_m2` is refused; `failure_by_family`; the G3 floor for the family; the 1,000-seed benchmark; 20 preview rebuilds; two reruns of 100; both pins of rule 4 in R2's form with `done/v18-r1-base-pins.json`; area-driven seeds moved to another family as R2 says; the build on each delivered outline without `--unreviewed`; and the docs.

Approved for delivery: Winson Chu, December 12, 2026, from the trial; the final look report is looked at before the receiver gets it.

Requirements:

- The family file is still `crates/core/data/shape-families/residential-multifamily-low-rise.json`. Its room types are R1's, changed as this table says. `entry`, `living`, `dining`, `kitchen`, `storage` and `laundry` keep R1's rows and links, and `bedroom` keeps its link from `living`.

  | Room type | `kind` | `role` | `place` | `count` | Opens off |
  |---|---|---|---|---|---|
  | `lobby` | `hall` | `circulation` | `off_spine` | 1 | `living`, by `cased` or `single` |
  | `bath` | `bath` | `private` | `beside_parent` | 1 | `lobby` only |
  | `ensuite` | `bath` | `private` | `beside_parent` | 0 to 1, at most 1 for each bedroom | `bedroom` only |

  No `parent`, `required` or `extra` link joins `living` or `dining` to `bath` or `ensuite`. Sizes are the builder's, inside the gates; the trial used 3 to 5.5 m² for the lobby, at least 1,100 mm a side, and its file is `/tmp/v18-trials/lobby/R-split-walled-mid.json` (not in the repo; the table and the gates are what count). `review.note` says the counts, sizes and links are the project's own choices.
- A Rust test whose name holds `residential_multifamily` builds 20 seeds and finds in each graph no link between a room of a bath's kind and a room on the spine. It takes every kind from the family file, so `the_engine_quotes_no_room_kind` stays green.
- `docs/areas/graph-generator.md`'s apartment paragraph says what the lobby and the en-suite do.

Done when, on the sample run with no `--unreviewed`:

- Every run ends as a built plan, or as a refusal with `unplaceable_shape` or `unplaceable_graph`. At least five outlines build 18 or more of their 20 runs, and the five delivered outlines build at least 95 of their 100.
- Every built plan has the number of rooms asked for, with one each of `entry`, `living`, `kitchen`, `lobby` and `bath`, and at least one `bedroom`. `dining`, `storage`, `laundry` and `ensuite` each appear in at least 10 built plans.
- In every built plan: no room of kind `bath` links to `living` or `dining`; the `bath` links to the `lobby` and nothing else, and an `ensuite` to its bedroom and nothing else; the `lobby` links to `living` or `dining` by a cased opening or a single door, and to the bath.
- Of the built plans:
  - the hub is lived-in in at least 95%;
  - the median hub reach is at least 0.70 (the bath's link moves to the lobby by design), and the reach is at least 0.5 in at least 95%;
  - the side ratio, neighbour, outside wall and net area gates are R1's;
  - the median circulation share of net area is at most 0.15, and none is above 0.25.
- On the five outlines, `--area 130` with seeds 1 to 20 (rooms as in the sample) builds at least 80 of 100, and `--area 180 --rooms 10` with seeds 1 to 10 builds at least 40 of 50.
- 20 built plans, run again, write the same files.
- The check leaves a look report of R1's form in `target/v18-residential-look/`, adding for each plan what the bath opens off and its circulation share.

## R4 L Shape

Slice `v18-r4-apartment-l-shape`. Previous check: `done/v18-r3-apartment-lobby.sh`.

Deliver the apartment family on `l_shape` too. Tried by hand on December 12, 2026, on the family as R2 left it: its rooms could not fill the L's raised wing. The wing must be deeper than the bar by at least 0.45 of the bar's depth (`shapes.json`'s `raise`, which the `cut` proportion needs); the 4.2 m living room makes the bar 9 m deep or more, and only a kitchen of 3.2 to 1 or longer reaches that far. With the kitchen's `max_side_ratio` at 3.2 instead of 2.5 and nothing else changed, `l_shape` built 20 of 20 on the sample and 100 of 100 on seeds 1 to 100; the five outlines delivered stayed at 97 of 100 or more, and every look gate of R1 held. The kitchen is then the wing in every `l_shape` plan. It also keeps `l_shape` building when R5 widens the living room (at 4.6 m: 37 of 100 without it, 100 with it). The numbers below are built rates and measures, because R3 changes the family before this slice.

`stepped`, `narrow_bar` and `court` stay out: see Later.

Approved for delivery: Winson Chu, December 12, 2026, from the trial; the final look report is looked at before the receiver gets it.

Requirements:

- Only the family file, tests, docs and `done/` change; no engine code (for the reviewer: rule 10). The kitchen's `max_side_ratio` is 3.2; any other size change is the builder's, inside the gates, with every `max_side_ratio` at 3.5 or less. `deliver.shapes` is `bar`, `l_shape`, `corner_notch`, `t_shape`, `side_nub` and `opposite_wings`. `review.note` says what changed and that the values are the project's own.
- The Rust test whose name holds `residential_multifamily` also builds the family on `l_shape` for 20 seeds.
- `docs/areas/graph-generator.md` names the six outlines and says why the kitchen is longer.

Done when, on the sample run with no `--unreviewed`:

- Every run ends as a built plan, or as a refusal with `unplaceable_shape` or `unplaceable_graph`.
- Each of the six outlines in `deliver.shapes` builds 18 or more of its 20 runs. On seeds 1 to 100, by the sample's rule for rooms, interior and bumps, each of the six builds 95 or more.
- R3's gates on rooms, kinds and links, and its look gates, hold for the built plans of the six outlines together, and for `l_shape`'s alone.
- No room's largest rectangle is longer than its room type's `max_side_ratio` allows.
- `generate --archetype residential-multifamily-low-rise --shape l_shape` builds without `--unreviewed` for seeds 1 to 5.
- In a `schema_version: 2` `residential` batch that holds at least 200 of the family's seeds: rows on `l_shape` are there; none is on `narrow_bar`, `stepped` or `court`; the G3 floor holds for the family by `failure_by_family`.
- 20 built `l_shape` plans, run again, write the same files.
- The look report adds at least eight built `l_shape` plans, and names the room kinds that fill the L's wing.

## R5 Wider Living Room

Slice `v18-r5-wider-living`. Previous check: `done/v18-r4-apartment-l-shape.sh`.

The engine draws the spine at its room type's least side, so every apartment's living room is about 4.4 m across between its walls' centre lines and only its length changes. With this slice a family file can give a spine room type a range of widths, and each attempt draws one. The apartment family uses it. Tried by hand on December 12, 2026, with copies of the family whose `living` and `dining` had one least side each, on the sample:

| Least side of the spine | Built | On the five outlines | Hub side ratio, median and largest | Hub's share of net area, median |
|---|---|---|---|---|
| 3.8 m | 130 of 180 | 100 of 100 | 2.08 and 3.85 | 0.37 |
| 4.2 m (before) | 123 of 180 | 98 of 100 | 1.91 and 3.19 | 0.40 |
| 4.6 m | 112 of 180 | 96 of 100 | 1.72 and 2.68 | 0.41 |
| 5.0 m | 104 of 180 | 99 of 100 | 1.52 and 2.27 | 0.43 |
| 5.4 m | 98 of 180 | 93 of 100 | 1.54 and 1.96 | 0.45 |

Past 5.0 m `t_shape` falls to 14 of its 20 runs and the living room nears its 60 m² cap. Small plans suffer most: asked for 60 m² on the five outlines, 43 of 100 built at 4.2 m and 27 at 5.0 m. Drawing a width on each attempt, rather than once for the seed, lets a hard plan fall back to a narrower one. The width is set in one place (`layout.rs`, where the spine's depth `s` is the first spine room's least side plus 0 to 200 mm).

Approved for delivery: Winson Chu, December 12, 2026, from the trial; the final look report is looked at before the receiver gets it.

Requirements:

- **The field.** A room type whose `place` is `spine` may have `spine_mm`: the least and the most width of the spine, in whole millimetres, least first, each a multiple of 100. The least is at least the `min_side_mm` of every spine room type of the family, and the most is at most 12,000. A `spine_mm` on another room type, or a wrong one, is refused when the family is read (`invalid_family`), with an error that says what to fix.
- **The draw.** The spine's width is still decided by the plan's first spine room. When that room's type has `spine_mm`, each attempt draws the width from the range in 100 mm steps, each equally likely, taking one number from the attempt's random source in place of the one drawn today for the 0 to 200 mm. No other number is drawn, or not drawn, because of it.
- **Families without it keep their bytes.** No built-in family but the apartment family has `spine_mm`. The generate pin of rule 4 holds for the nine families that were there before R1, and the deliver pin in R2's form, both with `done/v18-r1-base-pins.json`.
- **The apartment family.** `living` has `spine_mm` `[3800, 5000]`, and `living` and `dining` have `min_side_mm` 3800. `review.note` says the widths are the project's own choice.
- A Rust test whose name holds `spine_mm` reads two toy families (in `generate/testdata/shape-graph/`), one with the field and one without. Over 20 seeds the first's spine widths lie in its range and take at least four values; each kind of wrong field is refused; one seed writes the same files twice.
- `docs/areas/graph-generator.md` says what `spine_mm` does, and its apartment paragraph gives the range in place of the 4.2 m least side.

Done when, on the sample run with no `--unreviewed`:

- Every run ends as a built plan, or as a refusal with `unplaceable_shape` or `unplaceable_graph`. Each of the six delivered outlines builds 18 or more of its 20 runs.
- R4's gates on rooms, kinds, links and looks hold for the built plans.
- **The spread.** A plan's spine width is the shorter side of the largest rectangle of its `living` space (`spaces[].bounds`). Every one lies from 3,800 to 5,600 mm; from the 10th to the 90th percentile they spread by at least 800 mm; at least 25% are 4,800 mm or more.
- The hub's median share of net area is at most 0.45.
- Asked for 60, 120 and 180 m² (`--area`) on the six outlines, seeds 1 to 20 (6 or 7 rooms at 60 m², 6 to 10 at 120 m², 8 to 10 at 180 m²), it builds no fewer than on this slice's base less 8 of each 120. The base counts are recorded when the check is written and kept under `done/`.
- The G3 floor holds for the family, in a `residential` batch that holds at least 200 of its seeds.
- 20 built plans, run again, write the same files, and two reruns of 100 delivered seeds give the same SHA-256 for every file.
- The look report gives each plan's spine width among its numbers.

## R6 Apartment Rule Pack

Slice `v18-r6-apartment-rule-pack`. Previous check: `done/v18-r5-wider-living.sh`.

A graph rule pack that `rule_check` judges apartments by. It is ready, not switched on: the family's `pack_id` stays null, so no plan changes. Switching it on (the family naming the pack, so every failing rule discards an attempt in `generate`) is a later slice with its own yes.

Designed on December 12, 2026: most rules are what the house evaluators already do (counts, areas, allowed connections by kind pair and means, `one_door`, `joins_only`, `reach`, `entry_space`). A draft pack on 20 apartment plans passed everything but the bath off the living room, which R3 fixes. Two rules need new code: the hub is lived-in, and every bedroom has an outside wall. The second can only be judged on an extracted graph, which has boundaries; one of the 20 plans had a bedroom with no outside wall, a generator defect this rule is there to show.

Requirements:

- `crates/core/data/graph-rules/residential-multifamily-low-rise.json`, with `pack_id` `residential-multifamily-low-rise.graph-rules/1`, `archetype` `residential-multifamily-low-rise`, `origin` `authored_from_generator`, `reference_plans` empty and `reference_plan_count` 0, every rule exploratory, and a note that says the ranges and links are the project's own, written from the family, with no plan traced.
- Its kinds are the family's, with the roles and ranges of its file; its connections allow every link the family can draw (bedroom and laundry off the dining room too, as the engine does) and none between a bath and the living or dining room.
- Its rules, `AP-001` and up: kinds known; edges name spaces; counts; areas; connections; one entry; the entry opens into the living room, the dining room or the lobby; the kitchen opens off the living or dining room; storage only off a bedroom; the bath only off the lobby, an en-suite only off its bedroom; every room reached from the entry; the hub is lived-in (the room with most links, a tie to the larger, is `living` or `dining`); every bedroom has 1.2 m or more of outside wall (extracted graphs only).
- The two new rules live in a module of their own, as the other packs' do, and `rule_check --archetype residential-multifamily-low-rise` dispatches to it. The CLI's usage text and the command's docs name it.
- `the_engine_quotes_no_room_kind` sets `entry` aside as it does `shell` (the engine quotes `"entry"` as a JSON key), so the pack may name it.
- Tests: the family fits the pack (its kinds, roles, ranges and link types, as `Family::parse` checks a family that names a pack); a hand-broken graph fails each rule it breaks and nothing else.
- The family's `pack_id` stays null, and its plans keep their files.
- `docs/areas/rule-packs.md` has a paragraph on the pack.

Done when:

- On the sample's built plans of the six delivered outlines, with no `--unreviewed`, every plan passes every rule but the outside-wall one on its generated graph and on its extracted graph (`run --script` then `topology`, with kinds), and at least 95% pass the outside-wall rule.
- A copy of the family file with `pack_id` set, run with `--family-file` on the same runs, writes the same `topology-graph.json`, `building-ir.json` and script as the built-in family for every seed whose plan passes every rule; its `program-graph.json` differs only in `pack_id`, and its `report.json` adds the rules. The check prints how many seeds would change if the pack were switched on.
- R5's gates on the sample hold.

## Later, not sliced

- Bedrooms off the lobby: a room hung off another waits until every room type it may hang off is placed, and a room cell can take more than two in its row (an engine change).
- `stepped` for apartments, behind a family-file key that makes neighbouring pieces of one side at the same depth one piece; a family without the key keeps its bytes. By family file alone `stepped` builds 11 to 15 of 20.
- Switching the apartment rule pack on (the family names it), with its own yes.
- A hub layout of its own: a squarer hub with rooms on all four sides. Only if the look report shows the lived-in spine is not enough.
- Two dwellings either side of a stair and landing.
- Balconies: dropped on December 12, 2026. A family file would mark a room type as outdoor, drawn against the outside of the plan behind a parapet; whether gross area counts it would be settled first.

`narrow_bar` (its living room would be longer than 4 to 1) and `court` (6 of 20 at best) are not apartment outlines.

## Out Of Scope

- Rotation inside BIMCraft beyond the engine's quarter turns and mirroring.
- Skewed exterior walls or angled wings.
- Importing or copying dataset plans.
