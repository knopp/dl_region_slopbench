//! Clean-slate 100% safe Rust implementation of `DlRegion` (`#[forbid(unsafe_code)]`).
//!
//! Instead of storing the entire canvas in one global Y-X banded array (where
//! rects on one side chop unrelated rects on the far side into horizontal slices),
//! `FastRegion` partitions X into fixed 256 px vertical strips (`STRIP_SHIFT = 8`):
//!
//! - **Empty / simple (1-rect) regions:** stored purely as `bounds` with zero
//!   heap allocations (`strips` is empty). Operations collapse back to simple
//!   in O(1) whenever `total_area == bounds.area()`.
//! - **Fixed 256 px X-strips (<= 64 strips, ~16,384 px wide):** covers virtually
//!   all real display viewports with 1:1 aligned columns (`Empty`, `Simple(IRect)`,
//!   or shared `Complex(Arc<Strip>)`).
//! - **Global single-strip fallback (> 64 strips):** wide local-space scenes
//!   (e.g. `DlRTree` / zoomed-out canvases) store one unpartitioned `Strip`
//!   (`is_global = true`) with no coordinate limit or variable-shift machinery.
//! - **64x64 coarse full-coverage culling & per-strip 64-bit `y_mask`:** rejects
//!   vertical misses in O(1) and culls provably subsumed rects on >1.5x overdraw.

use std::sync::Arc;

use crate::rect::{ActiveRect, IRect, Span, SpanLine};

/// Fixed strip width = 2^8 = 256 px; up to 64 strips covers ~16,384 px wide.
const STRIP_SHIFT: u32 = 8;
const MAX_STRIPS: usize = 64;
/// Leading lines scanned linearly before switching to binary search.
const BINARY_SEARCH_THRESHOLD: usize = 10;

#[inline]
const fn rect_area(r: IRect) -> u64 {
    if r.is_empty() { 0 } else { (r.right as i64 - r.left as i64) as u64 * (r.bottom as i64 - r.top as i64) as u64 }
}

/// Bitmask with bits `lo..hi` set (`0 <= lo < hi <= 64`).
#[inline]
const fn bit_range(lo: u32, hi: u32) -> u64 {
    let count = hi - lo;
    (if count >= 64 { u64::MAX } else { (1u64 << count) - 1 }) << lo
}

/// Smallest right-shift mapping `[0, extent)` into 64 buckets (`0..64`).
#[inline]
const fn mask_shift_64(extent: u32) -> u32 {
    if extent <= 64 { 0 } else { (32 - (extent - 1).leading_zeros()).saturating_sub(6) }
}

/// Exact integer X-interval `[left, right)` owned by 256 px world strip `strip_idx`.
#[inline]
fn strip_x_range(strip_idx: i32) -> (i32, i32) {
    let left = ((strip_idx as i64) << STRIP_SHIFT) as i32;
    let right = (((strip_idx as i64) + 1) << STRIP_SHIFT).min(i32::MAX as i64) as i32;
    (left, right)
}

#[inline]
fn span_start(lines: &[SpanLine], i: usize) -> usize {
    if i == 0 { 0 } else { lines[i - 1].span_end as usize }
}

#[inline]
fn find_first_line_after(lines: &[SpanLine], target_top: i32) -> usize {
    if lines.len() > BINARY_SEARCH_THRESHOLD && lines[BINARY_SEARCH_THRESHOLD].bottom <= target_top {
        let start = BINARY_SEARCH_THRESHOLD + 1;
        start + lines[start..].partition_point(|l| l.bottom <= target_top)
    } else {
        lines.iter().take_while(|l| l.bottom <= target_top).count()
    }
}

#[inline]
fn find_intersection_start(a: &[SpanLine], b: &[SpanLine]) -> (usize, usize) {
    let start = BINARY_SEARCH_THRESHOLD + 1;
    if a.len() > BINARY_SEARCH_THRESHOLD && a[BINARY_SEARCH_THRESHOLD].bottom <= b[0].top {
        (start + a[start..].partition_point(|l| l.bottom <= b[0].top), 0)
    } else if b.len() > BINARY_SEARCH_THRESHOLD && b[BINARY_SEARCH_THRESHOLD].bottom <= a[0].top {
        (0, start + b[start..].partition_point(|l| l.bottom <= a[0].top))
    } else {
        (0, 0)
    }
}

/// Inline span-slice equality (faster than `memcmp`/`bcmp` on typical 1–4 span lines).
#[inline]
fn spans_eq(a: &[Span], b: &[Span]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(x, y)| x == y)
}

/// 1- or 2-pass 8-bit LSD radix sort by `r.top` (insertion sort below 64 rects).
/// With a 16,384 px canvas height, `max_top - min_top` always fits in 16 bits.
#[inline(never)]
fn radix_sort_by_top(rects: &mut Vec<IRect>, min_top: i32, max_top: i32) {
    let n = rects.len();
    if n < 2 || min_top == max_top {
        return;
    }
    if n < 64 {
        for i in 1..n {
            let v = rects[i];
            let mut j = i;
            while j > 0 && rects[j - 1].top > v.top {
                rects[j] = rects[j - 1];
                j -= 1;
            }
            rects[j] = v;
        }
        return;
    }

    let radix_pass = |src: &[IRect], dst: &mut [IRect], shift: u32| {
        let mut counts = [0u32; 256];
        for r in src {
            counts[(((r.top - min_top) as u32 >> shift) & 0xFF) as usize] += 1;
        }
        let mut sum = 0u32;
        for c in &mut counts {
            let v = *c;
            *c = sum;
            sum += v;
        }
        for &r in src {
            let b = (((r.top - min_top) as u32 >> shift) & 0xFF) as usize;
            dst[counts[b] as usize] = r;
            counts[b] += 1;
        }
    };

    let mut scratch = vec![IRect::empty(); n];
    radix_pass(rects, &mut scratch, 0);
    if max_top - min_top <= 0xFF {
        std::mem::swap(rects, &mut scratch);
    } else {
        radix_pass(&scratch, rects, 8);
    }
}

