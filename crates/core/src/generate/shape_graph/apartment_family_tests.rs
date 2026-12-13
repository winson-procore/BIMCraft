//! The built-in apartment family (`residential-multifamily-low-rise`): reviewed and delivered on six outlines up to 180 m²,
//! builds 20 seeds without `allow_unreviewed`, writes identical files on repeat runs, and opens no bath onto the spine. No room
//! kind is quoted here.

use super::family::{self, Family};
use super::{Request, build, build_family};

const NAME: &str = "residential-multifamily-low-rise";

#[test]
fn residential_multifamily_builds_20_seeds_refuses_unreviewed_and_is_deterministic() {
    let text = family::builtin(NAME).expect("built-in apartment family");
    let fam = Family::parse(text).unwrap_or_else(|e| panic!("{NAME}: {e}"));
    assert_eq!(fam.name, NAME);
    assert_eq!(fam.review.status, "reviewed");
    assert_eq!(fam.pack_id, None);
    let deliver = fam.deliver.as_ref().expect("delivery defaults");
    let shapes = deliver.shapes.clone().expect("the outlines it is delivered on");
    assert_eq!(shapes, ["bar", "l_shape", "corner_notch", "t_shape", "side_nub", "opposite_wings"]);
    assert_eq!(deliver.area_m2.map(|a| a.1), Some(180));

    let first_req = Request::new(NAME.into(), 1, 7, 0, None, false);
    let unreviewed = Family::parse(&text.replace("\"status\": \"reviewed\"", "\"status\": \"unreviewed\"")).expect("the copy parses");
    let err = build_family(&unreviewed, &first_req, false).err().expect("an unreviewed copy is refused without allow");
    assert_eq!(err.code, "unreviewed_family");

    for seed in 1..=20u64 {
        let rooms = 6 + (seed % 5) as i64;
        let req = Request::new(NAME.into(), seed, rooms, 0, None, false);
        let built = build(&req, false).unwrap_or_else(|e| panic!("seed {seed} ({rooms} rooms): {e}"));
        assert_eq!(built.rooms, rooms as usize, "seed {seed}");
    }
    for seed in 1..=20 {
        let rooms = 6 + (seed % 5) as i64;
        let req = Request::new(NAME.into(), seed, rooms, 0, Some("l_shape".into()), false);
        let built = build(&req, false).unwrap_or_else(|e| panic!("l_shape seed {seed} ({rooms} rooms): {e}"));
        assert_eq!(built.rooms, rooms as usize, "l_shape seed {seed}");
    }

    let first = build(&first_req, false).unwrap_or_else(|e| panic!("seed 1 first run: {e}"));
    let second = build(&first_req, false).unwrap_or_else(|e| panic!("seed 1 second run: {e}"));
    assert_eq!(first.topology_hash, second.topology_hash);
    assert_eq!(first.files, second.files);
}

/// The baths open off the lobby or a bedroom: in 20 built plans no door or opening joins a room of a bath's kind (one that
/// holds a WC) to a room on the spine. Both kinds come from the family file.
#[test]
fn residential_multifamily_no_bath_opens_onto_the_spine() {
    let fam = Family::parse(family::builtin(NAME).expect("built-in apartment family")).expect("parses");
    let spine: std::collections::BTreeSet<&str> =
        fam.types.iter().filter(|t| t.place == family::Place::Spine).map(|t| t.kind.as_str()).collect();
    let wet: std::collections::BTreeSet<&str> =
        fam.types.iter().filter(|t| t.contents.iter().any(|c| c.family == "WC")).map(|t| t.kind.as_str()).collect();
    assert!(!spine.is_empty() && !wet.is_empty() && spine.is_disjoint(&wet), "spine {spine:?}, wet {wet:?}");

    let mut wet_rooms = 0;
    for seed in 1..=20u64 {
        let req = Request::new(NAME.into(), seed, 6 + (seed % 5) as i64, 0, None, false);
        let built = build(&req, false).unwrap_or_else(|e| panic!("seed {seed}: {e}"));
        let text = built.files.iter().find(|(n, _)| *n == "topology-graph.json").map(|(_, t)| t.as_str()).expect("a graph");
        let topo: serde_json::Value = serde_json::from_str(text).expect("a JSON graph");
        let kind_of: std::collections::BTreeMap<&str, &str> =
            topo["nodes"].as_array().into_iter().flatten().filter_map(|n| Some((n["id"].as_str()?, n["kind"].as_str()?))).collect();
        wet_rooms += kind_of.values().filter(|k| wet.contains(*k)).count();
        for e in topo["edges"].as_array().into_iter().flatten() {
            let (Some(a), Some(b)) = (e["from"].as_str().and_then(|a| kind_of.get(a)), e["to"].as_str().and_then(|b| kind_of.get(b)))
            else {
                continue;
            };
            let joins = (wet.contains(a) && spine.contains(b)) || (wet.contains(b) && spine.contains(a));
            assert!(!joins, "seed {seed}: {} links a {a} room to a {b} room on the spine", e["id"]);
        }
    }
    assert!(wet_rooms >= 20, "every plan has a bath: {wet_rooms} in 20 plans");
}

