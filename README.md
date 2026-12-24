# `dl_region_slopbench`

A cross-language benchmark comparing **Rust**, **Dart AOT**, and **TypeScript** (**Bun JIT**, **Bun AOT**, **Node.js**, **Static Hermes**, and **Perry**) on a real-world, allocation- and integer-heavy 2D geometry workload: **2D integer region algebra** (building non-overlapping rectangle sets, boolean union/intersection, and hit-testing).

Inspired by Flutter's [`DlRegion`](https://github.com/flutter/flutter/blob/master/engine/src/flutter/display_list/geometry/dl_region.cc) (used for damage/clip regions and view slicing), preserving API but with faster implementation. Every language implements the same algorithm, runs on the exact same randomly generated rectangle inputs, and is verified against the same correctness test suite.

*(Built by yelling at neon to see how close Dart AOT and JS/TS AOT compilers can get to safe Rust on non-trivial code.)*

---

## Results (Apple M1 Max, macOS 27.4)

Total time across **40 benchmarks** (single-rect and region-vs-region intersection queries, union, intersection, building regions from 2,000 overlapping rectangles of varying sizes, and extracting rectangles):

| Implementation | Total (µs) | vs Rust | Geomean vs Rust | Peak Footprint | Peak RSS | Binary Size |
|---|---:|---:|---:|---:|---:|---:|
| **Rust (safe)** | **575.6** | **1.00×** | **1.00×** | **3.84 MiB** | **4.36 MiB** | **510 KB** |
| **Dart AOT** | **1,211.8** | **2.11×** | **1.80×** | **13.75 MiB** | **19.22 MiB** | **5.6 MB** |
| Bun 1.5 `--compile` (JIT) | 1,378.9 | 2.40× | 2.19× | 82.50 MiB | 119.19 MiB | 133.1 MB |
| Bun 1.5 `--compile --aot --trim` | 1,594.7 | 2.77× | 2.75× | 85.67 MiB | 97.02 MiB | 21.0 MB |
| Node.js v26.12 (V8) | 1,910.2 | 3.32× | 3.70× | 536.19 MiB | 652.55 MiB | system |
| Static Hermes (`-typed -O`) | 9,524.8 | 16.55× | 14.97× | 28.69 MiB | 33.41 MiB | 153 KB + 5.0 MB VM |
| Static Hermes (untyped `-O`) | 14,348.0 | 24.93× | 26.11× | 52.02 MiB | 64.47 MiB | 315 KB + 5.0 MB VM |
| Perry 0.5.1665 (LLVM 22) | 17,703.4 | 30.75× | 31.33× | 187.05 MiB | 200.09 MiB | 7.1 MB |

*Memory measured via macOS `/usr/bin/time -l`: **Peak Footprint** (`phys_footprint`) is the process's actual private dirty RAM cost (heap, stack, writable/compressed pages, excluding clean shared/executable pages — what Activity Monitor reports), while **Peak RSS** also includes clean file-backed pages like the mapped binary and shared libraries.*

### Category Breakdown (µs)

| Category | Rust (safe) | Dart AOT | Bun JIT | Bun AOT | Node V8 | SHermes `-typed` | SHermes untyped | Perry |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `IntersectsSingleRect` (4) | 4.9 | 7.2 | 9.8 | 11.6 | 10.3 | 42.6 | 120.1 | 156.5 |
| `IntersectsRegion` (8) | 0.3 | 0.7 | 0.6 | 0.8 | 0.9 | 2.7 | 7.5 | 37.8 |
| `Union` (8) | 61.4 | 136.9 | 206.9 | 225.2 | 297.9 | 1,588.8 | 2,218.3 | 1,710.8 |
| `Intersection` (12) | 47.4 | 68.3 | 95.9 | 110.8 | 172.3 | 748.1 | 1,089.1 | 889.7 |
| `FromRects` (4) | 445.7 | 955.6 | 1,034.2 | 1,177.9 | 1,373.1 | 6,593.7 | 10,395.8 | 14,499.6 |
| `GetRects` (4) | 15.8 | 43.1 | 31.6 | 68.3 | 55.6 | 548.8 | 517.1 | 408.9 |

