//! `deliver` through `Session::execute`, with a fake DWG writer (the DXF text as the file's bytes).
//!
//! Each plan a delivery builds costs seconds in a debug build, so the tests that build share one small brief each and check all
//! they can on it; what a brief alone decides is checked on the jobs it reads (`read_brief_for_tests`), which builds nothing.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde_json::{Value, json};

use super::deliver::{read_brief_for_tests, rerun_indices, rooms_for};
use super::shape_graph;
use crate::engine::Session;

const GV: &str = "bimcraft-0.0.0+abc1234";

fn dir(test: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("bimcraft-deliver-{}-{test}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).expect("temp dir");
    d
}

fn session() -> Session {
    let mut s = Session::new();
    s.dwg_writer = Some(Arc::new(|dxf, _| Ok(dxf.as_bytes().to_vec())));
    s.generator_version = Some(GV.into());
    s
}

fn put(d: &Path, name: &str, bytes: &[u8]) -> String {
    let p = d.join(name);
    std::fs::write(&p, bytes).expect("write");
    p.display().to_string()
}

fn props(dwg: &str) -> BTreeMap<String, String> {
    let lines: Vec<&str> = dwg.lines().collect();
    let mut out = BTreeMap::new();
    for w in lines.windows(8) {
        if w[0] == "  9" && w[1] == "$CUSTOMPROPERTYTAG" && w[2] == "  1" && w[4] == "  9" && w[5] == "$CUSTOMPROPERTY" && w[6] == "  1" {
            out.insert(w[3].to_string(), w[7].to_string());
        }
    }
    out
}

fn v2_brief(d: &Path, name: &str, text: &str) -> String {
    put(d, name, text.as_bytes())
}

const RIGHTS: &[u8] = "line one\r\nnon-ascii \u{2014} here, no final newline".as_bytes();

fn brief3(d: &Path) -> String {
    put(
        d,
        "brief.json",
        br#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 4, "rooms": [8, 12], "rooms_tol": 2}]}"#,
    )
}

fn brief1(d: &Path) -> String {
    put(
        d,
        "brief1.json",
        br#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "rooms": [8, 12], "rooms_tol": 2}]}"#,
    )
}

fn params(d: &Path, brief: &str, id: &str, rights: Option<&str>, root: &Path) -> Value {
    let mut p = json!({"brief": brief, "delivery_id": id, "path": root.display().to_string(), "rerun": 2, "jobs": 2});
    if let Some(r) = rights {
        p["rights"] = json!(r);
    }
    let _ = d;
    p
}

/// Every path under `root` with its size and bytes' length, modified time.
fn tree(root: &Path) -> BTreeMap<String, (bool, u64, std::time::SystemTime, Vec<u8>)> {
    let mut out = BTreeMap::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(d) = stack.pop() {
        for e in std::fs::read_dir(&d).expect("read_dir").flatten() {
            let p = e.path();
            let md = std::fs::symlink_metadata(&p).expect("md");
            let rel = p.strip_prefix(root).expect("rel").display().to_string();
            if md.is_dir() {
                stack.push(p.clone());
                out.insert(rel, (true, 0, md.modified().expect("mtime"), Vec::new()));
            } else {
                out.insert(rel, (false, md.len(), md.modified().expect("mtime"), std::fs::read(&p).expect("read")));
            }
        }
    }
    out
}

fn names(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir).expect("ls").flatten().map(|e| e.file_name().to_string_lossy().into()).collect();
    names.sort();
    names
}

