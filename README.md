# Synthetic generator

This repository generates original floor plans from a building family, a seed, and a room count. The same arguments always write the same files. A generation reads no source drawing, calls no model, and uses no network.

The tree started as [BIMCraft](https://github.com/IPedrax/BIMCraft), a Rust building modeler. That code is the first drawing backend: it measures the plan, checks it, and can write a project, a script, and DWG, DXF, and PNG. The generator's own result is the plan, as JSON.

## What a run writes

One `generate` call writes one plan into `--out`. These four files, indexed by `manifest.json`, are the generator output:

| File | What it holds |
| --- | --- |
| `program-graph.json` | The rooms that were sampled, and how they must connect |
| `topology-graph.json` | The placed rooms, doors, and openings, after read-back |
| `building-ir.json` | The placed plan in whole millimetres: footprint, levels, spaces, walls, openings, components |
| `report.json` | Rule-pack and read-back verdicts |
| `manifest.json` | The seed, the family, the outline, the room count, and an FNV-1a-64 hash of each file |

`script.bimcraft.txt` is a BIMCraft backend artifact. It lowers the placed plan into BIMCraft commands so this tree can measure room areas, run topology read-back, and export drawings. Another CAD or BIM tool should read `building-ir.json` and `topology-graph.json` directly.

Lengths in the files and on the command line are millimetres. A plan contains no clock time, host name, process id, or absolute path.

## Build

Rust 1.90 or newer.

```sh
cargo build -p bimcraft-cli
```

The binary is `target/debug/bimcraft-cli`. The default build includes the Revit file reader and the DWG bridge. `--no-default-features` leaves both out.

## Generate a plan

Shape-graph families live in `crates/core/data/shape-families/`. The built-in names are `house`, `office-pattern`, `studio-office`, `clinic`, `hospital`, `school`, and `medical-day`. Room kinds and connection rules come from the family file and from `crates/core/data/graph-rules/`. The engine code names none of them.

```sh
./target/debug/bimcraft-cli generate \
  --archetype house --seed 7 --rooms 8 --out DIR
```

`--rooms` is the size of the plan. `--rooms-tol T` allows any count from `R - T` to `R + T`, chosen by the seed. `--shape` pins one catalogue outline (`bar`, `narrow_bar`, `l_shape`, `corner_notch`, `stepped`, `t_shape`, `side_nub`, `opposite_wings`, `court`). Left unset, the seed chooses the outline, whether it is mirrored, and how many quarter-turns it takes. Floor area is a result, printed on the manifest as `net_area_m2` and `gross_area_m2`.

```sh
./target/debug/bimcraft-cli generate \
  --family-file path/to/family.json --seed 3 --rooms 12 --rooms-tol 2 \
  --interior mixed --bumps on --gridlines off --out DIR
```

`--interior` is `aligned`, `jogged`, or `mixed`. `--bumps` is `on` or `off`. `--ext-pen`, `--ext-light`, `--int-pen`, and `--int-light` pin exterior and interior wall line weight and grey. A family marked unreviewed runs only with `--unreviewed allow`.

A refused brief exits non-zero, writes nothing, and prints `{"error": CODE, "message": TEXT}` on stderr. Codes include `invalid_params`, `unknown_archetype`, `unknown_shape`, `invalid_family`, `unreviewed_family`, `unsatisfiable_rooms`, `unplaceable_shape`, and `unplaceable_graph`.

The older area-driven path is still available. It takes a floor area instead of a room count, and it is a separate engine (`crates/core/src/old_generator/`):

```sh
./target/debug/bimcraft-cli generate \
  --archetype office --seed 1 --area 400 --out DIR
```

`--rooms` together with `--area` or `--area-sqft` is refused.

To draw the BIMCraft script:

```sh
./target/debug/bimcraft-cli run --script DIR/script.bimcraft.txt --save DIR/plan.png
```

`--save` also writes `.bimcraft`, `.ifc`, `.glb`, `.svg`, `.dxf`, and `.dwg` by extension.

Generator tests:

```sh
cargo test -p bimcraft-core generate::
```

Before a change is finished, the workspace checks are:

```sh
cargo fmt --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
```

## What we are building toward

The generator owns the plan through `building-ir.json`. A backend starts from that file and is the only place a tool's names appear.

```text
family file + rule pack + seed + room count
        │
        ▼
program-graph → topology-graph → building-ir → report
        │
        ├── BIMCraft backend → script.bimcraft.txt → project, DWG, DXF, PNG
        ├── IFC backend      → .ifc
        └── Revit backend    → a Revit model
```

Today `generate` writes the JSON and the BIMCraft script in one step, and openings in `building-ir.json` still carry BIMCraft family and type names. The work ahead:

1. Keep the four JSON files and `manifest.json` as the generator output. Record which backend ran, and treat the script hash as a test of the BIMCraft backend.
2. Compile `building-ir.json` into `script.bimcraft.txt` in that backend. `bimcraft-cli run` stays the way this tree draws and measures a plan.
3. Store semantic opening fields on the IR: operation, width, height, symbol, and role. The BIMCraft backend maps those onto its door and window families. An IFC backend maps them onto `IfcDoor` and `IfcWindow`. A Revit backend maps them onto Revit families.
4. Add the IFC and Revit backends beside the BIMCraft one. A backend is done when it builds a model from the IR and reads rooms and doors back into the same `topology-graph.json` schema. The comparison stays with the generator.
5. Keep generation deterministic. The same family, seed, and room count keep the same graph hashes on every machine.

Family files, rule packs, and the layout stay the generator's. Drawing commands, the model, and the DWG, DXF, and PNG writers stay the BIMCraft backend.

## Licence

Code in this repository is MIT OR Apache-2.0, except `crates/rvt`. That crate reads Revit `.rvt` and `.rfa` files, contains code ported from [rvt-rs](https://github.com/DrunkOnJava/rvt-rs), and is Apache-2.0 only. The desktop app and the command line take it through the `rvt` feature, which is on by default, so **a build that includes it is distributed under Apache-2.0**. A build with `--no-default-features` is MIT OR Apache-2.0. See [docs/rvt-provenance.md](docs/rvt-provenance.md), [NOTICE](NOTICE), [LICENSE-MIT](LICENSE-MIT), and [LICENSE-APACHE](LICENSE-APACHE).