/// Compact local Y-X banded geometry for a single 256 px vertical X-strip.
#[derive(Clone, Debug)]
struct Strip {
    bounds: IRect,
    area: u64,
    /// 64-bit Y-occupancy bitmask covering `[bounds.top, bounds.bottom)`.
    y_mask: u64,
    y_shift: u32,
    lines: Vec<SpanLine>,
    spans: Vec<Span>,
}

/// One column in a `FastRegion`'s strip table.
#[derive(Clone, Debug)]
enum StripSlot {
    Empty,
    /// Single solid rectangle — zero heap allocations.
    Simple(IRect),
    /// Shared immutable complex strip — O(1) clone on untouched strips.
    Complex(Arc<Strip>),
}

impl StripSlot {
    #[inline] fn is_empty(&self) -> bool { matches!(self, Self::Empty) }
    #[inline] fn bounds(&self) -> IRect {
        match self { Self::Empty => IRect::empty(), Self::Simple(r) => *r, Self::Complex(s) => s.bounds }
    }
    #[inline] fn area(&self) -> u64 {
        match self { Self::Empty => 0, Self::Simple(r) => rect_area(*r), Self::Complex(s) => s.area }
    }
    #[inline] fn span_count(&self) -> usize {
        match self { Self::Empty => 0, Self::Simple(_) => 1, Self::Complex(s) => s.spans.len() }
    }

    #[inline]
    fn intersects_rect(&self, rect: IRect) -> bool {
        match self {
            Self::Empty => false,
            Self::Simple(sr) => sr.intersects_with_rect(rect),
            Self::Complex(sc) => sc.intersects_rect(rect),
        }
    }

    #[inline]
    fn intersects_slot(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Empty, _) | (_, Self::Empty) => false,
            (Self::Simple(ar), Self::Simple(br)) => ar.intersects_with_rect(*br),
            (Self::Simple(ar), Self::Complex(bs)) => bs.intersects_rect(*ar),
            (Self::Complex(as_), Self::Simple(br)) => as_.intersects_rect(*br),
            (Self::Complex(as_), Self::Complex(bs)) => as_.intersects_strip(bs),
        }
    }

    /// Returns `(lines, spans)` views using stack buffers when `self` is `Simple`.
    #[inline]
    fn as_view<'a>(&'a self, l: &'a mut [SpanLine; 1], s: &'a mut [Span; 1]) -> (&'a [SpanLine], &'a [Span]) {
        match self {
            Self::Simple(r) => {
                l[0] = SpanLine { top: r.top, bottom: r.bottom, span_end: 1 };
                s[0] = Span { left: r.left, right: r.right };
                (l, s)
            }
            Self::Complex(c) => (&c.lines, &c.spans),
            Self::Empty => (&[], &[]),
        }
    }
}

/// Builds a `StripSlot` from `(lines, spans)` and `bounds`, computing exact area
/// and 64-bit Y-bitmask and collapsing to `Simple` if it completely fills `bounds`.
#[inline(never)]
fn finalize_strip(bounds: IRect, lines: Vec<SpanLine>, spans: Vec<Span>) -> StripSlot {
    if spans.is_empty() {
        return StripSlot::Empty;
    }
    if spans.len() == 1 {
        return StripSlot::Simple(bounds);
    }

    let y_shift = mask_shift_64((bounds.bottom as i64 - bounds.top as i64) as u32);
    let (mut y_mask, mut area, mut sb) = (0u64, 0u64, 0usize);

    for l in &lines {
        let se = l.span_end as usize;
        let w_sum: u64 = spans[sb..se].iter().map(|s| (s.right as i64 - s.left as i64) as u64).sum();
        area += w_sum * (l.bottom as i64 - l.top as i64) as u64;
        let b0 = ((l.top as i64 - bounds.top as i64) as u32) >> y_shift;
        let b1 = ((l.bottom as i64 - 1 - bounds.top as i64) as u32) >> y_shift;
        y_mask |= bit_range(b0, b1 + 1);
        sb = se;
    }

    if area == rect_area(bounds) {
        return StripSlot::Simple(bounds);
    }
    StripSlot::Complex(Arc::new(Strip { bounds, area, y_mask, y_shift, lines, spans }))
}

/// Commits spans speculatively appended at `spans[span_mark..]`, coalescing
/// vertically with the previous band if identical.
#[inline]
fn commit_spans(lines: &mut Vec<SpanLine>, spans: &mut Vec<Span>, top: i32, bottom: i32, span_mark: usize) {
    let n = lines.len();
    if n > 0 && lines[n - 1].bottom == top {
        let (ps, pe) = (span_start(lines, n - 1), lines[n - 1].span_end as usize);
        if spans_eq(&spans[ps..pe], &spans[span_mark..]) {
            spans.truncate(span_mark);
            lines[n - 1].bottom = bottom;
            return;
        }
    }
    lines.push(SpanLine { top, bottom, span_end: spans.len() as u32 });
}

fn append_line(lines: &mut Vec<SpanLine>, spans: &mut Vec<Span>, top: i32, bottom: i32, src: &[Span]) {
    let n = lines.len();
    if n > 0 && lines[n - 1].bottom == top {
        let (ps, pe) = (span_start(lines, n - 1), lines[n - 1].span_end as usize);
        if spans_eq(&spans[ps..pe], src) {
            lines[n - 1].bottom = bottom;
            return;
        }
    }
    spans.extend_from_slice(src);
    lines.push(SpanLine { top, bottom, span_end: spans.len() as u32 });
}