/// `deliver.shapes` and `deliver.area_m2` are refused when wrong, naming the key and what to fix.
#[test]
fn deliver_shapes_and_area_are_checked_when_the_family_is_read() {
    let text = family::builtin(NAME).expect("built-in apartment family");
    let with = |key: &str, value: serde_json::Value| {
        let mut v: serde_json::Value = serde_json::from_str(text).expect("the family is JSON");
        v["deliver"][key] = value;
        Family::parse(&v.to_string())
    };
    use serde_json::json;
    for (key, value, names) in [
        ("shapes", json!(["bar", "t_shape", "bar"]), "`bar` is given twice"),
        ("shapes", json!(["bar", "hexagon_x"]), "hexagon_x"),
        ("shapes", json!([]), "deliver.shapes"),
        ("shapes", json!("bar"), "deliver.shapes"),
        ("area_m2", json!([200, 100]), "deliver.area_m2"),
        ("area_m2", json!([100.5, 180]), "deliver.area_m2"),
        ("area_m2", json!([180]), "deliver.area_m2"),
    ] {
        let err = with(key, value.clone()).err().unwrap_or_else(|| panic!("{key} = {value} was accepted"));
        assert!(err.contains(names) && err.contains(key), "{key} = {value}: {err}");
    }
    let ok = with("shapes", json!(["t_shape", "bar"])).expect("two outlines");
    assert_eq!(ok.deliver.and_then(|d| d.shapes), Some(vec!["bar".to_string(), "t_shape".to_string()]), "in the catalogue's order");
    assert!(with("area_m2", json!([60, 180])).is_ok());
}

/// A jog gives the spine the strip a room's front leaves; the apartment's spine is lived in, so no part of any of its rooms but
/// circulation is under 600 mm either way (a hall may take a thinner strip).
#[test]
fn residential_multifamily_jogged_plans_have_no_room_part_under_600_mm() {
    let fam = Family::parse(family::builtin(NAME).expect("built-in apartment family")).expect("parses");
    let outlines = fam.deliver.as_ref().and_then(|d| d.shapes.clone()).expect("its outlines");
    let json = |built: &super::Built, name: &str| -> serde_json::Value {
        let text = built.files.iter().find(|(n, _)| *n == name).map(|(_, t)| t.as_str()).unwrap_or("null");
        serde_json::from_str(text).expect("a JSON file")
    };
    let mut checked = 0;
    for seed in 1000060..1000120u64 {
        let mut req =
            Request::new(NAME.into(), seed, 6 + (seed % 5) as i64, 0, Some(outlines[seed as usize % outlines.len()].clone()), false);
        req.interior = super::Interior::Jogged;
        req.bumps = seed % 2 == 0;
        let Ok(built) = build(&req, false) else { continue };
        let topo = json(&built, "topology-graph.json");
        let roles: std::collections::BTreeMap<&str, &str> =
            topo["nodes"].as_array().into_iter().flatten().filter_map(|n| Some((n["id"].as_str()?, n["role"].as_str()?))).collect();
        let ir = json(&built, "building-ir.json");
        for sp in ir["spaces"].as_array().into_iter().flatten() {
            let id = sp["source_2d"].as_str().unwrap_or_default();
            let bounds = sp["bounds"].as_array().cloned().unwrap_or_default();
            if roles.get(id) == Some(&"circulation") && bounds.len() > 1 {
                continue;
            }
            for b in &bounds {
                let (w, d) = (b["width"].as_f64().unwrap_or(0.0), b["depth"].as_f64().unwrap_or(0.0));
                assert!(w >= 600.0 && d >= 600.0, "seed {seed} ({:?}): {id} has a part {w} x {d} mm", req.shape);
            }
        }
        checked += 1;
    }
    assert!(checked >= 40, "only {checked} of 60 seeds built");
}
