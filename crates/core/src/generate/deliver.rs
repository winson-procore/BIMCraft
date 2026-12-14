//! The `deliver` command: a brief of batches of seeds to one delivery folder, and a second folder holding a spread of its seeds
//! made again, for the receiver's determinism check. Every plan is built in memory along the path `generate` and `run` take, and
//! its DWG is streamed to its file; the manifest is written once every plan is done. Detail: `docs/areas/graph-generator.md`.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Mutex, PoisonError};

use serde::Deserialize;
use serde_json::{Value, json};

use super::program::Archetype;
use super::shape_graph::{self, family};
use super::{Refusal, ShapedOptions, refuse};
use crate::engine::Session;
use crate::model::mix;
use crate::old_generator::{AreaRequest, MAX_AREA_M2};

const MAX_PATH: usize = 4096;
/// The most a brief or a rights file may hold, bytes.
const MAX_FILE: u64 = 4 << 20;
const MAX_BATCHES: usize = 10_000;
/// The most seeds a delivery may ask for.
const MAX_SEEDS: u64 = 1_000_000;
const MAX_RERUN: i64 = 100_000;
const MAX_JOBS: i64 = 64;
const DEFAULT_RERUN: i64 = 50;
/// The most rooms a `schema_version: 2` batch draws when it names no `max_rooms`, and the most it may name.
const DEFAULT_MAX_ROOMS: i64 = 15;
const MAX_ROOMS_BATCH: i64 = 50;
const SALT: u64 = 0x5EED_0F0A_C0DE_1234;
/// The area of an `area` batch's seed has a salt of its own, so a brief's rooms and areas never move together.
const AREA_SALT: u64 = 0x5EED_A4EA_0F0A_77B1;
const V2_BUILDING_TYPE_SALT: u64 = 0x325F_424C_4454_5950;
const V2_FAMILY_SALT: u64 = 0x325F_4641_4D49_4C59;
const V2_SHAPE_SALT: u64 = 0x325F_5348_4150_4521;
const V2_ROOMS_SALT: u64 = 0x325F_524F_4F4D_5321;
const V2_INTERIOR_SALT: u64 = 0x325F_494E_5445_5221;
const V2_BUMPS_SALT: u64 = 0x325F_4255_4D50_5321;
const V2_GRIDLINES_SALT: u64 = 0x325F_4752_4944_5321;
const V2_AREA_SALT: u64 = 0x325F_4152_4541_5321;
/// A delivered building's name: this prefix and its running number in seed order, zero-padded so names sort as they count.
const BUILDING_PREFIX: &str = "b";
const BUILDING_DIGITS: usize = 9;
const HEADER: &str = "seed,file,sha256,generator_version,units,wall_layers,door_layers,window_layers,building,floor,drawing";
const HEADER_V2: &str = "seed,file,sha256,generator_version,units,wall_layers,door_layers,window_layers,building,floor,drawing,building_type,archetype,shape,rooms,interior,bumps,gridlines,layout";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Params {
    /// The root the delivery is written under.
    path: String,
    brief: String,
    delivery_id: String,
    rights: Option<String>,
    rerun: Option<i64>,
    jobs: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BriefV1 {
    #[allow(dead_code)]
    schema_version: i64,
    batches: Vec<BatchV1>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BatchV1 {
    archetype: String,
    first_seed: u64,
    count: u64,
    rooms: Option<[i64; 2]>,
    area: Option<[f64; 2]>,
    rooms_tol: Option<i64>,
    unreviewed: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BriefV2 {
    #[allow(dead_code)]
    schema_version: i64,
    batches: Vec<BatchV2>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BatchV2 {
    first_seed: u64,
    count: u64,
    building_types: Option<Vec<String>>,
    interior: Option<String>,
    bumps: Option<String>,
    gridlines: Option<String>,
    /// The most rooms a plan of this batch may have, from 1 to 50; 15 when left out.
    max_rooms: Option<i64>,
    /// Pin a whole-integer target gross area (m²) for every seed of this batch.
    area_m2: Option<i64>,
    /// Lower bound of a whole-integer target gross area range (m²), paired with `max_area_m2`.
    min_area_m2: Option<i64>,
    /// Upper bound of a whole-integer target gross area range (m²), paired with `min_area_m2`.
    max_area_m2: Option<i64>,
}

#[derive(Clone)]
pub(super) struct Job {
    pub(super) archetype: String,
    pub(super) seed: u64,
    pub(super) rooms: i64,
    /// The gross area, whole m2, of a seed of an `area` batch; `rooms` is then unused.
    pub(super) area: Option<i64>,
    /// Optional whole-integer target gross area (m²) for a `schema_version: 2` shape-graph job.
    pub(super) target_area_m2: Option<i64>,
    pub(super) tol: i64,
    pub(super) unreviewed: bool,
    pub(super) schema_version: i64,
    pub(super) building_type: Option<String>,
    pub(super) shape: Option<String>,
    pub(super) interior: Option<shape_graph::Interior>,
    pub(super) bumps: bool,
    pub(super) gridlines: bool,
    /// The most rooms the plan may have (`schema_version: 2` only): a plan over it is an error, never delivered.
    pub(super) max_rooms: Option<i64>,
}

struct RowMeta {
    building_type: String,
    archetype: String,
    shape: String,
    rooms: usize,
    interior: String,
    bumps: String,
    gridlines: String,
}

struct Row {
    seed: u64,
    file: String,
    sha256: String,
    /// The plan manifest's `building`, a hash of its layout: what `buildings` counts.
    layout: String,
    /// The manifest's name for it ([`building_name`]), given once every seed is done.
    building: String,
    bytes: u64,
    meta: Option<RowMeta>,
}

enum Outcome {
    Row(Box<Row>),
    Skipped { seed: u64, code: &'static str, message: String },
}

/// The rooms a seed is asked for: between `lo` and `hi`, by the seed alone. Past deliveries depend on this never changing.
pub(super) fn rooms_for(seed: u64, lo: i64, hi: i64) -> i64 {
    let span = (hi - lo + 1).max(1) as u64;
    lo + (mix(seed ^ SALT) % span) as i64
}

fn range_for(seed: u64, salt: u64, lo: i64, hi: i64) -> i64 {
    let span = (hi - lo + 1).max(1) as u64;
    lo + (mix(seed ^ salt) % span) as i64
}

/// The gross area, whole square metres, a seed is asked for: between `lo` and `hi`, by the seed alone. Past deliveries depend on
/// this never changing.
pub(super) fn area_for(seed: u64, lo: i64, hi: i64) -> i64 {
    let span = (hi - lo + 1).max(1) as u64;
    lo + (mix(seed ^ AREA_SALT) % span) as i64
}

/// Which `k` of `n` rows the rerun repeats: spread evenly through them, the first and last stretch included.
pub(super) fn rerun_indices(n: usize, k: usize) -> Vec<usize> {
    let k = k.min(n);
    (0..k).map(|i| ((2 * i + 1) * n) / (2 * k)).collect()
}

fn bad(message: impl Into<String>) -> Refusal {
    refuse("invalid_brief", message)
}

fn params_error(message: impl Into<String>) -> Refusal {
    refuse("invalid_params", message)
}

fn read_capped(path: &str) -> std::io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    std::fs::File::open(path)?.take(MAX_FILE + 1).read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// One reviewed built-in family that can participate in a v2 delivery.
#[derive(Clone)]
struct ReviewedFamily {
    name: String,
    building_type: String,
    weight: f64,
    rooms: (i64, i64),
    limit_hi: i64,
    tol: i64,
    area_by_rooms: BTreeMap<i64, (f64, f64)>,
    /// `deliver.shapes`: the outlines its seeds pick among, when it names them.
    shapes: Option<Vec<String>>,
    /// `deliver.area_m2`: the gross areas an area-driven seed of it may be asked for, when it gives them.
    area_m2: Option<(i64, i64)>,
    /// `deliver.no_jog_with_bumps`: keep unpinned `interior` aligned when `bumps` is on.
    no_jog_with_bumps: bool,
}

impl ReviewedFamily {
    fn holds_area(&self, target: i64) -> bool {
        self.area_m2.is_none_or(|(lo, hi)| (lo..=hi).contains(&target))
    }
}

/// The plain building type SD records. v1 still writes whatever the family file says.
fn plain_building_type(text: &str) -> Option<String> {
    let head = text.split_once(" (").map_or(text, |(head, _)| head);
    if head.is_empty() || !head.chars().all(|c| c.is_ascii_lowercase() || c == '-') { None } else { Some(head.to_string()) }
}

fn family_defaults(fam: &family::Family) -> (i64, i64, i64) {
    if let Some(d) = &fam.deliver {
        (d.rooms[0], d.rooms[1], d.rooms_tol)
    } else {
        let (lo, hi) = fam.count_limits();
        (lo, hi, 0)
    }
}

fn reviewed_families() -> Result<BTreeMap<String, Vec<ReviewedFamily>>, Refusal> {
    let mut groups: BTreeMap<String, Vec<ReviewedFamily>> = BTreeMap::new();
    for (name, text) in family::BUILTIN {
        let fam = family::Family::parse(text).map_err(|e| bad(format!("the built-in family `{name}`: {e}")))?;
        if fam.review.status != "reviewed" {
            continue;
        }
        let Some(building_type) = plain_building_type(&fam.building_type) else { continue };
        let (lo, hi, tol) = family_defaults(&fam);
        let (_, limit_hi) = fam.count_limits();
        let mut area_by_rooms = BTreeMap::new();
        for n in lo..=limit_hi.min(MAX_ROOMS_BATCH) {
            if let Some(bounds) = shape_graph::area_bounds(&fam, n) {
                area_by_rooms.insert(n, bounds);
            }
        }
        groups.entry(building_type.clone()).or_default().push(ReviewedFamily {
            name: (*name).to_string(),
            building_type,
            weight: fam.weight,
            rooms: (lo, hi),
            limit_hi,
            tol,
            area_by_rooms,
            shapes: fam.deliver.as_ref().and_then(|d| d.shapes.clone()),
            area_m2: fam.deliver.as_ref().and_then(|d| d.area_m2),
            no_jog_with_bumps: fam.deliver.as_ref().is_some_and(|d| d.no_jog_with_bumps),
        });
    }
    for fams in groups.values_mut() {
        fams.sort_by(|a, b| a.name.cmp(&b.name));
    }
    Ok(groups)
}

/// Choose a room count in `lo..=hi` for an area-driven v2 seed, preferring counts whose achievable gross area brackets `target`.
fn rooms_for_target_area(fam: &ReviewedFamily, seed: u64, target: i64) -> i64 {
    let (lo, hi) = fam.rooms;
    let tf = target as f64;
    let pick_from = |cands: &[i64]| cands[pick_index(seed, V2_ROOMS_SALT, cands.len())];
    let comfortable: Vec<i64> =
        (lo..=hi).filter(|n| fam.area_by_rooms.get(n).is_some_and(|&(a_lo, a_hi)| a_lo * 1.05 <= tf && tf <= a_hi * 0.90)).collect();
    if !comfortable.is_empty() {
        return pick_from(&comfortable);
    }
    let feasible: Vec<i64> =
        (lo..=hi).filter(|n| fam.area_by_rooms.get(n).is_some_and(|&(a_lo, a_hi)| a_lo * 0.90 <= tf && tf <= a_hi * 1.08)).collect();
    if !feasible.is_empty() {
        return pick_from(&feasible);
    }
    let mut best_dist = f64::INFINITY;
    let mut closest = Vec::new();
    for n in lo..=hi {
        let Some(&(a_lo, a_hi)) = fam.area_by_rooms.get(&n) else { continue };
        let dist = if tf < a_lo {
            a_lo - tf
        } else if tf > a_hi {
            tf - a_hi
        } else {
            0.0
        };
        if dist < best_dist - 1e-6 {
            best_dist = dist;
            closest.clear();
            closest.push(n);
        } else if (dist - best_dist).abs() <= 1e-6 {
            closest.push(n);
        }
    }
    if !closest.is_empty() { pick_from(&closest) } else { range_for(seed, V2_ROOMS_SALT, lo, hi) }
}

fn pick_index(seed: u64, salt: u64, n: usize) -> usize {
    if n == 0 { 0 } else { (mix(seed ^ salt) % n as u64) as usize }
}

fn pick_weighted(seed: u64, salt: u64, fams: &[ReviewedFamily]) -> usize {
    let total: f64 = fams.iter().map(|f| f.weight).sum();
    if total <= 0.0 {
        return 0;
    }
    let mut target = (mix(seed ^ salt) as f64 / u64::MAX as f64) * total;
    for (i, fam) in fams.iter().enumerate() {
        if target < fam.weight {
            return i;
        }
        target -= fam.weight;
    }
    fams.len().saturating_sub(1)
}

fn seed_bool(seed: u64, salt: u64) -> bool {
    mix(seed ^ salt) & 1 == 1
}

/// True for `pct`% of seeds (deterministic per `(seed, salt)`).
fn seed_chance(seed: u64, salt: u64, pct: u64) -> bool {
    mix(seed ^ salt) % 100 < pct
}

/// The brief's seeds as jobs, in seed order, or what is wrong with it.
fn read_brief(path: &str) -> Result<Vec<Job>, Refusal> {
    if path.trim().is_empty() || path.len() > MAX_PATH || path.contains('\0') {
        return Err(params_error("`brief` is the path of a brief JSON file"));
    }
    let bytes = read_capped(path).map_err(|e| bad(format!("the brief {path:?} can't be read: {e}")))?;
    if bytes.len() as u64 > MAX_FILE {
        return Err(bad(format!("a brief is at most {MAX_FILE} bytes")));
    }
    let value: Value = serde_json::from_slice(&bytes).map_err(|e| bad(format!("the brief: {e}")))?;
    match value.get("schema_version").and_then(Value::as_i64) {
        Some(1) => read_brief_v1(value),
        Some(2) => read_brief_v2(value),
        Some(v) => Err(bad(format!("`schema_version` is 1 or 2, not {v}"))),
        None => Err(bad("the brief: missing field `schema_version`")),
    }
}

#[cfg(test)]
pub(super) fn read_brief_for_tests(path: &str) -> Result<Vec<Job>, Refusal> {
    read_brief(path)
}

fn validate_ranges(
    ranges: &mut Vec<(u64, u64)>,
    total: &mut u64,
    first_seed: u64,
    count: u64,
    at: impl Fn(&str) -> Refusal,
) -> Result<(), Refusal> {
    if count < 1 {
        return Err(at("`count` is at least 1"));
    }
    let end = first_seed.checked_add(count).ok_or_else(|| at("`first_seed` + `count` is past the largest seed"))?;
    *total = total.saturating_add(count);
    if *total > MAX_SEEDS {
        return Err(bad(format!("a delivery is at most {MAX_SEEDS} seeds")));
    }
    ranges.push((first_seed, end));
    Ok(())
}

fn check_overlaps(ranges: &mut [(u64, u64)]) -> Result<(), Refusal> {
    ranges.sort_unstable();
    if let Some(w) = ranges.windows(2).find(|w| w[1].0 < w[0].1) {
        return Err(bad(format!("two batches share seeds: one ends at {} and the next starts at {}", w[0].1 - 1, w[1].0)));
    }
    Ok(())
}

fn read_brief_v1(value: Value) -> Result<Vec<Job>, Refusal> {
    let brief: BriefV1 = serde_json::from_value(value).map_err(|e| bad(format!("the brief: {e}")))?;
    if brief.batches.is_empty() || brief.batches.len() > MAX_BATCHES {
        return Err(bad(format!("`batches` holds 1 to {MAX_BATCHES} batches")));
    }
    let max = shape_graph::MAX_ROOMS;
    let mut ranges: Vec<(u64, u64)> = Vec::new();
    let mut total = 0u64;
    for (i, b) in brief.batches.iter().enumerate() {
        let at = |what: &str| bad(format!("batch {i}: {what}"));
        match (&b.rooms, &b.area) {
            (Some(_), Some(_)) | (None, None) => return Err(at("give `rooms` or `area`, one of them")),
            (None, Some([lo, hi])) => {
                if Archetype::parse(&b.archetype).is_none() {
                    return Err(at(&format!(
                        "`archetype` is one of {} for a batch by `area`; got {:?}",
                        Archetype::names(),
                        b.archetype.chars().take(40).collect::<String>()
                    )));
                }
                if !(lo.is_finite() && hi.is_finite() && *lo > 0.0 && lo <= hi && *hi <= MAX_AREA_M2 && lo.ceil() <= hi.floor()) {
                    return Err(at(&format!(
                        "`area` is two square-metre areas, least first, above 0 and at most {MAX_AREA_M2}, with a whole number between them"
                    )));
                }
                if b.rooms_tol.is_some() {
                    return Err(at("`rooms_tol` belongs to a batch by `rooms`"));
                }
            }
            (Some([lo, hi]), None) => {
                if family::builtin(&b.archetype).is_none() {
                    return Err(at(&format!(
                        "`archetype` is one of {} for a batch by `rooms`; got {:?}",
                        family::builtin_names(),
                        b.archetype.chars().take(40).collect::<String>()
                    )));
                }
                if *lo < 1 || lo > hi || *hi > max {
                    return Err(at(&format!("`rooms` is two whole numbers, fewest first, from 1 to {max}")));
                }
            }
        }
        if b.rooms_tol.is_some_and(|t| !(0..=max).contains(&t)) {
            return Err(at(&format!("`rooms_tol` is from 0 to {max}")));
        }
        if b.unreviewed.as_deref().is_some_and(|u| u != "allow") {
            return Err(at("`unreviewed` is `allow`, or left out"));
        }
        validate_ranges(&mut ranges, &mut total, b.first_seed, b.count, at)?;
    }
    check_overlaps(&mut ranges)?;
    let mut jobs = Vec::with_capacity(total as usize);
    for b in &brief.batches {
        let [lo, hi] = b.rooms.unwrap_or([1, 1]);
        let [alo, ahi] = b.area.unwrap_or([1.0, 1.0]);
        for seed in b.first_seed..b.first_seed + b.count {
            jobs.push(Job {
                archetype: b.archetype.clone(),
                seed,
                rooms: rooms_for(seed, lo, hi),
                area: b.area.map(|_| area_for(seed, alo.ceil() as i64, ahi.floor() as i64)),
                target_area_m2: None,
                tol: b.rooms_tol.unwrap_or(0),
                unreviewed: b.unreviewed.is_some(),
                schema_version: 1,
                building_type: None,
                shape: None,
                interior: None,
                bumps: true,
                gridlines: false,
                max_rooms: None,
            });
        }
    }
    jobs.sort_by_key(|j| j.seed);
    Ok(jobs)
}

fn read_brief_v2(value: Value) -> Result<Vec<Job>, Refusal> {
    let brief: BriefV2 = serde_json::from_value(value).map_err(|e| bad(format!("the brief: {e}")))?;
    if brief.batches.is_empty() || brief.batches.len() > MAX_BATCHES {
        return Err(bad(format!("`batches` holds 1 to {MAX_BATCHES} batches")));
    }
    let groups = reviewed_families()?;
    let shapes = family::shapes().map_err(|e| bad(format!("the embedded shape catalogue: {e}")))?;
    let shape_ids: Vec<String> = shapes.iter().map(|s| s.id.clone()).collect();
    let mut ranges: Vec<(u64, u64)> = Vec::new();
    let mut total = 0u64;
    let mut batch_types: Vec<Vec<String>> = Vec::new();
    let mut batch_options: Vec<ShapedOptions> = Vec::new();
    let mut batch_fits: Vec<BTreeMap<String, Vec<ReviewedFamily>>> = Vec::new();
    let mut batch_caps: Vec<i64> = Vec::new();
    let mut batch_areas: Vec<Option<(i64, i64)>> = Vec::new();
    let max_area_int = MAX_AREA_M2 as i64;
    for (i, b) in brief.batches.iter().enumerate() {
        let at = |what: &str| bad(format!("batch {i}: {what}"));
        validate_ranges(&mut ranges, &mut total, b.first_seed, b.count, at)?;
        let cap = b.max_rooms.unwrap_or(DEFAULT_MAX_ROOMS);
        if !(1..=MAX_ROOMS_BATCH).contains(&cap) {
            return Err(at(&format!("`max_rooms` is a whole number from 1 to {MAX_ROOMS_BATCH}")));
        }
        let area_range = match (b.area_m2, b.min_area_m2, b.max_area_m2) {
            (None, None, None) => None,
            (Some(a), None, None) => {
                if !(1..=max_area_int).contains(&a) {
                    return Err(at(&format!("`area_m2` is a whole number from 1 to {max_area_int}")));
                }
                Some((a, a))
            }
            (None, Some(lo), Some(hi)) => {
                if !(1..=max_area_int).contains(&lo) || !(1..=max_area_int).contains(&hi) || lo > hi {
                    return Err(at(&format!(
                        "`min_area_m2` and `max_area_m2` are whole numbers from 1 to {max_area_int} with `min_area_m2 <= max_area_m2`"
                    )));
                }
                Some((lo, hi))
            }
            (Some(_), Some(_), _) | (Some(_), _, Some(_)) => {
                return Err(at("`area_m2` cannot be combined with `min_area_m2` or `max_area_m2`"));
            }
            (None, Some(_), None) | (None, None, Some(_)) => {
                return Err(at("`min_area_m2` and `max_area_m2` must be given together"));
            }
        };
        let fits = fitting_families(&groups, cap);
        let types = match &b.building_types {
            None => fits.keys().cloned().collect::<Vec<String>>(),
            Some(list) => {
                if list.is_empty() {
                    return Err(at("`building_types` is non-empty"));
                }
                let mut seen = BTreeSet::new();
                for bt in list {
                    if !seen.insert(bt) {
                        return Err(at("`building_types` has no duplicates"));
                    }
                    if !groups.contains_key(bt) {
                        return Err(at(&format!("`building_types` names a type no reviewed family covers: {bt:?}")));
                    }
                    if !fits.contains_key(bt) {
                        return Err(at(&format!("`building_types` names {bt:?}, which has no reviewed family of at most {cap} rooms")));
                    }
                }
                list.clone()
            }
        };
        if types.is_empty() {
            return Err(at(&format!("no reviewed family has at most {cap} rooms")));
        }
        let opts = ShapedOptions::parse(b.interior.as_deref(), b.bumps.as_deref(), b.gridlines.as_deref()).map_err(|e| at(&e))?;
        if matches!(opts.interior, Some(shape_graph::Interior::Mixed)) {
            return Err(at("`interior` is `aligned` or `jogged`; got \"mixed\""));
        }
        batch_types.push(types);
        batch_options.push(opts);
        batch_fits.push(fits);
        batch_caps.push(cap);
        batch_areas.push(area_range);
    }
    check_overlaps(&mut ranges)?;
    let mut jobs = Vec::with_capacity(total as usize);
    let per_batch = brief
        .batches
        .iter()
        .zip(batch_types.iter().zip(batch_options.iter()))
        .zip(batch_fits.iter().zip(batch_caps.iter().zip(batch_areas.iter())));
    for ((b, (types, opts)), (fits, (cap, area_range))) in per_batch {
        for seed in b.first_seed..b.first_seed + b.count {
            let bt = types[pick_index(seed, V2_BUILDING_TYPE_SALT, types.len())].clone();
            let Some(fams) = fits.get(&bt) else {
                return Err(bad(format!("`building_types` names a type no reviewed family covers: {bt:?}")));
            };
            let mut fam = &fams[pick_weighted(seed, V2_FAMILY_SALT, fams)];
            let (rooms, target_area_m2) = match *area_range {
                Some((alo, ahi)) => {
                    let target = if alo == ahi { alo } else { range_for(seed, V2_AREA_SALT, alo, ahi) };
                    if !fam.holds_area(target) {
                        let others: Vec<ReviewedFamily> = fams.iter().filter(|f| f.holds_area(target)).cloned().collect();
                        if !others.is_empty() {
                            let name = &others[pick_weighted(seed, V2_FAMILY_SALT, &others)].name;
                            fam = fams.iter().find(|f| f.name == *name).unwrap_or(fam);
                        }
                    }
                    (rooms_for_target_area(fam, seed, target), Some(target))
                }
                None => {
                    let (lo, hi) = fam.rooms;
                    (range_for(seed, V2_ROOMS_SALT, lo, hi), None)
                }
            };
            let outlines = fam.shapes.as_deref().unwrap_or(&shape_ids);
            let shape = outlines[pick_index(seed, V2_SHAPE_SALT, outlines.len())].clone();
            let bumps = opts.bumps.unwrap_or(seed_chance(seed, V2_BUMPS_SALT, 70));
            let interior = opts.interior.unwrap_or_else(|| {
                if !(fam.no_jog_with_bumps && bumps) && seed_bool(seed, V2_INTERIOR_SALT) {
                    shape_graph::Interior::Jogged
                } else {
                    shape_graph::Interior::Aligned
                }
            });
            let gridlines = opts.gridlines.unwrap_or(seed_bool(seed, V2_GRIDLINES_SALT));
            jobs.push(Job {
                archetype: fam.name.clone(),
                seed,
                rooms,
                area: None,
                target_area_m2,
                // The tolerance never takes a plan past the cap: the plan may have up to `rooms + tol`.
                tol: fam.tol.min(*cap - rooms).max(0),
                unreviewed: false,
                schema_version: 2,
                building_type: Some(fam.building_type.clone()),
                shape: Some(shape),
                interior: Some(interior),
                bumps,
                gridlines,
                max_rooms: Some(*cap),
            });
        }
    }
    jobs.sort_by_key(|j| j.seed);
    Ok(jobs)
}

/// The reviewed families a batch capped at `cap` rooms may draw from: those whose fewest rooms fit under it, each with its most
/// cut to `cap`. When the brief asks for more than the default 15, a family whose reviewed most already reaches 15 is raised up to
/// `cap` within its own room limit; one reviewed below 15 keeps its range. A type none of whose families fit is left out.
fn fitting_families(groups: &BTreeMap<String, Vec<ReviewedFamily>>, cap: i64) -> BTreeMap<String, Vec<ReviewedFamily>> {
    let mut out = BTreeMap::new();
    for (bt, fams) in groups {
        let kept: Vec<ReviewedFamily> = fams
            .iter()
            .filter(|f| f.rooms.0 <= cap)
            .map(|f| {
                let hi = if cap > DEFAULT_MAX_ROOMS && f.rooms.1 >= DEFAULT_MAX_ROOMS { cap.min(f.limit_hi) } else { f.rooms.1.min(cap) };
                ReviewedFamily { rooms: (f.rooms.0, hi.max(f.rooms.0)), ..f.clone() }
            })
            .collect();
        if !kept.is_empty() {
            out.insert(bt.clone(), kept);
        }
    }
    out
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 100
        && !id.starts_with('.')
        && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

fn valid_version(v: &str) -> bool {
    v.contains('+') && valid_id(&v.replace('+', "-"))
}

fn interior_name(i: shape_graph::Interior) -> &'static str {
    match i {
        shape_graph::Interior::Aligned => "aligned",
        shape_graph::Interior::Jogged => "jogged",
        shape_graph::Interior::Mixed => "mixed",
    }
}

fn on_off(v: bool) -> &'static str {
    if v { "on" } else { "off" }
}

/// One seed: built in memory, run in a scratch session as `run --script` runs it, given the `generator_version` drawing property,
/// saved as DWG at `dwg`, read back for its hash.
fn make_one(job: &Job, writer: &crate::cad::DwgWriter, gv: &str, dir: &Path) -> Result<Outcome, String> {
    let built = match job.area {
        // A plan by area: the generator's own, drawn to the delivery rules, as `generate --delivery on` makes it.
        Some(area) => match Archetype::parse(&job.archetype)
            .ok_or_else(|| Refusal { code: "unknown_archetype", message: job.archetype.clone() })
            .and_then(|a| crate::old_generator::build_for_delivery(a, job.seed, AreaRequest::m2(area as f64)))
        {
            Ok(b) => b,
            Err(Refusal { code, message }) => return Ok(Outcome::Skipped { seed: job.seed, code, message }),
        },
        None => {
            let mut request =
                shape_graph::Request::new(job.archetype.clone(), job.seed, job.rooms, job.tol, job.shape.clone(), job.gridlines);
            request.interior = job.interior.unwrap_or(request.interior);
            request.bumps = job.bumps;
            request.target_area_m2 = job.target_area_m2;
            match shape_graph::build(&request, job.unreviewed) {
                Ok(b) => b,
                Err(Refusal { code, message }) => return Ok(Outcome::Skipped { seed: job.seed, code, message }),
            }
        }
    };
    let text = |name: &str| built.files.iter().find(|(n, _)| *n == name).map(|(_, t)| t.as_str());
    let script = text("script.bimcraft.txt").ok_or("generation_failed: the plan has no script")?;
    let manifest: Value = serde_json::from_str(text("manifest.json").unwrap_or("null")).unwrap_or(Value::Null);
    let layout = manifest["building"].as_str().ok_or("generation_failed: the plan's manifest names no building")?.to_string();
    let meta = if job.schema_version == 2 {
        Some(RowMeta {
            building_type: job.building_type.clone().ok_or("generation_failed: v2 job has no building_type")?,
            archetype: job.archetype.clone(),
            shape: manifest["shape"].as_str().ok_or("generation_failed: the plan's manifest names no shape")?.to_string(),
            rooms: manifest["rooms"]["actual"].as_u64().ok_or("generation_failed: the plan's manifest names no room count")? as usize,
            interior: manifest["interior"]
                .as_str()
                .unwrap_or(interior_name(job.interior.unwrap_or(shape_graph::Interior::Aligned)))
                .to_string(),
            bumps: on_off(job.bumps).to_string(),
            gridlines: on_off(job.gridlines).to_string(),
        })
    } else {
        None
    };
    if let (Some(cap), Some(m)) = (job.max_rooms, &meta)
        && m.rooms as i64 > cap
    {
        return Err(format!("generation_failed: seed {} made {} rooms, over `max_rooms` {cap}", job.seed, m.rooms));
    }
    let name = format!("{}_s{}.dwg", job.archetype, job.seed);
    let at = dir.join("dwg").join(&name);
    crate::ids::keeping_reproducible(|| -> Result<(), String> {
        let mut scratch = Session::new();
        scratch.dwg_writer = Some(writer.clone());
        scratch.script(script).map_err(|e| format!("generation_failed: the plan's script does not run: {e}"))?;
        if let Some(meta) = &meta {
            let rooms = meta.rooms.to_string();
            let props = [
                ("building_type", meta.building_type.as_str()),
                ("archetype", meta.archetype.as_str()),
                ("shape", meta.shape.as_str()),
                ("rooms", rooms.as_str()),
                ("interior", meta.interior.as_str()),
                ("bumps", meta.bumps.as_str()),
                ("gridlines", meta.gridlines.as_str()),
                ("brief_schema", "2"),
            ];
            for (name, value) in props {
                scratch
                    .execute("drawing_property", &json!({"name": name, "value": value}))
                    .map_err(|e| format!("generation_failed: {e}"))?;
            }
            if let Some(ext) = manifest["wall_thickness"]["exterior_mm"].as_i64() {
                scratch
                    .execute("drawing_property", &json!({"name": "exterior_wall_mm", "value": ext.to_string()}))
                    .map_err(|e| format!("generation_failed: {e}"))?;
            }
            if let Some(int) = manifest["wall_thickness"]["interior_mm"].as_i64() {
                scratch
                    .execute("drawing_property", &json!({"name": "interior_wall_mm", "value": int.to_string()}))
                    .map_err(|e| format!("generation_failed: {e}"))?;
            }
            if let Some(target) = job.target_area_m2 {
                let target_s = target.to_string();
                for (name, value) in [("layout_engine", "shape-graph-area"), ("target_area_m2", target_s.as_str())] {
                    scratch
                        .execute("drawing_property", &json!({"name": name, "value": value}))
                        .map_err(|e| format!("generation_failed: {e}"))?;
                }
                if let Some(gross) = manifest["gross_area_m2"].as_f64() {
                    scratch
                        .execute("drawing_property", &json!({"name": "gross_area_m2", "value": format!("{gross:.2}")}))
                        .map_err(|e| format!("generation_failed: {e}"))?;
                }
            }
        }
        scratch
            .execute("drawing_property", &json!({"name": "generator_version", "value": gv}))
            .map_err(|e| format!("generation_failed: {e}"))?;
        scratch.execute("save", &json!({"path": at.display().to_string()})).map_err(|e| format!("output_unwritable: {e}"))?;
        Ok(())
    })?;
    let bytes = std::fs::read(&at).map_err(|e| format!("output_unwritable: {}: {e}", at.display()))?;
    Ok(Outcome::Row(Box::new(Row {
        seed: job.seed,
        file: format!("dwg/{name}"),
        sha256: crate::sha256::hex(&bytes),
        layout,
        building: String::new(),
        bytes: bytes.len() as u64,
        meta,
    })))
}

/// Every job on `threads` plain threads, each pulling the next index, results by position. The reproducible-GUID state is
/// thread-local, so a seed's job never shares a thread's state with another's while it runs.
fn run_all(jobs: &[Job], dir: &Path, writer: &crate::cad::DwgWriter, gv: &str, threads: usize) -> Result<Vec<Outcome>, String> {
    let next = AtomicUsize::new(0);
    let failed = AtomicBool::new(false);
    let slots: Mutex<Vec<Option<Result<Outcome, String>>>> = Mutex::new((0..jobs.len()).map(|_| None).collect());
    std::thread::scope(|scope| {
        for _ in 0..threads.min(jobs.len()).max(1) {
            scope.spawn(|| {
                loop {
                    if failed.load(Ordering::Relaxed) {
                        return;
                    }
                    let i = next.fetch_add(1, Ordering::Relaxed);
                    let Some(job) = jobs.get(i) else { return };
                    let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| make_one(job, writer, gv, dir)))
                        .unwrap_or_else(|_| Err(format!("generation_failed: seed {} stopped the generator", job.seed)));
                    if done.is_err() {
                        failed.store(true, Ordering::Relaxed);
                    }
                    slots.lock().unwrap_or_else(PoisonError::into_inner)[i] = Some(done);
                }
            });
        }
    });
    let slots = slots.into_inner().unwrap_or_else(PoisonError::into_inner);
    let mut out = Vec::with_capacity(slots.len());
    let mut first_error = None;
    for slot in slots {
        match slot {
            Some(Ok(o)) => out.push(o),
            Some(Err(e)) => {
                first_error.get_or_insert(e);
            }
            None => {}
        }
    }
    match first_error {
        Some(e) => Err(e),
        None => Ok(out),
    }
}

/// The name of the `n`th delivered building, from 1: `b000000001`.
fn building_name(n: usize) -> String {
    format!("{BUILDING_PREFIX}{n:0BUILDING_DIGITS$}")
}

fn csv_row(r: &Row, gv: &str) -> String {
    format!("{},{},{},{gv},mm,A-WALL,A-DOOR,A-GLAZ,{},1,", r.seed, r.file, r.sha256, r.building)
}

fn csv_row_v2(r: &Row, gv: &str) -> String {
    let base = csv_row(r, gv);
    match &r.meta {
        Some(m) => format!(
            "{base},{},{},{},{},{},{},{},{}",
            m.building_type, m.archetype, m.shape, m.rooms, m.interior, m.bumps, m.gridlines, r.layout
        ),
        None => base,
    }
}

fn manifest(rows: &[&Row], gv: &str) -> String {
    let v2 = rows.iter().any(|r| r.meta.is_some());
    let mut text = String::from(if v2 { HEADER_V2 } else { HEADER });
    text.push('\n');
    for r in rows {
        if v2 {
            text.push_str(&csv_row_v2(r, gv));
        } else {
            text.push_str(&csv_row(r, gv));
        }
        text.push('\n');
    }
    text
}

/// A share of `whole`, to four places; 0 when there is nothing whole.
fn share(part: usize, whole: usize) -> f64 {
    if whole == 0 { 0.0 } else { ((part as f64 / whole as f64) * 10_000.0).round() / 10_000.0 }
}

/// G4: how often a layout repeats in a delivery. A layout is its canonical hash, so one layout from two seeds or two chunks
/// counts as one; the top layouts are the ten most copied, the most first, then by hash.
fn layout_diversity(rows: &[&Row]) -> Value {
    let mut copies: BTreeMap<&str, usize> = BTreeMap::new();
    for r in rows {
        *copies.entry(r.layout.as_str()).or_default() += 1;
    }
    let delivered = rows.len();
    let distinct = copies.len();
    let mut top: Vec<(&str, usize)> = copies.iter().map(|(l, n)| (*l, *n)).collect();
    top.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(b.0)));
    let top10: usize = top.iter().take(10).map(|t| t.1).sum();
    let mut per_type: BTreeMap<&str, BTreeMap<&str, usize>> = BTreeMap::new();
    for r in rows {
        if let Some(m) = &r.meta {
            *per_type.entry(m.building_type.as_str()).or_default().entry(r.layout.as_str()).or_default() += 1;
        }
    }
    let mut by_type = serde_json::Map::new();
    for (t, layouts) in &per_type {
        let n: usize = layouts.values().sum();
        let d = layouts.len();
        by_type.insert(t.to_string(), json!({"delivered_rows": n, "distinct_layouts": d, "duplicate_layout_rate": share(n - d, n)}));
    }
    json!({
        "delivered_rows": delivered,
        "distinct_layouts": distinct,
        "duplicate_rows": delivered - distinct,
        "duplicate_layout_rate": share(delivered - distinct, delivered),
        "max_copies_per_layout": top.first().map_or(0, |t| t.1),
        "top10_layout_share": share(top10, delivered),
        "top_layouts": top.iter().take(10).map(|(l, n)| json!({"layout": l, "copies": n})).collect::<Vec<Value>>(),
        "by_building_type": by_type,
    })
}