/// Appends the remaining tail of one strip's lines in bulk (coalescing only the first).
fn append_tail_lines(
    lines: &mut Vec<SpanLine>,
    spans: &mut Vec<Span>,
    rem_lines: &[SpanLine],
    rem_spans: &[Span],
    sb: usize,
    cur_top: i32,
) {
    let Some((&first, rest)) = rem_lines.split_first() else { return };
    let first_se = first.span_end as usize;
    append_line(lines, spans, cur_top.max(first.top), first.bottom, &rem_spans[sb..first_se]);
    if let Some(last) = rest.last() {
        let delta = spans.len() as i64 - first_se as i64;
        spans.extend_from_slice(&rem_spans[first_se..last.span_end as usize]);
        lines.reserve(rest.len());
        for &l in rest {
            lines.push(SpanLine { top: l.top, bottom: l.bottom, span_end: (l.span_end as i64 + delta) as u32 });
        }
    }
}

#[inline(never)]
fn union_line_spans(dst: &mut Vec<Span>, a: &[Span], b: &[Span]) {
    dst.reserve(a.len() + b.len());
    let (mut i, mut j) = (0usize, 0usize);
    let mut cur = if a[0].left < b[0].left { i = 1; a[0] } else { j = 1; b[0] };

    while i < a.len() && j < b.len() {
        let take1 = a[i].left < b[j].left;
        let next = if take1 { a[i] } else { b[j] };
        i += take1 as usize;
        j += (!take1) as usize;
        if next.left > cur.right {
            dst.push(cur);
            cur = next;
        } else {
            cur.right = cur.right.max(next.right);
        }
    }

    for (slice, mut idx) in [(a, i), (b, j)] {
        while idx < slice.len() {
            let next = slice[idx];
            idx += 1;
            if next.left > cur.right {
                dst.push(cur);
                dst.push(next);
                dst.extend_from_slice(&slice[idx..]);
                return;
            }
            cur.right = cur.right.max(next.right);
        }
    }
    dst.push(cur);
}

#[inline]
fn intersect_line_spans(dst: &mut Vec<Span>, a: &[Span], b: &[Span]) -> usize {
    if a[0].left >= b[b.len() - 1].right || b[0].left >= a[a.len() - 1].right {
        return 0;
    }
    let start_len = dst.len();
    dst.reserve(a.len() + b.len() - 1);
    let (mut i, mut j) = (0usize, 0usize);
    while i < a.len() && j < b.len() {
        let (sa, sb) = (a[i], b[j]);
        if sa.right <= sb.left {
            i += 1;
        } else if sb.right <= sa.left {
            j += 1;
        } else {
            let right = sa.right.min(sb.right);
            dst.push(Span { left: sa.left.max(sb.left), right });
            i += (sa.right == right) as usize;
            j += (sb.right == right) as usize;
        }
    }
    dst.len() - start_len
}

#[inline]
fn spans_intersect(a: &[Span], b: &[Span]) -> bool {
    let (mut i, mut j) = (0usize, 0usize);
    while i < a.len() && j < b.len() {
        if a[i].right <= b[j].left {
            i += 1;
        } else if b[j].right <= a[i].left {
            j += 1;
        } else {
            return true;
        }
    }
    false
}

/// Builds a `StripSlot` from non-empty rectangles already clipped to one strip
/// and pre-sorted by `top`, using a sweep line with skip-prune and dominance pruning.
#[inline(never)]
fn build_strip(rects: &[IRect], active: &mut Vec<ActiveRect>) -> StripSlot {
    let count = rects.len();
    if count == 0 {
        return StripSlot::Empty;
    }
    if count == 1 {
        return StripSlot::Simple(rects[0]);
    }

    let (mut min_l, mut max_r, mut max_b) = (rects[0].left, rects[0].right, rects[0].bottom);
    for r in &rects[1..] {
        min_l = min_l.min(r.left);
        max_r = max_r.max(r.right);
        max_b = max_b.max(r.bottom);
    }
    let bounds = IRect::from_ltrb(min_l, rects[0].top, max_r, max_b);

    let mut lines = Vec::with_capacity(count);
    let mut spans = Vec::with_capacity(count * 2);
    active.clear();

    let (mut next_rect, mut cur_y, mut min_active_bottom) = (0usize, i32::MIN, i32::MAX);

    while next_rect < count || !active.is_empty() {
        if cur_y >= min_active_bottom {
            active.retain(|r| r.bottom > cur_y);
        }
        if active.is_empty() {
            if next_rect >= count {
                break;
            }
            cur_y = rects[next_rect].top;
        }

        // Insert rects entering at `cur_y` sorted by `left`, skipping dominated rects.
        while next_rect < count && rects[next_rect].top <= cur_y {
            let sr = rects[next_rect];
            next_rect += 1;
            let r = ActiveRect { left: sr.left, right: sr.right, bottom: sr.bottom };

            if let Some(&last) = active.last() {
                if last.left <= r.left {
                    if last.right < r.right || last.bottom < r.bottom {
                        active.push(r);
                    }
                    continue;
                }
            } else {
                active.push(r);
                continue;
            }

            let pos = if active.len() <= 16 {
                let mut p = active.len();
                while p > 0 && active[p - 1].left > r.left { p -= 1; }
                p
            } else {
                active.partition_point(|a| a.left <= r.left)
            };
            if pos > 0 && active[pos - 1].right >= r.right && active[pos - 1].bottom >= r.bottom {
                continue;
            }
            active.insert(pos, r);
        }

        // Sweep active list: emit merged X-spans, compute min bottom, drop dominated rects.
        let span_mark = spans.len();
        spans.reserve(active.len());

        let first = active[0];
        let (mut start_x, mut end_x, mut end_y) = (first.left, first.right, first.bottom);
        let (mut dom_r, mut dom_b, mut write) = (first.right, first.bottom, 1usize);

        for i in 1..active.len() {
            let r = active[i];
            if r.right <= dom_r && r.bottom <= dom_b {
                continue;
            }
            if write != i {
                active[write] = r;
            }
            write += 1;
            if r.left >= dom_r || (r.right >= dom_r && r.bottom >= dom_b) {
                dom_r = r.right;
                dom_b = r.bottom;
            }
            if r.left > end_x {
                spans.push(Span { left: start_x, right: end_x });
                start_x = r.left;
                end_x = r.right;
            } else if r.right > end_x {
                end_x = r.right;
            }
            end_y = end_y.min(r.bottom);
        }
        active.truncate(write);
        spans.push(Span { left: start_x, right: end_x });

        min_active_bottom = end_y;
        if next_rect < count {
            end_y = end_y.min(rects[next_rect].top);
        }
        commit_spans(&mut lines, &mut spans, cur_y, end_y, span_mark);
        cur_y = end_y;
    }

    finalize_strip(bounds, lines, spans)
}