/// One v1 delivery with a rights file and a rerun of two: the folder holds the delivery and its rerun and nothing else, each with
/// the rights, a manifest numbered in seed order and drawings that carry the generator version; the first drawing's bytes are pinned.
#[test]
fn a_v1_delivery_writes_its_folder_manifest_and_drawings() {
    let d = dir("v1");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let rights = put(&d, "rights.txt", RIGHTS);
    let brief = brief3(&d);
    let reply = session().execute("deliver", &params(&d, &brief, "t1", Some(&rights), &root)).expect("deliver");
    assert_eq!(reply["generator_version"], GV);
    assert_eq!(reply["files"], 4);
    assert!(reply["skipped"].as_array().is_some_and(Vec::is_empty));
    assert!(reply["folder"].as_str().is_some_and(|f| Path::new(f).ends_with(Path::new(GV).join("t1"))));
    assert!(reply["rerun_folder"].as_str().is_some_and(|f| Path::new(f).ends_with(Path::new(GV).join("t1-rerun"))));
    assert!(reply["sources"]["house"].as_array().is_some_and(|a| !a.is_empty()));

    let gv = root.join(GV);
    assert_eq!(names(&root), [GV]);
    assert_eq!(names(&gv), ["t1", "t1-rerun"]);
    let want = format!("  9\n$CUSTOMPROPERTYTAG\n  1\ngenerator_version\n  9\n$CUSTOMPROPERTY\n  1\n{GV}\n");
    for (folder, n) in [("t1", 4), ("t1-rerun", 2)] {
        let f = gv.join(folder);
        assert_eq!(names(&f), ["RIGHTS.txt", "dwg", "manifest.csv"]);
        assert_eq!(std::fs::read(f.join("RIGHTS.txt")).expect("rights"), RIGHTS);
        assert_eq!(names(&f.join("dwg")).len(), n);
        for name in names(&f.join("dwg")) {
            let dwg = std::fs::read_to_string(f.join("dwg").join(&name)).expect("the fake writer's DXF text");
            assert!(dwg.contains(&want), "{folder}/{name} has no generator_version property");
        }
    }

    let f = gv.join("t1");
    let text = std::fs::read_to_string(f.join("manifest.csv")).expect("csv");
    assert!(!text.contains('\r') && text.ends_with('\n'));
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines[0], "seed,file,sha256,generator_version,units,wall_layers,door_layers,window_layers,building,floor,drawing");
    assert_eq!(lines.len(), 5);
    let mut total = 0;
    for (i, line) in lines[1..].iter().enumerate() {
        let c: Vec<&str> = line.split(',').collect();
        assert_eq!(c.len(), 11, "{line}");
        assert_eq!(c[0], (i + 1).to_string());
        assert_eq!(c[1], format!("dwg/house_s{}.dwg", i + 1));
        let bytes = std::fs::read(f.join(c[1])).expect("dwg");
        assert_eq!(c[2], crate::sha256::hex(&bytes));
        total += bytes.len();
        assert_eq!(&c[3..8], [GV, "mm", "A-WALL", "A-DOOR", "A-GLAZ"]);
        assert_eq!(c[8], format!("b{:09}", i + 1));
        assert_eq!((c[9], c[10]), ("1", ""));
    }
    let first: Vec<&str> = lines[1].split(',').collect();
    // Re-recorded when wall thicknesses came to vary by seed (G5).
    assert_eq!(first[2], "9f684efef48de2124141e4ddd0c5f5fd4ea2439e5e297c1be7287852da0d99d8", "past deliveries depend on these bytes");
    assert!(reply["buildings"].as_u64().is_some_and(|n| (1..=4).contains(&n)), "{reply}");
    assert_eq!(reply["average_file_bytes"].as_f64().map(|a| a.round() as usize), Some((total as f64 / 4.0).round() as usize));
    // The rerun's rows are the delivery's rows for its seeds, seeds 2 and 4 of four: spread through the delivery.
    let rerun = std::fs::read_to_string(gv.join("t1-rerun").join("manifest.csv")).expect("rerun csv");
    let rl: Vec<&str> = rerun.lines().collect();
    assert_eq!(rl.len(), 3);
    assert!(rl[1..].iter().all(|l| lines.contains(l)), "{rl:?}");
    assert!(rl[1].starts_with("2,") && rl[2].starts_with("4,"), "{rl:?}");
}