/// How many of a group's seeds were asked for, delivered and skipped.
#[derive(Default)]
struct Tally {
    requested: usize,
    delivered: usize,
}

fn tally_json(groups: &BTreeMap<String, Tally>) -> Value {
    let mut out = serde_json::Map::new();
    for (k, t) in groups {
        let skipped = t.requested - t.delivered;
        out.insert(
            k.clone(),
            json!({"requested": t.requested, "delivered": t.delivered, "skipped": skipped, "failure_rate": share(skipped, t.requested)}),
        );
    }
    Value::Object(out)
}

/// G2: the seeds asked for, delivered and skipped; the skip codes; the failure rate overall, per building type, per shape and
/// per family (the archetype a seed was finally given).
fn failure_report(jobs: &[Job], rows: &[&Row], skipped: &[Value]) -> Value {
    let delivered: BTreeSet<u64> = rows.iter().map(|r| r.seed).collect();
    let mut codes: BTreeMap<String, usize> = BTreeMap::new();
    for s in skipped {
        if let Some(code) = s["error"].as_str() {
            *codes.entry(code.to_string()).or_default() += 1;
        }
    }
    let mut by_type: BTreeMap<String, Tally> = BTreeMap::new();
    let mut by_shape: BTreeMap<String, Tally> = BTreeMap::new();
    let mut by_family: BTreeMap<String, Tally> = BTreeMap::new();
    for job in jobs {
        let ok = delivered.contains(&job.seed);
        let e = by_family.entry(job.archetype.clone()).or_default();
        e.requested += 1;
        e.delivered += usize::from(ok);
        if let Some(t) = &job.building_type {
            let e = by_type.entry(t.clone()).or_default();
            e.requested += 1;
            e.delivered += usize::from(ok);
        }
        if let Some(sh) = &job.shape {
            let e = by_shape.entry(sh.clone()).or_default();
            e.requested += 1;
            e.delivered += usize::from(ok);
        }
    }
    json!({
        "requested_seeds": jobs.len(),
        "delivered_seeds": rows.len(),
        "skipped_seeds": skipped.len(),
        "failure_rate": share(skipped.len(), jobs.len()),
        "skip_codes": codes,
        "failure_by_building_type": tally_json(&by_type),
        "failure_by_shape": tally_json(&by_shape),
        "failure_by_family": tally_json(&by_family),
    })
}