impl Strip {
    #[inline]
    fn intersects_rect(&self, rect: IRect) -> bool {
        if !self.bounds.intersects_with_rect(rect) {
            return false;
        }
        // Reject vertical gaps in O(1) using the 64-bit Y-occupancy bitmask.
        let b0 = ((rect.top.max(self.bounds.top) as i64 - self.bounds.top as i64) as u32) >> self.y_shift;
        let b1 = ((rect.bottom.min(self.bounds.bottom) as i64 - 1 - self.bounds.top as i64) as u32) >> self.y_shift;
        if (self.y_mask & bit_range(b0, b1 + 1)) == 0 {
            return false;
        }

        let (lines, spans) = (self.lines.as_slice(), self.spans.as_slice());
        let mut i = find_first_line_after(lines, rect.top);
        if i >= lines.len() {
            return false;
        }
        let mut sb = span_start(lines, i);
        while i < lines.len() && lines[i].top < rect.bottom {
            let se = lines[i].span_end as usize;
            for s in &spans[sb..se] {
                if s.left >= rect.right { break; }
                if s.right > rect.left { return true; }
            }
            sb = se;
            i += 1;
        }
        false
    }

    fn intersects_strip(&self, other: &Self) -> bool {
        if !self.bounds.intersects_with_rect(other.bounds) {
            return false;
        }
        let (a_lines, b_lines) = (self.lines.as_slice(), other.lines.as_slice());
        let (a_spans, b_spans) = (self.spans.as_slice(), other.spans.as_slice());
        let (mut ai, mut bi) = find_intersection_start(a_lines, b_lines);
        if ai >= a_lines.len() || bi >= b_lines.len() {
            return false;
        }
        let (mut a_sb, mut b_sb) = (span_start(a_lines, ai), span_start(b_lines, bi));

        while ai < a_lines.len() && bi < b_lines.len() {
            let (al, bl) = (a_lines[ai], b_lines[bi]);
            if al.bottom <= bl.top {
                a_sb = al.span_end as usize;
                ai += 1;
            } else if bl.bottom <= al.top {
                b_sb = bl.span_end as usize;
                bi += 1;
            } else {
                let (a_se, b_se) = (al.span_end as usize, bl.span_end as usize);
                if spans_intersect(&a_spans[a_sb..a_se], &b_spans[b_sb..b_se]) {
                    return true;
                }
                if al.bottom <= bl.bottom { a_sb = a_se; ai += 1; }
                if bl.bottom <= al.bottom { b_sb = b_se; bi += 1; }
            }
        }
        false
    }
}

/// Union of two `StripSlot`s covering the same X-strip.
#[inline(never)]
fn union_strip_slots(a: StripSlot, b: StripSlot) -> StripSlot {
    if a.is_empty() { return b; }
    if b.is_empty() { return a; }
    if let StripSlot::Simple(ar) = a {
        if ar.contains(b.bounds()) { return a; }
    }
    if let StripSlot::Simple(br) = b {
        if br.contains(a.bounds()) { return b; }
    }
    if let (StripSlot::Simple(ar), StripSlot::Simple(br)) = (&a, &b) {
        if (ar.left == br.left && ar.right == br.right && ar.top <= br.bottom && br.top <= ar.bottom)
            || (ar.top == br.top && ar.bottom == br.bottom && ar.left <= br.right && br.left <= ar.right)
        {
            return StripSlot::Simple(ar.union(*br));
        }
    }

    let (mut al_buf, mut as_buf) = ([SpanLine::default()], [Span::default()]);
    let (mut bl_buf, mut bs_buf) = ([SpanLine::default()], [Span::default()]);
    let (a_lines, a_spans) = a.as_view(&mut al_buf, &mut as_buf);
    let (b_lines, b_spans) = b.as_view(&mut bl_buf, &mut bs_buf);

    let mut lines = Vec::with_capacity(a_lines.len() + b_lines.len());
    let mut spans = Vec::with_capacity(a_spans.len() + b_spans.len());
    let (mut ai, mut bi, mut a_sb, mut b_sb, mut cur_top) = (0usize, 0usize, 0usize, 0usize, i32::MIN);

    while ai < a_lines.len() && bi < b_lines.len() {
        let (al, bl) = (a_lines[ai], b_lines[bi]);
        let (a_top, b_top) = (cur_top.max(al.top), cur_top.max(bl.top));
        let (a_se, b_se) = (al.span_end as usize, bl.span_end as usize);

        if a_top < b_top {
            let bottom = al.bottom.min(b_top);
            append_line(&mut lines, &mut spans, a_top, bottom, &a_spans[a_sb..a_se]);
            cur_top = bottom;
            if cur_top == al.bottom { a_sb = a_se; ai += 1; }
        } else if b_top < a_top {
            let bottom = bl.bottom.min(a_top);
            append_line(&mut lines, &mut spans, b_top, bottom, &b_spans[b_sb..b_se]);
            cur_top = bottom;
            if cur_top == bl.bottom { b_sb = b_se; bi += 1; }
        } else {
            let bottom = al.bottom.min(bl.bottom);
            let mark = spans.len();
            union_line_spans(&mut spans, &a_spans[a_sb..a_se], &b_spans[b_sb..b_se]);
            commit_spans(&mut lines, &mut spans, a_top, bottom, mark);
            cur_top = bottom;
            if cur_top == al.bottom { a_sb = a_se; ai += 1; }
            if cur_top == bl.bottom { b_sb = b_se; bi += 1; }
        }
    }

    append_tail_lines(&mut lines, &mut spans, &a_lines[ai..], a_spans, a_sb, cur_top);
    append_tail_lines(&mut lines, &mut spans, &b_lines[bi..], b_spans, b_sb, cur_top);
    finalize_strip(a.bounds().union(b.bounds()), lines, spans)
}