/// `rerun: 0` writes no rerun folder and `rights: "emailed"` no rights file: the delivery's own folder alone.
#[test]
fn rerun_0_and_emailed_rights_write_the_delivery_alone() {
    let d = dir("rerun0");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let brief = brief1(&d);
    let mut s = session();
    let mut p = params(&d, &brief, "z", Some("emailed"), &root);
    p["rerun"] = json!(0);
    let reply = s.execute("deliver", &p).expect("deliver");
    assert_eq!(reply["files"], 1);
    assert_eq!(reply["rerun_folder"], Value::Null);
    assert_eq!(names(&root.join(GV)), ["z"]);
    assert_eq!(names(&root.join(GV).join("z")), ["dwg", "manifest.csv"]);
    p["rerun"] = json!(-1);
    p["delivery_id"] = json!("z2");
    refused(&mut s, &p, "invalid_params");
}

/// Plans are built on several threads; how many changes no byte of the delivery.
#[test]
fn the_jobs_do_not_change_the_bytes() {
    let d = dir("jobs");
    let brief = v2_brief(
        &d,
        "brief.json",
        r#"{"schema_version": 2, "batches": [{"first_seed": 21, "count": 3, "building_types": ["residential"], "gridlines": "off"}]}"#,
    );
    let mut trees = Vec::new();
    for jobs in [1, 3] {
        let root = d.join(format!("root{jobs}"));
        std::fs::create_dir_all(&root).expect("root");
        let mut p = params(&d, &brief, "j", Some("emailed"), &root);
        p["rerun"] = json!(0);
        p["jobs"] = json!(jobs);
        session().execute("deliver", &p).expect("deliver");
        trees.push(tree(&root).into_iter().filter(|(_, v)| !v.0).map(|(k, v)| (k, v.3)).collect::<BTreeMap<_, _>>());
    }
    assert!(!trees[0].is_empty());
    assert_eq!(trees[0], trees[1]);
}

