//! The built-in apartment family (`residential-multifamily-low-rise`): unreviewed until approved for delivery,
//! builds 20 seeds with `allow_unreviewed`, and writes identical files on repeat runs. No room kind is quoted here.

use super::family::{self, Family};
use super::{Request, build};

const NAME: &str = "residential-multifamily-low-rise";

#[test]
fn residential_multifamily_builds_20_seeds_refuses_unreviewed_and_is_deterministic() {
    let text = family::builtin(NAME).expect("built-in apartment family");
    let fam = Family::parse(text).unwrap_or_else(|e| panic!("{NAME}: {e}"));
    assert_eq!(fam.name, NAME);
    assert_eq!(fam.review.status, "unreviewed");
    assert_eq!(fam.pack_id, None);

    let first_req = Request::new(NAME.into(), 1, 7, 0, None, false);
    let err = build(&first_req, false).err().expect("unreviewed family must be refused without allow");
    assert_eq!(err.code, "unreviewed_family");

    for seed in 1..=20u64 {
        let rooms = 6 + (seed % 5) as i64;
        let req = Request::new(NAME.into(), seed, rooms, 0, None, false);
        let built = build(&req, true).unwrap_or_else(|e| panic!("seed {seed} ({rooms} rooms): {e}"));
        assert_eq!(built.rooms, rooms as usize, "seed {seed}");
    }

    let first = build(&first_req, true).unwrap_or_else(|e| panic!("seed 1 first run: {e}"));
    let second = build(&first_req, true).unwrap_or_else(|e| panic!("seed 1 second run: {e}"));
    assert_eq!(first.topology_hash, second.topology_hash);
    assert_eq!(first.files, second.files);
}