/// Intersection of two `StripSlot`s (works for both matching and coarse-vs-fine strips).
#[inline(never)]
fn intersect_strip_slots(a: &StripSlot, b: &StripSlot) -> StripSlot {
    match (a, b) {
        (StripSlot::Empty, _) | (_, StripSlot::Empty) => return StripSlot::Empty,
        (StripSlot::Simple(ar), StripSlot::Simple(br)) => {
            return ar.intersection(*br).map_or(StripSlot::Empty, StripSlot::Simple);
        }
        (StripSlot::Simple(ar), StripSlot::Complex(bs)) if ar.contains(bs.bounds) => {
            return StripSlot::Complex(Arc::clone(bs));
        }
        (StripSlot::Complex(as_), StripSlot::Simple(br)) if br.contains(as_.bounds) => {
            return StripSlot::Complex(Arc::clone(as_));
        }
        _ => {}
    }
    if !a.bounds().intersects_with_rect(b.bounds()) {
        return StripSlot::Empty;
    }

    let (mut al_buf, mut as_buf) = ([SpanLine::default()], [Span::default()]);
    let (mut bl_buf, mut bs_buf) = ([SpanLine::default()], [Span::default()]);
    let (a_lines, a_spans) = a.as_view(&mut al_buf, &mut as_buf);
    let (b_lines, b_spans) = b.as_view(&mut bl_buf, &mut bs_buf);
    let (mut ai, mut bi) = find_intersection_start(a_lines, b_lines);
    if ai >= a_lines.len() || bi >= b_lines.len() {
        return StripSlot::Empty;
    }

    let (mut out_lines, mut out_spans) = (Vec::new(), Vec::new());
    let (mut min_l, mut max_r, mut first_top, mut last_bot) = (i32::MAX, i32::MIN, 0, 0);
    let (mut a_sb, mut b_sb, mut cur_top) = (span_start(a_lines, ai), span_start(b_lines, bi), i32::MIN);

    while ai < a_lines.len() && bi < b_lines.len() {
        let (al, bl) = (a_lines[ai], b_lines[bi]);
        let (a_top, b_top) = (cur_top.max(al.top), cur_top.max(bl.top));
        let (a_se, b_se) = (al.span_end as usize, bl.span_end as usize);

        if al.bottom <= b_top {
            a_sb = a_se;
            ai += 1;
        } else if bl.bottom <= a_top {
            b_sb = b_se;
            bi += 1;
        } else {
            let (top, bottom) = (a_top.max(b_top), al.bottom.min(bl.bottom));
            let mark = out_spans.len();
            if intersect_line_spans(&mut out_spans, &a_spans[a_sb..a_se], &b_spans[b_sb..b_se]) > 0 {
                if out_lines.is_empty() { first_top = top; }
                min_l = min_l.min(out_spans[mark].left);
                max_r = max_r.max(out_spans.last().unwrap().right);
                last_bot = bottom;
                commit_spans(&mut out_lines, &mut out_spans, top, bottom, mark);
            }
            cur_top = bottom;
            if cur_top == al.bottom { a_sb = a_se; ai += 1; }
            if cur_top == bl.bottom { b_sb = b_se; bi += 1; }
        }
    }

    if out_lines.is_empty() {
        return StripSlot::Empty;
    }
    finalize_strip(IRect::from_ltrb(min_l, first_top, max_r, last_bot), out_lines, out_spans)
}

/// 2-pass zero-division 64x64 coarse full-coverage filter for high-overdraw inputs.
/// Pass 1 stamps cells strictly inside large rects; Pass 2 filters smaller rects.
#[inline(never)]
fn coarse_cull_overdraw(input: &[IRect], bounds: IRect) -> Vec<IRect> {
    let sx = mask_shift_64((bounds.right as i64 - bounds.left as i64) as u32);
    let sy = mask_shift_64((bounds.bottom as i64 - bounds.top as i64) as u32);
    let (mx, my) = ((1u64 << sx) - 1, (1u64 << sy) - 1);
    let (min_big_w, min_big_h) = (2i64 << sx, 2i64 << sy);
    let (bl, bt) = (bounds.left as i64, bounds.top as i64);

    let mut grid = [0u64; 64];
    let mut kept = Vec::with_capacity(input.len() / 2);

    let is_covered = |grid: &[u64; 64], dl: u64, dr: u64, dt: u64, db: u64| -> bool {
        let need = bit_range((dl >> sx) as u32, ((dr + mx) >> sx) as u32);
        let (cy0, cy1) = ((dt >> sy) as usize, ((db + my) >> sy) as usize);
        grid[cy0..cy1].iter().all(|&row| (row & need) == need)
    };

    for pass_big in [true, false] {
        for &r in input {
            let (w, h) = (r.right as i64 - r.left as i64, r.bottom as i64 - r.top as i64);
            if w <= 0 || h <= 0 || (w >= min_big_w && h >= min_big_h) != pass_big {
                continue;
            }
            let (dl, dr) = ((r.left as i64 - bl) as u64, (r.right as i64 - bl) as u64);
            let (dt, db) = ((r.top as i64 - bt) as u64, (r.bottom as i64 - bt) as u64);
            if is_covered(&grid, dl, dr, dt, db) {
                continue;
            }
            kept.push(r);
            if pass_big {
                let (fx0, fx1) = (((dl + mx) >> sx) as u32, (dr >> sx) as u32);
                let (fy0, fy1) = (((dt + my) >> sy) as usize, (db >> sy) as usize);
                if fx0 < fx1 && fy0 < fy1 {
                    let stamp = bit_range(fx0, fx1);
                    for row in &mut grid[fy0..fy1] { *row |= stamp; }
                }
            }
        }
    }
    kept
}