/// One small v2 delivery: the header, each drawing's properties against its row, the layout and failure reports against the rows,
/// and the first plan rebuilt by `generate` from the values read back from its drawing.
#[test]
fn a_v2_delivery_stamps_its_rows_drawings_and_reports_alike() {
    let d = dir("v2");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let brief = v2_brief(
        &d,
        "v2.json",
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 3, "building_types": ["residential"], "gridlines": "on"}]}"#,
    );
    let jobs = read_brief_for_tests(&brief).expect("jobs");
    let mut p = params(&d, &brief, "v2", Some("emailed"), &root);
    p["rerun"] = json!(0);
    let reply = session().execute("deliver", &p).expect("deliver");
    assert_eq!(reply["rerun_folder"], Value::Null);
    let folder = root.join(GV).join("v2");
    let csv = std::fs::read_to_string(folder.join("manifest.csv")).expect("csv");
    let lines: Vec<&str> = csv.lines().collect();
    assert_eq!(
        lines[0],
        "seed,file,sha256,generator_version,units,wall_layers,door_layers,window_layers,building,floor,drawing,building_type,archetype,shape,rooms,interior,bumps,gridlines,layout"
    );
    let rows: Vec<Vec<&str>> = lines[1..].iter().map(|l| l.split(',').collect()).collect();
    assert!(!rows.is_empty(), "{reply}");
    let mut copies: BTreeMap<&str, usize> = BTreeMap::new();
    for c in &rows {
        assert_eq!(c.len(), 19, "{c:?}");
        assert!(c[18].contains('-'), "the layout column holds the plan's layout hash: {c:?}");
        *copies.entry(c[18]).or_default() += 1;
        let p = props(&std::fs::read_to_string(folder.join(c[1])).expect("dwg text"));
        assert_eq!(p["generator_version"], GV);
        assert_eq!(p["brief_schema"], "2");
        assert_eq!(
            [&p["building_type"], &p["archetype"], &p["shape"], &p["rooms"], &p["interior"], &p["bumps"], &p["gridlines"]],
            [c[11], c[12], c[13], c[14], c[15], c[16], c[17]]
        );
        assert_eq!(c[17], "on");
        assert_eq!(c[11], "residential");
        let ext: i64 = p["exterior_wall_mm"].parse().expect("exterior_wall_mm");
        let int: i64 = p["interior_wall_mm"].parse().expect("interior_wall_mm");
        assert!((200..=400).contains(&ext) && (100..=200).contains(&int) && ext > int, "ext={ext}, int={int}");
    }

    let div = &reply["layout_diversity"];
    assert_eq!(div["delivered_rows"], rows.len());
    assert_eq!(div["distinct_layouts"], copies.len());
    assert_eq!(div["duplicate_rows"], rows.len() - copies.len());
    let most = *copies.values().max().expect("a layout");
    assert_eq!(div["max_copies_per_layout"], most);
    assert_eq!(div["top_layouts"][0]["copies"], most);
    assert_eq!(div["top_layouts"].as_array().map(Vec::len), Some(copies.len().min(10)));
    assert_eq!(reply["requested_seeds"], 3);
    assert_eq!(reply["delivered_seeds"], rows.len());
    assert_eq!(reply["skipped_seeds"], 3 - rows.len());
    for key in ["failure_by_building_type", "failure_by_shape", "failure_by_family"] {
        let total: u64 = reply[key].as_object().expect(key).values().map(|g| g["requested"].as_u64().expect("requested")).sum();
        assert_eq!(total, 3, "{key} covers every requested seed");
    }
    for (arch, g) in reply["failure_by_family"].as_object().expect("failure_by_family") {
        let delivered = rows.iter().filter(|c| c[12] == arch).count();
        assert_eq!(g["delivered"], delivered, "{arch}: {g}");
        assert_eq!(g["requested"].as_u64().map(|r| r - g["skipped"].as_u64().unwrap_or(0)), Some(delivered as u64), "{arch}: {g}");
    }

    let c = &rows[0];
    let seed: u64 = c[0].parse().expect("seed");
    let prop = props(&std::fs::read_to_string(folder.join(c[1])).expect("dwg text"));
    let job = jobs.iter().find(|j| j.seed == seed).expect("job");
    let out = d.join("generate");
    session()
        .execute(
            "generate",
            &json!({
                "path": out.display().to_string(),
                "archetype": prop["archetype"],
                "seed": seed,
                "rooms": prop["rooms"].parse::<i64>().expect("rooms"),
                "rooms_tol": job.tol,
                "shape": prop["shape"],
                "interior": prop["interior"],
                "bumps": prop["bumps"],
                "gridlines": prop["gridlines"]
            }),
        )
        .expect("generate");
    let manifest: Value = serde_json::from_str(&std::fs::read_to_string(out.join("manifest.json")).expect("manifest")).expect("json");
    assert_eq!(manifest["building"], c[18], "generate rebuilds the delivered layout");
    assert_eq!(manifest["rooms"]["actual"].to_string(), prop["rooms"]);
    assert_eq!(manifest["wall_thickness"]["exterior_mm"].to_string(), prop["exterior_wall_mm"]);
    assert_eq!(manifest["wall_thickness"]["interior_mm"].to_string(), prop["interior_wall_mm"]);
}