### Toolchains
- **Rust:** `rustc 1.100.0` (release, thin LTO, `#![forbid(unsafe_code)]`)
- **Dart:** `Dart SDK 3.15.0-264.0.dev` (`dart compile exe`)
- **Bun:** `1.5.0` (`--compile` and `--compile --aot --trim --no-compile-function-source`)
- **Node.js:** `v26.12.1`
- **Static Hermes:** `facebook/hermes` (`static_h` branch @ `859a8ce`)
- **Perry:** `0.5.1665`

---

## Takeaways

- **Rust (safe):** The baseline at `576 µs`, `3.8 MiB` memory footprint, and a `510 KB` binary with zero `unsafe`.
- **Dart AOT:** The surprise winner among managed runtimes — within **1.8×–2.1×** of safe Rust, faster than every JS/TS runtime (including JITs), using only **`13.8 MiB`** peak memory and a **`5.6 MB`** standalone binary.
- **Bun 1.5 (`--aot --trim`):** The only JS/TS AOT compiler that stays close to JIT speed (`1,595 µs` vs `1,379 µs`, ~15% slower) while shrinking the standalone binary **6.3×** (`133 MB → 21 MB`).
- **Node.js (V8):** Solid throughput (`1,910 µs`), but V8's GC trades RAM aggressively in tight allocation loops, peaking at **`536 MiB` footprint / `653 MiB` RSS**.
- **Static Hermes (`-typed -O`):** Great memory footprint (`28.7 MiB`) and tiny executable (`153 KB` + `5 MB` VM), and typed mode speeds up query paths 2.7× over untyped. Array-heavy loops lag behind because `-typed` doesn't support typed `Int32Array` yet and every array read/write currently goes through an out-of-line runtime call instead of inline indexing.
- **Perry:** Compiles TypeScript via LLVM into a `7.1 MB` binary, but trails even untyped Static Hermes on both speed (`17.7 ms`) and memory (`187 MiB` footprint).

---

## What the Algorithm Does

Instead of slicing the entire canvas into one global list of horizontal bands (where a rectangle on the left chops up unrelated rectangles on the right), `FastRegion` partitions space into vertical **256 px X-strips** (falling back to a single strip for scenes wider than ~16,384 px):

- Empty and single-rectangle regions allocate nothing on the heap, and operations collapse back to a single rectangle automatically when exact covered area equals the bounding box.
- Unchanged strips are shared by reference across unions and intersections without copying.
- Construction uses a coarse overdraw grid to discard hidden rectangles early, radix/insertion sorting, and a sweep-line builder; queries reject vertical misses using a 64-bit Y-occupancy bitmask.

---

## Repository Layout

```text
.
├── rust/       # Safe Rust implementation, tests, and standalone benchmark
├── dart/       # Dart implementation, tests, and standalone benchmark
├── ts/         # Zero-dependency TypeScript implementation, tests, and benchmark
└── scripts/
    ├── gen_shermes.py      # Generates Flow-typed & untyped Static Hermes sources
    └── run_benchmarks.py   # Builds, tests, benchmarks, and measures memory across all runtimes
```

---

## Running

Clone the repo and run all available runtimes (uninstalled ones are skipped automatically):

```bash
git clone https://github.com/knopp/dl_region_slopbench.git
cd dl_region_slopbench
python3 scripts/run_benchmarks.py
```

Run a subset:

```bash
python3 scripts/run_benchmarks.py --only rust,dart,bun-jit,bun-aot,node
```

Include Static Hermes by pointing to your `shermes` binary:

```bash
SHERMES=/path/to/hermes_static/build_release/bin/shermes \
  python3 scripts/run_benchmarks.py --only shermes-typed,shermes-untyped
```

### Individual Runtimes

```bash
# Rust
cd rust && cargo test --release && cargo run --release --bin bench

# Dart AOT
cd dart && dart run test/fast_region_test.dart && dart compile exe bin/bench.dart -o ../build/dl_region_dart_bench && ../build/dl_region_dart_bench

# TypeScript (Bun / Node)
bun ts/fast_region_test.ts && bun ts/bench.ts
node ts/fast_region_test.ts && node ts/bench.ts
```