/// What this run made, so a failure takes exactly that away again.
struct Made {
    folders: Vec<PathBuf>,
    version_dir: Option<PathBuf>,
}

impl Made {
    fn undo(&self) {
        for f in &self.folders {
            let _ = std::fs::remove_dir_all(f);
        }
        if let Some(v) = &self.version_dir {
            let _ = std::fs::remove_dir(v);
        }
    }
}

/// The `deliver` command.
pub fn deliver(s: &mut Session, p: &Value) -> Result<Value, String> {
    run(s, p).map_err(|r| r.to_string())
}

fn run(s: &Session, p: &Value) -> Result<Value, Refusal> {
    // Everything is checked before the disk is touched, in this order.
    let given: Params = serde_json::from_value(p.clone()).map_err(|e| {
        params_error(format!(
            "{e}; `deliver` takes `brief`, `delivery_id`, `rights` (a file, or `emailed`), `path` (the root to write under), `rerun` and `jobs`"
        ))
    })?;
    if given.path.trim().is_empty() || given.path.len() > MAX_PATH || given.path.contains('\0') {
        return Err(params_error(format!("`path` is the root folder to write under: not empty, at most {MAX_PATH} bytes")));
    }
    if !valid_id(&given.delivery_id) {
        return Err(params_error("`delivery_id` is up to 100 letters, digits, `.`, `_` and `-`, and does not start with `.`"));
    }
    let rerun = given.rerun.unwrap_or(DEFAULT_RERUN);
    if !(0..=MAX_RERUN).contains(&rerun) {
        return Err(params_error(format!("`rerun` is from 0 to {MAX_RERUN}")));
    }
    let threads = match given.jobs {
        Some(j) if (1..=MAX_JOBS).contains(&j) => j as usize,
        Some(_) => return Err(params_error(format!("`jobs` is from 1 to {MAX_JOBS}"))),
        None => std::thread::available_parallelism().map_or(1, usize::from).clamp(1, MAX_JOBS as usize),
    };
    let rights: Option<Vec<u8>> = match given.rights.as_deref() {
        None => return Err(refuse("missing_rights", "give `rights`: the path of the signed rights statement, or `emailed`")),
        Some("emailed") => None,
        Some(file) => {
            let missing =
                |why: &str| refuse("missing_rights", format!("`rights` {file:?} {why}: give the signed statement's file, or `emailed`"));
            if file.is_empty() || file.len() > MAX_PATH || file.contains('\0') {
                return Err(missing("is not a file path"));
            }
            let bytes = read_capped(file).map_err(|e| missing(&format!("can't be read ({e})")))?;
            if bytes.is_empty() {
                return Err(missing("is empty"));
            }
            if bytes.len() as u64 > MAX_FILE {
                return Err(params_error(format!("a rights file is at most {MAX_FILE} bytes")));
            }
            Some(bytes)
        }
    };
    let jobs = read_brief(&given.brief)?;
    let gv = s
        .generator_version
        .as_deref()
        .filter(|v| valid_version(v))
        .ok_or_else(|| params_error("this build has no generator version (`bimcraft-<release>+<commit>`), so it can't deliver"))?;
    let writer = s.dwg_writer.clone().ok_or_else(|| params_error("this build can't write DWG, so it can't deliver"))?;
    let version_dir = Path::new(&given.path).join(gv);
    let dfold = version_dir.join(&given.delivery_id);
    // `rerun: 0` is for callers that check determinism themselves: no rerun folder at all.
    let rfold = (rerun > 0).then(|| version_dir.join(format!("{}-rerun", given.delivery_id)));
    for f in std::iter::once(&dfold).chain(&rfold) {
        if std::fs::symlink_metadata(f).is_ok() {
            return Err(refuse("delivery_exists", format!("{} is already there; a fix is a new `delivery_id`", f.display())));
        }
    }

    let made_version = std::fs::symlink_metadata(&version_dir).is_err();
    let mut made = Made { folders: Vec::new(), version_dir: made_version.then(|| version_dir.clone()) };
    let result =
        write_delivery(&given, &jobs, rights.as_deref(), gv, &writer, threads, rerun as usize, (&dfold, rfold.as_deref()), &mut made);
    if result.is_err() {
        made.undo();
    }
    result
}