#[test]
fn v2_seed_draws_cover_options_and_pins_do_not_move_other_draws() {
    let d = dir("v2-seed-control");
    let all = v2_brief(&d, "all.json", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1000}]}"#);
    let jobs = read_brief_for_tests(&all).expect("brief");
    assert_eq!(jobs.len(), 1000);
    let types: BTreeSet<_> = jobs.iter().filter_map(|j| j.building_type.as_deref()).collect();
    assert_eq!(types, BTreeSet::from(["clinic", "commercial", "dining", "educational", "hospital", "office", "residential"]));
    let families: BTreeSet<_> = jobs.iter().map(|j| j.archetype.as_str()).collect();
    assert_eq!(
        families,
        BTreeSet::from([
            "clinic",
            "commercial-retail",
            "dining-restaurant",
            "hospital",
            "house",
            "medical-day",
            "office-pattern",
            "residential-multifamily-low-rise",
            "school",
            "studio-office",
        ])
    );
    let shapes: BTreeSet<String> = jobs.iter().filter_map(|j| j.shape.clone()).collect();
    let expected_shapes: BTreeSet<String> = shape_graph::family::shapes().expect("shapes").into_iter().map(|s| s.id).collect();
    assert_eq!(shapes, expected_shapes);
    assert!(jobs.iter().any(|j| j.interior == Some(shape_graph::Interior::Aligned)));
    assert!(jobs.iter().any(|j| j.interior == Some(shape_graph::Interior::Jogged)));
    let bumps_on = jobs.iter().filter(|j| j.bumps).count();
    assert!((650..=750).contains(&bumps_on), "unpinned bumps share {bumps_on}/1000 outside 70% band");
    for arch in ["hospital", "school", "dining-restaurant"] {
        let fam_jobs: Vec<_> = jobs.iter().filter(|j| j.archetype == arch).collect();
        assert!(!fam_jobs.is_empty(), "{arch} missing");
        assert!(
            fam_jobs.iter().all(|j| !(j.bumps && j.interior == Some(shape_graph::Interior::Jogged))),
            "{arch} must never combine jogged interior with bumps when unpinned"
        );
        assert!(fam_jobs.iter().any(|j| j.bumps && j.interior == Some(shape_graph::Interior::Aligned)), "{arch} needs bumps+aligned");
        assert!(fam_jobs.iter().any(|j| !j.bumps && j.interior == Some(shape_graph::Interior::Jogged)), "{arch} needs jogged without bumps");
    }
    assert!(
        jobs.iter().any(|j| j.archetype == "clinic" && j.bumps && j.interior == Some(shape_graph::Interior::Jogged)),
        "other families still allow jogged + bumps"
    );
    assert!(jobs.iter().any(|j| j.gridlines) && jobs.iter().any(|j| !j.gridlines));

    let pinned = v2_brief(
        &d,
        "pinned.json",
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1000, "interior": "jogged", "bumps": "off", "gridlines": "on"}]}"#,
    );
    let pinned = read_brief_for_tests(&pinned).expect("pinned");
    for (a, p) in jobs.iter().zip(&pinned) {
        assert_eq!(p.interior, Some(shape_graph::Interior::Jogged));
        assert!(!p.bumps);
        assert!(p.gridlines);
        assert_eq!(
            (a.seed, &a.building_type, &a.archetype, &a.shape, a.rooms),
            (p.seed, &p.building_type, &p.archetype, &p.shape, p.rooms)
        );
    }
}

#[test]
fn v2_refuses_forbidden_keys_bad_options_and_overlapping_seeds() {
    let d = dir("v2-refusals");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let mut s = session();
    for (i, text) in [
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "archetype": "house"}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "rooms": [8, 12]}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "rooms_tol": 2}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "area": [100, 200]}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "unreviewed": "allow"}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "shape": "bar"}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "building_types": []}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "building_types": ["office", "office"]}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "building_types": ["airport"]}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "interior": "mixed"}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "bumps": "maybe"}]}"#,
        r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 3}, {"first_seed": 3, "count": 2}]}"#,
    ]
    .iter()
    .enumerate()
    {
        let brief = v2_brief(&d, &format!("bad-{i}.json"), text);
        refused(&mut s, &params(&d, &brief, "bad", Some("emailed"), &root), "invalid_brief");
    }
    assert_eq!(std::fs::read_dir(&root).expect("ls").count(), 0);
}

#[test]
fn shared_option_errors_match_generate_word_for_word() {
    let d = dir("shared-options");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let generate = session()
        .execute(
            "generate",
            &json!({"path": d.join("g").display().to_string(), "archetype": "house", "seed": 1, "rooms": 8, "bumps": "maybe"}),
        )
        .expect_err("generate refuses");
    let brief = v2_brief(&d, "bad.json", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 1, "bumps": "maybe"}]}"#);
    let deliver = session().execute("deliver", &params(&d, &brief, "d", Some("emailed"), &root)).expect_err("deliver refuses");
    assert_eq!(generate.strip_prefix("invalid_params: "), deliver.strip_prefix("invalid_brief: batch 0: "));
}

#[test]
fn v2_hundred_thousand_seed_brief_validates_without_building() {
    let d = dir("v2-scale-validate");
    let brief = v2_brief(&d, "brief.json", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 100000}]}"#);
    assert_eq!(read_brief_for_tests(&brief).expect("brief").len(), 100_000);
}

fn refused(s: &mut Session, p: &Value, code: &str) {
    let e = s.execute("deliver", p).expect_err("refused");
    assert!(e.starts_with(&format!("{code}: ")), "{e}");
}

