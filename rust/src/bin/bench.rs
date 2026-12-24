#![forbid(unsafe_code)]

use std::fs;
use std::hint::black_box;
use std::time::{Duration, Instant};

use dl_region_rust::{FastRegion, IRect};

/// Exact MT19937 PRNG seeded identically to `std::seed_seq{2, 1, 3}`,
/// bit-for-bit identical to the Dart and TypeScript benchmark harnesses.
struct Mt19937 {
    mt: [u32; 624],
    index: usize,
}

impl Mt19937 {
    fn seed_seq(seeds: &[u32]) -> Self {
        const N: usize = 624;
        const T: usize = 11;
        const P: usize = (N - T) / 2; // 306
        const Q: usize = P + T; // 317

        let s = seeds.len();
        let mut state = [0x8b8b_8b8bu32; N];
        let t1 = |x: u32| (x ^ (x >> 27)).wrapping_mul(1_664_525);
        let t2 = |x: u32| (x ^ (x >> 27)).wrapping_mul(1_566_083_941);

        let m = (s + 1).max(N);
        for k in 0..m {
            let km1 = if k == 0 { N - 1 } else { (k - 1) % N };
            let r1 = t1(state[k % N] ^ state[(k + P) % N] ^ state[km1]);
            let add = if k == 0 {
                s as u32
            } else if k <= s {
                (k % N) as u32 + seeds[k - 1]
            } else {
                (k % N) as u32
            };
            let r2 = r1.wrapping_add(add);
            state[(k + P) % N] = state[(k + P) % N].wrapping_add(r1);
            state[(k + Q) % N] = state[(k + Q) % N].wrapping_add(r2);
            state[k % N] = r2;
        }
        for k in m..(m + N) {
            let km1 = (k - 1) % N;
            let r3 = t2(
                state[k % N]
                    .wrapping_add(state[(k + P) % N])
                    .wrapping_add(state[km1]),
            );
            let r4 = r3.wrapping_sub((k % N) as u32);
            state[(k + P) % N] ^= r3;
            state[(k + Q) % N] ^= r4;
            state[k % N] = r4;
        }
        Self {
            mt: state,
            index: N,
        }
    }

    fn twist(&mut self) {
        for i in 0..624 {
            let y = (self.mt[i] & 0x8000_0000) | (self.mt[(i + 1) % 624] & 0x7fff_ffff);
            self.mt[i] = self.mt[(i + 397) % 624] ^ (y >> 1);
            if (y & 1) != 0 {
                self.mt[i] ^= 0x9908_b0df;
            }
        }
        self.index = 0;
    }

    fn next_u32(&mut self) -> u32 {
        if self.index >= 624 {
            self.twist();
        }
        let mut y = self.mt[self.index];
        self.index += 1;
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c_5680;
        y ^= (y << 15) & 0xefc6_0000;
        y ^= y >> 18;
        y
    }

    fn next_range(&mut self, lo: i32, hi: i32) -> i32 {
        let span = (hi - lo + 1) as u32;
        lo + (self.next_u32() % span) as i32
    }
}

fn generate_rects(rng: &mut Mt19937, bounds: IRect, num_rects: usize, max_size: i32) -> Vec<IRect> {
    let max_x = max_size.min(bounds.width());
    let max_y = max_size.min(bounds.height());
    let mut out = Vec::with_capacity(num_rects);
    for _ in 0..num_rects {
        let x = rng.next_range(bounds.left, bounds.right - max_x);
        let y = rng.next_range(bounds.top, bounds.bottom - max_y);
        let w = rng.next_range(1, max_x);
        let h = rng.next_range(1, max_y);
        out.push(IRect::from_xywh(x, y, w, h));
    }
    out
}

fn random_sub_rect(rng: &mut Mt19937, rect: IRect, size_factor: f64) -> IRect {
    let w = (rect.width() as f64 * size_factor) as i32;
    let h = (rect.height() as f64 * size_factor) as i32;
    let x = rng.next_range(0, rect.width() - w);
    let y = rng.next_range(0, rect.height() - h);
    IRect::from_xywh(rect.left + x, rect.top + y, w, h)
}

