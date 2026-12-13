//! `spine_mm`: a spine room type's range of widths, one drawn for each attempt in 100 mm steps. Two toy families, the `workshop`
//! (`toy-family.json`, no field) and a copy whose lane has one (`toy-family-spine-mm.json`), through the engine.

use std::collections::BTreeSet;

use serde_json::Value;

use super::family::{Family, Place, shapes};
use super::fit::up;
use super::{Interior, Request, build_family, wall_thickness};

const WITHOUT: &str = include_str!("../testdata/shape-graph/toy-family.json");
const WITH: &str = include_str!("../testdata/shape-graph/toy-family-spine-mm.json");

fn request(seed: u64) -> Request {
    let ids: Vec<String> = shapes().expect("the catalogue reads").into_iter().map(|s| s.id).collect();
    Request {
        archetype: String::new(),
        seed,
        rooms: 7 + (seed % 6) as i64,
        tolerance: 0,
        shape: Some(ids[(seed as usize) % ids.len()].clone()),
        gridlines: false,
        interior: Interior::Aligned,
        bumps: false,
        target_area_m2: None,
    }
}

fn file<'a>(files: &'a [(&str, String)], name: &str) -> &'a str {
    files.iter().find(|(n, _)| *n == name).map(|(_, t)| t.as_str()).unwrap_or_default()
}

/// The spine's width between its walls' centre lines: the shorter side of the largest rectangle of a spine room.
fn spine_width(fam: &Family, files: &[(&str, String)]) -> i64 {
    let topo: Value = serde_json::from_str(file(files, "topology-graph.json")).expect("the graph is JSON");
    let ir: Value = serde_json::from_str(file(files, "building-ir.json")).expect("the building is JSON");
    let spine_keys: BTreeSet<&str> = fam.types.iter().filter(|t| t.place == Place::Spine).map(|t| t.key.as_str()).collect();
    let spine_rooms: BTreeSet<&str> = topo["nodes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|n| n["room_type"].as_str().is_some_and(|t| spine_keys.contains(t)))
        .filter_map(|n| n["id"].as_str())
        .collect();
    let mut best = (0.0, 0.0);
    for sp in ir["spaces"].as_array().into_iter().flatten() {
        if !sp["source_2d"].as_str().is_some_and(|id| spine_rooms.contains(id)) {
            continue;
        }
        for b in sp["bounds"].as_array().into_iter().flatten() {
            let (w, d) = (b["width"].as_f64().unwrap_or(0.0), b["depth"].as_f64().unwrap_or(0.0));
            if w * d > best.0 {
                best = (w * d, w.min(d));
            }
        }
    }
    best.1 as i64
}

#[test]
fn spine_mm_draws_the_spine_width_from_its_range_and_a_family_without_it_keeps_its_own() {
    let with = Family::parse(WITH).expect("the toy family with spine_mm parses");
    let without = Family::parse(WITHOUT).expect("the toy family without spine_mm parses");
    let lane = with.types.iter().find(|t| t.place == Place::Spine).expect("a spine room type");
    assert_eq!(lane.spine_mm, Some((1500, 2700)));
    assert!(without.types.iter().all(|t| t.spine_mm.is_none()));

    let (mut drawn, mut built) = (BTreeSet::new(), 0);
    for seed in 1..=20u64 {
        let Ok(plan) = build_family(&with, &request(seed), false) else { continue };
        built += 1;
        let loss = wall_thickness::choose(seed, &with.building_type).loss_max();
        let s = spine_width(&with, &plan.files);
        let least = up((1500 + loss) as f64);
        assert_eq!((s - least) % 100, 0, "seed {seed}: the spine is {s} mm, not a whole number of 100 mm steps from {least}");
        let width = 1500 + (s - least);
        assert!((1500..=2700).contains(&width), "seed {seed}: a spine of {s} mm is a width of {width}, outside [1500, 2700]");
        drawn.insert(width);
    }
    assert!(built >= 15, "only {built} of 20 seeds built");
    assert!(drawn.len() >= 4, "the widths drawn over 20 seeds take {} values: {drawn:?}", drawn.len());

    for seed in 1..=20u64 {
        let Ok(plan) = build_family(&without, &request(seed), false) else { continue };
        let loss = wall_thickness::choose(seed, &without.building_type).loss_max();
        let least = up((1500 + loss) as f64);
        let s = spine_width(&without, &plan.files);
        assert!(s >= least, "seed {seed}: without spine_mm the spine is {s} mm, under the lane's least side {least}");
    }
}

#[test]
fn spine_mm_writes_the_same_files_twice() {
    let with = Family::parse(WITH).expect("the toy family with spine_mm parses");
    let req = (1..=20u64).map(request).find(|r| build_family(&with, r, false).is_ok()).expect("a seed that builds");
    let (a, b) = (build_family(&with, &req, false), build_family(&with, &req, false));
    let (a, b) = (a.expect("first run"), b.expect("second run"));
    assert_eq!(a.files, b.files);
}

#[test]
fn spine_mm_refuses_each_kind_of_wrong_field() {
    let line = "\"spine_mm\": [1500, 2700],";
    assert!(WITH.contains(line));
    let on_lane = |v: &str| WITH.replace(line, &format!("\"spine_mm\": {v},"));
    let named = [
        ("most before least", on_lane("[2700, 1500]")),
        ("least not a multiple of 100", on_lane("[1550, 2700]")),
        ("most not a multiple of 100", on_lane("[1500, 2750]")),
        ("below the lane's least side", on_lane("[1400, 2700]")),
        ("above 12,000", on_lane("[1500, 12100]")),
        ("one number", on_lane("[1500]")),
        ("three numbers", on_lane("[1500, 2000, 2700]")),
        ("strings", on_lane("[\"1500\", \"2700\"]")),
        ("a fraction", on_lane("[1500.5, 2700]")),
        ("not a list", on_lane("2000")),
        ("negative", on_lane("[-100, 2700]")),
        (
            "on a room type off the spine",
            WITH.replace(line, "").replace(
                "\"min_side_mm\": 2400,\n      \"max_links\": 3",
                "\"min_side_mm\": 2400,\n      \"spine_mm\": [2400, 3000],\n      \"max_links\": 3",
            ),
        ),
    ];
    for (what, text) in named {
        assert_ne!(text, WITH, "{what}: the copy changed nothing");
        let err = Family::parse(&text).err().unwrap_or_else(|| panic!("{what}: a wrong spine_mm parsed"));
        assert!(err.contains("spine_mm") && !err.contains("unknown field"), "{what}: {err}");
    }
    let wider_min = WITH.replace("\"min_side_mm\": 1500,", "\"min_side_mm\": 1600,");
    assert_ne!(wider_min, WITH);
    let err = Family::parse(&wider_min).expect_err("a least width under a spine room type's least side is refused");
    assert!(err.contains("spine_mm") && err.contains("min_side_mm"), "{err}");
}