fn io(path: &Path, e: std::io::Error) -> Refusal {
    refuse("output_unwritable", format!("{}: {e}", path.display()))
}

fn from_message(e: String) -> Refusal {
    match e.split_once(": ") {
        Some((code, message)) if ["generation_failed", "output_unwritable"].contains(&code) => Refusal {
            code: if code == "generation_failed" { "generation_failed" } else { "output_unwritable" },
            message: message.to_string(),
        },
        _ => refuse("generation_failed", e),
    }
}

#[allow(clippy::too_many_arguments)]
fn write_delivery(
    given: &Params,
    jobs: &[Job],
    rights: Option<&[u8]>,
    gv: &str,
    writer: &crate::cad::DwgWriter,
    threads: usize,
    rerun: usize,
    (dfold, rfold): (&Path, Option<&Path>),
    made: &mut Made,
) -> Result<Value, Refusal> {
    let version_dir = dfold.parent().ok_or_else(|| params_error("`path` has no parent"))?;
    std::fs::create_dir_all(version_dir).map_err(|e| io(version_dir, e))?;
    for f in std::iter::once(dfold).chain(rfold) {
        std::fs::create_dir(f).map_err(|e| io(f, e))?;
        made.folders.push(f.to_path_buf());
        std::fs::create_dir(f.join("dwg")).map_err(|e| io(f, e))?;
    }
    let mut outcomes = run_all(jobs, dfold, writer, gv, threads).map_err(from_message)?;
    // The outcomes are in seed order; a skipped seed takes no number, so the names run on without a gap.
    for (n, r) in outcomes.iter_mut().filter_map(|o| if let Outcome::Row(r) = o { Some(r) } else { None }).enumerate() {
        r.building = building_name(n + 1);
    }
    let mut rows: Vec<&Row> = Vec::new();
    let mut skipped: Vec<Value> = Vec::new();
    for o in &outcomes {
        match o {
            Outcome::Row(r) => rows.push(r.as_ref()),
            Outcome::Skipped { seed, code, message } => skipped.push(json!({"seed": seed, "error": code, "message": message})),
        }
    }
    if rows.is_empty() {
        // No summary is printed for a refusal, so the refusal itself says why each seed was skipped: how many with each
        // code, and the first one's own message.
        let mut codes: BTreeMap<&str, usize> = BTreeMap::new();
        let mut first = String::new();
        for o in &outcomes {
            if let Outcome::Skipped { seed, code, message } = o {
                *codes.entry(*code).or_default() += 1;
                if first.is_empty() {
                    first = format!(" The first, seed {seed}: {message}");
                }
            }
        }
        let codes: Vec<String> = codes.iter().map(|(code, n)| format!("{n} with `{code}`")).collect();
        return Err(refuse(
            "empty_delivery",
            format!(
                "all {} seeds of the brief were skipped ({}), so there is nothing to deliver.{first}",
                outcomes.len(),
                codes.join(", ")
            ),
        ));
    }
    // The rerun: a spread of the delivered seeds, made again from the brief.
    let by_seed: BTreeMap<u64, &Job> = jobs.iter().map(|j| (j.seed, j)).collect();
    let picked: Vec<Job> = rerun_indices(rows.len(), rerun.min(rows.len()))
        .into_iter()
        .filter_map(|i| by_seed.get(&rows[i].seed).map(|j| (*j).clone()))
        .collect();
    let mut again = match rfold {
        Some(rfold) => run_all(&picked, rfold, writer, gv, threads).map_err(from_message)?,
        None => Vec::new(),
    };
    let names: BTreeMap<u64, &str> = rows.iter().map(|r| (r.seed, r.building.as_str())).collect();
    for o in &mut again {
        if let Outcome::Row(r) = o {
            r.building = names.get(&r.seed).map_or_else(String::new, |n| (*n).to_string());
        }
    }
    let mut rerun_rows: Vec<&Row> = Vec::new();
    for o in &again {
        match o {
            Outcome::Row(r) => rerun_rows.push(r.as_ref()),
            Outcome::Skipped { seed, .. } => {
                return Err(refuse("nondeterministic", format!("seed {seed} was delivered, and refused the second time")));
            }
        }
    }
    for r in &rerun_rows {
        let row_text = |row: &Row| if row.meta.is_some() { csv_row_v2(row, gv) } else { csv_row(row, gv) };
        let first = rows.iter().find(|d| d.seed == r.seed).filter(|d| d.layout == r.layout).map(|d| row_text(d));
        if first.as_deref() != Some(row_text(r).as_str()) {
            return Err(refuse("nondeterministic", format!("seed {} made a different file the second time", r.seed)));
        }
    }
    for (folder, list) in std::iter::once((dfold, &rows)).chain(rfold.map(|r| (r, &rerun_rows))) {
        let at = folder.join("manifest.csv");
        std::fs::write(&at, manifest(list, gv)).map_err(|e| io(&at, e))?;
        if let Some(bytes) = rights {
            let at = folder.join("RIGHTS.txt");
            std::fs::write(&at, bytes).map_err(|e| io(&at, e))?;
        }
    }
    let files = rows.len();
    let total: u64 = rows.iter().map(|r| r.bytes).sum();
    let buildings = rows.iter().map(|r| r.layout.as_str()).collect::<BTreeSet<_>>().len();
    let mut sources = serde_json::Map::new();
    for job in jobs.iter().filter(|j| j.area.is_none()) {
        if !sources.contains_key(&job.archetype) {
            let fam = shape_graph::builtin_family(&job.archetype)?;
            sources.insert(job.archetype.clone(), json!(fam.sources));
        }
    }
    let _ = &given.brief;
    let failures = failure_report(jobs, &rows, &skipped);
    let diversity = layout_diversity(&rows);
    let mut reply = json!({
        "folder": dfold.display().to_string(),
        "rerun_folder": rfold.map(|r| r.display().to_string()),
        "generator_version": gv,
        "files": files,
        "buildings": buildings,
        "average_file_bytes": total as f64 / files as f64,
        "skipped": skipped,
        "sources": sources,
    });
    if let Some(o) = reply.as_object_mut() {
        if let Value::Object(extra) = failures {
            o.extend(extra);
        }
        o.insert("layout_diversity".to_string(), diversity);
    }
    Ok(reply)
}
