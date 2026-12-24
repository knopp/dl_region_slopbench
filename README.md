# `dl_region_slopbench`

A cross-language benchmark comparing **Rust**, **Dart** (**Dart AOT** and **[`dartc`](https://github.com/medz/dartc)**), and **TypeScript** (**Bun JIT**, **Bun AOT**, **Node.js**, **Static Hermes**, and **Perry**) on a real-world, allocation- and integer-heavy 2D geometry workload: **2D integer region algebra** (building non-overlapping rectangle sets, boolean union/intersection, and hit-testing).

Inspired by Flutter's [`DlRegion`](https://github.com/flutter/flutter/blob/master/engine/src/flutter/display_list/geometry/dl_region.cc) (used for damage/clip regions and view slicing), preserving API but with faster implementation. Every language implements the same algorithm, runs on the exact same randomly generated rectangle inputs, and is verified against the same correctness test suite.

*(Built by yelling at neon to see how close Dart AOT and JS/TS AOT compilers can get to safe Rust on non-trivial code.)*

---

## Results (Apple M1 Max, macOS 27.4)

Total time across **40 benchmarks** (median of 3 runs per target — single-rect and region-vs-region intersection queries, union, intersection, building regions from 2,000 overlapping rectangles of varying sizes, and extracting rectangles):

| Implementation | Total (µs) | vs Rust | Geomean vs Rust | Peak Footprint | Peak RSS | Binary Size |
|---|---:|---:|---:|---:|---:|---:|
| **Rust (safe)** | **563.2** | **1.00×** | **1.00×** | **3.83 MiB** | **4.34 MiB** | **510 KB** |
| **Dart AOT (unsafe pragmas)** | **1,092.5** | **1.94×** | **1.34×** | **~25 MiB** | **~31 MiB** | **5.6 MB** |
| **Dart AOT** | **1,170.3** | **2.08×** | **1.73×** | **~25 MiB** | **~31 MiB** | **5.6 MB** |
| Bun 1.5 `--compile` (JIT) | 1,178.1 | 2.09× | 1.91× | 79.08 MiB | 123.28 MiB | 133.1 MB |
| **`dartc` v0.8.0** | **1,392.2** | **2.47×** | **2.07×** | **5.50 MiB** | **5.88 MiB** | **193 KB** |
| Bun 1.5 `--compile --aot --trim` | 1,491.0 | 2.65× | 2.55× | 82.47 MiB | 91.53 MiB | 21.0 MB |
| Node.js v26.12 (V8) | 1,530.8 | 2.72× | 2.64× | 454.56 MiB | 658.27 MiB | system |
| Static Hermes (`-typed -O`) | 6,059.7 | 10.76× | 10.57× | 28.75 MiB | 33.45 MiB | 153 KB + 5.0 MB VM |
| Static Hermes (untyped `-O`) | 13,260.4 | 23.55× | 24.62× | 53.03 MiB | 61.22 MiB | 315 KB + 5.0 MB VM |
| Perry 0.5.1665 (LLVM 22) | 17,030.9 | 30.24× | 28.65× | 177.95 MiB | 200.47 MiB | 7.1 MB |

*Memory measured via macOS `/usr/bin/time -l`: **Peak Footprint** (`phys_footprint`) is the process's actual private dirty RAM cost (heap, stack, writable/compressed pages, excluding clean shared/executable pages — what Activity Monitor reports), while **Peak RSS** also includes clean file-backed pages like the mapped binary and shared libraries. Dart AOT's nursery dynamically steps between ~14 MiB and ~26 MiB across short runs depending on GC timing; the steady-state ~25 MiB tier is reported for both Dart variants.*

### Category Breakdown (µs)

| Category | Rust (safe) | Dart AOT (unsafe) | Dart AOT | Bun JIT | `dartc` | Bun AOT | Node V8 | SHermes `-typed` | SHermes untyped | Perry |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `IntersectsSingleRect` (4) | 5.0 | 6.0 | 8.2 | 9.8 | 8.9 | 11.7 | 10.6 | 45.9 | 120.4 | 152.1 |
| `IntersectsRegion` (8) | 0.3 | 0.5 | 0.8 | 0.6 | 0.7 | 0.8 | 1.0 | 2.9 | 7.6 | 37.8 |
| `Union` (8) | 63.1 | 104.7 | 127.6 | 164.0 | 163.1 | 201.2 | 231.8 | 896.3 | 1,934.8 | 1,559.6 |
| `Intersection` (12) | 45.6 | 46.0 | 65.5 | 78.1 | 74.4 | 96.1 | 111.4 | 475.5 | 957.1 | 819.2 |
| `FromRects` (4) | 433.1 | 903.8 | 925.6 | 895.5 | 1,062.6 | 1,112.8 | 1,118.8 | 4,087.3 | 9,720.8 | 14,049.0 |
| `GetRects` (4) | 16.1 | 31.6 | 42.7 | 30.1 | 82.5 | 68.3 | 57.2 | 551.8 | 519.6 | 413.3 |

### Toolchains
- **Rust:** `rustc 1.100.0` (release, thin LTO, `#![forbid(unsafe_code)]`)
- **Dart:** `Dart SDK 3.15.0-264.0.dev` (`dart compile exe`)
- **`dartc`:** `v0.8.0` ([`medz/dartc`](https://github.com/medz/dartc), native Dart compiler written in Dart)
- **Bun:** `1.5.0` (`--compile` and `--compile --aot --trim --no-compile-function-source`)
- **Node.js:** `v26.12.1`
- **Static Hermes:** `facebook/hermes` (`static_h` branch @ `859a8ce`)
- **Perry:** `0.5.1665`

---

## Takeaways

- **Rust (safe):** The baseline at `563 µs`, `3.8 MiB` memory footprint, and a `510 KB` binary with zero `unsafe`.
- **Dart AOT:** The surprise winner among managed runtimes — standard Dart AOT lands within **1.73× geomean / 2.08× total** of safe Rust (`1,170 µs`), beating every JS/TS runtime (including JITs), using ~**`25 MiB`** steady-state peak memory (down to `14 MiB` on shorter runs) and a **`5.6 MB`** standalone binary. Adding `@pragma('vm:unsafe:no-bounds-checks')` and `@pragma('vm:unsafe:no-interrupts')` (`dart/lib/fast_region_unsafe.dart`) brings it to **`1,093 µs`** (**`1.34×` geomean** vs safe Rust, matching Rust on `Intersection` at `46.0` vs `45.6 µs`).
- **`dartc` v0.8.0:** Wildly impressive for an independent native Dart compiler written in Dart with its own assembler and linker — compiled the Dart codebase untouched in <2 seconds, passed all 12/12 tests, produced a **`193 KB`** standalone binary (smaller than Rust's `510 KB` and 29× smaller than official Dart AOT), used only **`5.50 MiB`** peak memory (4.5× leaner than official Dart AOT and right behind Rust's `3.83 MiB`), and ran at **`1,392 µs`** (**`2.07×` geomean** vs Rust) — beating Bun AOT, Node.js V8, Static Hermes, and Perry.
- **Bun 1.5 (`--compile` vs `--aot --trim`):** Bun JIT (`1,178 µs`) practically ties safe Dart AOT once scratch buffers are reused; Bun `--aot --trim` (`1,491 µs`) stays within ~26% of JIT while shrinking the standalone binary **6.3×** (`133 MB → 21 MB`).
- **Node.js (V8):** Strong throughput (`1,531 µs`, catching up to Bun AOT once scratch buffers are reused), but V8's GC trades RAM aggressively in tight allocation loops, peaking at **`455 MiB` footprint / `658 MiB` RSS**.
- **Static Hermes (`-typed -O`):** Reusing scratch buffers cut time by **36%** (`9,525 → 6,060 µs`, now 2.2× faster than untyped) with a compact **`28.8 MiB`** footprint and tiny executable (`153 KB` + `5 MB` VM). Array-heavy loops still lag behind because `-typed` doesn't support typed `Int32Array` yet and every array read/write currently goes through an out-of-line runtime call instead of inline indexing.
- **Perry:** Compiles TypeScript via LLVM into a `7.1 MB` binary, but trails even untyped Static Hermes on both speed (`17.0 ms`) and memory (`178 MiB` footprint).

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
python3 scripts/run_benchmarks.py --only rust,dart-unsafe,dart,bun-jit,bun-aot,node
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
