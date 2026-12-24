// Clean-slate TypeScript implementation of `DlRegion` using flat `Int32Array`
// storage and fixed 256 px vertical X-strips (`FastRegion` algorithm).
//
// Designed with zero Node/runtime imports and pure 32-bit bitwise math (no
// BigInt) so it compiles cleanly under Bun, Node, Deno, Perry, and ts-aot.

const STRIP_SHIFT = 8;
const MAX_STRIPS = 64;
const BINARY_SEARCH_THRESHOLD = 10;
const MIN_I32 = -2147483648;
const MAX_I32 = 2147483647;

export class IRect {
  readonly left: number;
  readonly top: number;
  readonly right: number;
  readonly bottom: number;

  constructor(left: number, top: number, right: number, bottom: number) {
    this.left = left | 0;
    this.top = top | 0;
    this.right = right | 0;
    this.bottom = bottom | 0;
  }

  static readonly empty: IRect = new IRect(0, 0, 0, 0);

  static fromXYWH(x: number, y: number, w: number, h: number): IRect {
    return new IRect(x, y, x + w, y + h);
  }

  get width(): number {
    return this.right - this.left;
  }

  get height(): number {
    return this.bottom - this.top;
  }

  get isEmpty(): boolean {
    return this.left >= this.right || this.top >= this.bottom;
  }

  get area(): number {
    return this.isEmpty ? 0 : (this.right - this.left) * (this.bottom - this.top);
  }

  contains(o: IRect): boolean {
    return (
      !this.isEmpty &&
      !o.isEmpty &&
      this.left <= o.left &&
      this.top <= o.top &&
      this.right >= o.right &&
      this.bottom >= o.bottom
    );
  }

  intersectsWithRect(o: IRect): boolean {
    return (
      !this.isEmpty &&
      !o.isEmpty &&
      this.left < o.right &&
      o.left < this.right &&
      this.top < o.bottom &&
      o.top < this.bottom
    );
  }

  intersectsLTRB(l: number, t: number, r: number, b: number): boolean {
    return (
      !this.isEmpty &&
      l < r &&
      t < b &&
      this.left < r &&
      l < this.right &&
      this.top < b &&
      t < this.bottom
    );
  }

  union(o: IRect): IRect {
    if (this.isEmpty) return o;
    if (o.isEmpty) return this;
    return new IRect(
      this.left < o.left ? this.left : o.left,
      this.top < o.top ? this.top : o.top,
      this.right > o.right ? this.right : o.right,
      this.bottom > o.bottom ? this.bottom : o.bottom,
    );
  }

  intersection(o: IRect): IRect | null {
    const l = this.left > o.left ? this.left : o.left;
    const t = this.top > o.top ? this.top : o.top;
    const r = this.right < o.right ? this.right : o.right;
    const b = this.bottom < o.bottom ? this.bottom : o.bottom;
    return l < r && t < b ? new IRect(l, t, r, b) : null;
  }

  equals(o: IRect): boolean {
    return (
      this.left === o.left &&
      this.top === o.top &&
      this.right === o.right &&
      this.bottom === o.bottom
    );
  }
}

class PackedBuf {
  readonly stride: number;
  data: Int32Array;
  count: number;

  constructor(stride: number, initialElements: number = 16) {
    this.stride = stride;
    const elems = initialElements < 4 ? 4 : initialElements;
    this.data = new Int32Array(elems * stride);
    this.count = 0;
  }

  ensureExtra(extraElements: number): void {
    const needed = (this.count + extraElements) * this.stride;
    if (needed <= this.data.length) return;
    let cap = this.data.length;
    while (cap < needed) cap <<= 1;
    const next = new Int32Array(cap);
    const old = this.data;
    const copyLen = this.count * this.stride;
    for (let i = 0; i < copyLen; i++) next[i] = old[i];
    this.data = next;
  }

  push2(a: number, b: number): void {
    this.ensureExtra(1);
    const k = this.count << 1;
    const d = this.data;
    d[k] = a;
    d[k + 1] = b;
    this.count++;
  }

  push3(a: number, b: number, c: number): void {
    this.ensureExtra(1);
    const k = this.count * 3;
    const d = this.data;
    d[k] = a;
    d[k + 1] = b;
    d[k + 2] = c;
    this.count++;
  }

  push4(a: number, b: number, c: number, dVal: number): void {
    this.ensureExtra(1);
    const k = this.count << 2;
    const d = this.data;
    d[k] = a;
    d[k + 1] = b;
    d[k + 2] = c;
    d[k + 3] = dVal;
    this.count++;
  }

  insert3(pos: number, a: number, b: number, c: number): void {
    this.ensureExtra(1);
    const d = this.data;
    const start = pos * 3;
    for (let k = this.count * 3 - 1; k >= start; k--) {
      d[k + 3] = d[k];
    }
    d[start] = a;
    d[start + 1] = b;
    d[start + 2] = c;
    this.count++;
  }

  extendElements(src: Int32Array, startElem: number, endElem: number): void {
    const n = endElem - startElem;
    if (n <= 0) return;
    this.ensureExtra(n);
    const s = this.stride;
    const dstOff = this.count * s;
    const srcOff = startElem * s;
    const len = n * s;
    const d = this.data;
    for (let i = 0; i < len; i++) d[dstOff + i] = src[srcOff + i];
    this.count += n;
  }

  // Always allocates a fresh exact-sized copy (safe to call on reused scratch buffers).
  copyExactArray(): Int32Array {
    const len = this.count * this.stride;
    const out = new Int32Array(len);
    const d = this.data;
    for (let i = 0; i < len; i++) out[i] = d[i];
    return out;
  }

  toExactArray(): Int32Array {
    const len = this.count * this.stride;
    if (len === this.data.length) return this.data;
    const out = new Int32Array(len);
    const d = this.data;
    for (let i = 0; i < len; i++) out[i] = d[i];
    return out;
  }
}

// 32-bit bitmask helpers: maps bit ranges in [0, 64) onto (lo32, hi32) pairs.
function bitRange32(lo: number, hi: number): number {
  const count = hi - lo;
  if (count <= 0) return 0;
  return (count >= 32 ? 0xffffffff : ((1 << count) - 1)) << lo;
}

function maskLo(lo: number, hi: number): number {
  if (lo >= 32) return 0;
  return bitRange32(lo, hi < 32 ? hi : 32);
}

function maskHi(lo: number, hi: number): number {
  if (hi <= 32) return 0;
  return bitRange32(lo > 32 ? lo - 32 : 0, hi - 32);
}

function maskShift64(extent: number): number {
  if (extent <= 64) return 0;
  const bits = 32 - Math.clz32((extent - 1) >>> 0);
  return bits > 6 ? bits - 6 : 0;
}

