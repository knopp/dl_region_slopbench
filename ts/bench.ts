import { FastRegion, IRect } from './fast_region.ts';

// Exact MT19937 PRNG matching C++ `std::mt19937` seeded with `std::seed_seq{2, 1, 3}`.
class Mt19937 {
  private readonly mt: Uint32Array;
  private index: number;

  constructor(seeds: number[]) {
    const n = 624;
    const t = 11;
    const p = 306;
    const q = p + t;
    const s = seeds.length;
    const state = new Uint32Array(n);
    state.fill(0x8b8b8b8b);

    const t1 = (x: number): number => Math.imul(x ^ (x >>> 27), 1664525) >>> 0;
    const t2 = (x: number): number => Math.imul(x ^ (x >>> 27), 1566083941) >>> 0;

    const m = s + 1 > n ? s + 1 : n;
    for (let k = 0; k < m; k++) {
      const km1 = k === 0 ? n - 1 : (k - 1) % n;
      const r1 = t1((state[k % n] ^ state[(k + p) % n] ^ state[km1]) >>> 0);
      const add = k === 0 ? s : k <= s ? (k % n) + seeds[k - 1] : k % n;
      const r2 = (r1 + add) >>> 0;
      state[(k + p) % n] = (state[(k + p) % n] + r1) >>> 0;
      state[(k + q) % n] = (state[(k + q) % n] + r2) >>> 0;
      state[k % n] = r2;
    }
    for (let k = m; k < m + n; k++) {
      const km1 = (k - 1) % n;
      const r3 = t2((state[k % n] + state[(k + p) % n] + state[km1]) >>> 0);
      const r4 = (r3 - (k % n)) >>> 0;
      state[(k + p) % n] = (state[(k + p) % n] ^ r3) >>> 0;
      state[(k + q) % n] = (state[(k + q) % n] ^ r4) >>> 0;
      state[k % n] = r4;
    }
    this.mt = state;
    this.index = 624;
  }

  nextU32(): number {
    if (this.index >= 624) this.twist();
    let y = this.mt[this.index++];
    y ^= y >>> 11;
    y ^= (y << 7) & 0x9d2c5680;
    y ^= (y << 15) & 0xefc60000;
    y ^= y >>> 18;
    return y >>> 0;
  }

  private twist(): void {
    const mt = this.mt;
    for (let i = 0; i < 624; i++) {
      const y = (mt[i] & 0x80000000) | (mt[(i + 1) % 624] & 0x7fffffff);
      mt[i] = (mt[(i + 397) % 624] ^ (y >>> 1) ^ ((y & 1) !== 0 ? 0x9908b0df : 0)) >>> 0;
    }
    this.index = 0;
  }

  nextRange(lo: number, hi: number): number {
    const span = hi - lo + 1;
    return lo + (this.nextU32() % span);
  }
}

function generateFlatRects(
  rng: Mt19937,
  bounds: IRect,
  numRects: number,
  maxSize: number,
): Int32Array {
  const maxX = maxSize < bounds.width ? maxSize : bounds.width;
  const maxY = maxSize < bounds.height ? maxSize : bounds.height;
  const out = new Int32Array(numRects << 2);
  for (let i = 0; i < numRects; i++) {
    const x = rng.nextRange(bounds.left, bounds.right - maxX);
    const y = rng.nextRange(bounds.top, bounds.bottom - maxY);
    const w = rng.nextRange(1, maxX);
    const h = rng.nextRange(1, maxY);
    const k = i << 2;
    out[k] = x;
    out[k + 1] = y;
    out[k + 2] = x + w;
    out[k + 3] = y + h;
  }
  return out;
}

function randomSubRect(rng: Mt19937, rect: IRect, sizeFactor: number): IRect {
  const w = (rect.width * sizeFactor) | 0;
  const h = (rect.height * sizeFactor) | 0;
  const x = rng.nextRange(0, rect.width - w);
  const y = rng.nextRange(0, rect.height - h);
  return new IRect(rect.left + x, rect.top + y, rect.left + x + w, rect.top + y + h);
}