#[test]
fn refusals_write_nothing_at_all() {
    let d = dir("refusals");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let rights = put(&d, "rights.txt", RIGHTS);
    let empty = put(&d, "empty.txt", b"");
    let brief = brief1(&d);
    let overlap = put(
        &d,
        "overlap.json",
        br#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 6, "rooms": [8, 12]},
        {"archetype": "house", "first_seed": 4, "count": 6, "rooms": [8, 12]}]}"#,
    );
    let before = tree(&root);
    let mut s = session();
    refused(&mut s, &params(&d, &brief, "r", None, &root), "missing_rights");
    refused(&mut s, &params(&d, &brief, "r", Some(&d.join("none.txt").display().to_string()), &root), "missing_rights");
    refused(&mut s, &params(&d, &brief, "r", Some(&empty), &root), "missing_rights");
    refused(&mut s, &params(&d, &overlap, "r", Some(&rights), &root), "invalid_brief");
    refused(&mut s, &params(&d, &brief, "../r", Some(&rights), &root), "invalid_params");
    refused(&mut s, &params(&d, &brief, ".hidden", Some(&rights), &root), "invalid_params");
    let mut bare = Session::new();
    refused(&mut bare, &params(&d, &brief, "r", Some(&rights), &root), "invalid_params");
    let mut no_writer = session();
    no_writer.dwg_writer = None;
    refused(&mut no_writer, &params(&d, &brief, "r", Some(&rights), &root), "invalid_params");
    let mut no_version = session();
    no_version.generator_version = None;
    refused(&mut no_version, &params(&d, &brief, "r", Some(&rights), &root), "invalid_params");
    assert_eq!(tree(&root), before);

    // A second delivery of the same id, and a rerun folder alone: refused, and nothing under ROOT changes.
    let mut once = params(&d, &brief, "x", Some(&rights), &root);
    once["rerun"] = json!(0);
    s.execute("deliver", &once).expect("deliver");
    let before = tree(&root);
    refused(&mut s, &once, "delivery_exists");
    assert_eq!(tree(&root), before);
    std::fs::create_dir(root.join(GV).join("y-rerun")).expect("rerun folder");
    let before = tree(&root);
    refused(&mut s, &params(&d, &brief, "y", Some(&rights), &root), "delivery_exists");
    assert_eq!(tree(&root), before);
}

/// Seeds no plan can meet are skipped with their code and take no building number, and the failure report counts them.
#[test]
fn seeds_no_family_can_meet_are_skipped_counted_and_take_no_number() {
    let d = dir("skipped");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let rights = put(&d, "rights.txt", RIGHTS);
    let brief = put(
        &d,
        "brief.json",
        br#"{"schema_version": 1, "batches": [
        {"archetype": "house", "first_seed": 1, "count": 2, "rooms": [8, 12], "rooms_tol": 2},
        {"archetype": "house", "first_seed": 101, "count": 2, "rooms": [2, 2], "rooms_tol": 0}]}"#,
    );
    let reply = s_deliver(&d, &brief, &rights, &root);
    assert_eq!(reply["files"], 2);
    let skipped = reply["skipped"].as_array().expect("skipped");
    assert_eq!(skipped.len(), 2);
    for (k, s) in skipped.iter().enumerate() {
        assert_eq!(s["seed"], 101 + k);
        assert_eq!(s["error"], "unsatisfiable_rooms");
    }
    assert_eq!(reply["requested_seeds"], 4);
    assert_eq!(reply["delivered_seeds"], 2);
    assert_eq!(reply["skipped_seeds"], 2);
    assert_eq!(reply["failure_rate"].as_f64(), Some(0.5));
    assert_eq!(reply["skip_codes"], json!({"unsatisfiable_rooms": 2}));
    let csv = std::fs::read_to_string(root.join(GV).join("sk").join("manifest.csv")).expect("csv");
    let names: Vec<&str> = csv.lines().skip(1).filter_map(|l| l.split(',').nth(8)).collect();
    assert_eq!(names, ["b000000001", "b000000002"]);
    assert!(!root.join(GV).join("sk").join("dwg").join("house_s101.dwg").exists());
}

