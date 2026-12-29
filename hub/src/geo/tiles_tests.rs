// SPDX-License-Identifier: Apache-2.0

//! The walk itself at the work bound (issue #141). The public build is in `tests/tile_limits.rs`.

use super::*;

/// An edge across tiles 100 to 103 of row 100 at z16, drawn into tile 100: one visit eastwards,
/// four westwards.
#[test]
fn tiles_a_walk_never_passes_the_work_limit() {
    let (left, top) = (100.0 * 512.0, 100.0 * 512.0);
    let near = (left + 10.0, top + 10.0);
    let far = (left + 4.0 * 512.0 - 10.0, top + 20.0);
    for (from, to, visits) in [(near, far, 1), (far, near, 4)] {
        for limit in 0..=visits + 1 {
            let mut w = TileSegments::with_limits(usize::MAX, limit);
            let open = add_world_segment(&mut w, (16, 100, 100), from, to);
            assert_eq!(w.work(), limit.min(visits), "limit {limit}");
            assert_eq!(w.drawn(), usize::from(limit >= visits), "limit {limit}");
            assert_eq!(open, limit > visits, "limit {limit}");
        }
    }
}