fn measure_ns<F: FnMut()>(mut f: F, min_time_ms: u64) -> f64 {
    for _ in 0..5 {
        f();
    }
    let min_dur = Duration::from_millis(min_time_ms);
    let mut iters: u64 = 1;
    loop {
        let t0 = Instant::now();
        for _ in 0..iters {
            f();
        }
        let elapsed = t0.elapsed();
        if elapsed >= min_dur {
            return elapsed.as_nanos() as f64 / iters as f64;
        }
        let elapsed_ms = elapsed.as_secs_f64() * 1000.0;
        if elapsed_ms < 1.0 {
            iters = iters.saturating_mul(10);
        } else {
            let next = ((iters as f64) * (min_time_ms as f64 * 1.2) / elapsed_ms).ceil() as u64;
            iters = if next > iters { next } else { iters * 2 };
        }
    }
}

struct BenchResult {
    name: String,
    cpu_time: f64,
    time_unit: &'static str,
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut out_path: Option<String> = None;
    let mut i = 1;
    while i < args.len() {
        if args[i] == "--out" && i + 1 < args.len() {
            out_path = Some(args[i + 1].clone());
            i += 2;
        } else {
            i += 1;
        }
    }

    let mut results: Vec<BenchResult> = Vec::with_capacity(40);
    let mut bench = |name: &str, unit: &'static str, f: &mut dyn FnMut()| {
        let ns = measure_ns(f, 200);
        let val = if unit == "ns" { ns } else { ns / 1000.0 };
        let full_name = format!("BM_RustFast_{name}");
        if unit == "ns" {
            println!("{full_name:<50}{:>11.1} ns", val);
        } else {
            println!("{full_name:<50}{:>11.2} us", val);
        }
        results.push(BenchResult {
            name: full_name,
            cpu_time: val,
            time_unit: unit,
        });
    };

    let sizes: [(&str, i32); 4] = [
        ("Tiny", 30),
        ("Small", 100),
        ("Medium", 400),
        ("Large", 1500),
    ];

    // 1. IntersectsSingleRect (500 rects in 0..4000, 100 query rects)
    for &(label, max_size) in &sizes {
        let mut rng = Mt19937::seed_seq(&[2, 1, 3]);
        let mut init = Vec::with_capacity(500);
        for _ in 0..500 {
            let x = rng.next_range(0, 4000);
            let y = rng.next_range(0, 4000);
            let w = rng.next_range(1, max_size);
            let h = rng.next_range(1, max_size);
            init.push(IRect::from_xywh(x, y, w, h));
        }
        let region = FastRegion::from_rects(&init);
        let mut queries = Vec::with_capacity(100);
        for _ in 0..100 {
            let x = rng.next_range(0, 4000);
            let y = rng.next_range(0, 4000);
            let w = rng.next_range(1, max_size);
            let h = rng.next_range(1, max_size);
            queries.push(IRect::from_xywh(x, y, w, h));
        }
        bench(&format!("IntersectsSingleRect/{label}"), "ns", &mut || {
            let mut hits = 0u32;
            for &q in black_box(&queries) {
                if region.intersects_rect(q) {
                    hits += 1;
                }
            }
            black_box(hits);
        });
    }

    // 2. IntersectsRegion (1.0 and 0.3 asymmetric)
    for &(suffix, factor) in &[("", 1.0f64), ("Asymmetric", 0.3f64)] {
        for &(label, max_size) in &sizes {
            let mut rng = Mt19937::seed_seq(&[2, 1, 3]);
            let bounds1 = IRect::from_xywh(0, 0, 4000, 4000);
            let bounds2 = random_sub_rect(&mut rng, bounds1, factor);
            let r1 = FastRegion::from_rects(&generate_rects(&mut rng, bounds1, 500, max_size));
            let r2 = FastRegion::from_rects(&generate_rects(
                &mut rng,
                bounds2,
                (500.0 * factor) as usize,
                max_size,
            ));
            bench(&format!("IntersectsRegion/{label}{suffix}"), "ns", &mut || {
                black_box(black_box(&r1).intersects_region(black_box(&r2)));
            });
        }
    }

    // 3. Operation: Union & Intersection (full, asymmetric, single-rect)
    for &(op_name, is_union) in &[("Union", true), ("Intersection", false)] {
        for &(suffix, factor) in &[("", 1.0f64), ("Asymmetric", 0.3f64)] {
            for &(label, max_size) in &sizes {
                let mut rng = Mt19937::seed_seq(&[2, 1, 3]);
                let bounds1 = IRect::from_xywh(0, 0, 4000, 4000);
                let bounds2 = random_sub_rect(&mut rng, bounds1, factor);
                let r1 = FastRegion::from_rects(&generate_rects(&mut rng, bounds1, 500, max_size));
                let r2 = FastRegion::from_rects(&generate_rects(
                    &mut rng,
                    bounds2,
                    (500.0 * factor) as usize,
                    max_size,
                ));
                bench(
                    &format!("Operation/{op_name}_{label}{suffix}"),
                    "us",
                    &mut || {
                        if is_union {
                            black_box(FastRegion::make_union(black_box(&r1), black_box(&r2)));
                        } else {
                            black_box(FastRegion::make_intersection(
                                black_box(&r1),
                                black_box(&r2),
                            ));
                        }
                    },
                );
            }
        }
        if !is_union {
            for &(label, max_size) in &sizes {
                let mut rng = Mt19937::seed_seq(&[2, 1, 3]);
                let bounds1 = IRect::from_xywh(0, 0, 4000, 4000);
                let bounds2 = random_sub_rect(&mut rng, bounds1, 1.0);
                let r1 = FastRegion::from_rects(&generate_rects(&mut rng, bounds1, 500, max_size));
                let r2 = FastRegion::from_rects(&generate_rects(&mut rng, bounds2, 1, max_size));
                bench(
                    &format!("Operation/Intersection_SingleRect_{label}"),
                    "us",
                    &mut || {
                        black_box(FastRegion::make_intersection(
                            black_box(&r1),
                            black_box(&r2),
                        ));
                    },
                );
            }
        }
    }

    // 4. FromRects (2000 rects in 0..4000)
    for &(label, max_size) in &sizes {
        let mut rng = Mt19937::seed_seq(&[2, 1, 3]);
        let mut rects = Vec::with_capacity(2000);
        for _ in 0..2000 {
            let x = rng.next_range(0, 4000);
            let y = rng.next_range(0, 4000);
            let w = rng.next_range(1, max_size);
            let h = rng.next_range(1, max_size);
            rects.push(IRect::from_xywh(x, y, w, h));
        }
        bench(&format!("FromRects/{label}"), "us", &mut || {
            black_box(FastRegion::from_rects(black_box(&rects)));
        });
    }

    // 5. GetRects (deband = false)
    for &(label, max_size) in &sizes {
        let mut rng = Mt19937::seed_seq(&[2, 1, 3]);
        let mut rects = Vec::with_capacity(2000);
        for _ in 0..2000 {
            let x = rng.next_range(0, 4000);
            let y = rng.next_range(0, 4000);
            let w = rng.next_range(1, max_size);
            let h = rng.next_range(1, max_size);
            rects.push(IRect::from_xywh(x, y, w, h));
        }
        let region = FastRegion::from_rects(&rects);
        bench(&format!("GetRects/{label}"), "us", &mut || {
            black_box(black_box(&region).get_rects(false));
        });
    }

    let mut total_us = 0.0;
    let mut json_entries = Vec::with_capacity(results.len());
    for r in &results {
        total_us += if r.time_unit == "ns" {
            r.cpu_time / 1000.0
        } else {
            r.cpu_time
        };
        json_entries.push(format!(
            "{{\"name\":\"{}\",\"cpu_time\":{},\"time_unit\":\"{}\"}}",
            r.name, r.cpu_time, r.time_unit
        ));
    }
    let json_str = format!("{{\"benchmarks\":[{}]}}", json_entries.join(","));
    println!("TOTAL_40_US: {:.2}", total_us);
    println!("JSON_BEGIN");
    println!("{json_str}");
    println!("JSON_END");

    if let Some(path) = out_path {
        fs::write(&path, &json_str).expect("failed to write JSON output");
    }
}