/// Balanced O(N log K) pairwise merge of strip slots into one global slot.
fn merge_slots(slots: &[StripSlot]) -> StripSlot {
    let mut cur: Vec<StripSlot> = slots.iter().filter(|s| !s.is_empty()).cloned().collect();
    while cur.len() > 1 {
        let mut next = Vec::with_capacity(cur.len().div_ceil(2));
        let mut it = cur.into_iter();
        while let Some(a) = it.next() {
            next.push(match it.next() { Some(b) => union_strip_slots(a, b), None => a });
        }
        cur = next;
    }
    cur.pop().unwrap_or(StripSlot::Empty)
}

/// Clean-slate 100% safe Rust region implementation using fixed 256 px X-strips
/// (up to ~16,384 px wide) with a single-strip global fallback for wider scenes.
#[derive(Clone, Debug, Default)]
pub struct FastRegion {
    bounds: IRect,
    first_strip: i32,
    /// True when the region exceeds ~16,384 px wide (`strips` holds 1 global `Strip`).
    is_global: bool,
    /// Empty for empty or simple (single-rect) regions.
    strips: Vec<StripSlot>,
}

impl FastRegion {
    #[inline] pub fn new() -> Self { Self::default() }
    #[inline] pub fn bounds(&self) -> IRect { self.bounds }
    #[inline] pub fn is_empty(&self) -> bool { self.bounds.is_empty() }
    #[inline] pub fn is_complex(&self) -> bool { !self.strips.is_empty() }
    #[inline] pub fn is_simple(&self) -> bool { self.strips.is_empty() }

    #[inline]
    pub fn from_rect(rect: IRect) -> Self {
        if rect.is_empty() {
            Self::default()
        } else {
            Self { bounds: rect, first_strip: 0, is_global: false, strips: Vec::new() }
        }
    }

    #[inline]
    fn from_global(slot: StripSlot) -> Self {
        match slot {
            StripSlot::Empty => Self::default(),
            StripSlot::Simple(r) => Self::from_rect(r),
            StripSlot::Complex(sc) => Self {
                bounds: sc.bounds,
                first_strip: 0,
                is_global: true,
                strips: vec![StripSlot::Complex(sc)],
            },
        }
    }

    pub fn from_rects(unsorted_rects: &[IRect]) -> Self {
        if unsorted_rects.is_empty() {
            return Self::default();
        }

        let (mut min_l, mut min_t, mut max_r, mut max_b, mut max_t) =
            (i32::MAX, i32::MAX, i32::MIN, i32::MIN, i32::MIN);
        let (mut count, mut input_area, mut only_rect) = (0usize, 0u64, IRect::empty());

        for &r in unsorted_rects {
            if r.left < r.right && r.top < r.bottom {
                only_rect = r;
                count += 1;
                min_l = min_l.min(r.left);
                min_t = min_t.min(r.top);
                max_t = max_t.max(r.top);
                max_r = max_r.max(r.right);
                max_b = max_b.max(r.bottom);
                input_area = input_area.saturating_add(rect_area(r));
            }
        }
        if count == 0 { return Self::default(); }
        if count == 1 { return Self::from_rect(only_rect); }

        let bounds = IRect::from_ltrb(min_l, min_t, max_r, max_b);
        let bounds_area = rect_area(bounds);

        let mut sorted = if count >= 128 && input_area > bounds_area + (bounds_area >> 1) {
            coarse_cull_overdraw(unsorted_rects, bounds)
        } else if count == unsorted_rects.len() {
            unsorted_rects.to_vec()
        } else {
            unsorted_rects.iter().copied().filter(|r| !r.is_empty()).collect()
        };
        radix_sort_by_top(&mut sorted, min_t, max_t);

        let first_strip = bounds.left >> STRIP_SHIFT;
        let span_strips = ((bounds.right - 1) >> STRIP_SHIFT) as i64 - first_strip as i64 + 1;
        let mut active_scratch = Vec::with_capacity(64);

        // Single strip (<= 256 px) or wide canvas (> 16,384 px): build one unpartitioned strip.
        if span_strips <= 1 || span_strips > MAX_STRIPS as i64 {
            let slot = build_strip(&sorted, &mut active_scratch);
            if slot.area() == bounds_area {
                return Self::from_rect(bounds);
            }
            return Self {
                bounds,
                first_strip,
                is_global: span_strips > MAX_STRIPS as i64,
                strips: vec![slot],
            };
        }

        let num_strips = span_strips as usize;
        let bucket_cap = if sorted.len() >= 32 { (sorted.len() / num_strips).max(16) } else { 4 };
        let mut buckets: Vec<Vec<IRect>> = (0..num_strips).map(|_| Vec::with_capacity(bucket_cap)).collect();
        for &r in &sorted {
            let (s0, s1) = (r.left >> STRIP_SHIFT, (r.right - 1) >> STRIP_SHIFT);
            if s0 == s1 {
                buckets[(s0 - first_strip) as usize].push(r);
            } else {
                for s in s0..=s1 {
                    let (sl, sr) = strip_x_range(s);
                    buckets[(s - first_strip) as usize]
                        .push(IRect::from_ltrb(r.left.max(sl), r.top, r.right.min(sr), r.bottom));
                }
            }
        }

        let mut strips = Vec::with_capacity(num_strips);
        let mut total_area = 0u64;
        for b in &buckets {
            let slot = build_strip(b, &mut active_scratch);
            total_area += slot.area();
            strips.push(slot);
        }

        if total_area == bounds_area {
            Self::from_rect(bounds)
        } else {
            Self { bounds, first_strip, is_global: false, strips }
        }
    }

