//! The V18 delivery contract: `max_rooms` on `schema_version: 2` batches (U3), checked on the jobs a brief reads, which builds no
//! plan. The layout diversity (G4) and failure (G2) reports are checked on a delivery in `deliver_tests`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::Arc;

use serde_json::json;

use super::deliver::{Job, read_brief_for_tests};
use super::shape_graph::{self, family};
use crate::engine::Session;

fn dir(test: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("bimcraft-deliver-v18-{}-{test}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("root")).expect("temp dir");
    d
}

/// The jobs of a v2 brief with one batch.
fn jobs(test: &str, batch: &str) -> Vec<Job> {
    let path = dir(test).join("brief.json");
    std::fs::write(&path, format!(r#"{{"schema_version": 2, "batches": [{batch}]}}"#)).expect("write brief");
    read_brief_for_tests(&path.display().to_string()).expect("brief")
}

/// Each built-in family's `(fewest, most)` rooms, and its reviewed `deliver.rooms` most.
fn limits() -> BTreeMap<String, ((i64, i64), i64)> {
    family::BUILTIN
        .iter()
        .map(|(name, text)| {
            let fam = family::Family::parse(text).expect("built-in family");
            let reviewed = fam.deliver.as_ref().map_or(fam.count_limits().1, |d| d.rooms[1]);
            ((*name).to_string(), (fam.count_limits(), reviewed))
        })
        .collect()
}

/// A plan may hold up to `rooms + tol` rooms, so that is what the cap bounds; a cap past fifteen lifts only the families reviewed
/// up to fifteen, and never past a family's own room limit.
#[test]
fn every_job_fits_its_batchs_max_rooms_and_its_familys_limits() {
    let limits = limits();
    for (cap, batch) in [
        (15, r#"{"first_seed": 1, "count": 300}"#),
        (9, r#"{"first_seed": 1, "count": 300, "max_rooms": 9}"#),
        (16, r#"{"first_seed": 1, "count": 300, "max_rooms": 16}"#),
        (50, r#"{"first_seed": 1, "count": 300, "max_rooms": 50}"#),
    ] {
        let jobs = jobs(&format!("cap-{cap}"), batch);
        assert!(!jobs.is_empty(), "max_rooms {cap} keeps some family");
        for job in &jobs {
            let ((lo, hi), reviewed) = limits[&job.archetype];
            let tag = format!("max_rooms {cap}, seed {} ({})", job.seed, job.archetype);
            assert!(job.rooms + job.tol <= cap, "{tag}: {} rooms + {} tolerance", job.rooms, job.tol);
            assert!((lo..=hi).contains(&job.rooms), "{tag}: {} rooms outside {lo}..={hi}", job.rooms);
            if reviewed < 15 {
                assert!(job.rooms <= reviewed, "{tag}: {} rooms past its reviewed {reviewed}", job.rooms);
            }
        }
    }
    let hospital = jobs("cap-18-hospital", r#"{"first_seed": 2000000, "count": 100, "building_types": ["hospital"], "max_rooms": 18}"#);
    assert!(hospital.iter().any(|j| j.rooms > 15), "max_rooms 18 asks for hospitals of 16 to 18 rooms");
}

#[test]
fn omitting_max_rooms_matches_explicit_max_rooms_fifteen() {
    let omitted = jobs("cap-omitted", r#"{"first_seed": 1000000, "count": 100}"#);
    let explicit = jobs("cap-explicit", r#"{"first_seed": 1000000, "count": 100, "max_rooms": 15}"#);
    assert_eq!(omitted.len(), explicit.len());
    for (a, b) in omitted.iter().zip(&explicit) {
        assert_eq!((a.seed, &a.archetype, a.rooms, a.tol, a.max_rooms), (b.seed, &b.archetype, b.rooms, b.tol, b.max_rooms));
    }
}

#[test]
fn max_rooms_is_a_whole_number_from_one_to_fifty() {
    let d = dir("bad-cap");
    let root = d.join("root");
    let mut s = Session::new();
    s.dwg_writer = Some(Arc::new(|dxf, _| Ok(dxf.as_bytes().to_vec())));
    s.generator_version = Some("bimcraft-0.0.0+abc1234".into());
    for bad in ["0", "51", "15.5", "\"15\"", "-3"] {
        let path = d.join("bad.json");
        let text = format!(r#"{{"schema_version": 2, "batches": [{{"first_seed": 1, "count": 2, "max_rooms": {bad}}}]}}"#);
        std::fs::write(&path, text).expect("write brief");
        let p = json!({"brief": path.display().to_string(), "delivery_id": "b", "path": root.display().to_string(), "rights": "emailed"});
        let e = s.execute("deliver", &p).expect_err("refused");
        assert!(e.starts_with("invalid_brief: "), "`max_rooms` {bad}: {e}");
    }
    assert_eq!(std::fs::read_dir(&root).expect("ls").count(), 0, "a refused brief writes nothing");
}

#[test]
fn widened_families_parse_and_exceed_pre_g2_upper_bounds() {
    let pre_g2_max: [(&str, &str, f64); 5] = [
        ("clinic", "exam", 14.0),
        ("hospital", "patient_room", 30.0),
        ("office-pattern", "open_office", 180.0),
        ("studio-office", "studio", 300.0),
        ("school", "classroom", 85.0),
    ];
    for (arch, room_key, old_hi) in pre_g2_max {
        let text = family::builtin(arch).expect("built-in family");
        let fam = family::Family::parse(text).unwrap_or_else(|e| panic!("{arch}: {e}"));
        let ty = fam.types.iter().find(|t| t.key == room_key).unwrap_or_else(|| panic!("{arch} missing {room_key}"));
        assert!(ty.area.1 > old_hi, "{arch}.{room_key} max area {} did not widen past {old_hi}", ty.area.1);
        assert!(ty.min_side >= 600, "{arch}.{room_key} min_side {} < 600 mm", ty.min_side);
    }
}

fn plain_building_type(bt: &str) -> &str {
    bt.split(" (").next().unwrap_or(bt)
}

fn is_valid_slug(slug: &str) -> bool {
    let mut chars = slug.chars();
    chars.next().is_some_and(|c| c.is_ascii_lowercase()) && chars.all(|c| c.is_ascii_lowercase() || c == '-')
}

fn jaccard(a: &BTreeSet<String>, b: &BTreeSet<String>) -> f64 {
    let union = a.union(b).count();
    if union == 0 { 0.0 } else { a.intersection(b).count() as f64 / union as f64 }
}

#[test]
fn g3_two_new_reviewed_building_types_have_distinct_taxonomies_and_limits() {
    let baseline_types = BTreeSet::from(["clinic", "educational", "hospital", "office", "residential"]);
    let baseline_archs = BTreeSet::from(["clinic", "hospital", "house", "medical-day", "office-pattern", "school", "studio-office"]);

    let mut base_kinds_by_arch: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut base_rts_by_arch: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut base_all_kinds: BTreeSet<String> = BTreeSet::new();
    let mut new_fams: Vec<(String, family::Family)> = Vec::new();

    for (name, text) in family::BUILTIN {
        let fam = family::Family::parse(text).unwrap_or_else(|e| panic!("{name}: {e}"));
        if fam.review.status != "reviewed" {
            continue;
        }
        let bt = plain_building_type(&fam.building_type);
        assert!(is_valid_slug(bt), "{name}: invalid building_type slug {bt:?}");
        if baseline_types.contains(bt) {
            let ks: BTreeSet<String> = fam.types.iter().map(|t| t.kind.clone()).collect();
            let rts: BTreeSet<String> = fam.types.iter().map(|t| t.key.clone()).collect();
            base_all_kinds.extend(ks.iter().cloned());
            base_kinds_by_arch.insert((*name).to_string(), ks);
            base_rts_by_arch.insert((*name).to_string(), rts);
        } else {
            assert!(!baseline_archs.contains(name), "{name}: new building_type {bt} reuses baseline archetype");
            new_fams.push(((*name).to_string(), fam));
        }
    }

    let new_types: BTreeSet<String> = new_fams.iter().map(|(_, f)| plain_building_type(&f.building_type).to_string()).collect();
    assert_eq!(new_types.len(), 2, "expected exactly 2 new reviewed building types, got {new_types:?}");

    let mut new_sets: Vec<(String, BTreeSet<String>, BTreeSet<String>)> = Vec::new();
    for (name, fam) in &new_fams {
        let deliver = fam.deliver.as_ref().unwrap_or_else(|| panic!("{name}: missing deliver defaults"));
        assert!(deliver.rooms[1] <= 15, "{name}: deliver.rooms[1]={} > 15", deliver.rooms[1]);
        assert!(fam.count_limits().1 >= 18, "{name}: count_limits().1={} < 18", fam.count_limits().1);

        let kinds: BTreeSet<String> = fam.types.iter().map(|t| t.kind.clone()).collect();
        let rts: BTreeSet<String> = fam.types.iter().map(|t| t.key.clone()).collect();
        let roles: BTreeSet<String> = fam.types.iter().map(|t| t.role.clone()).collect();
        let conns: BTreeSet<&'static str> = fam.links.iter().flat_map(|l| l.types.iter().map(|c| c.id())).collect();

        assert!(rts.len() >= 6, "{name}: only {} room types", rts.len());
        assert!(kinds.len() >= 5, "{name}: only {} kinds", kinds.len());
        assert!(roles.len() >= 3, "{name}: only {} roles", roles.len());
        assert!(conns.len() >= 2, "{name}: only {} connection types", conns.len());
        let novel = kinds.difference(&base_all_kinds).count();
        assert!(novel >= 2, "{name}: only {novel} novel kinds outside baseline");

        for (barch, bks) in &base_kinds_by_arch {
            let jk = jaccard(&kinds, bks);
            let jr = jaccard(&rts, &base_rts_by_arch[barch]);
            assert!(jk <= 0.40, "{name} vs {barch}: kind Jaccard {jk:.3} > 0.40");
            assert!(jr <= 0.40, "{name} vs {barch}: room_type Jaccard {jr:.3} > 0.40");
        }
        new_sets.push((name.clone(), kinds, rts));
    }

    assert_eq!(new_sets.len(), 2);
    let jk_pair = jaccard(&new_sets[0].1, &new_sets[1].1);
    let jr_pair = jaccard(&new_sets[0].2, &new_sets[1].2);
    assert!(jk_pair <= 0.40, "new families kind Jaccard {jk_pair:.3} > 0.40");
    assert!(jr_pair <= 0.40, "new families room_type Jaccard {jr_pair:.3} > 0.40");
}

#[test]
fn g3_new_building_types_expand_in_v2_briefs_and_build_clean_plans() {
    for (bt, arch) in [("commercial", "commercial-retail"), ("dining", "dining-restaurant")] {
        let pinned = jobs(&format!("g3-pin-{bt}"), &format!(r#"{{"first_seed": 7100000, "count": 40, "building_types": ["{bt}"]}}"#));
        assert_eq!(pinned.len(), 40);
        assert!(pinned.iter().all(|j| j.building_type.as_deref() == Some(bt) && j.archetype == arch));

        let max18 = jobs(
            &format!("g3-max18-{bt}"),
            &format!(r#"{{"first_seed": 7200000, "count": 80, "building_types": ["{bt}"], "max_rooms": 18}}"#),
        );
        assert!(max18.iter().all(|j| (9..=12).contains(&j.rooms)), "{bt}: max_rooms=18 stayed inside reviewed 9..=12");

        let req = shape_graph::Request::new(arch.to_string(), 7100001, 12, 0, Some("bar".into()), false);
        let built = shape_graph::build(&req, false).unwrap_or_else(|e| panic!("{arch} build failed: {e:?}"));
        let file = |name: &str| -> serde_json::Value {
            let text = &built.files.iter().find(|(n, _)| *n == name).unwrap_or_else(|| panic!("{arch} missing {name}")).1;
            serde_json::from_str(text).expect("valid json")
        };
        assert_eq!(file("manifest.json")["family_review"], "reviewed");
        assert_eq!(file("report.json")["summary"]["fail"], 0);
    }
}

#[test]
fn g1_area_brief_validates_whole_integers_and_rejects_floats_and_conflicts() {
    let pin = jobs("g1-pin", r#"{"first_seed": 8000000, "count": 10, "building_types": ["office"], "area_m2": 450}"#);
    assert_eq!(pin.len(), 10);
    assert!(pin.iter().all(|j| j.area.is_none()));

    let rng =
        jobs("g1-range", r#"{"first_seed": 8001000, "count": 10, "building_types": ["office"], "min_area_m2": 300, "max_area_m2": 650}"#);
    assert_eq!(rng.len(), 10);
    assert!(rng.iter().all(|j| j.area.is_none()));

    let d = dir("g1-bad-area");
    let root = d.join("root");
    let mut s = Session::new();
    s.dwg_writer = Some(Arc::new(|dxf, _| Ok(dxf.as_bytes().to_vec())));
    s.generator_version = Some("dwg_generator-0.3.0+0123456789ab".into());
    for (cid, raw) in [
        ("float-area-half", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 250.5}]}"#),
        ("float-area-zero", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 250.0}]}"#),
        (
            "float-min-half",
            r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 150.5, "max_area_m2": 400}]}"#,
        ),
        (
            "float-max-half",
            r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 150, "max_area_m2": 400.5}]}"#,
        ),
        (
            "float-min-zero",
            r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 150.0, "max_area_m2": 400}]}"#,
        ),
        ("str-area", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": "300"}]}"#),
        ("bool-area", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": true}]}"#),
        ("zero-area", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 0}]}"#),
        ("neg-area", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": -200}]}"#),
        ("over-max", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 5001}]}"#),
        ("inverted", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 500, "max_area_m2": 300}]}"#),
        ("only-min", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "min_area_m2": 200}]}"#),
        ("only-max", r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "max_area_m2": 400}]}"#),
        (
            "conflict-both",
            r#"{"schema_version": 2, "batches": [{"first_seed": 1, "count": 2, "area_m2": 350, "min_area_m2": 200, "max_area_m2": 500}]}"#,
        ),
    ] {
        let path = d.join(format!("{cid}.json"));
        std::fs::write(&path, raw).expect("write brief");
        let p = json!({"brief": path.display().to_string(), "delivery_id": cid, "path": root.display().to_string(), "rights": "emailed", "rerun": 0, "jobs": 1});
        let e = s.execute("deliver", &p).expect_err(&format!("{cid} should be refused"));
        assert!(e.starts_with("invalid_brief: "), "{cid}: {e}");
    }
    assert_eq!(std::fs::read_dir(&root).expect("ls").count(), 0, "refused briefs write nothing");
}

