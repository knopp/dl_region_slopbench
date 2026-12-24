#![forbid(unsafe_code)]

pub mod fast_region;
pub mod rect;

pub use fast_region::FastRegion;
pub use rect::IRect;

#[cfg(test)]
mod tests {
    use crate::{FastRegion, IRect};

    /// Verifies exact geometric equivalence between `actual` (non-overlapping rects)
    /// and the union of `expected` rects using a coordinate-compressed cell grid.
    fn assert_region_matches_union(actual: &[IRect], expected: &[IRect]) {
        for (i, &a) in actual.iter().enumerate() {
            assert!(!a.is_empty(), "empty rect in output: {a:?}");
            for &b in &actual[i + 1..] {
                assert!(
                    !a.intersects_with_rect(b),
                    "overlapping rects in output: {a:?} and {b:?}"
                );
            }
        }

        let mut xs = Vec::new();
        let mut ys = Vec::new();
        for &r in actual.iter().chain(expected.iter()) {
            if r.is_empty() {
                continue;
            }
            xs.push(r.left);
            xs.push(r.right);
            ys.push(r.top);
            ys.push(r.bottom);
        }
        xs.sort_unstable();
        xs.dedup();
        ys.sort_unstable();
        ys.dedup();

        for y_pair in ys.windows(2) {
            let (y0, y1) = (y_pair[0], y_pair[1]);
            for x_pair in xs.windows(2) {
                let (x0, x1) = (x_pair[0], x_pair[1]);
                let cell = IRect::from_ltrb(x0, y0, x1, y1);
                let in_actual = actual.iter().any(|r| r.contains(cell));
                let in_expected = expected.iter().any(|r| !r.is_empty() && r.contains(cell));
                assert_eq!(
                    in_actual, in_expected,
                    "cell mismatch at {cell:?}: actual={in_actual}, expected={in_expected}"
                );
            }
        }
    }

    #[test]
    fn empty_region() {
        let r = FastRegion::new();
        assert!(r.is_empty());
        assert!(r.is_simple());
        assert!(!r.is_complex());
        assert!(r.get_rects(true).is_empty());
    }

    #[test]
    fn single_rect() {
        let rect = IRect::from_ltrb(10, 10, 50, 50);
        let r = FastRegion::from_rects(&[rect]);
        assert!(!r.is_empty());
        assert!(r.is_simple());
        assert!(!r.is_complex());
        assert_eq!(r.bounds(), rect);
        assert_eq!(r.get_rects(true), vec![rect]);
    }

    #[test]
    fn empty_rect_handling() {
        let r = FastRegion::from_rect(IRect::from_ltrb(10, 10, 10, 20));
        assert!(r.is_empty());
        assert!(r.is_simple());
        assert!(!r.is_complex());
        assert!(r.get_rects(true).is_empty());
    }

    #[test]
    fn merge_touching() {
        let r = FastRegion::from_rects(&[
            IRect::from_xywh(0, 0, 10, 10),
            IRect::from_xywh(-10, -10, 10, 10),
            IRect::from_xywh(10, 10, 10, 10),
            IRect::from_xywh(-10, 0, 10, 10),
            IRect::from_xywh(0, 10, 10, 10),
            IRect::from_xywh(0, -10, 10, 10),
            IRect::from_xywh(10, 0, 10, 10),
            IRect::from_xywh(10, -10, 10, 10),
            IRect::from_xywh(-10, 10, 10, 10),
        ]);
        assert!(r.is_simple());
        assert_eq!(r.get_rects(true), vec![IRect::from_xywh(-10, -10, 30, 30)]);
    }

    #[test]
    fn deband() {
        let r = FastRegion::from_rects(&[
            IRect::from_xywh(0, 0, 50, 50),
            IRect::from_xywh(60, 0, 20, 20),
            IRect::from_xywh(90, 0, 50, 50),
        ]);
        assert_eq!(
            r.get_rects(true),
            vec![
                IRect::from_xywh(60, 0, 20, 20),
                IRect::from_xywh(0, 0, 50, 50),
                IRect::from_xywh(90, 0, 50, 50),
            ]
        );
        assert_eq!(
            r.get_rects(false),
            vec![
                IRect::from_xywh(0, 0, 50, 20),
                IRect::from_xywh(60, 0, 20, 20),
                IRect::from_xywh(90, 0, 50, 20),
                IRect::from_xywh(0, 20, 50, 30),
                IRect::from_xywh(90, 20, 50, 30),
            ]
        );
    }