    /// Trims empty outer strips, computes tight bounds/area, and collapses to Empty/Simple.
    #[inline(never)]
    fn from_strips(first_strip: i32, mut strips: Vec<StripSlot>) -> Self {
        let Some(first_ne) = strips.iter().position(|s| !s.is_empty()) else { return Self::default() };
        let last_ne = strips.iter().rposition(|s| !s.is_empty()).unwrap();
        strips.truncate(last_ne + 1);
        if first_ne > 0 {
            strips.drain(0..first_ne);
        }
        let first_strip = first_strip + first_ne as i32;

        let (mut min_l, mut min_t, mut max_r, mut max_b, mut total_area) =
            (i32::MAX, i32::MAX, i32::MIN, i32::MIN, 0u64);
        for slot in &strips {
            let b = slot.bounds();
            if !b.is_empty() {
                min_l = min_l.min(b.left);
                min_t = min_t.min(b.top);
                max_r = max_r.max(b.right);
                max_b = max_b.max(b.bottom);
                total_area += slot.area();
            }
        }
        let bounds = IRect::from_ltrb(min_l, min_t, max_r, max_b);
        if total_area == rect_area(bounds) {
            Self::from_rect(bounds)
        } else {
            Self { bounds, first_strip, is_global: false, strips }
        }
    }

    /// World strip range `(s0, s1)` of a non-global stripped region overlapping `rect`.
    #[inline]
    fn strip_range_for(&self, rect: IRect) -> (i32, i32) {
        let s0 = (rect.left >> STRIP_SHIFT).max(self.first_strip);
        let s1 = ((rect.right - 1) >> STRIP_SHIFT).min(self.first_strip + self.strips.len() as i32 - 1);
        (s0, s1)
    }

    /// Returns this non-global region's slot at 256 px world strip `s`.
    #[inline]
    fn slot_at(&self, s: i32) -> StripSlot {
        if self.is_simple() {
            let (sl, sr) = strip_x_range(s);
            let (l, r) = (self.bounds.left.max(sl), self.bounds.right.min(sr));
            if l < r { StripSlot::Simple(IRect::from_ltrb(l, self.bounds.top, r, self.bounds.bottom)) } else { StripSlot::Empty }
        } else {
            let idx = s as i64 - self.first_strip as i64;
            if idx >= 0 && (idx as usize) < self.strips.len() { self.strips[idx as usize].clone() } else { StripSlot::Empty }
        }
    }

    /// Converts any region to a single global `StripSlot` (only used on >16k px unions).
    fn to_global_slot(&self) -> StripSlot {
        if self.is_simple() {
            StripSlot::Simple(self.bounds)
        } else if self.is_global {
            self.strips[0].clone()
        } else {
            merge_slots(&self.strips)
        }
    }

    pub fn make_union(a: &Self, b: &Self) -> Self {
        if a.is_empty() { return b.clone(); }
        if b.is_empty() { return a.clone(); }
        if a.is_simple() && a.bounds.contains(b.bounds) { return a.clone(); }
        if b.is_simple() && b.bounds.contains(a.bounds) { return b.clone(); }

        let union_bounds = a.bounds.union(b.bounds);
        let first_strip = union_bounds.left >> STRIP_SHIFT;
        let span_strips = ((union_bounds.right - 1) >> STRIP_SHIFT) as i64 - first_strip as i64 + 1;

        if a.is_global || b.is_global || span_strips > MAX_STRIPS as i64 {
            return Self::from_global(union_strip_slots(a.to_global_slot(), b.to_global_slot()));
        }

        let num_strips = span_strips as usize;
        let mut strips = Vec::with_capacity(num_strips);
        let mut total_area = 0u64;
        for offset in 0..num_strips {
            let s = first_strip + offset as i32;
            let slot = union_strip_slots(a.slot_at(s), b.slot_at(s));
            total_area += slot.area();
            strips.push(slot);
        }

        if total_area == rect_area(union_bounds) {
            Self::from_rect(union_bounds)
        } else {
            Self { bounds: union_bounds, first_strip, is_global: false, strips }
        }
    }

    pub fn make_intersection(a: &Self, b: &Self) -> Self {
        if !a.bounds.intersects_with_rect(b.bounds) {
            return Self::default();
        }
        match (a.is_simple(), b.is_simple()) {
            (true, true) => return a.bounds.intersection(b.bounds).map_or_else(Self::default, Self::from_rect),
            (true, false) | (false, true) => {
                let (rect, reg) = if a.is_simple() { (a.bounds, b) } else { (b.bounds, a) };
                if rect.contains(reg.bounds) { return reg.clone(); }
                let rect_slot = StripSlot::Simple(rect);
                if reg.is_global {
                    return Self::from_global(intersect_strip_slots(&reg.strips[0], &rect_slot));
                }
                let (s0, s1) = reg.strip_range_for(rect);
                if s0 > s1 { return Self::default(); }
                let (i0, i1) = ((s0 - reg.first_strip) as usize, (s1 - reg.first_strip) as usize);
                let strips = reg.strips[i0..=i1].iter().map(|s| intersect_strip_slots(s, &rect_slot)).collect();
                return Self::from_strips(s0, strips);
            }
            (false, false) => {}
        }

        match (a.is_global, b.is_global) {
            (true, true) => Self::from_global(intersect_strip_slots(&a.strips[0], &b.strips[0])),
            (false, true) | (true, false) => {
                let (stripped, global) = if a.is_global { (b, a) } else { (a, b) };
                let (s0, s1) = stripped.strip_range_for(global.bounds);
                if s0 > s1 { return Self::default(); }
                let (i0, i1) = ((s0 - stripped.first_strip) as usize, (s1 - stripped.first_strip) as usize);
                let strips = stripped.strips[i0..=i1]
                    .iter()
                    .map(|s| intersect_strip_slots(s, &global.strips[0]))
                    .collect();
                Self::from_strips(s0, strips)
            }
            (false, false) => {
                let s0 = a.first_strip.max(b.first_strip);
                let s1 = (a.first_strip + a.strips.len() as i32 - 1)
                    .min(b.first_strip + b.strips.len() as i32 - 1);
                if s0 > s1 { return Self::default(); }
                let a_slice = &a.strips[(s0 - a.first_strip) as usize..=(s1 - a.first_strip) as usize];
                let b_slice = &b.strips[(s0 - b.first_strip) as usize..=(s1 - b.first_strip) as usize];
                let strips = a_slice.iter().zip(b_slice).map(|(sa, sb)| intersect_strip_slots(sa, sb)).collect();
                Self::from_strips(s0, strips)
            }
        }
    }