#[test]
fn g1_area_control_drives_layout_geometry_and_preview_parity() {
    let d = dir("g1-parity");
    let mut s = Session::new();
    // Non-integer area with rooms is refused.
    let err = s
        .execute(
            "generate",
            &json!({"archetype": "office-pattern", "seed": 8100001, "rooms": 12, "rooms_tol": 0, "shape": "bar", "area_m2": 300.5, "path": d.join("bad")}),
        )
        .expect_err("non-integer area_m2 with rooms must fail");
    assert!(err.starts_with("invalid_params: "), "{err}");

    // Paired small vs large for the same seed grows gross area >= 1.35x and changes layout hash.
    let small_dir = d.join("small");
    let large_dir = d.join("large");
    let r_small = s
        .execute(
            "generate",
            &json!({"archetype": "office-pattern", "seed": 8100001, "rooms": 12, "rooms_tol": 0, "shape": "bar", "interior": "aligned", "bumps": "off", "gridlines": "off", "area_m2": 300, "path": small_dir}),
        )
        .expect("small build");
    let r_large = s
        .execute(
            "generate",
            &json!({"archetype": "office-pattern", "seed": 8100001, "rooms": 12, "rooms_tol": 0, "shape": "bar", "interior": "aligned", "bumps": "off", "gridlines": "off", "area_m2": 640, "path": large_dir}),
        )
        .expect("large build");
    let g_small = r_small["gross_area_m2"].as_f64().expect("gross small");
    let g_large = r_large["gross_area_m2"].as_f64().expect("gross large");
    assert!((255.0..=345.0).contains(&g_small), "small gross {g_small} outside ±15% of 300");
    assert!((544.0..=736.0).contains(&g_large), "large gross {g_large} outside ±15% of 640");
    assert!(g_large >= g_small * 1.35, "large {g_large} did not grow >= 1.35x over small {g_small}");
    let m_small: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(small_dir.join("manifest.json")).expect("m_small")).expect("json");
    let m_large: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(large_dir.join("manifest.json")).expect("m_large")).expect("json");
    assert_ne!(m_small["building"], m_large["building"], "layout hash must change between 300 and 640 m2");

    // Delivery stamps target_area_m2/gross_area_m2/layout_engine and preview rebuild matches manifest.csv layout hash.
    let brief_path = d.join("brief.json");
    std::fs::write(
        &brief_path,
        r#"{"schema_version": 2, "batches": [{"first_seed": 8100000, "count": 4, "building_types": ["office"], "area_m2": 450}]}"#,
    )
    .expect("write brief");
    let root = d.join("root");
    let gv = "dwg_generator-0.3.0+0123456789ab";
    s.dwg_writer = Some(Arc::new(|dxf, _| Ok(dxf.as_bytes().to_vec())));
    s.generator_version = Some(gv.into());
    let reply = s
        .execute(
            "deliver",
            &json!({"brief": brief_path.display().to_string(), "delivery_id": "g1", "path": root.display().to_string(), "rights": "emailed", "rerun": 0, "jobs": 1}),
        )
        .expect("deliver");
    assert!(reply["delivered_seeds"].as_u64().unwrap_or(0) >= 3, "reply={reply}");
    let ddir = root.join(gv).join("g1");
    let csv = std::fs::read_to_string(ddir.join("manifest.csv")).expect("manifest.csv");
    let mut lines = csv.lines();
    let _hdr = lines.next().expect("header");
    let row = lines.next().expect("first row");
    let cols: Vec<&str> = row.split(',').collect();
    let (seed, file, arch, shape, rooms, interior, bumps, gridlines, layout) = (
        cols[0].parse::<u64>().expect("seed"),
        cols[1],
        cols[12],
        cols[13],
        cols[14].parse::<i64>().expect("rooms"),
        cols[15],
        cols[16],
        cols[17],
        cols[18],
    );
    let dxf = std::fs::read_to_string(ddir.join(file)).expect("dwg(dxf)");
    assert!(
        dxf.contains("  9\n$CUSTOMPROPERTYTAG\n  1\ntarget_area_m2\n  9\n$CUSTOMPROPERTY\n  1\n450\n"),
        "missing target_area_m2=450 in DWGPROPS"
    );
    assert!(
        dxf.contains("  9\n$CUSTOMPROPERTYTAG\n  1\nlayout_engine\n  9\n$CUSTOMPROPERTY\n  1\nshape-graph-area\n"),
        "missing layout_engine in DWGPROPS"
    );
    assert!(dxf.contains("  9\n$CUSTOMPROPERTYTAG\n  1\ngross_area_m2\n  9\n$CUSTOMPROPERTY\n  1\n"), "missing gross_area_m2 in DWGPROPS");

    let pdir = d.join("preview");
    s.execute(
        "generate",
        &json!({
            "archetype": arch, "seed": seed, "rooms": rooms, "rooms_tol": 0,
            "shape": shape, "interior": interior, "bumps": bumps, "gridlines": gridlines,
            "area_m2": 450, "path": pdir
        }),
    )
    .expect("preview generate");
    let pm: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(pdir.join("manifest.json")).expect("pm")).expect("json");
    assert_eq!(pm["building"].as_str(), Some(layout), "preview layout hash must match manifest.csv");
}

