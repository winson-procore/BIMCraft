//! The residential-multifamily-low-rise pack: the apartment family fits it, a whole apartment passes every rule, and each
//! hand-broken copy fails the rule it breaks and nothing else.

use serde_json::{Value, json};

use super::*;
use crate::generate::shape_graph::family::{self, Family};

const NAME: &str = "residential-multifamily-low-rise";

fn pack() -> &'static Pack {
    Pack::embedded(NAME).unwrap()
}

/// The family file, read as JSON.
fn family_file() -> Value {
    serde_json::from_str(family::builtin(NAME).unwrap()).unwrap()
}

/// A space of the family's room type `ty`, at the middle of its area range.
fn node(fam: &Value, ty: &str, id: &str) -> Value {
    let r = &fam["rooms"][ty];
    let area = (r["area_m2"][0].as_f64().unwrap() + r["area_m2"][1].as_f64().unwrap()) / 2.0;
    json!({"id": id, "kind": r["kind"], "role": r["role"], "room_type": ty, "area_m2": area})
}

fn door(a: &str, b: &str, op: &str) -> Value {
    json!({"kind": "door", "from": a, "to": b, "operation": op})
}

fn open(a: &str, b: &str) -> Value {
    json!({"kind": "open", "from": a, "to": b})
}

/// A two-bedroom apartment with a dining room, an en-suite, two storages and a laundry, as the generator writes it.
fn whole() -> Value {
    let fam = family_file();
    let rooms = [
        ("entry", "entry"),
        ("living", "living"),
        ("dining", "dining"),
        ("kitchen", "kitchen"),
        ("lobby", "lobby"),
        ("bath", "bath"),
        ("bedroom", "bedroom_1"),
        ("bedroom", "bedroom_2"),
        ("ensuite", "ensuite"),
        ("storage", "storage_1"),
        ("storage", "storage_2"),
        ("laundry", "laundry"),
    ];
    json!({
        "entry": {"room": "entry"},
        "nodes": rooms.iter().map(|(t, id)| node(&fam, t, id)).collect::<Vec<_>>(),
        "edges": [
            {"kind": "door", "from": "entry", "to": "exterior", "exterior": true, "operation": "swing"},
            open("entry", "living"), open("living", "dining"), open("living", "kitchen"), open("living", "lobby"),
            door("living", "bedroom_1", "swing"), door("living", "bedroom_2", "swing"), door("living", "laundry", "sliding"),
            door("lobby", "bath", "swing"), door("bedroom_1", "ensuite", "swing"), door("bedroom_1", "storage_1", "sliding"),
            door("bedroom_2", "storage_2", "folding"),
        ],
    })
}

fn run(g: &Value) -> Vec<Check> {
    check(pack(), &Graph::from_value(g).unwrap()).unwrap()
}

/// The names of the rules that fail.
fn failing(g: &Value) -> Vec<String> {
    run(g).into_iter().filter(|c| c.status == Status::Fail).map(|c| c.name).collect()
}

fn edges(g: &mut Value) -> &mut Vec<Value> {
    g["edges"].as_array_mut().unwrap()
}

fn drop_edge(g: &mut Value, a: &str, b: &str) {
    let before = edges(g).len();
    edges(g).retain(|e| !((e["from"] == a && e["to"] == b) || (e["from"] == b && e["to"] == a)));
    assert_eq!(edges(g).len(), before - 1, "one edge {a}-{b}");
}

fn set(g: &mut Value, id: &str, key: &str, v: Value) {
    let n = g["nodes"].as_array_mut().unwrap().iter_mut().find(|n| n["id"] == id).unwrap();
    n[key] = v;
}

fn broken(change: impl FnOnce(&mut Value)) -> Vec<String> {
    let mut g = whole();
    change(&mut g);
    failing(&g)
}

#[test]
fn the_pack_names_no_plan_and_its_rules_are_ap_and_exploratory() {
    let p = pack();
    assert_eq!(p.pack_id, format!("{NAME}.graph-rules/1"));
    assert_eq!(p.archetype, NAME);
    assert_eq!(p.origin, "authored_from_generator");
    assert!(p.reference_plans.is_empty() && p.sources.is_empty() && p.reference_plan_count == 0);
    let ids: Vec<&str> = p.rules.iter().map(|r| r.id.as_str()).collect();
    let want: Vec<String> = (1..=13).map(|i| format!("AP-{i:03}")).collect();
    assert_eq!(ids, want);
    assert!(p.rules.iter().all(|r| r.classification == "exploratory"));
    assert!(names().contains(NAME));
}