let sink: unknown = null;

function measureNs(fn: () => void, minTimeMs: number = 200): number {
  for (let i = 0; i < 5; i++) fn();
  let iters = 1;
  while (true) {
    const t0 = performance.now();
    for (let i = 0; i < iters; i++) fn();
    const elapsedMs = performance.now() - t0;
    if (elapsedMs >= minTimeMs) {
      return (elapsedMs * 1e6) / iters;
    }
    if (elapsedMs < 1.0) {
      iters *= 10;
    } else {
      const next = Math.ceil((iters * (minTimeMs * 1.2)) / elapsedMs);
      iters = next > iters ? next : iters * 2;
    }
  }
}

interface BenchResult {
  name: string;
  cpu_time: number;
  time_unit: string;
}

const results: BenchResult[] = [];
const sizes: Array<[string, number]> = [
  ['Tiny', 30],
  ['Small', 100],
  ['Medium', 400],
  ['Large', 1500],
];

function bench(name: string, unit: string, fn: () => void): void {
  const ns = measureNs(fn);
  const val = unit === 'ns' ? ns : ns / 1000.0;
  results.push({ name: 'BM_TSFast_' + name, cpu_time: val, time_unit: unit });
  const valStr = unit === 'ns' ? val.toFixed(1) + ' ns' : val.toFixed(2) + ' us';
  console.log(('BM_TSFast_' + name).padEnd(50) + valStr.padStart(14));
}

// 1. IntersectsSingleRect
for (let si = 0; si < sizes.length; si++) {
  const label = sizes[si][0];
  const maxSize = sizes[si][1];
  const rng = new Mt19937([2, 1, 3]);
  const init = new Int32Array(500 * 4);
  for (let i = 0; i < 500; i++) {
    const x = rng.nextRange(0, 4000);
    const y = rng.nextRange(0, 4000);
    const w = rng.nextRange(1, maxSize);
    const h = rng.nextRange(1, maxSize);
    const k = i << 2;
    init[k] = x;
    init[k + 1] = y;
    init[k + 2] = x + w;
    init[k + 3] = y + h;
  }
  const region = FastRegion.fromFlatRects(init);
  const queries = new Int32Array(100 * 4);
  for (let i = 0; i < 100; i++) {
    const x = rng.nextRange(0, 4000);
    const y = rng.nextRange(0, 4000);
    const w = rng.nextRange(1, maxSize);
    const h = rng.nextRange(1, maxSize);
    const k = i << 2;
    queries[k] = x;
    queries[k + 1] = y;
    queries[k + 2] = x + w;
    queries[k + 3] = y + h;
  }
  bench('IntersectsSingleRect/' + label, 'ns', () => {
    let hits = 0;
    for (let k = 0; k < 400; k += 4) {
      if (region.intersectsLTRB(queries[k], queries[k + 1], queries[k + 2], queries[k + 3])) {
        hits++;
      }
    }
    sink = hits;
  });
}

// 2. IntersectsRegion
const factors: Array<[string, number]> = [
  ['', 1.0],
  ['Asymmetric', 0.3],
];
for (let fi = 0; fi < factors.length; fi++) {
  const suffix = factors[fi][0];
  const factor = factors[fi][1];
  for (let si = 0; si < sizes.length; si++) {
    const label = sizes[si][0];
    const maxSize = sizes[si][1];
    const rng = new Mt19937([2, 1, 3]);
    const bounds1 = new IRect(0, 0, 4000, 4000);
    const bounds2 = randomSubRect(rng, bounds1, factor);
    const r1 = FastRegion.fromFlatRects(generateFlatRects(rng, bounds1, 500, maxSize));
    const r2 = FastRegion.fromFlatRects(
      generateFlatRects(rng, bounds2, (500 * factor) | 0, maxSize),
    );
    bench('IntersectsRegion/' + label + suffix, 'ns', () => {
      sink = r1.intersectsRegion(r2);
    });
  }
}

