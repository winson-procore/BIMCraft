//! The gridlines of an outline: a line at each corner's x and y, numbered and lettered, as both engines draw them.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};

pub(crate) fn grid_name(mut i: usize, letters: bool) -> String {
    if !letters {
        return (i + 1).to_string();
    }
    let mut name = String::new();
    loop {
        let c = (b'A' + (i % 26) as u8) as char;
        name.insert(0, c);
        if i < 26 {
            return name;
        }
        i = i / 26 - 1;
    }
}

/// How far a plan's gridlines run past its bounding box, mm.
const GRID_PAST: i64 = 1_500;

/// The corners of an outline given as a closed ring of points: the vertices where the direction changes.
pub(crate) fn ring_corners(ring: &[[i64; 2]]) -> Vec<[i64; 2]> {
    let n = ring.len();
    (0..n)
        .filter(|&k| {
            let (p, q, r) = (ring[(k + n - 1) % n], ring[k], ring[(k + 1) % n]);
            (q[0] - p[0]) * (r[1] - q[1]) - (q[1] - p[1]) * (r[0] - q[0]) != 0
        })
        .map(|k| ring[k])
        .collect()
}

/// The corners of an outline drawn as separate wall segments: a point where a horizontal and a vertical segment meet. A point
/// where a segment ends on a straight run (a collinear join) is not a corner.
#[cfg(test)]
pub(crate) fn segment_corners(segments: &[([i64; 2], [i64; 2])]) -> Vec<[i64; 2]> {
    let mut seen: BTreeMap<[i64; 2], (bool, bool)> = BTreeMap::new();
    for (a, b) in segments {
        let horizontal = a[1] == b[1];
        for p in [*a, *b] {
            let e = seen.entry(p).or_default();
            if horizontal {
                e.0 = true;
            } else {
                e.1 = true;
            }
        }
    }
    seen.into_iter().filter(|(_, (h, v))| *h && *v).map(|(p, _)| p).collect()
}

/// Minimum spacing between two gridlines on the same axis, mm. Coordinates closer than this are merged onto the
/// dominant wall line (longest total exterior wall length).
pub(crate) const MIN_GRID_SPACING: i64 = 1_800;

/// Keep coordinates separated by at least `min_spacing`, preferring lines with longer total exterior wall length.
fn filter_axis(lengths: &BTreeMap<i64, i64>, min_spacing: i64) -> Vec<i64> {
    let mut ranked: Vec<(i64, i64)> = lengths.iter().map(|(&coord, &len)| (coord, len)).collect();
    ranked.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let mut kept: Vec<i64> = Vec::new();
    for (coord, _) in ranked {
        if kept.iter().all(|&k| (coord - k).abs() >= min_spacing) {
            kept.push(coord);
        }
    }
    kept.sort_unstable();
    kept
}

/// Gridlines from exterior wall segments: vertical lines at dominant x coordinates (numbered 1.. left to right) and
/// horizontal lines at dominant y coordinates (lettered A.. up), merging lines closer than `MIN_GRID_SPACING` onto the
/// longer exterior wall line and extending each line 1,500 mm past the walls' bounding box.
pub(crate) fn segment_grids(segments: &[([i64; 2], [i64; 2])]) -> Vec<Value> {
    let mut x_len: BTreeMap<i64, i64> = BTreeMap::new();
    let mut y_len: BTreeMap<i64, i64> = BTreeMap::new();
    let (mut x0, mut x1, mut y0, mut y1) = (i64::MAX, i64::MIN, i64::MAX, i64::MIN);
    for &(a, b) in segments {
        for p in [a, b] {
            x0 = x0.min(p[0]);
            x1 = x1.max(p[0]);
            y0 = y0.min(p[1]);
            y1 = y1.max(p[1]);
        }
        if a[0] == b[0] {
            *x_len.entry(a[0]).or_default() += (b[1] - a[1]).abs();
        } else if a[1] == b[1] {
            *y_len.entry(a[1]).or_default() += (b[0] - a[0]).abs();
        }
    }
    if x0 > x1 || y0 > y1 {
        return Vec::new();
    }
    let xs = filter_axis(&x_len, MIN_GRID_SPACING);
    let ys = filter_axis(&y_len, MIN_GRID_SPACING);
    let mut out = Vec::new();
    for (i, x) in xs.iter().enumerate() {
        out.push(json!({"start": [x, y0 - GRID_PAST], "end": [x, y1 + GRID_PAST], "name": grid_name(i, false)}));
    }
    for (i, y) in ys.iter().enumerate() {
        out.push(json!({"start": [x0 - GRID_PAST, y], "end": [x1 + GRID_PAST, y], "name": grid_name(i, true)}));
    }
    out
}

/// The params of the `grid` lines of an outline's corners: a vertical line at each distinct x, numbered from 1 left to right,
/// and a horizontal one at each distinct y, lettered from A up, each running 1,500 mm past the corners' bounding box.
pub(crate) fn outline_grids(corners: &[[i64; 2]]) -> Vec<Value> {
    let xs: BTreeSet<i64> = corners.iter().map(|p| p[0]).collect();
    let ys: BTreeSet<i64> = corners.iter().map(|p| p[1]).collect();
    let (Some(x0), Some(x1), Some(y0), Some(y1)) = (xs.first(), xs.last(), ys.first(), ys.last()) else { return Vec::new() };
    let mut out = Vec::new();
    for (i, x) in xs.iter().enumerate() {
        out.push(json!({"start": [x, y0 - GRID_PAST], "end": [x, y1 + GRID_PAST], "name": grid_name(i, false)}));
    }
    for (i, y) in ys.iter().enumerate() {
        out.push(json!({"start": [x0 - GRID_PAST, y], "end": [x1 + GRID_PAST, y], "name": grid_name(i, true)}));
    }
    out
}