#[test]
fn the_family_fits_the_pack() {
    let text = family::builtin(NAME).unwrap();
    let at = text.find("\"pack_id\": null").unwrap();
    let named = format!("{}\"pack_id\": \"{NAME}\"{}", &text[..at], &text[at + "\"pack_id\": null".len()..]);
    let fam = Family::parse(&named).unwrap();
    assert_eq!(fam.pack_id.as_deref(), Some(NAME));
    let p = pack();
    assert!(p.has_kinds && p.has_connections);
    // Each kind is the family's room types of that kind: one role, the counts summed, the areas widest.
    for (kind, k) in &p.kinds {
        let types: Vec<_> = fam.types.iter().filter(|t| &t.kind == kind).collect();
        assert!(!types.is_empty(), "the family has the kind {kind}");
        assert!(types.iter().all(|t| t.role == k.role), "{kind}'s role");
        let count = (types.iter().map(|t| t.count.0).sum::<i64>() as f64, types.iter().map(|t| t.count.1).sum::<i64>() as f64);
        assert_eq!((k.count.0, k.count.1), (count.0, Some(count.1)), "{kind}'s count");
        let lo = types.iter().map(|t| t.area.0).fold(f64::INFINITY, f64::min);
        let hi = types.iter().map(|t| t.area.1).fold(0.0, f64::max);
        assert_eq!((k.area_m2.0, k.area_m2.1), (lo, Some(hi)), "{kind}'s area");
    }
    assert!(fam.types.iter().all(|t| p.kinds.contains_key(&t.kind)));
    // The built-in family stays unjudged.
    assert_eq!(Family::parse(text).unwrap().pack_id, None);
}

#[test]
fn a_whole_apartment_passes_every_rule() {
    let checks = run(&whole());
    assert_eq!(checks.len(), 13);
    assert_eq!(failing(&whole()), Vec::<String>::new(), "{checks:?}");
}

#[test]
fn each_hand_broken_apartment_fails_the_rule_it_breaks() {
    assert_eq!(broken(|g| set(g, "bath", "area_m2", json!(0.5))), ["areas"]);
    assert_eq!(
        broken(|g| {
            g["nodes"].as_array_mut().unwrap().push(node(&family_file(), "kitchen", "kitchen_2"));
            edges(g).push(open("living", "kitchen_2"));
        }),
        ["counts"]
    );
    assert_eq!(broken(|g| edges(g).push(door("bedroom_1", "bedroom_2", "swing"))), ["connections"]);
    assert_eq!(broken(|g| edges(g).push(door("living", "ghost", "swing"))), ["edges-name-spaces"]);
    assert_eq!(
        broken(|g| {
            g["nodes"].as_array_mut().unwrap().push(json!({"id": "sauna", "kind": "sauna", "role": "support", "area_m2": 4.0}));
            edges(g).push(door("living", "sauna", "swing"));
        }),
        ["kinds-known"]
    );
    assert_eq!(
        broken(|g| {
            drop_edge(g, "entry", "living");
            edges(g).push(open("entry", "lobby"));
            edges(g).push(door("entry", "laundry", "swing"));
        }),
        ["connections", "entry-opens-into"]
    );
    assert_eq!(
        broken(|g| {
            drop_edge(g, "living", "kitchen");
            edges(g).push(door("lobby", "kitchen", "swing"));
        }),
        ["connections", "kitchen-off-living"]
    );
    assert_eq!(
        broken(|g| {
            drop_edge(g, "bedroom_2", "storage_2");
            edges(g).push(door("living", "storage_2", "sliding"));
        }),
        ["connections", "storage-off-bedroom"]
    );
    assert_eq!(broken(|g| edges(g).push(door("living", "bath", "swing"))), ["connections", "bath-off-lobby"]);
    assert_eq!(broken(|g| edges(g).push(door("dining", "bath", "swing"))), ["connections", "bath-off-lobby"]);
    assert_eq!(broken(|g| edges(g).push(door("bedroom_2", "ensuite", "swing"))), ["bath-off-lobby"]);
    assert_eq!(broken(|g| drop_edge(g, "living", "laundry")), ["reach-all"]);
    assert_eq!(broken(|g| g["entry"] = json!({"room": "lobby"})), ["one-entry"]);
}

/// A one-bedroom apartment whose bedroom has an en-suite and `storages` closets, the living room and the bedroom of the given
/// areas: the living room has four links, the bedroom two and its closets.
fn one_bedroom(storages: usize, living: f64, bedroom: f64) -> Value {
    let fam = family_file();
    let rooms =
        [("entry", "entry"), ("living", "living"), ("kitchen", "kitchen"), ("lobby", "lobby"), ("bath", "bath"), ("ensuite", "ensuite")];
    let mut nodes: Vec<Value> = rooms.iter().map(|(t, id)| node(&fam, t, id)).collect();
    nodes.push(json!({"id": "bedroom", "kind": "bedroom", "role": "private", "area_m2": bedroom}));
    nodes[1]["area_m2"] = json!(living);
    let mut edges = vec![
        open("entry", "living"),
        open("living", "kitchen"),
        open("living", "lobby"),
        door("living", "bedroom", "swing"),
        door("lobby", "bath", "swing"),
        door("bedroom", "ensuite", "swing"),
    ];
    for i in 0..storages {
        nodes.push(node(&fam, "storage", &format!("storage_{i}")));
        edges.push(door("bedroom", &format!("storage_{i}"), "sliding"));
    }
    json!({"entry": "entry", "nodes": nodes, "edges": edges})
}