function binarySearchLines(lines: Int32Array, lineCount: number, targetTop: number): number {
  let lo = BINARY_SEARCH_THRESHOLD + 1;
  let hi = lineCount;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (lines[mid * 3 + 1] <= targetTop) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

function findFirstLineAfter(lines: Int32Array, lineCount: number, targetTop: number): number {
  if (
    lineCount > BINARY_SEARCH_THRESHOLD &&
    lines[BINARY_SEARCH_THRESHOLD * 3 + 1] <= targetTop
  ) {
    return binarySearchLines(lines, lineCount, targetTop);
  }
  let i = 0;
  while (i < lineCount && lines[i * 3 + 1] <= targetTop) i++;
  return i;
}

function spansEq(
  a: Int32Array,
  a0: number,
  a1: number,
  b: Int32Array,
  b0: number,
  b1: number,
): boolean {
  const n = a1 - a0;
  if (n !== b1 - b0) return false;
  const len = n << 1;
  const as = a0 << 1;
  const bs = b0 << 1;
  for (let k = 0; k < len; k++) {
    if (a[as + k] !== b[bs + k]) return false;
  }
  return true;
}

function spansIntersect(
  a: Int32Array,
  a0: number,
  a1: number,
  b: Int32Array,
  b0: number,
  b1: number,
): boolean {
  let i = a0 << 1;
  const iEnd = a1 << 1;
  let j = b0 << 1;
  const jEnd = b1 << 1;
  while (i < iEnd && j < jEnd) {
    if (a[i + 1] <= b[j]) {
      i += 2;
    } else if (b[j + 1] <= a[i]) {
      j += 2;
    } else {
      return true;
    }
  }
  return false;
}

// Module-level scratch buffers reused across calls — eliminates temporary
// typed-array allocation and zero-fill churn on every build/union/intersection.
const _radixCounts = new Int32Array(256);
const _radixDstBuf = new PackedBuf(4, 256);
const _cullGrid = new Uint32Array(128);
const _cullKept = new PackedBuf(4, 256);
const _workScratch = new PackedBuf(4, 256);
const _activeScratch = new PackedBuf(3, 64);
const _buildLines = new PackedBuf(3, 256);
const _buildSpans = new PackedBuf(2, 512);
const _tmpLineA = new Int32Array(3);
const _tmpSpanA = new Int32Array(2);
const _tmpLineB = new Int32Array(3);
const _tmpSpanB = new Int32Array(2);
const _stripBuckets: PackedBuf[] = [];
for (let _s = 0; _s < MAX_STRIPS; _s++) _stripBuckets.push(new PackedBuf(4, 64));

function makeSimpleStrip(bounds: IRect): Strip {
  return new Strip(bounds, bounds.area, 0, 0, 0, null, null);
}

function radixSortByTop(
  rects: Int32Array,
  count: number,
  minTop: number,
  maxTop: number,
): Int32Array {
  if (count < 2 || minTop === maxTop) return rects;

  const len4 = count << 2;
  if (count < 64) {
    for (let i = 4; i < len4; i += 4) {
      const l = rects[i];
      const t = rects[i + 1];
      const r = rects[i + 2];
      const b = rects[i + 3];
      let j = i;
      while (j > 0 && rects[j - 3] > t) {
        rects[j] = rects[j - 4];
        rects[j + 1] = rects[j - 3];
        rects[j + 2] = rects[j - 2];
        rects[j + 3] = rects[j - 1];
        j -= 4;
      }
      rects[j] = l;
      rects[j + 1] = t;
      rects[j + 2] = r;
      rects[j + 3] = b;
    }
    return rects;
  }

  const range = (maxTop - minTop) >>> 0;
  const passes = ((32 - Math.clz32(range)) + 7) >>> 3;
  let src: Int32Array = rects;
  _radixDstBuf.count = 0;
  _radixDstBuf.ensureExtra(count);
  let dst: Int32Array = _radixDstBuf.data;
  const counts = _radixCounts;

  for (let pass = 0; pass < passes; pass++) {
    const shift = pass << 3;
    for (let b = 0; b < 256; b++) counts[b] = 0;
    for (let i = 0; i < len4; i += 4) {
      counts[((src[i + 1] - minTop) >>> shift) & 0xff]++;
    }
    let sum = 0;
    for (let b = 0; b < 256; b++) {
      const c = counts[b];
      counts[b] = sum;
      sum += c;
    }
    for (let i = 0; i < len4; i += 4) {
      const bucket = ((src[i + 1] - minTop) >>> shift) & 0xff;
      const outPos = counts[bucket] << 2;
      counts[bucket]++;
      dst[outPos] = src[i];
      dst[outPos + 1] = src[i + 1];
      dst[outPos + 2] = src[i + 2];
      dst[outPos + 3] = src[i + 3];
    }
    const tmp = src;
    src = dst;
    dst = tmp;
  }
  return src;
}

class Strip {
  readonly bounds: IRect;
  readonly area: number;
  readonly yMaskLo: number;
  readonly yMaskHi: number;
  readonly yShift: number;
  readonly lines: Int32Array | null;
  readonly spans: Int32Array | null;
  readonly lineCount: number;
  readonly spanCount: number;

  constructor(
    bounds: IRect,
    area: number,
    yMaskLo: number,
    yMaskHi: number,
    yShift: number,
    lines: Int32Array | null,
    spans: Int32Array | null,
  ) {
    this.bounds = bounds;
    this.area = area;
    this.yMaskLo = yMaskLo | 0;
    this.yMaskHi = yMaskHi | 0;
    this.yShift = yShift | 0;
    this.lines = lines;
    this.spans = spans;
    this.lineCount = lines === null ? 1 : (lines.length / 3) | 0;
    this.spanCount = spans === null ? 1 : spans.length >>> 1;
  }

  get isSimple(): boolean {
    return this.lines === null;
  }

  linesView(tmp: Int32Array): Int32Array {
    if (this.lines !== null) return this.lines;
    tmp[0] = this.bounds.top;
    tmp[1] = this.bounds.bottom;
    tmp[2] = 1;
    return tmp;
  }

  spansView(tmp: Int32Array): Int32Array {
    if (this.spans !== null) return this.spans;
    tmp[0] = this.bounds.left;
    tmp[1] = this.bounds.right;
    return tmp;
  }

  intersectsLTRB(rl: number, rt: number, rr: number, rb: number): boolean {
    const b = this.bounds;
    if (!b.intersectsLTRB(rl, rt, rr, rb)) return false;
    const ls = this.lines;
    if (ls === null) return true;

    const qTop = rt > b.top ? rt : b.top;
    const qBot = rb < b.bottom ? rb : b.bottom;
    const b0 = (qTop - b.top) >>> this.yShift;
    const b1 = (qBot - 1 - b.top) >>> this.yShift;
    const loHit = this.yMaskLo & maskLo(b0, b1 + 1);
    const hiHit = this.yMaskHi & maskHi(b0, b1 + 1);
    if ((loHit | hiHit) === 0) return false;

    const sp = this.spans!;
    const n = this.lineCount;
    let i = findFirstLineAfter(ls, n, rt);
    if (i >= n) return false;

    let sb = i === 0 ? 0 : ls[i * 3 - 1];
    while (i < n && ls[i * 3] < rb) {
      const se = ls[i * 3 + 2];
      for (let k = sb << 1; k < (se << 1); k += 2) {
        if (sp[k] >= rr) break;
        if (sp[k + 1] > rl) return true;
      }
      sb = se;
      i++;
    }
    return false;
  }

  intersectsStrip(o: Strip): boolean {
    if (!this.bounds.intersectsWithRect(o.bounds)) return false;
    const aLines = this.lines;
    const bLines = o.lines;
    if (aLines === null) {
      return (
        bLines === null ||
        o.intersectsLTRB(this.bounds.left, this.bounds.top, this.bounds.right, this.bounds.bottom)
      );
    }
    if (bLines === null) {
      return this.intersectsLTRB(o.bounds.left, o.bounds.top, o.bounds.right, o.bounds.bottom);
    }

    const aSpans = this.spans!;
    const bSpans = o.spans!;
    const aCount = this.lineCount;
    const bCount = o.lineCount;
    let ai = 0;
    let bi = 0;
    if (
      aCount > BINARY_SEARCH_THRESHOLD &&
      aLines[BINARY_SEARCH_THRESHOLD * 3 + 1] <= bLines[0]
    ) {
      ai = binarySearchLines(aLines, aCount, bLines[0]);
    } else if (
      bCount > BINARY_SEARCH_THRESHOLD &&
      bLines[BINARY_SEARCH_THRESHOLD * 3 + 1] <= aLines[0]
    ) {
      bi = binarySearchLines(bLines, bCount, aLines[0]);
    }
    if (ai >= aCount || bi >= bCount) return false;

    let aSb = ai === 0 ? 0 : aLines[ai * 3 - 1];
    let bSb = bi === 0 ? 0 : bLines[bi * 3 - 1];
    while (ai < aCount && bi < bCount) {
      const aTop = aLines[ai * 3];
      const aBot = aLines[ai * 3 + 1];
      const aSe = aLines[ai * 3 + 2];
      const bTop = bLines[bi * 3];
      const bBot = bLines[bi * 3 + 1];
      const bSe = bLines[bi * 3 + 2];

      if (aBot <= bTop) {
        aSb = aSe;
        ai++;
      } else if (bBot <= aTop) {
        bSb = bSe;
        bi++;
      } else {
        if (spansIntersect(aSpans, aSb, aSe, bSpans, bSb, bSe)) return true;
        if (aBot <= bBot) {
          aSb = aSe;
          ai++;
        }
        if (bBot <= aBot) {
          bSb = bSe;
          bi++;
        }
      }
    }
    return false;
  }
}

function finalizeStrip(bounds: IRect, linesBuf: PackedBuf, spansBuf: PackedBuf): Strip | null {
  if (spansBuf.count === 0) return null;
  if (spansBuf.count === 1) return makeSimpleStrip(bounds);

  const ls = linesBuf.data;
  const sp = spansBuf.data;
  const lineCount = linesBuf.count;
  const yShift = maskShift64(bounds.height);
  const bTop = bounds.top;

  let yMaskLo = 0;
  let yMaskHi = 0;
  let area = 0;
  let sb = 0;
  for (let i = 0; i < lineCount; i++) {
    const lTop = ls[i * 3];
    const lBot = ls[i * 3 + 1];
    const se = ls[i * 3 + 2];
    let wSum = 0;
    for (let k = sb << 1; k < (se << 1); k += 2) {
      wSum += sp[k + 1] - sp[k];
    }
    area += wSum * (lBot - lTop);
    const b0 = (lTop - bTop) >>> yShift;
    const b1 = (lBot - 1 - bTop) >>> yShift;
    yMaskLo |= maskLo(b0, b1 + 1);
    yMaskHi |= maskHi(b0, b1 + 1);
    sb = se;
  }

  if (area === bounds.area) return makeSimpleStrip(bounds);
  return new Strip(
    bounds,
    area,
    yMaskLo,
    yMaskHi,
    yShift,
    linesBuf.copyExactArray(),
    spansBuf.copyExactArray(),
  );
}

function commitSpans(
  lines: PackedBuf,
  spans: PackedBuf,
  top: number,
  bot: number,
  mark: number,
): void {
  const n = lines.count;
  if (n > 0 && lines.data[(n - 1) * 3 + 1] === top) {
    const prev = n - 1;
    const ps = prev === 0 ? 0 : lines.data[prev * 3 - 1];
    const pe = lines.data[prev * 3 + 2];
    if (spansEq(spans.data, ps, pe, spans.data, mark, spans.count)) {
      spans.count = mark;
      lines.data[prev * 3 + 1] = bot;
      return;
    }
  }
  lines.push3(top, bot, spans.count);
}

function appendLine(
  lines: PackedBuf,
  spans: PackedBuf,
  top: number,
  bot: number,
  src: Int32Array,
  s0: number,
  s1: number,
): void {
  const n = lines.count;
  if (n > 0 && lines.data[(n - 1) * 3 + 1] === top) {
    const prev = n - 1;
    const ps = prev === 0 ? 0 : lines.data[prev * 3 - 1];
    const pe = lines.data[prev * 3 + 2];
    if (spansEq(spans.data, ps, pe, src, s0, s1)) {
      lines.data[prev * 3 + 1] = bot;
      return;
    }
  }
  spans.extendElements(src, s0, s1);
  lines.push3(top, bot, spans.count);
}

function appendTailLines(
  lines: PackedBuf,
  spans: PackedBuf,
  remLines: Int32Array,
  start: number,
  remCount: number,
  remSpans: Int32Array,
  sb: number,
  curTop: number,
): void {
  if (start >= remCount) return;
  const firstTop = remLines[start * 3];
  const firstBot = remLines[start * 3 + 1];
  const firstSe = remLines[start * 3 + 2];
  appendLine(
    lines,
    spans,
    curTop > firstTop ? curTop : firstTop,
    firstBot,
    remSpans,
    sb,
    firstSe,
  );
  const next = start + 1;
  if (next >= remCount) return;

  const delta = spans.count - firstSe;
  spans.extendElements(remSpans, firstSe, remLines[(remCount - 1) * 3 + 2]);
  lines.ensureExtra(remCount - next);
  const outL = lines.data;
  let dst = lines.count * 3;
  for (let i = next; i < remCount; i++) {
    const k = i * 3;
    outL[dst] = remLines[k];
    outL[dst + 1] = remLines[k + 1];
    outL[dst + 2] = remLines[k + 2] + delta;
    dst += 3;
  }
  lines.count = (dst / 3) | 0;
}

function drainSpanTail(
  out: Int32Array,
  outIdx: number,
  curL: number,
  curR: number,
  src: Int32Array,
  idx: number,
  end: number,
): number {
  while (idx < end) {
    const nl = src[idx << 1];
    const nr = src[(idx << 1) + 1];
    idx++;
    if (nl > curR) {
      out[outIdx << 1] = curL;
      out[(outIdx << 1) + 1] = curR;
      outIdx++;
      out[outIdx << 1] = nl;
      out[(outIdx << 1) + 1] = nr;
      outIdx++;
      if (idx < end) {
        const rem = (end - idx) << 1;
        const dstOff = outIdx << 1;
        const srcOff = idx << 1;
        for (let i = 0; i < rem; i++) out[dstOff + i] = src[srcOff + i];
        outIdx += end - idx;
      }
      return outIdx;
    }
    if (nr > curR) curR = nr;
  }
  out[outIdx << 1] = curL;
  out[(outIdx << 1) + 1] = curR;
  return outIdx + 1;
}

function unionLineSpans(
  dst: PackedBuf,
  a: Int32Array,
  a0: number,
  a1: number,
  b: Int32Array,
  b0: number,
  b1: number,
): void {
  dst.ensureExtra((a1 - a0) + (b1 - b0));
  const out = dst.data;
  let outIdx = dst.count;
  let i = a0;
  let j = b0;
  let curL: number;
  let curR: number;
  if (a[i << 1] < b[j << 1]) {
    curL = a[i << 1];
    curR = a[(i << 1) + 1];
    i++;
  } else {
    curL = b[j << 1];
    curR = b[(j << 1) + 1];
    j++;
  }

  while (i < a1 && j < b1) {
    let nl: number;
    let nr: number;
    if (a[i << 1] < b[j << 1]) {
      nl = a[i << 1];
      nr = a[(i << 1) + 1];
      i++;
    } else {
      nl = b[j << 1];
      nr = b[(j << 1) + 1];
      j++;
    }
    if (nl > curR) {
      out[outIdx << 1] = curL;
      out[(outIdx << 1) + 1] = curR;
      outIdx++;
      curL = nl;
      curR = nr;
    } else if (nr > curR) {
      curR = nr;
    }
  }

  dst.count =
    i < a1
      ? drainSpanTail(out, outIdx, curL, curR, a, i, a1)
      : drainSpanTail(out, outIdx, curL, curR, b, j, b1);
}

function intersectLineSpans(
  dst: PackedBuf,
  a: Int32Array,
  a0: number,
  a1: number,
  b: Int32Array,
  b0: number,
  b1: number,
): number {
  if (a[a0 << 1] >= b[((b1 - 1) << 1) + 1] || b[b0 << 1] >= a[((a1 - 1) << 1) + 1]) {
    return 0;
  }
  const startCount = dst.count;
  dst.ensureExtra((a1 - a0) + (b1 - b0));
  const out = dst.data;
  let outIdx = startCount;
  let i = a0;
  let j = b0;

  while (i < a1 && j < b1) {
    const al = a[i << 1];
    const ar = a[(i << 1) + 1];
    const bl = b[j << 1];
    const br = b[(j << 1) + 1];
    if (ar <= bl) {
      i++;
    } else if (br <= al) {
      j++;
    } else {
      const r = ar < br ? ar : br;
      out[outIdx << 1] = al > bl ? al : bl;
      out[(outIdx << 1) + 1] = r;
      outIdx++;
      if (ar === r) i++;
      if (br === r) j++;
    }
  }
  dst.count = outIdx;
  return outIdx - startCount;
}

function buildStrip(rects: Int32Array, rectCount: number, activeBuf: PackedBuf): Strip | null {
  if (rectCount === 0) return null;
  if (rectCount === 1) {
    return makeSimpleStrip(new IRect(rects[0], rects[1], rects[2], rects[3]));
  }

  let minL = rects[0];
  let maxR = rects[2];
  let maxB = rects[3];
  const len4 = rectCount << 2;
  for (let i = 4; i < len4; i += 4) {
    if (rects[i] < minL) minL = rects[i];
    if (rects[i + 2] > maxR) maxR = rects[i + 2];
    if (rects[i + 3] > maxB) maxB = rects[i + 3];
  }
  const bounds = new IRect(minL, rects[1], maxR, maxB);

  const lines = _buildLines;
  const spans = _buildSpans;
  lines.count = 0;
  spans.count = 0;
  lines.ensureExtra(rectCount);
  spans.ensureExtra(rectCount * 2);
  activeBuf.count = 0;

  let nextRect = 0;
  let curY = MIN_I32;
  let minActiveBottom = MAX_I32;

  while (nextRect < rectCount || activeBuf.count > 0) {
    if (curY >= minActiveBottom) {
      const a = activeBuf.data;
      let write = 0;
      for (let i = 0; i < activeBuf.count; i++) {
        const k = i * 3;
        if (a[k + 2] > curY) {
          if (write !== i) {
            const w = write * 3;
            a[w] = a[k];
            a[w + 1] = a[k + 1];
            a[w + 2] = a[k + 2];
          }
          write++;
        }
      }
      activeBuf.count = write;
    }

    if (activeBuf.count === 0) {
      if (nextRect >= rectCount) break;
      curY = rects[(nextRect << 2) + 1];
    }

    while (nextRect < rectCount && rects[(nextRect << 2) + 1] <= curY) {
      const k = nextRect << 2;
      const rl = rects[k];
      const rr = rects[k + 2];
      const rb = rects[k + 3];
      nextRect++;

      const aCount = activeBuf.count;
      if (aCount === 0) {
        activeBuf.push3(rl, rr, rb);
        continue;
      }

      const a = activeBuf.data;
      const lastK = (aCount - 1) * 3;
      if (a[lastK] <= rl) {
        if (a[lastK + 1] < rr || a[lastK + 2] < rb) {
          activeBuf.push3(rl, rr, rb);
        }
        continue;
      }

      let pos: number;
      if (aCount <= 16) {
        pos = aCount;
        while (pos > 0 && a[(pos - 1) * 3] > rl) pos--;
      } else {
        let lo = 0;
        let hi = aCount;
        while (lo < hi) {
          const mid = (lo + hi) >>> 1;
          if (a[mid * 3] <= rl) lo = mid + 1;
          else hi = mid;
        }
        pos = lo;
      }

      if (pos > 0 && a[(pos - 1) * 3 + 1] >= rr && a[(pos - 1) * 3 + 2] >= rb) {
        continue;
      }
      activeBuf.insert3(pos, rl, rr, rb);
    }

    const a = activeBuf.data;
    const aCount = activeBuf.count;
    const spanMark = spans.count;
    spans.ensureExtra(aCount);
    const spOut = spans.data;
    let spIdx = spanMark;

    let startX = a[0];
    let endX = a[1];
    let endY = a[2];
    let domR = endX;
    let domB = endY;
    let write = 1;

    for (let i = 1; i < aCount; i++) {
      const k = i * 3;
      const rl = a[k];
      const rr = a[k + 1];
      const rb = a[k + 2];
      if (rr <= domR && rb <= domB) continue;
      if (write !== i) {
        const w = write * 3;
        a[w] = rl;
        a[w + 1] = rr;
        a[w + 2] = rb;
      }
      write++;
      if (rl >= domR || (rr >= domR && rb >= domB)) {
        domR = rr;
        domB = rb;
      }
      if (rl > endX) {
        spOut[spIdx << 1] = startX;
        spOut[(spIdx << 1) + 1] = endX;
        spIdx++;
        startX = rl;
        endX = rr;
      } else if (rr > endX) {
        endX = rr;
      }
      if (rb < endY) endY = rb;
    }
    activeBuf.count = write;
    spOut[spIdx << 1] = startX;
    spOut[(spIdx << 1) + 1] = endX;
    spans.count = spIdx + 1;

    minActiveBottom = endY;
    if (nextRect < rectCount) {
      const nextTop = rects[(nextRect << 2) + 1];
      if (nextTop < endY) endY = nextTop;
    }
    commitSpans(lines, spans, curY, endY, spanMark);
    curY = endY;
  }

  return finalizeStrip(bounds, lines, spans);
}

function unionStrips(a: Strip | null, b: Strip | null): Strip | null {
  if (a === null) return b;
  if (b === null) return a;
  const ab = a.bounds;
  const bb = b.bounds;
  if (a.isSimple && ab.contains(bb)) return a;
  if (b.isSimple && bb.contains(ab)) return b;
  if (a.isSimple && b.isSimple) {
    if (
      (ab.left === bb.left &&
        ab.right === bb.right &&
        ab.top <= bb.bottom &&
        bb.top <= ab.bottom) ||
      (ab.top === bb.top &&
        ab.bottom === bb.bottom &&
        ab.left <= bb.right &&
        bb.left <= ab.right)
    ) {
      return makeSimpleStrip(ab.union(bb));
    }
  }

  const aLines = a.linesView(_tmpLineA);
  const aSpans = a.spansView(_tmpSpanA);
  const bLines = b.linesView(_tmpLineB);
  const bSpans = b.spansView(_tmpSpanB);
  const aCount = a.lineCount;
  const bCount = b.lineCount;
  const lines = _buildLines;
  const spans = _buildSpans;
  lines.count = 0;
  spans.count = 0;
  lines.ensureExtra(aCount + bCount);
  spans.ensureExtra(a.spanCount + b.spanCount);

  let ai = 0;
  let bi = 0;
  let aSb = 0;
  let bSb = 0;
  let curTop = MIN_I32;

  while (ai < aCount && bi < bCount) {
    const alTop = aLines[ai * 3];
    const alBot = aLines[ai * 3 + 1];
    const aSe = aLines[ai * 3 + 2];
    const blTop = bLines[bi * 3];
    const blBot = bLines[bi * 3 + 1];
    const bSe = bLines[bi * 3 + 2];
    const aTop = curTop > alTop ? curTop : alTop;
    const bTop = curTop > blTop ? curTop : blTop;

    if (aTop < bTop) {
      const bot = alBot < bTop ? alBot : bTop;
      appendLine(lines, spans, aTop, bot, aSpans, aSb, aSe);
      curTop = bot;
      if (curTop === alBot) {
        aSb = aSe;
        ai++;
      }
    } else if (bTop < aTop) {
      const bot = blBot < aTop ? blBot : aTop;
      appendLine(lines, spans, bTop, bot, bSpans, bSb, bSe);
      curTop = bot;
      if (curTop === blBot) {
        bSb = bSe;
        bi++;
      }
    } else {
      const bot = alBot < blBot ? alBot : blBot;
      const mark = spans.count;
      unionLineSpans(spans, aSpans, aSb, aSe, bSpans, bSb, bSe);
      commitSpans(lines, spans, aTop, bot, mark);
      curTop = bot;
      if (curTop === alBot) {
        aSb = aSe;
        ai++;
      }
      if (curTop === blBot) {
        bSb = bSe;
        bi++;
      }
    }
  }

  appendTailLines(lines, spans, aLines, ai, aCount, aSpans, aSb, curTop);
  appendTailLines(lines, spans, bLines, bi, bCount, bSpans, bSb, curTop);
  return finalizeStrip(ab.union(bb), lines, spans);
}

function intersectStrips(a: Strip | null, b: Strip | null): Strip | null {
  if (a === null || b === null) return null;
  const ab = a.bounds;
  const bb = b.bounds;
  if (!ab.intersectsWithRect(bb)) return null;
  if (a.isSimple && b.isSimple) return makeSimpleStrip(ab.intersection(bb)!);
  if (a.isSimple && ab.contains(bb)) return b;
  if (b.isSimple && bb.contains(ab)) return a;

  const aLines = a.linesView(_tmpLineA);
  const aSpans = a.spansView(_tmpSpanA);
  const bLines = b.linesView(_tmpLineB);
  const bSpans = b.spansView(_tmpSpanB);
  const aCount = a.lineCount;
  const bCount = b.lineCount;
  let ai = 0;
  let bi = 0;
  if (
    aCount > BINARY_SEARCH_THRESHOLD &&
    aLines[BINARY_SEARCH_THRESHOLD * 3 + 1] <= bLines[0]
  ) {
    ai = binarySearchLines(aLines, aCount, bLines[0]);
  } else if (
    bCount > BINARY_SEARCH_THRESHOLD &&
    bLines[BINARY_SEARCH_THRESHOLD * 3 + 1] <= aLines[0]
  ) {
    bi = binarySearchLines(bLines, bCount, aLines[0]);
  }
  if (ai >= aCount || bi >= bCount) return null;

  const outLines = _buildLines;
  const outSpans = _buildSpans;
  outLines.count = 0;
  outSpans.count = 0;
  let minL = MAX_I32;
  let maxR = MIN_I32;
  let firstTop = 0;
  let lastBot = 0;
  let aSb = ai === 0 ? 0 : aLines[ai * 3 - 1];
  let bSb = bi === 0 ? 0 : bLines[bi * 3 - 1];
  let curTop = MIN_I32;

  while (ai < aCount && bi < bCount) {
    const alTop = aLines[ai * 3];
    const alBot = aLines[ai * 3 + 1];
    const aSe = aLines[ai * 3 + 2];
    const blTop = bLines[bi * 3];
    const blBot = bLines[bi * 3 + 1];
    const bSe = bLines[bi * 3 + 2];
    const aTop = curTop > alTop ? curTop : alTop;
    const bTop = curTop > blTop ? curTop : blTop;

    if (alBot <= bTop) {
      aSb = aSe;
      ai++;
    } else if (blBot <= aTop) {
      bSb = bSe;
      bi++;
    } else {
      const top = aTop > bTop ? aTop : bTop;
      const bot = alBot < blBot ? alBot : blBot;
      const mark = outSpans.count;
      if (intersectLineSpans(outSpans, aSpans, aSb, aSe, bSpans, bSb, bSe) > 0) {
        if (outLines.count === 0) firstTop = top;
        const fl = outSpans.data[mark << 1];
        const lr = outSpans.data[((outSpans.count - 1) << 1) + 1];
        if (fl < minL) minL = fl;
        if (lr > maxR) maxR = lr;
        lastBot = bot;
        commitSpans(outLines, outSpans, top, bot, mark);
      }
      curTop = bot;
      if (curTop === alBot) {
        aSb = aSe;
        ai++;
      }
      if (curTop === blBot) {
        bSb = bSe;
        bi++;
      }
    }
  }

  return outLines.count === 0
    ? null
    : finalizeStrip(new IRect(minL, firstTop, maxR, lastBot), outLines, outSpans);
}

// 2-pass 64x64 coarse full-coverage filter using Uint32Array(128) (2 x u32 per row, zero BigInt).
function coarseCullOverdraw(input: Int32Array, count: number, bounds: IRect): PackedBuf {
  const sx = maskShift64(bounds.width);
  const sy = maskShift64(bounds.height);
  const mx = (1 << sx) - 1;
  const my = (1 << sy) - 1;
  const minBigW = 2 << sx;
  const minBigH = 2 << sy;
  const bl = bounds.left;
  const bt = bounds.top;

  const grid = _cullGrid;
  for (let i = 0; i < 128; i++) grid[i] = 0;
  const kept = _cullKept;
  kept.count = 0;
  kept.ensureExtra(count >>> 1);
  const len4 = count << 2;

  for (let pass = 0; pass < 2; pass++) {
    const passBig = pass === 0;
    for (let i = 0; i < len4; i += 4) {
      const rl = input[i];
      const rt = input[i + 1];
      const rr = input[i + 2];
      const rb = input[i + 3];
      const w = rr - rl;
      const h = rb - rt;
      if (w <= 0 || h <= 0 || (w >= minBigW && h >= minBigH) !== passBig) continue;

      const dl = rl - bl;
      const dr = rr - bl;
      const dt = rt - bt;
      const db = rb - bt;
      const cx0 = dl >>> sx;
      const cx1 = (dr + mx) >>> sx;
      const needLo = maskLo(cx0, cx1) >>> 0;
      const needHi = maskHi(cx0, cx1) >>> 0;
      const cy0 = dt >>> sy;
      const cy1 = (db + my) >>> sy;

      let covered = true;
      for (let row = cy0; row < cy1; row++) {
        const idx = row << 1;
        if (((grid[idx] & needLo) >>> 0) !== needLo || ((grid[idx + 1] & needHi) >>> 0) !== needHi) {
          covered = false;
          break;
        }
      }
      if (covered) continue;

      kept.push4(rl, rt, rr, rb);
      if (passBig) {
        const fx0 = (dl + mx) >>> sx;
        const fx1 = dr >>> sx;
        const fy0 = (dt + my) >>> sy;
        const fy1 = db >>> sy;
        if (fx0 < fx1 && fy0 < fy1) {
          const sLo = maskLo(fx0, fx1);
          const sHi = maskHi(fx0, fx1);
          for (let row = fy0; row < fy1; row++) {
            const idx = row << 1;
            grid[idx] |= sLo;
            grid[idx + 1] |= sHi;
          }
        }
      }
    }
  }
  return kept;
}

function mergeSlots(slots: Array<Strip | null>): Strip | null {
  const cur: Strip[] = [];
  for (let i = 0; i < slots.length; i++) {
    const s = slots[i];
    if (s !== null) cur.push(s);
  }
  let len = cur.length;
  while (len > 1) {
    let out = 0;
    for (let i = 0; i < len; i += 2) {
      cur[out++] = i + 1 < len ? unionStrips(cur[i], cur[i + 1])! : cur[i];
    }
    len = out;
  }
  return len === 0 ? null : cur[0];
}

export class FastRegion {
  readonly bounds: IRect;
  private readonly firstStrip: number;
  private readonly isGlobal: boolean;
  private readonly strips: Array<Strip | null> | null;

  private constructor(
    bounds: IRect,
    firstStrip: number,
    isGlobal: boolean,
    strips: Array<Strip | null> | null,
  ) {
    this.bounds = bounds;
    this.firstStrip = firstStrip | 0;
    this.isGlobal = isGlobal;
    this.strips = strips;
  }

  static readonly empty: FastRegion = new FastRegion(IRect.empty, 0, false, null);

  static fromRect(rect: IRect): FastRegion {
    return rect.isEmpty ? FastRegion.empty : new FastRegion(rect, 0, false, null);
  }

  static fromLTRB(l: number, t: number, r: number, b: number): FastRegion {
    return FastRegion.fromRect(new IRect(l, t, r, b));
  }

  static fromRects(rects: IRect[]): FastRegion {
    if (rects.length === 0) return FastRegion.empty;
    const flat = new Int32Array(rects.length << 2);
    let out = 0;
    for (let i = 0; i < rects.length; i++) {
      const r = rects[i];
      if (!r.isEmpty) {
        flat[out] = r.left;
        flat[out + 1] = r.top;
        flat[out + 2] = r.right;
        flat[out + 3] = r.bottom;
        out += 4;
      }
    }
    return out === 0 ? FastRegion.empty : FastRegion.fromFlatSlice(flat, out >>> 2);
  }

  static fromFlatRects(flatRects: Int32Array): FastRegion {
    return flatRects.length < 4
      ? FastRegion.empty
      : FastRegion.fromFlatSlice(flatRects, flatRects.length >>> 2);
  }

  private static fromFlatSlice(input: Int32Array, totalIn: number): FastRegion {
    let minL = MAX_I32;
    let minT = MAX_I32;
    let maxR = MIN_I32;
    let maxB = MIN_I32;
    let maxT = MIN_I32;
    let count = 0;
    let inputArea = 0;
    let onlyIdx = 0;
    const len4 = totalIn << 2;

    for (let i = 0; i < len4; i += 4) {
      const l = input[i];
      const t = input[i + 1];
      const r = input[i + 2];
      const b = input[i + 3];
      if (l < r && t < b) {
        onlyIdx = i;
        count++;
        if (l < minL) minL = l;
        if (t < minT) minT = t;
        if (t > maxT) maxT = t;
        if (r > maxR) maxR = r;
        if (b > maxB) maxB = b;
        inputArea += (r - l) * (b - t);
      }
    }
    if (count === 0) return FastRegion.empty;
    if (count === 1) {
      return FastRegion.fromLTRB(
        input[onlyIdx],
        input[onlyIdx + 1],
        input[onlyIdx + 2],
        input[onlyIdx + 3],
      );
    }

    const bounds = new IRect(minL, minT, maxR, maxB);
    const boundsArea = bounds.area;

    let work: Int32Array;
    let workCount: number;
    if (count >= 128 && inputArea > boundsArea * 1.5) {
      const culled = coarseCullOverdraw(input, totalIn, bounds);
      work = culled.data;
      workCount = culled.count;
    } else if (count === totalIn) {
      _workScratch.count = 0;
      _workScratch.ensureExtra(count);
      work = _workScratch.data;
      for (let i = 0; i < len4; i++) work[i] = input[i];
      workCount = count;
    } else {
      _workScratch.count = 0;
      _workScratch.ensureExtra(count);
      work = _workScratch.data;
      let out = 0;
      for (let i = 0; i < len4; i += 4) {
        if (input[i] < input[i + 2] && input[i + 1] < input[i + 3]) {
          work[out] = input[i];
          work[out + 1] = input[i + 1];
          work[out + 2] = input[i + 2];
          work[out + 3] = input[i + 3];
          out += 4;
        }
      }
      workCount = out >>> 2;
    }

    const sorted = radixSortByTop(work, workCount, minT, maxT);
    const firstStrip = minL >> STRIP_SHIFT;
    const spanStrips = ((maxR - 1) >> STRIP_SHIFT) - firstStrip + 1;
    const activeScratch = _activeScratch;

    if (spanStrips <= 1 || spanStrips > MAX_STRIPS) {
      const slot = buildStrip(sorted, workCount, activeScratch);
      if (slot === null) return FastRegion.empty;
      if (slot.area === boundsArea) return FastRegion.fromRect(bounds);
      return new FastRegion(bounds, firstStrip, spanStrips > MAX_STRIPS, [slot]);
    }

    const buckets = _stripBuckets;
    for (let s = 0; s < spanStrips; s++) {
      buckets[s].count = 0;
    }

    const wLen4 = workCount << 2;
    for (let i = 0; i < wLen4; i += 4) {
      const rl = sorted[i];
      const rt = sorted[i + 1];
      const rr = sorted[i + 2];
      const rb = sorted[i + 3];
      const s0 = rl >> STRIP_SHIFT;
      const s1 = (rr - 1) >> STRIP_SHIFT;
      if (s0 === s1) {
        buckets[s0 - firstStrip].push4(rl, rt, rr, rb);
      } else {
        for (let s = s0; s <= s1; s++) {
          const sl = s << STRIP_SHIFT;
          const sr = (s + 1) * (1 << STRIP_SHIFT);
          const srClamped = sr > MAX_I32 ? MAX_I32 : sr;
          buckets[s - firstStrip].push4(
            rl > sl ? rl : sl,
            rt,
            rr < srClamped ? rr : srClamped,
            rb,
          );
        }
      }
    }

    const strips: Array<Strip | null> = [];
    let totalArea = 0;
    for (let s = 0; s < spanStrips; s++) {
      const b = buckets[s];
      const slot = buildStrip(b.data, b.count, activeScratch);
      strips.push(slot);
      if (slot !== null) totalArea += slot.area;
    }

    return totalArea === boundsArea
      ? FastRegion.fromRect(bounds)
      : new FastRegion(bounds, firstStrip, false, strips);
  }

  private static fromGlobal(slot: Strip | null): FastRegion {
    if (slot === null) return FastRegion.empty;
    if (slot.isSimple) return FastRegion.fromRect(slot.bounds);
    return new FastRegion(slot.bounds, 0, true, [slot]);
  }

  private static fromStrips(firstStrip: number, strips: Array<Strip | null>): FastRegion {
    let firstNe = -1;
    for (let i = 0; i < strips.length; i++) {
      if (strips[i] !== null) {
        firstNe = i;
        break;
      }
    }
    if (firstNe < 0) return FastRegion.empty;
    let lastNe = strips.length - 1;
    while (strips[lastNe] === null) lastNe--;

    const trimmed =
      firstNe === 0 && lastNe === strips.length - 1
        ? strips
        : strips.slice(firstNe, lastNe + 1);
    let minL = MAX_I32;
    let minT = MAX_I32;
    let maxR = MIN_I32;
    let maxB = MIN_I32;
    let totalArea = 0;
    for (let i = 0; i < trimmed.length; i++) {
      const s = trimmed[i];
      if (s !== null) {
        const b = s.bounds;
        if (b.left < minL) minL = b.left;
        if (b.top < minT) minT = b.top;
        if (b.right > maxR) maxR = b.right;
        if (b.bottom > maxB) maxB = b.bottom;
        totalArea += s.area;
      }
    }
    const bounds = new IRect(minL, minT, maxR, maxB);
    return totalArea === bounds.area
      ? FastRegion.fromRect(bounds)
      : new FastRegion(bounds, firstStrip + firstNe, false, trimmed);
  }

  get isEmpty(): boolean {
    return this.bounds.isEmpty;
  }

  get isSimple(): boolean {
    return this.strips === null;
  }

  get isComplex(): boolean {
    return this.strips !== null;
  }

  private slotAt(s: number): Strip | null {
    const st = this.strips;
    if (st === null) {
      const sl = s << STRIP_SHIFT;
      const sr = (s + 1) * (1 << STRIP_SHIFT);
      const srClamped = sr > MAX_I32 ? MAX_I32 : sr;
      const l = this.bounds.left > sl ? this.bounds.left : sl;
      const r = this.bounds.right < srClamped ? this.bounds.right : srClamped;
      return l < r ? makeSimpleStrip(new IRect(l, this.bounds.top, r, this.bounds.bottom)) : null;
    }
    const idx = s - this.firstStrip;
    return idx >= 0 && idx < st.length ? st[idx] : null;
  }

  private toGlobalSlot(): Strip | null {
    const st = this.strips;
    if (st === null) return this.isEmpty ? null : makeSimpleStrip(this.bounds);
    return this.isGlobal ? st[0] : mergeSlots(st);
  }

  private static intersectStrippedWithSlot(stripped: FastRegion, slot: Strip): FastRegion {
    const st = stripped.strips!;
    const s0a = slot.bounds.left >> STRIP_SHIFT;
    const s0 = s0a > stripped.firstStrip ? s0a : stripped.firstStrip;
    const s1a = (slot.bounds.right - 1) >> STRIP_SHIFT;
    const s1b = stripped.firstStrip + st.length - 1;
    const s1 = s1a < s1b ? s1a : s1b;
    if (s0 > s1) return FastRegion.empty;
    const count = s1 - s0 + 1;
    const base = s0 - stripped.firstStrip;
    const out: Array<Strip | null> = [];
    for (let i = 0; i < count; i++) {
      out.push(intersectStrips(st[base + i], slot));
    }
    return FastRegion.fromStrips(s0, out);
  }

  static makeUnion(a: FastRegion, b: FastRegion): FastRegion {
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    if (a.isSimple && a.bounds.contains(b.bounds)) return a;
    if (b.isSimple && b.bounds.contains(a.bounds)) return b;

    const unionBounds = a.bounds.union(b.bounds);
    const firstStrip = unionBounds.left >> STRIP_SHIFT;
    const spanStrips = ((unionBounds.right - 1) >> STRIP_SHIFT) - firstStrip + 1;

    if (a.isGlobal || b.isGlobal || spanStrips > MAX_STRIPS) {
      return FastRegion.fromGlobal(unionStrips(a.toGlobalSlot(), b.toGlobalSlot()));
    }

    const strips: Array<Strip | null> = [];
    let totalArea = 0;
    for (let offset = 0; offset < spanStrips; offset++) {
      const s = firstStrip + offset;
      const slot = unionStrips(a.slotAt(s), b.slotAt(s));
      strips.push(slot);
      if (slot !== null) totalArea += slot.area;
    }
    return totalArea === unionBounds.area
      ? FastRegion.fromRect(unionBounds)
      : new FastRegion(unionBounds, firstStrip, false, strips);
  }

  static makeIntersection(a: FastRegion, b: FastRegion): FastRegion {
    if (!a.bounds.intersectsWithRect(b.bounds)) return FastRegion.empty;
    if (a.isSimple && b.isSimple) {
      return FastRegion.fromRect(a.bounds.intersection(b.bounds)!);
    }
    if (a.isSimple || b.isSimple) {
      const simple = a.isSimple ? a : b;
      const reg = a.isSimple ? b : a;
      if (simple.bounds.contains(reg.bounds)) return reg;
      const rectSlot = makeSimpleStrip(simple.bounds);
      return reg.isGlobal
        ? FastRegion.fromGlobal(intersectStrips(reg.strips![0], rectSlot))
        : FastRegion.intersectStrippedWithSlot(reg, rectSlot);
    }

    if (a.isGlobal && b.isGlobal) {
      return FastRegion.fromGlobal(intersectStrips(a.strips![0], b.strips![0]));
    }
    if (a.isGlobal || b.isGlobal) {
      const stripped = a.isGlobal ? b : a;
      const global = a.isGlobal ? a : b;
      return FastRegion.intersectStrippedWithSlot(stripped, global.strips![0]!);
    }

    const aSt = a.strips!;
    const bSt = b.strips!;
    const s0 = a.firstStrip > b.firstStrip ? a.firstStrip : b.firstStrip;
    const aLast = a.firstStrip + aSt.length - 1;
    const bLast = b.firstStrip + bSt.length - 1;
    const s1 = aLast < bLast ? aLast : bLast;
    if (s0 > s1) return FastRegion.empty;
    const count = s1 - s0 + 1;
    const aBase = s0 - a.firstStrip;
    const bBase = s0 - b.firstStrip;
    const out: Array<Strip | null> = [];
    for (let i = 0; i < count; i++) {
      out.push(intersectStrips(aSt[aBase + i], bSt[bBase + i]));
    }
    return FastRegion.fromStrips(s0, out);
  }

  getFlatRects(deband: boolean = true): Int32Array {
    if (this.isEmpty) return new Int32Array(0);
    const st = this.strips;
    if (st === null) {
      const out = new Int32Array(4);
      out[0] = this.bounds.left;
      out[1] = this.bounds.top;
      out[2] = this.bounds.right;
      out[3] = this.bounds.bottom;
      return out;
    }

    let total = 0;
    for (let i = 0; i < st.length; i++) {
      const s = st[i];
      if (s !== null) total += s.spanCount;
    }

    if (!deband) {
      const out = new Int32Array(total << 2);
      let cursor = 0;
      for (let i = 0; i < st.length; i++) {
        const slot = st[i];
        if (slot === null) continue;
        const ls = slot.lines;
        if (ls === null) {
          const b = slot.bounds;
          out[cursor] = b.left;
          out[cursor + 1] = b.top;
          out[cursor + 2] = b.right;
          out[cursor + 3] = b.bottom;
          cursor += 4;
        } else {
          const sp = slot.spans!;
          const n = slot.lineCount;
          let sb = 0;
          for (let li = 0; li < n; li++) {
            const lTop = ls[li * 3];
            const lBot = ls[li * 3 + 1];
            const se = ls[li * 3 + 2];
            for (let k = sb << 1; k < (se << 1); k += 2) {
              out[cursor] = sp[k];
              out[cursor + 1] = lTop;
              out[cursor + 2] = sp[k + 1];
              out[cursor + 3] = lBot;
              cursor += 4;
            }
            sb = se;
          }
        }
      }
      return out;
    }

    const out = new PackedBuf(4, total);
    let prev = new PackedBuf(4, 8);
    let cur = new PackedBuf(4, 8);

    for (let i = 0; i < st.length; i++) {
      const slot = st[i];
      if (slot === null) continue;
      const ls = slot.lines;
      if (ls === null) {
        const b = slot.bounds;
        out.push4(b.left, b.top, b.right, b.bottom);
        continue;
      }
      const sp = slot.spans!;
      const n = slot.lineCount;
      prev.count = 0;
      let prevBottom = MIN_I32;
      let sb = 0;

      for (let li = 0; li < n; li++) {
        const lTop = ls[li * 3];
        const lBot = ls[li * 3 + 1];
        const se = ls[li * 3 + 2];
        cur.count = 0;
        if (lTop !== prevBottom) {
          out.extendElements(prev.data, 0, prev.count);
          prev.count = 0;
        }
        const pData = prev.data;
        const pCount = prev.count;
        let pi = 0;
        for (let k = sb; k < se; k++) {
          const sl = sp[k << 1];
          const sr = sp[(k << 1) + 1];
          while (pi < pCount && pData[pi << 2] < sl) {
            const pk = pi << 2;
            out.push4(pData[pk], pData[pk + 1], pData[pk + 2], pData[pk + 3]);
            pi++;
          }
          if (pi < pCount && pData[pi << 2] === sl && pData[(pi << 2) + 2] === sr) {
            cur.push4(sl, pData[(pi << 2) + 1], sr, lBot);
            pi++;
          } else {
            cur.push4(sl, lTop, sr, lBot);
          }
        }
        out.extendElements(prev.data, pi, pCount);
        const tmp = prev;
        prev = cur;
        cur = tmp;
        prevBottom = lBot;
        sb = se;
      }
      out.extendElements(prev.data, 0, prev.count);
    }
    return out.toExactArray();
  }

  getRects(deband: boolean = true): IRect[] {
    const flat = this.getFlatRects(deband);
    const n = flat.length >>> 2;
    const out: IRect[] = [];
    for (let i = 0; i < n; i++) {
      const k = i << 2;
      out.push(new IRect(flat[k], flat[k + 1], flat[k + 2], flat[k + 3]));
    }
    return out;
  }

  intersectsLTRB(left: number, top: number, right: number, bottom: number): boolean {
    if (!this.bounds.intersectsLTRB(left, top, right, bottom)) return false;
    const st = this.strips;
    if (st === null) return true;
    if (this.isGlobal) return st[0]!.intersectsLTRB(left, top, right, bottom);

    const s0a = left >> STRIP_SHIFT;
    const s0 = s0a > this.firstStrip ? s0a : this.firstStrip;
    const s1a = (right - 1) >> STRIP_SHIFT;
    const s1b = this.firstStrip + st.length - 1;
    const s1 = s1a < s1b ? s1a : s1b;
    const i0 = s0 - this.firstStrip;
    const i1 = s1 - this.firstStrip;
    for (let i = i0; i <= i1; i++) {
      const slot = st[i];
      if (slot !== null && slot.intersectsLTRB(left, top, right, bottom)) return true;
    }
    return false;
  }

  intersectsRect(rect: IRect): boolean {
    return this.intersectsLTRB(rect.left, rect.top, rect.right, rect.bottom);
  }

  intersectsRegion(other: FastRegion): boolean {
    if (!this.bounds.intersectsWithRect(other.bounds)) return false;
    if (this.isSimple) return other.isSimple || other.intersectsRect(this.bounds);
    if (other.isSimple) return this.intersectsRect(other.bounds);

    if (this.isGlobal && other.isGlobal) {
      return this.strips![0]!.intersectsStrip(other.strips![0]!);
    }
    if (this.isGlobal || other.isGlobal) {
      const stripped = this.isGlobal ? other : this;
      const gSlot = (this.isGlobal ? this : other).strips![0]!;
      const sSt = stripped.strips!;
      const s0a = gSlot.bounds.left >> STRIP_SHIFT;
      const s0 = s0a > stripped.firstStrip ? s0a : stripped.firstStrip;
      const s1a = (gSlot.bounds.right - 1) >> STRIP_SHIFT;
      const s1b = stripped.firstStrip + sSt.length - 1;
      const s1 = s1a < s1b ? s1a : s1b;
      const i0 = s0 - stripped.firstStrip;
      const i1 = s1 - stripped.firstStrip;
      for (let i = i0; i <= i1; i++) {
        const s = sSt[i];
        if (s !== null && s.intersectsStrip(gSlot)) return true;
      }
      return false;
    }

    const aSt = this.strips!;
    const bSt = other.strips!;
    const s0 = this.firstStrip > other.firstStrip ? this.firstStrip : other.firstStrip;
    const aLast = this.firstStrip + aSt.length - 1;
    const bLast = other.firstStrip + bSt.length - 1;
    const s1 = aLast < bLast ? aLast : bLast;
    for (let s = s0; s <= s1; s++) {
      const sa = aSt[s - this.firstStrip];
      const sb = bSt[s - other.firstStrip];
      if (sa !== null && sb !== null && sa.intersectsStrip(sb)) return true;
    }
    return false;
  }
}