fn s_deliver(d: &Path, brief: &str, rights: &str, root: &Path) -> Value {
    let mut p = params(d, brief, "sk", Some(rights), root);
    p["rerun"] = json!(0);
    session().execute("deliver", &p).expect("deliver")
}

#[test]
fn briefs_the_schema_does_not_allow_are_invalid() {
    let d = dir("briefs");
    let root = d.join("root");
    std::fs::create_dir_all(&root).expect("root");
    let rights = put(&d, "rights.txt", RIGHTS);
    let mut s = session();
    for (i, text) in [
        r#"{"schema_version": 2, "batches": []}"#,
        r#"{"schema_version": 1, "batches": []}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "barn", "first_seed": 1, "count": 1, "rooms": [8, 12]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "rooms": [8, 12], "area": [100, 200]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "area": [200, 100]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "area": [100.2, 100.8]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "area": [0, 100]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "area": [100, 5001]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "barn", "first_seed": 1, "count": 1, "area": [100, 200]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 18446744073709551615, "count": 5, "rooms": [8, 12]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 0, "rooms": [8, 12]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "rooms": [12, 8]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 5000000, "rooms": [8, 12]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 1, "count": 1, "rooms": [8, 12], "extra": 1}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "clinic", "first_seed": 1, "count": 1, "rooms": [8, 12], "area": [600, 700]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "clinic", "first_seed": 1, "count": 1}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "office", "first_seed": 1, "count": 1, "rooms": [8, 12]}]}"#,
        r#"{"schema_version": 1, "batches": [{"archetype": "no-such-family", "first_seed": 1, "count": 1, "rooms": [12, 12], "unreviewed": "allow"}]}"#,
        "not json",
    ]
    .iter()
    .enumerate()
    {
        let brief = put(&d, &format!("b{i}.json"), text.as_bytes());
        refused(&mut s, &params(&d, &brief, "b", Some(&rights), &root), "invalid_brief");
    }
    assert_eq!(std::fs::read_dir(&root).expect("ls").count(), 0);
    refused(&mut s, &params(&d, "/dev/zero", "b", Some(&rights), &root), "invalid_brief");
    refused(&mut s, &params(&d, "/nonexistent/b.json", "b", Some(&rights), &root), "invalid_brief");
}

#[test]
fn the_rerun_is_spread_through_the_delivery() {
    for (n, k) in [(200usize, 50usize), (190, 50), (4, 2), (3, 50), (1, 1), (7, 7)] {
        let k = k.min(n);
        let at = rerun_indices(n, k);
        assert_eq!(at.len(), k);
        assert!(at.windows(2).all(|w| w[0] < w[1]) && at.iter().all(|i| *i < n));
        let step = n.div_ceil(k);
        if k < n {
            assert!(at[0] <= step && *at.last().unwrap() + 1 + step >= n, "{n} {k} {at:?}");
            assert!(at.windows(2).all(|w| w[1] - w[0] <= step + 1));
        } else {
            assert_eq!(at, (0..n).collect::<Vec<_>>());
        }
    }
    assert_eq!(&rerun_indices(200, 50)[..3], [2, 6, 10]);
    assert_eq!(rerun_indices(4, 2), [1, 3]);
}

#[test]
fn a_seeds_room_count_depends_on_the_seed_alone_and_stays_pinned() {
    for seed in 0..500 {
        let r = rooms_for(seed, 5, 22);
        assert!((5..=22).contains(&r));
        assert_eq!(r, rooms_for(seed, 5, 22));
    }
    assert_eq!(rooms_for(9, 7, 7), 7);
    let first: Vec<i64> = (1..=5).map(|s| rooms_for(s, 5, 22)).collect();
    assert_eq!(first, PINNED, "past deliveries depend on these never changing");
}

const PINNED: [i64; 5] = [5, 19, 5, 17, 16];