    pub fn get_rects(&self, deband: bool) -> Vec<IRect> {
        if self.is_empty() { return Vec::new(); }
        if self.is_simple() { return vec![self.bounds]; }

        let total: usize = self.strips.iter().map(StripSlot::span_count).sum();
        if !deband {
            let mut rects = vec![IRect::empty(); total];
            let mut cursor = 0usize;
            for slot in &self.strips {
                match slot {
                    StripSlot::Empty => {}
                    StripSlot::Simple(r) => { rects[cursor] = *r; cursor += 1; }
                    StripSlot::Complex(sc) => {
                        let mut sb = 0usize;
                        for line in &sc.lines {
                            let se = line.span_end as usize;
                            for (d, sp) in rects[cursor..cursor + se - sb].iter_mut().zip(&sc.spans[sb..se]) {
                                *d = IRect::from_ltrb(sp.left, line.top, sp.right, line.bottom);
                            }
                            cursor += se - sb;
                            sb = se;
                        }
                    }
                }
            }
            return rects;
        }

        // O(N) two-pointer vertical debanding per strip (no quadratic remove/scan).
        let mut rects = Vec::with_capacity(total);
        let (mut prev, mut cur) = (Vec::<IRect>::new(), Vec::<IRect>::new());
        for slot in &self.strips {
            match slot {
                StripSlot::Empty => {}
                StripSlot::Simple(r) => rects.push(*r),
                StripSlot::Complex(sc) => {
                    prev.clear();
                    let (mut prev_bottom, mut sb) = (i32::MIN, 0usize);
                    for line in &sc.lines {
                        let se = line.span_end as usize;
                        cur.clear();
                        if line.top != prev_bottom {
                            rects.extend_from_slice(&prev);
                            prev.clear();
                        }
                        let mut pi = 0usize;
                        for sp in &sc.spans[sb..se] {
                            while pi < prev.len() && prev[pi].left < sp.left {
                                rects.push(prev[pi]);
                                pi += 1;
                            }
                            if pi < prev.len() && prev[pi].left == sp.left && prev[pi].right == sp.right {
                                cur.push(IRect::from_ltrb(sp.left, prev[pi].top, sp.right, line.bottom));
                                pi += 1;
                            } else {
                                cur.push(IRect::from_ltrb(sp.left, line.top, sp.right, line.bottom));
                            }
                        }
                        rects.extend_from_slice(&prev[pi..]);
                        std::mem::swap(&mut prev, &mut cur);
                        prev_bottom = line.bottom;
                        sb = se;
                    }
                    rects.extend_from_slice(&prev);
                }
            }
        }
        rects
    }

    #[inline]
    pub fn intersects_rect(&self, rect: IRect) -> bool {
        if !self.bounds.intersects_with_rect(rect) { return false; }
        if self.is_simple() { return true; }
        if self.is_global { return self.strips[0].intersects_rect(rect); }

        let (s0, s1) = self.strip_range_for(rect);
        let (i0, i1) = ((s0 - self.first_strip) as usize, (s1 - self.first_strip) as usize);
        self.strips[i0..=i1].iter().any(|slot| slot.intersects_rect(rect))
    }

    #[inline]
    pub fn intersects_region(&self, region: &Self) -> bool {
        if !self.bounds.intersects_with_rect(region.bounds) { return false; }
        match (self.is_simple(), region.is_simple()) {
            (true, true) => return true,
            (true, false) => return region.intersects_rect(self.bounds),
            (false, true) => return self.intersects_rect(region.bounds),
            (false, false) => {}
        }

        match (self.is_global, region.is_global) {
            (true, true) => self.strips[0].intersects_slot(&region.strips[0]),
            (false, true) | (true, false) => {
                let (stripped, global) = if self.is_global { (region, self) } else { (self, region) };
                let (s0, s1) = stripped.strip_range_for(global.bounds);
                if s0 > s1 { return false; }
                let (i0, i1) = ((s0 - stripped.first_strip) as usize, (s1 - stripped.first_strip) as usize);
                stripped.strips[i0..=i1].iter().any(|s| s.intersects_slot(&global.strips[0]))
            }
            (false, false) => {
                let s0 = self.first_strip.max(region.first_strip);
                let s1 = (self.first_strip + self.strips.len() as i32 - 1)
                    .min(region.first_strip + region.strips.len() as i32 - 1);
                if s0 > s1 { return false; }
                let a_slice = &self.strips[(s0 - self.first_strip) as usize..=(s1 - self.first_strip) as usize];
                let b_slice = &region.strips[(s0 - region.first_strip) as usize..=(s1 - region.first_strip) as usize];
                a_slice.iter().zip(b_slice).any(|(sa, sb)| sa.intersects_slot(sb))
            }
        }
    }
}
