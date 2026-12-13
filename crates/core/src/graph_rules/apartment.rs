//! The residential-multifamily-low-rise pack's evaluators: most are the house's (counts, areas, connections, the entry, what
//! a room opens into), and two are its own. The hub, the space with the most links, a tie to the larger, is lived-in; and every
//! bedroom has outside wall, measured along the footprint, which only an extracted graph has.

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use super::{Check, Graph, Node, Pack, Rule, World, verdict};

/// Every rule of the apartment pack, judged on `graph`.
pub(super) fn check(pack: &Pack, graph: &Graph) -> Result<Vec<Check>, String> {
    let world = World::of(pack, graph);
    pack.rules.iter().map(|r| world.apartment(r)).collect()
}

/// How far a boundary edge may turn from a footprint edge and still run along it (the sine of about half a degree).
const PARALLEL: f64 = 0.01;
/// How far outside a footprint edge a boundary may lie, in mm, and still be on its inner side.
const SLACK_MM: f64 = 1.0;

impl World<'_> {
    fn apartment(&self, rule: &Rule) -> Result<Check, String> {
        let (problems, ok) = match rule.id.as_str() {
            "AP-001" => self.kinds_known(),
            "AP-002" => self.edges_name_spaces(),
            "AP-003" => self.counts(),
            "AP-004" => self.areas(),
            "AP-005" => self.connections(),
            "AP-006" => self.entry_space(rule)?,
            "AP-007" | "AP-008" | "AP-009" => self.joins_only(rule)?,
            "AP-010" => self.bath_way_in(rule)?,
            "AP-011" => self.reach_every(rule)?,
            "AP-012" => self.hub(rule)?,
            "AP-013" => self.outside_wall(rule)?,
            other => return Err(format!("the pack's rule {other} has no evaluator")),
        };
        Ok(verdict(rule, problems, ok))
    }

    fn number(rule: &Rule, key: &str) -> Result<f64, String> {
        Self::param(rule, key)?
            .as_f64()
            .filter(|v| v.is_finite() && *v >= 0.0)
            .ok_or_else(|| format!("the pack's rule {}: `{key}` is a number, at least 0", rule.id))
    }

    /// Every space of `kind` has `links` doors or open edges, each to a space of the `joins_only` kinds.
    fn bath_way_in(&self, rule: &Rule) -> Result<(Vec<String>, String), String> {
        let (mut problems, count) = self.one_door(rule)?;
        let (more, kinds) = self.joins_only(rule)?;
        problems.extend(more);
        Ok((problems, format!("{count}; {kinds}")))
    }

    /// Every space is reached from the entry without passing through a space of the blocked kinds.
    fn reach_every(&self, rule: &Rule) -> Result<(Vec<String>, String), String> {
        let blocked = Self::words(rule, "through_blocked")?;
        let ok = if blocked.is_empty() {
            "every space is reached from the entry".to_string()
        } else {
            format!("every space is reached from the entry without passing through {}", blocked.join(" or "))
        };
        let Some(entry) = self.graph.entry.as_deref().filter(|e| self.kind.contains_key(e)) else {
            return Ok((vec!["there is no entry to reach anything from".into()], ok));
        };
        let access = self.access();
        let mut seen = BTreeSet::from([entry]);
        let mut queue = VecDeque::from([entry]);
        while let Some(here) = queue.pop_front() {
            for &there in access.get(here).into_iter().flatten() {
                if seen.insert(there) && !self.kind_of(there).is_some_and(|k| blocked.contains(&k)) {
                    queue.push_back(there);
                }
            }
        }
        let problems = self
            .graph
            .nodes
            .iter()
            .filter(|n| !seen.contains(n.id.as_str()))
            .map(|n| format!("`{}` is not reached from `{entry}`", n.id))
            .collect();
        Ok((problems, ok))
    }

    /// The hub, the space with the most doors and open edges to other spaces (the door outside does not count), a tie to the
    /// larger, is of one of the `kinds`. Spaces tied on both are each the hub.
    fn hub(&self, rule: &Rule) -> Result<(Vec<String>, String), String> {
        let kinds = Self::words(rule, "kinds")?;
        let mut links: BTreeMap<&str, usize> = BTreeMap::new();
        for e in &self.inside {
            *links.entry(e.from.as_str()).or_default() += 1;
            *links.entry(e.to.as_str()).or_default() += 1;
        }
        let key = |n: &Node| (links.get(n.id.as_str()).copied().unwrap_or(0), n.area_m2.unwrap_or(0.0));
        let rank = |a: &Node, b: &Node| {
            let (ka, kb) = (key(a), key(b));
            ka.0.cmp(&kb.0).then(ka.1.total_cmp(&kb.1))
        };
        let ok = format!("the hub is a {}", kinds.join(" or "));
        let Some(best) = self.graph.nodes.iter().max_by(|a, b| rank(a, b)) else { return Ok((Vec::new(), ok)) };
        let problems = self
            .graph
            .nodes
            .iter()
            .filter(|n| rank(n, best).is_eq() && !n.kind.as_deref().is_some_and(|k| kinds.contains(&k)))
            .map(|n| {
                let (l, a) = key(n);
                format!("the hub is `{}`, a `{}` with {l} links and {a} m2", n.id, n.kind.as_deref().unwrap_or("space of no kind"))
            })
            .collect();
        Ok((problems, ok))
    }

    /// Every space of `kind` has `min_mm` or more of outside wall. Judged only on a graph with a footprint (an extracted one).
    fn outside_wall(&self, rule: &Rule) -> Result<(Vec<String>, String), String> {
        let kind = Self::word(rule, "kind")?;
        let (min, within) = (Self::number(rule, "min_mm")?, Self::number(rule, "within_mm")?);
        let ok = format!("every `{kind}` has {:.1} m or more of outside wall", min / 1000.0);
        let Some(outline) = &self.graph.footprint else {
            return Ok((Vec::new(), format!("{ok}: not judged, the graph has no footprint")));
        };
        let mut problems = Vec::new();
        for n in self.graph.nodes.iter().filter(|n| n.kind.as_deref() == Some(kind)) {
            match &n.boundary {
                None => problems.push(format!("`{}` has no boundary to measure", n.id)),
                Some(b) => {
                    let mm = outside_mm(b, outline, within);
                    if mm < min {
                        problems.push(format!("`{}` has {:.2} m of outside wall, less than {:.1} m", n.id, mm / 1000.0, min / 1000.0));
                    }
                }
            }
        }
        Ok((problems, ok))
    }
}