#[test]
fn the_hub_is_the_room_with_most_links_and_a_tie_goes_to_the_larger() {
    assert_eq!(failing(&one_bedroom(1, 38.0, 14.0)), Vec::<String>::new());
    assert_eq!(failing(&one_bedroom(3, 38.0, 14.0)), ["hub-lived-in"]);
    assert_eq!(failing(&one_bedroom(2, 17.0, 19.5)), ["hub-lived-in"]);
    assert_eq!(failing(&one_bedroom(2, 30.0, 19.5)), Vec::<String>::new());
}

fn rect(x0: f64, y0: f64, x1: f64, y1: f64) -> Value {
    json!([[x0, y0], [x1, y0], [x1, y1], [x0, y1]])
}

/// A whole apartment on a 12 x 10 m footprint (wall centre lines), each bedroom's boundary given at its finish faces.
fn extracted(bedroom_1: Value) -> Value {
    let mut g = whole();
    g["footprint"] = json!({"outline": rect(0.0, 0.0, 12000.0, 10000.0)});
    set(&mut g, "bedroom_1", "boundary", bedroom_1);
    set(&mut g, "bedroom_2", "boundary", rect(4070.0, 120.0, 7930.0, 3500.0));
    g
}

#[test]
fn a_bedroom_needs_outside_wall_on_an_extracted_graph() {
    // On the outside along 3.4 m of finish face, 3.6 m at the centre lines.
    assert_eq!(failing(&extracted(rect(120.0, 120.0, 3500.0, 3500.0))), Vec::<String>::new());
    // Between two partitions on a straight stretch of outside wall, the finish face is what counts.
    assert_eq!(failing(&extracted(rect(8000.0, 8800.0, 9210.0, 9880.0))), Vec::<String>::new());
    assert_eq!(failing(&extracted(rect(8000.0, 8800.0, 9190.0, 9880.0))), ["bedroom-outside-wall"]);
    // In a corner, each stretch runs on to the corner: 0.59 + 0.12 m along the top and 0.38 + 0.12 m down the side.
    assert_eq!(failing(&extracted(rect(11290.0, 9500.0, 11880.0, 9880.0))), Vec::<String>::new());
    assert_eq!(failing(&extracted(rect(11310.0, 9500.0, 11880.0, 9880.0))), ["bedroom-outside-wall"]);
    // An inner room, a metre and more from the outside, fails; a boundary just outside an edge is not on its inner side.
    assert_eq!(failing(&extracted(rect(3000.0, 4000.0, 6000.0, 7000.0))), ["bedroom-outside-wall"]);
    assert_eq!(failing(&extracted(rect(3000.0, -3500.0, 6000.0, -120.0))), ["bedroom-outside-wall"]);
    // A footprint drawn the other way round reads the same.
    let mut g = extracted(rect(120.0, 120.0, 3500.0, 3500.0));
    g["footprint"]["outline"] = json!([[0.0, 0.0], [0.0, 10000.0], [12000.0, 10000.0], [12000.0, 0.0]]);
    assert_eq!(failing(&g), Vec::<String>::new());
    // A bedroom with no boundary, on a graph that has a footprint, fails; with no footprint nothing is judged.
    let mut g = extracted(Value::Null);
    assert_eq!(failing(&g), ["bedroom-outside-wall"]);
    g.as_object_mut().unwrap().remove("footprint");
    assert_eq!(failing(&g), Vec::<String>::new());
}

#[test]
fn hostile_geometry_is_refused_and_never_panics() {
    for bad in [
        json!([[f64::MAX, 0.0], [0.0, 0.0], [0.0, 1.0]]),
        json!([[1e300, 0.0], [0.0, 0.0], [0.0, 1.0]]),
        json!([["a", 0.0]]),
        json!([[0.0]]),
        json!("square"),
        json!(vec![[0.0, 0.0]; MAX_ITEMS + 1]),
    ] {
        let mut g = whole();
        set(&mut g, "bedroom_1", "boundary", bad.clone());
        assert!(Graph::from_value(&g).is_err(), "boundary {bad}");
        let mut g = whole();
        g["footprint"] = json!({"outline": bad.clone()});
        assert!(Graph::from_value(&g).is_err(), "footprint {bad}");
    }
    // Degenerate rings are read and judged without a panic.
    for ring in [json!([]), json!([[0.0, 0.0]]), json!([[0.0, 0.0], [0.0, 0.0], [0.0, 0.0]])] {
        let mut g = extracted(ring.clone());
        g["footprint"]["outline"] = ring;
        assert!(failing(&g).iter().all(|n| n == "bedroom-outside-wall"));
    }
}