// 3. Union & Intersection
for (let opIdx = 0; opIdx < 2; opIdx++) {
  const isUnion = opIdx === 0;
  const opName = isUnion ? 'Union' : 'Intersection';
  for (let fi = 0; fi < factors.length; fi++) {
    const suffix = factors[fi][0];
    const factor = factors[fi][1];
    for (let si = 0; si < sizes.length; si++) {
      const label = sizes[si][0];
      const maxSize = sizes[si][1];
      const rng = new Mt19937([2, 1, 3]);
      const bounds1 = new IRect(0, 0, 4000, 4000);
      const bounds2 = randomSubRect(rng, bounds1, factor);
      const r1 = FastRegion.fromFlatRects(generateFlatRects(rng, bounds1, 500, maxSize));
      const r2 = FastRegion.fromFlatRects(
        generateFlatRects(rng, bounds2, (500 * factor) | 0, maxSize),
      );
      bench('Operation/' + opName + '_' + label + suffix, 'us', () => {
        sink = isUnion ? FastRegion.makeUnion(r1, r2) : FastRegion.makeIntersection(r1, r2);
      });
    }
  }
  if (!isUnion) {
    for (let si = 0; si < sizes.length; si++) {
      const label = sizes[si][0];
      const maxSize = sizes[si][1];
      const rng = new Mt19937([2, 1, 3]);
      const bounds1 = new IRect(0, 0, 4000, 4000);
      const bounds2 = randomSubRect(rng, bounds1, 1.0);
      const r1 = FastRegion.fromFlatRects(generateFlatRects(rng, bounds1, 500, maxSize));
      const r2 = FastRegion.fromFlatRects(generateFlatRects(rng, bounds2, 1, maxSize));
      bench('Operation/Intersection_SingleRect_' + label, 'us', () => {
        sink = FastRegion.makeIntersection(r1, r2);
      });
    }
  }
}

// 4. FromRects
for (let si = 0; si < sizes.length; si++) {
  const label = sizes[si][0];
  const maxSize = sizes[si][1];
  const rng = new Mt19937([2, 1, 3]);
  const rects = new Int32Array(2000 * 4);
  for (let i = 0; i < 2000; i++) {
    const x = rng.nextRange(0, 4000);
    const y = rng.nextRange(0, 4000);
    const w = rng.nextRange(1, maxSize);
    const h = rng.nextRange(1, maxSize);
    const k = i << 2;
    rects[k] = x;
    rects[k + 1] = y;
    rects[k + 2] = x + w;
    rects[k + 3] = y + h;
  }
  bench('FromRects/' + label, 'us', () => {
    sink = FastRegion.fromFlatRects(rects);
  });
}

// 5. GetRects (flat + boxed)
for (let si = 0; si < sizes.length; si++) {
  const label = sizes[si][0];
  const maxSize = sizes[si][1];
  const rng = new Mt19937([2, 1, 3]);
  const rects = new Int32Array(2000 * 4);
  for (let i = 0; i < 2000; i++) {
    const x = rng.nextRange(0, 4000);
    const y = rng.nextRange(0, 4000);
    const w = rng.nextRange(1, maxSize);
    const h = rng.nextRange(1, maxSize);
    const k = i << 2;
    rects[k] = x;
    rects[k + 1] = y;
    rects[k + 2] = x + w;
    rects[k + 3] = y + h;
  }
  const region = FastRegion.fromFlatRects(rects);
  bench('GetRects/' + label, 'us', () => {
    sink = region.getFlatRects(false);
  });
  bench('GetRectsBoxed/' + label, 'us', () => {
    sink = region.getRects(false);
  });
}

let totalUs = 0;
for (let i = 0; i < results.length; i++) {
  if (results[i].name.indexOf('GetRectsBoxed/') >= 0) continue;
  totalUs += results[i].time_unit === 'ns' ? results[i].cpu_time / 1000.0 : results[i].cpu_time;
}
console.log('TOTAL_40_US: ' + totalUs.toFixed(2));
console.log('JSON_BEGIN');
console.log(JSON.stringify({ benchmarks: results }));
console.log('JSON_END');
if (sink === '__never__') console.log(sink);