/// The length of `boundary` (at finish faces) that runs along `outline` (at wall centre lines), on its inner side and at most
/// `within` from it. A stretch's end within `within` of a corner of the outline runs on to the corner, so a room in a corner
/// is measured at the centre lines; an end at a partition stays at the finish face. The stretches along one edge are counted
/// once.
fn outside_mm(boundary: &[[f64; 2]], outline: &[[f64; 2]], within: f64) -> f64 {
    let n = outline.len();
    if n < 3 || boundary.len() < 2 {
        return 0.0;
    }
    let twice_area: f64 = (0..n).map(|i| outline[i][0] * outline[(i + 1) % n][1] - outline[(i + 1) % n][0] * outline[i][1]).sum();
    if !twice_area.is_finite() || twice_area == 0.0 {
        return 0.0;
    }
    let inward = twice_area.signum();
    let mut total = 0.0;
    for i in 0..n {
        let (p, q) = (outline[i], outline[(i + 1) % n]);
        let length = (q[0] - p[0]).hypot(q[1] - p[1]);
        if length <= 0.0 {
            continue;
        }
        let u = [(q[0] - p[0]) / length, (q[1] - p[1]) / length];
        let normal = [-u[1] * inward, u[0] * inward];
        let mut spans: Vec<(f64, f64)> = Vec::new();
        for j in 0..boundary.len() {
            let (a, b) = (boundary[j], boundary[(j + 1) % boundary.len()]);
            let v = [b[0] - a[0], b[1] - a[1]];
            let len = v[0].hypot(v[1]);
            if len <= 0.0 || (u[0] * v[1] - u[1] * v[0]).abs() > PARALLEL * len {
                continue;
            }
            let off = |c: [f64; 2]| (c[0] - p[0]) * normal[0] + (c[1] - p[1]) * normal[1];
            let along = |c: [f64; 2]| (c[0] - p[0]) * u[0] + (c[1] - p[1]) * u[1];
            let (da, db) = (off(a), off(b));
            let far = da.max(db);
            if da.min(db) < -SLACK_MM || far > within {
                continue;
            }
            let (ta, tb) = (along(a), along(b));
            let (lo, hi) = (ta.min(tb), ta.max(tb));
            let lo = if lo <= within { 0.0 } else { lo };
            let hi = if length - hi <= within { length } else { hi };
            if hi > lo {
                spans.push((lo, hi));
            }
        }
        spans.sort_by(|x, y| x.0.total_cmp(&y.0));
        let mut reach = f64::NEG_INFINITY;
        for (lo, hi) in spans {
            let lo = lo.max(reach);
            if hi > lo {
                total += hi - lo;
                reach = hi;
            }
        }
    }
    total
}
