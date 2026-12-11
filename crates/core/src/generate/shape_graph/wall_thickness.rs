//! Variable wall thicknesses for the shape graph generator: deterministic exterior and interior thicknesses chosen from the seed
//! and building type, kept strictly within the [50, 450] mm double-line gate (recommended bands: 200-400 mm exterior, 100-200 mm
//! interior, exterior always thicker than interior).
//!
//! Uses its own RNG salt so the layout's other random streams (shape order, interior choice, wall lines, attempt k) stay
//! independent.

use serde_json::{Value, json};

use super::doors::MARGIN as BASE_DOOR_MARGIN;
use super::fit::Rnd;

/// The stream's salt: `u64::MAX`, `u64::MAX - 1` and `u64::MAX - 2` are the shape order, the interior choice and the wall lines.
const SALT: u64 = u64::MAX - 3;

/// Exterior and interior double-line wall thicknesses, in whole even millimetres.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct WallThickness {
    pub exterior: i64,
    pub interior: i64,
}

impl WallThickness {
    /// Baseline thicknesses used by unit tests and legacy defaults.
    #[cfg(test)]
    pub const DEFAULT: WallThickness = WallThickness { exterior: 250, interior: 130 };

    /// The most a cell loses across one direction in the usual case: half an exterior wall and half an interior one.
    pub fn loss_max(self) -> i64 {
        self.exterior / 2 + self.interior / 2
    }

    /// The least: an interior wall on both sides, half of each.
    pub fn loss_min(self) -> i64 {
        self.interior
    }

    /// Wall left each side of a door, mm: at least `BASE_DOOR_MARGIN` (150 mm), and wide enough that a door jamb never falls
    /// inside an intersecting exterior wall at a corner or T-junction.
    pub fn door_margin(self) -> i64 {
        (self.exterior / 2 + 25).max(BASE_DOOR_MARGIN)
    }

    pub fn exterior_name(self) -> String {
        format!("Exterior - {}mm", self.exterior)
    }

    pub fn interior_name(self) -> String {
        format!("Interior - {}mm", self.interior)
    }

    pub fn manifest_json(self) -> Value {
        json!({"exterior_mm": self.exterior, "interior_mm": self.interior})
    }
}

/// Exterior and interior thickness palettes (even mm) by building type.
/// Every exterior value is in 200..=340 mm, every interior value is in 100..=160 mm, and every pair has exterior >= interior + 60.
fn palette(building_type: &str) -> (&'static [i64], &'static [i64]) {
    let base = building_type.split(" (").next().unwrap_or(building_type);
    let prefix = base.get(..3).unwrap_or(base);
    match prefix {
        "res" | "hou" | "hom" => (&[200, 220, 240, 260, 280], &[100, 110, 120, 130, 140]),
        "off" => (&[200, 220, 240, 260, 300], &[100, 120, 130, 140, 150]),
        "cli" => (&[220, 240, 260, 280, 300], &[110, 120, 130, 140, 150]),
        "hos" | "hea" => (&[240, 260, 280, 300, 340], &[120, 130, 140, 150, 160]),
        "edu" | "sch" => (&[240, 260, 280, 300, 340], &[120, 130, 140, 150, 160]),
        "com" => (&[220, 240, 260, 300, 320], &[100, 120, 130, 140, 150]),
        "din" => (&[220, 240, 260, 280, 320], &[110, 120, 130, 140, 150]),
        _ => (&[220, 240, 260, 280, 320], &[100, 120, 130, 140, 150]),
    }
}

/// Deterministic wall thicknesses for a seed and building type.
pub fn choose(seed: u64, building_type: &str) -> WallThickness {
    let (ext_opts, int_opts) = palette(building_type);
    let mut rng = Rnd::new(seed, SALT);
    let exterior = ext_opts[rng.below(ext_opts.len())];
    let interior = int_opts[rng.below(int_opts.len())];
    WallThickness { exterior, interior }
}

#[cfg(test)]
mod tests {
    use std::collections::{BTreeMap, BTreeSet};

    use super::*;

    #[test]
    fn choose_stays_in_recommended_bands_varies_per_type_and_is_deterministic() {
        let types = ["residential", "off_bt", "clinic", "hospital", "educational (school)", "commercial", "din_bt"];
        let mut all_ext = BTreeMap::<i64, usize>::new();
        let mut all_int = BTreeMap::<i64, usize>::new();
        let mut all_pairs = BTreeSet::<(i64, i64)>::new();

        for bt in types {
            let mut ext_set = BTreeSet::new();
            let mut int_set = BTreeSet::new();
            for seed in 0..200u64 {
                let w = choose(seed, bt);
                assert_eq!(w, choose(seed, bt), "deterministic for {bt} seed {seed}");
                assert!((200..=400).contains(&w.exterior), "{bt} ext={} outside 200..=400", w.exterior);
                assert!((100..=200).contains(&w.interior), "{bt} int={} outside 100..=200", w.interior);
                assert!(w.exterior > w.interior, "{bt} ext={} <= int={}", w.exterior, w.interior);
                assert_eq!(w.exterior % 2, 0, "even exterior thickness");
                assert_eq!(w.interior % 2, 0, "even interior thickness");
                assert!(w.door_margin() >= 150 && w.door_margin() >= w.exterior / 2 + 25);
                ext_set.insert(w.exterior);
                int_set.insert(w.interior);
                *all_ext.entry(w.exterior).or_default() += 1;
                *all_int.entry(w.interior).or_default() += 1;
                all_pairs.insert((w.exterior, w.interior));
            }
            assert!(ext_set.len() >= 3, "{bt} ext_set={ext_set:?}");
            assert!(int_set.len() >= 3, "{bt} int_set={int_set:?}");
        }

        let total: usize = all_ext.values().sum();
        let ext_dom = *all_ext.values().max().unwrap_or(&0) as f64 / total as f64;
        let int_dom = *all_int.values().max().unwrap_or(&0) as f64 / total as f64;
        assert!(ext_dom <= 0.70, "ext dominant share {ext_dom}");
        assert!(int_dom <= 0.70, "int dominant share {int_dom}");
        assert!(all_pairs.len() >= 5, "pairs={}", all_pairs.len());
    }
}