/// R2: a family's `deliver.shapes` are the only outlines its seeds are given, and an area-driven seed whose target is outside its
/// `deliver.area_m2` goes to another family of the type; a seed with no target is never moved.
#[test]
fn a_familys_outlines_and_area_range_steer_its_delivered_seeds() {
    const APT: &str = "residential-multifamily-low-rise";
    let fam = family::Family::parse(family::builtin(APT).expect("the apartment family")).expect("parses");
    let deliver = fam.deliver.expect("delivery defaults");
    let (outlines, (_, most)) = (deliver.shapes.expect("its outlines"), deliver.area_m2.expect("its areas"));

    let unpinned = jobs("r2-unpinned", r#"{"first_seed": 9400000, "count": 400, "building_types": ["residential"]}"#);
    let apartments: Vec<&Job> = unpinned.iter().filter(|j| j.archetype == APT).collect();
    let share = apartments.len() as f64 / unpinned.len() as f64;
    assert!((0.35..=0.65).contains(&share), "weight 1 beside `house` takes about half the residential seeds: {share}");
    let mut seen = BTreeSet::new();
    for j in &apartments {
        let shape = j.shape.clone().expect("a v2 job has a shape");
        assert!(outlines.contains(&shape), "seed {} on {shape}", j.seed);
        seen.insert(shape);
    }
    assert_eq!(seen.len(), outlines.len(), "every outline it names is used");
    let others: BTreeSet<String> = unpinned.iter().filter(|j| j.archetype != APT).filter_map(|j| j.shape.clone()).collect();
    assert_eq!(others.len(), 9, "a family naming no outlines keeps all nine");

    let above = jobs(
        "r2-above",
        &format!(
            r#"{{"first_seed": 9300000, "count": 60, "building_types": ["residential"], "min_area_m2": {}, "max_area_m2": 230}}"#,
            most + 1
        ),
    );
    assert!(above.iter().all(|j| j.archetype != APT), "a target past {most} m² goes to another residential family");
    let within = jobs(
        "r2-within",
        &format!(r#"{{"first_seed": 9310000, "count": 60, "building_types": ["residential"], "min_area_m2": 130, "max_area_m2": {most}}}"#),
    );
    assert!(within.iter().filter(|j| j.archetype == APT).count() >= 10, "targets inside its range keep it");
    let unpinned_again = jobs("r2-unpinned-again", r#"{"first_seed": 9300000, "count": 60, "building_types": ["residential"]}"#);
    assert!(unpinned_again.iter().any(|j| j.archetype == APT), "with no target, a seed is not moved");
}