    #[test]
    fn union_and_intersection() {
        let r1 = FastRegion::from_rects(&[
            IRect::from_xywh(0, 0, 20, 20),
            IRect::from_xywh(20, 20, 20, 20),
        ]);
        let r2 = FastRegion::from_rects(&[
            IRect::from_xywh(20, 0, 20, 20),
            IRect::from_xywh(0, 20, 20, 20),
        ]);
        assert!(!r1.intersects_region(&r2));
        let u = FastRegion::make_union(&r1, &r2);
        assert!(u.is_simple());
        assert_eq!(u.bounds(), IRect::from_xywh(0, 0, 40, 40));
        let i = FastRegion::make_intersection(&r1, &r2);
        assert!(i.is_empty());
    }

    #[test]
    fn high_overdraw_coarse_cull() {
        let mut rects = Vec::new();
        for i in 0..40 {
            rects.push(IRect::from_xywh(0, i * 10, 400, 30));
        }
        rects.push(IRect::from_xywh(0, 0, 400, 400));
        for i in 0..20 {
            rects.push(IRect::from_xywh(50 + i * 5, 50 + i * 5, 40, 40));
        }
        let r = FastRegion::from_rects(&rects);
        assert!(r.is_simple());
        assert_eq!(r.bounds(), IRect::from_xywh(0, 0, 400, 420));
        assert_region_matches_union(&r.get_rects(false), &rects);
        assert_region_matches_union(&r.get_rects(true), &rects);
    }

    /// Randomized differential test covering normal 256 px X-strip regions
    /// and >16,384 px wide scenes exercising the single-strip `is_global` fallback.
    #[test]
    fn randomized_differential_normal_and_wide_global() {
        let mut seed = 0x1234_5678_9abc_def0u64;
        let mut next = || -> i32 {
            seed = seed
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (seed >> 33) as i32
        };

        let gen_rects = |next: &mut dyn FnMut() -> i32, x0: i32, span: i32, n: usize| -> Vec<IRect> {
            let mut v = Vec::with_capacity(n);
            for _ in 0..n {
                let x = x0 + next().rem_euclid(span);
                let y = -2_000 + next().rem_euclid(4_000);
                let w = 1 + next().rem_euclid(300);
                let h = 1 + next().rem_euclid(150);
                v.push(IRect::from_xywh(x, y, w, h));
            }
            v
        };

        let configs = [
            (-400, 1_200, -7_500, 15_000),
            (0, 1_000, 0, 16_000),
            (-1_000, 1_500, -2_000, 14_000),
            (0, 1_000, 14_000, 1_000),
            (-7_500, 1_000, 6_500, 1_000),
            // >16k px wide scenes exercising the single-strip `is_global` fallback:
            (-400, 1_200, -50_000, 100_000),
            (0, 1_000, 25_000, 1_000),
            (-30_000, 50_000, -20_000, 80_000),
        ];

        for &(ax, aspan, bx, bspan) in &configs {
            for _ in 0..7 {
                let ra = gen_rects(&mut next, ax, aspan, 24);
                let rb = gen_rects(&mut next, bx, bspan, 24);

                let fa = FastRegion::from_rects(&ra);
                let fb = FastRegion::from_rects(&rb);

                assert_region_matches_union(&fa.get_rects(false), &ra);
                assert_region_matches_union(&fa.get_rects(true), &ra);

                let expected_intersects = ra
                    .iter()
                    .any(|a| rb.iter().any(|b| a.intersects_with_rect(*b)));
                assert_eq!(fa.intersects_region(&fb), expected_intersects);
                assert_eq!(fb.intersects_region(&fa), expected_intersects);

                let mut union_in = ra.clone();
                union_in.extend_from_slice(&rb);
                let u = FastRegion::make_union(&fa, &fb);
                assert_region_matches_union(&u.get_rects(false), &union_in);
                assert_region_matches_union(&u.get_rects(true), &union_in);

                let mut inter_in = Vec::new();
                for a in &ra {
                    for b in &rb {
                        if let Some(ov) = a.intersection(*b) {
                            inter_in.push(ov);
                        }
                    }
                }
                let inter = FastRegion::make_intersection(&fa, &fb);
                assert_region_matches_union(&inter.get_rects(false), &inter_in);
                assert_region_matches_union(&inter.get_rects(true), &inter_in);
            }
        }
    }
}