/// Every family file can be named by a v1 rooms batch, reviewed or not.
#[test]
fn a_rooms_batch_is_accepted_for_every_family_file() {
    let d = dir("family-files");
    let names = super::shape_graph::register_tests::family_file_names();
    let batch = |archetype: &str, first_seed: usize| json!({"archetype": archetype, "first_seed": first_seed, "count": 1, "rooms": [12, 12], "rooms_tol": 2, "unreviewed": "allow"});
    let all: Vec<Value> = names.iter().enumerate().map(|(i, n)| batch(n, 100 * (i + 1))).collect();
    let brief = put(&d, "all.json", json!({"schema_version": 1, "batches": all}).to_string().as_bytes());
    let jobs = read_brief_for_tests(&brief).expect("every family file is accepted");
    assert_eq!(jobs.len(), names.len());
}

/// A v2 delivery draws each seed's room count from its family's `deliver.rooms`; the receiver's token limit holds a plan of about
/// 15 rooms, so no family is delivered bigger.
#[test]
fn no_family_delivers_more_than_15_rooms() {
    for (name, text) in shape_graph::family::BUILTIN {
        let fam = shape_graph::family::Family::parse(text).expect("a built-in family parses");
        let d = fam.deliver.as_ref().unwrap_or_else(|| panic!("`{name}` has delivery defaults"));
        assert!(d.rooms[1] <= 15, "`{name}` delivers up to {} rooms", d.rooms[1]);
        if *name == "school" {
            assert_eq!(d.rooms, [10, 13], "a school delivers 10 to 13 rooms");
        }
    }
}

/// A reviewed family is delivered with or without `"unreviewed": "allow"`, which changes nothing for it. Every built-in family is
/// reviewed, so the refusal of an unreviewed one is tested on the build (`pack_tables_tests`), not through a brief.
#[test]
fn a_reviewed_family_is_delivered_with_or_without_unreviewed_allow() {
    let d = dir("unreviewed");
    let rights = put(&d, "rights.txt", RIGHTS);
    let batch = |allow: bool| {
        let mut b = json!({"archetype": "medical-day", "first_seed": 701, "count": 1, "rooms": [12, 12], "rooms_tol": 2});
        if allow {
            b["unreviewed"] = json!("allow");
        }
        b
    };
    let brief = |name: &str, batches: Value| put(&d, name, json!({"schema_version": 1, "batches": batches}).to_string().as_bytes());
    let mut trees = Vec::new();
    for allow in [false, true] {
        let r = d.join(if allow { "allowed" } else { "plain" });
        std::fs::create_dir_all(&r).expect("root");
        let reply = s_deliver(&d, &brief(&format!("{allow}.json"), json!([batch(allow)])), &rights, &r);
        assert_eq!(reply["files"], 1, "{reply}");
        let dwg = r.join(GV).join("sk").join("dwg");
        assert!(dwg.join("medical-day_s701.dwg").exists());
        trees.push(tree(&dwg).into_iter().map(|(name, (.., bytes))| (name, bytes)).collect::<BTreeMap<_, _>>());
    }
    assert_eq!(trees[0], trees[1], "the same drawings either way");
}

/// When every seed of a brief is skipped there is nothing to deliver: the refusal says how many seeds were skipped and with which
/// code, gives the first one's own message, and writes nothing.
#[test]
fn a_brief_whose_every_seed_is_skipped_is_refused_with_its_codes() {
    let d = dir("empty");
    let rights = put(&d, "rights.txt", RIGHTS);
    let alone = d.join("alone");
    std::fs::create_dir_all(&alone).expect("root");
    let brief = put(
        &d,
        "alone.json",
        br#"{"schema_version": 1, "batches": [{"archetype": "house", "first_seed": 101, "count": 2, "rooms": [2, 2], "rooms_tol": 0}]}"#,
    );
    let e = session().execute("deliver", &params(&d, &brief, "sk", Some(&rights), &alone)).expect_err("refused");
    assert!(e.starts_with("empty_delivery: "), "{e}");
    assert!(e.contains("all 2 seeds of the brief were skipped (2 with `unsatisfiable_rooms`)"), "{e}");
    assert!(e.contains("seed 101"), "the first skip's own message: {e}");
    assert_eq!(std::fs::read_dir(&alone).expect("ls").count(), 0);
}
