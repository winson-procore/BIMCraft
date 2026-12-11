//! The built-in office families are data: each is read with its pack, and three pinned plans of the studio are built from the file.

use super::family::{self, Family, Use};
use super::{Interior, Request, build};

const STUDIO_PLANS: [(&str, i64); 3] = [("bar", 8), ("l_shape", 15), ("court", 11)];

#[test]
fn each_office_family_names_its_pack() {
    for name in ["office-pattern", "studio-office"] {
        let fam = Family::parse(family::builtin(name).expect("built in")).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(fam.pack_id.as_deref(), Some(name), "the pack of {name}");
    }
}

#[test]
fn the_studio_office_builds_with_its_reception_joined_to_the_passage() {
    for (shape, rooms) in STUDIO_PLANS {
        let req = Request {
            archetype: "studio-office".into(),
            seed: 2,
            rooms,
            tolerance: 0,
            shape: Some(shape.into()),
            gridlines: false,
            interior: Interior::Aligned,
            bumps: false,
            target_area_m2: None,
        };
        let built = build(&req, false).unwrap_or_else(|r| panic!("{shape} {rooms}: {r}"));
        assert_eq!(built.rooms, rooms as usize, "{shape}");
        let graph = built.files.iter().find(|(n, _)| *n == "topology-graph.json").map(|(_, t)| t.clone()).unwrap_or_default();
        let g: serde_json::Value = serde_json::from_str(&graph).expect("a graph");
        // The pair the file's one required link names (each of those types has one room, whose id is the type's key).
        let fam = Family::parse(family::builtin("studio-office").expect("built in")).expect("parses");
        let required: Vec<_> = fam.links.iter().filter(|l| l.use_ == Use::Required).collect();
        assert_eq!(required.len(), 1);
        let (a, b) = (fam.types[required[0].from].key.as_str(), fam.types[required[0].to].key.as_str());
        let joined = g["edges"].as_array().into_iter().flatten().any(|e| {
            let ends = [e["from"].as_str().unwrap_or(""), e["to"].as_str().unwrap_or("")];
            ends.contains(&a) && ends.contains(&b)
        });
        assert!(joined, "{shape} {rooms}: {a} and {b} share no link");
    }
}
