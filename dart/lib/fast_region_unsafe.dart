/// Clean-slate pure Dart implementation of `DlRegion` using zero-cost
/// `extension type` views over flat `Int32List` storage and fixed 256 px
/// vertical X-strips (`FastRegion` algorithm).
///
/// - **Empty / simple (1-rect) regions:** stored inline as `bounds` with
///   `_strips == null` (zero list/strip allocations). Operations collapse back
///   to simple in O(1) whenever `totalArea == bounds.area`.
/// - **Fixed 256 px X-strips (<= 64 strips, ~16,384 px wide):** covers real
///   display viewports with 1:1 aligned columns (`null` = empty, `lines == null`
///   = simple strip, `lines != null` = shared immutable `_Strip`).
/// - **Global single-strip fallback (> 64 strips):** wide local-space scenes
///   store one unpartitioned `_Strip` (`_isGlobal = true`) with no coordinate
///   limit or variable-shift machinery.
/// - **64x64 coarse overdraw culling & per-strip 64-bit `yMask`:** rejects
///   vertical misses in O(1) and drops provably subsumed rects on >1.5x overdraw.
library;

import 'dart:math' show max, min;
import 'dart:typed_data';

/// Fixed strip width = 2^8 = 256 px; up to 64 strips covers ~16,384 px wide.
const int _stripShift = 8;
const int _maxStrips = 64;

/// Leading lines scanned linearly before switching to binary search.
const int _binarySearchThreshold = 10;

const int _minI32 = -0x80000000;
const int _maxI32 = 0x7FFFFFFF;

/// Immutable integer rectangle with half-open coordinates `[left, right) x [top, bottom)`.
final class IRect {
  const IRect.fromLTRB(this.left, this.top, this.right, this.bottom);

  const IRect.fromXYWH(int x, int y, int width, int height)
      : left = x,
        top = y,
        right = x + width,
        bottom = y + height;

  static const IRect empty = IRect.fromLTRB(0, 0, 0, 0);

  final int left;
  final int top;
  final int right;
  final int bottom;

  @pragma('vm:prefer-inline')
  int get width => right - left;
  @pragma('vm:prefer-inline')
  int get height => bottom - top;
  @pragma('vm:prefer-inline')
  bool get isEmpty => left >= right || top >= bottom;
  @pragma('vm:prefer-inline')
  int get area => isEmpty ? 0 : (right - left) * (bottom - top);

  @pragma('vm:prefer-inline')
  bool contains(IRect o) =>
      !isEmpty &&
      !o.isEmpty &&
      left <= o.left &&
      top <= o.top &&
      right >= o.right &&
      bottom >= o.bottom;

  @pragma('vm:prefer-inline')
  bool intersectsWithRect(IRect o) =>
      !isEmpty &&
      !o.isEmpty &&
      left < o.right &&
      o.left < right &&
      top < o.bottom &&
      o.top < bottom;

  @pragma('vm:prefer-inline')
  bool intersectsLTRB(int l, int t, int r, int b) =>
      !isEmpty &&
      l < r &&
      t < b &&
      left < r &&
      l < right &&
      top < b &&
      t < bottom;

  IRect union(IRect o) {
    if (isEmpty) return o;
    if (o.isEmpty) return this;
    return IRect.fromLTRB(
      min(left, o.left),
      min(top, o.top),
      max(right, o.right),
      max(bottom, o.bottom),
    );
  }

  IRect? intersection(IRect o) {
    final l = max(left, o.left);
    final t = max(top, o.top);
    final r = min(right, o.right);
    final b = min(bottom, o.bottom);
    return (l < r && t < b) ? IRect.fromLTRB(l, t, r, b) : null;
  }

  @override
  bool operator ==(Object other) =>
      other is IRect &&
      left == other.left &&
      top == other.top &&
      right == other.right &&
      bottom == other.bottom;

  @override
  int get hashCode => Object.hash(left, top, right, bottom);

  @override
  String toString() => 'IRect($left, $top, $right, $bottom)';
}

// ---------------------------------------------------------------------------
// Zero-cost extension-type views over packed `Int32List` buffers.
// All wrappers erase to `Int32List` at compile time (zero heap overhead).
// ---------------------------------------------------------------------------

/// Stride-4 view over `[left, top, right, bottom, ...]`.
extension type const _RectList._(Int32List raw) {
  @pragma('vm:prefer-inline')
  factory _RectList(Int32List raw) => _RectList._(raw);

  @pragma('vm:prefer-inline')
  int get count => raw.length >>> 2;

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int left(int i) => raw[i << 2];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int top(int i) => raw[(i << 2) + 1];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int right(int i) => raw[(i << 2) + 2];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int bottom(int i) => raw[(i << 2) + 3];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void set(int i, int l, int t, int r, int b) {
    final k = i << 2;
    // Write highest offset first so RangeAnalysis dominates the lower 3 checks.
    raw[k + 3] = b;
    raw[k + 2] = r;
    raw[k + 1] = t;
    raw[k] = l;
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void copyFrom(int dst, _RectList src, int srcIdx) {
    final d = dst << 2;
    final s = srcIdx << 2;
    final sr = src.raw;
    raw[d + 3] = sr[s + 3];
    raw[d + 2] = sr[s + 2];
    raw[d + 1] = sr[s + 1];
    raw[d] = sr[s];
  }
}

/// Stride-2 view over horizontal spans `[left, right, ...]`.
extension type const _SpanList._(Int32List raw) {
  @pragma('vm:prefer-inline')
  factory _SpanList(Int32List raw) => _SpanList._(raw);

  @pragma('vm:prefer-inline')
  int get count => raw.length >>> 1;

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int left(int i) => raw[i << 1];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int right(int i) => raw[(i << 1) + 1];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void set(int i, int l, int r) {
    final k = i << 1;
    raw[k + 1] = r;
    raw[k] = l;
  }
}

/// Stride-3 view over vertical bands `[top, bottom, spanEnd, ...]`.
/// `spanEnd` is a logical span index (`0..spans.count`), not a raw int32 offset.
extension type const _LineList._(Int32List raw) {
  @pragma('vm:prefer-inline')
  factory _LineList(Int32List raw) => _LineList._(raw);

  @pragma('vm:prefer-inline')
  int get count => raw.length ~/ 3;

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int top(int i) => raw[i * 3];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int bottom(int i) => raw[i * 3 + 1];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int spanEnd(int i) => raw[i * 3 + 2];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int spanStart(int i) => i == 0 ? 0 : raw[i * 3 - 1];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void set(int i, int top, int bottom, int spanEnd) {
    final k = i * 3;
    raw[k + 2] = spanEnd;
    raw[k + 1] = bottom;
    raw[k] = top;
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void setBottom(int i, int bottom) => raw[i * 3 + 1] = bottom;
}

/// Stride-3 view over sweep-line active rects `[left, right, bottom, ...]`.
extension type const _ActiveList._(Int32List raw) {
  @pragma('vm:prefer-inline')
  factory _ActiveList(Int32List raw) => _ActiveList._(raw);

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int left(int i) => raw[i * 3];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int right(int i) => raw[i * 3 + 1];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int bottom(int i) => raw[i * 3 + 2];

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void set(int i, int l, int r, int b) {
    final k = i * 3;
    raw[k + 2] = b;
    raw[k + 1] = r;
    raw[k] = l;
  }
}

/// Growable flat `Int32List` builder tracking logical element `count` at `stride`.
final class _PackedBuf {
  _PackedBuf(this.stride, [int initialElements = 16])
      : data = Int32List((initialElements < 4 ? 4 : initialElements) * stride);

  final int stride;
  Int32List data;
  int count = 0;

  @pragma('vm:prefer-inline')
  _RectList get rects => _RectList(data);
  @pragma('vm:prefer-inline')
  _SpanList get spans => _SpanList(data);
  @pragma('vm:prefer-inline')
  _LineList get lines => _LineList(data);
  @pragma('vm:prefer-inline')
  _ActiveList get active => _ActiveList(data);

  @pragma('vm:prefer-inline')
  void ensureExtra(int extraElements) {
    final needed = (count + extraElements) * stride;
    if (needed > data.length) _grow(needed);
  }

  // Keep the cold reallocation path out-of-line so hot `ensureExtra`/`push*`
  // callers inline cleanly without inflating code size or register pressure.
  @pragma('vm:never-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void _grow(int needed) {
    var cap = data.length;
    while (cap < needed) {
      cap <<= 1;
    }
    data = Int32List(cap)..setRange(0, count * stride, data);
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void pushSpan(int l, int r) {
    ensureExtra(1);
    spans.set(count++, l, r);
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void pushLine(int top, int bot, int spanEnd) {
    ensureExtra(1);
    lines.set(count++, top, bot, spanEnd);
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void pushActive(int l, int r, int b) {
    ensureExtra(1);
    active.set(count++, l, r, b);
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void pushRect(int l, int t, int r, int b) {
    ensureExtra(1);
    rects.set(count++, l, t, r, b);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void insertActive(int pos, int l, int r, int b) {
    ensureExtra(1);
    final raw = data;
    final start = pos * 3;
    for (var k = count * 3 - 1; k >= start; k--) {
      raw[k + 3] = raw[k];
    }
    active.set(pos, l, r, b);
    count++;
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void extendElements(Int32List src, int startElem, int endElem) {
    final n = endElem - startElem;
    if (n <= 0) return;
    ensureExtra(n);
    data.setRange(
      count * stride,
      (count + n) * stride,
      src,
      startElem * stride,
    );
    count += n;
  }

  /// Always allocates a fresh exact-sized copy (safe to call on reused scratch buffers).
  @pragma('vm:unsafe:no-bounds-checks')
  Int32List copyExactList() {
    final len = count * stride;
    return Int32List(len)..setRange(0, len, data);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  Int32List toExactList() {
    final len = count * stride;
    return len == data.length ? data : (Int32List(len)..setRange(0, len, data));
  }
}

// ---------------------------------------------------------------------------
// Isolate-local scratch buffers (Dart isolates are single-threaded, so reusing
// temporary buffers avoids repeated GC allocation and zero-fill overhead).
// ---------------------------------------------------------------------------

final Int32List _radixCounts = Int32List(256);
final _PackedBuf _radixDstBuf = _PackedBuf(4, 256);
final Int64List _cullGrid = Int64List(64);
final _PackedBuf _cullKept = _PackedBuf(4, 256);
final _PackedBuf _workScratch = _PackedBuf(4, 256);
final _PackedBuf _activeScratch = _PackedBuf(3, 64);
final _PackedBuf _buildLines = _PackedBuf(3, 256);
final _PackedBuf _buildSpans = _PackedBuf(2, 512);
final Int32List _tmpLineA = Int32List(3);
final Int32List _tmpSpanA = Int32List(2);
final Int32List _tmpLineB = Int32List(3);
final Int32List _tmpSpanB = Int32List(2);
final List<_PackedBuf> _stripBuckets = List<_PackedBuf>.generate(
  _maxStrips,
  (_) => _PackedBuf(4, 64),
  growable: false,
);

// ---------------------------------------------------------------------------
// Core bitmask, search, sort, and span helpers
// ---------------------------------------------------------------------------

/// Bitmask with bits `lo..hi` set (`0 <= lo < hi <= 64`, native 64-bit int).
@pragma('vm:prefer-inline')
int _bitRange(int lo, int hi) {
  final count = hi - lo;
  return (count >= 64 ? -1 : ((1 << count) - 1)) << lo;
}

/// Smallest right-shift mapping `[0, extent)` into 64 buckets (`0..64`).
/// Masking with `0xFFFFFFFF` lets Dart AOT prove Smi and emit a single `clz`.
@pragma('vm:prefer-inline')
int _maskShift64(int extent) =>
    extent <= 64 ? 0 : (((extent - 1) & 0xFFFFFFFF).bitLength) - 6;

@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
int _binarySearchLines(_LineList lines, int n, int targetTop) {
  var lo = _binarySearchThreshold + 1;
  var hi = n;
  while (lo < hi) {
    final mid = (lo + hi) >>> 1;
    if (lines.bottom(mid) <= targetTop) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
int _findFirstLineAfter(_LineList lines, int n, int targetTop) {
  if (n > _binarySearchThreshold &&
      lines.bottom(_binarySearchThreshold) <= targetTop) {
    return _binarySearchLines(lines, n, targetTop);
  }
  var i = 0;
  while (i < n && lines.bottom(i) <= targetTop) {
    i++;
  }
  return i;
}

@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
bool _spansEq(_SpanList a, int a0, int a1, _SpanList b, int b0, int b1) {
  final n = a1 - a0;
  if (n != b1 - b0) return false;
  for (var k = 0; k < n; k++) {
    if (a.left(a0 + k) != b.left(b0 + k) ||
        a.right(a0 + k) != b.right(b0 + k)) {
      return false;
    }
  }
  return true;
}

@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
bool _spansIntersect(_SpanList a, int a0, int a1, _SpanList b, int b0, int b1) {
  var i = a0;
  var j = b0;
  while (i < a1 && j < b1) {
    if (a.right(i) <= b.left(j)) {
      i++;
    } else if (b.right(j) <= a.left(i)) {
      j++;
    } else {
      return true;
    }
  }
  return false;
}

/// Adaptive 8-bit LSD radix sort of `_RectList` by `top` (insertion sort < 64).
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
_RectList _radixSortByTop(_RectList rects, int count, int minTop, int maxTop) {
  if (count < 2 || minTop == maxTop) return rects;

  if (count < 64) {
    for (var i = 1; i < count; i++) {
      final l = rects.left(i);
      final t = rects.top(i);
      final r = rects.right(i);
      final b = rects.bottom(i);
      var j = i;
      while (j > 0 && rects.top(j - 1) > t) {
        rects.copyFrom(j, rects, j - 1);
        j--;
      }
      rects.set(j, l, t, r, b);
    }
    return rects;
  }

  final range = (maxTop - minTop) & 0xFFFFFFFF;
  final passes = (range.bitLength + 7) >> 3;
  var src = rects;
  _radixDstBuf.count = 0;
  _radixDstBuf.ensureExtra(count);
  var dst = _radixDstBuf.rects;
  final counts = _radixCounts;

  for (var pass = 0; pass < passes; pass++) {
    final shift = pass << 3;
    counts.fillRange(0, 256, 0);
    for (var i = 0; i < count; i++) {
      counts[(((src.top(i) - minTop) & 0xFFFFFFFF) >>> shift) & 0xFF]++;
    }
    var sum = 0;
    for (var b = 0; b < 256; b++) {
      final c = counts[b];
      counts[b] = sum;
      sum += c;
    }
    for (var i = 0; i < count; i++) {
      final bucket = (((src.top(i) - minTop) & 0xFFFFFFFF) >>> shift) & 0xFF;
      dst.copyFrom(counts[bucket]++, src, i);
    }
    final tmp = src;
    src = dst;
    dst = tmp;
  }
  return src;
}

// ---------------------------------------------------------------------------
// Per-strip representation and operations
// ---------------------------------------------------------------------------

/// Immutable strip slot: `lines == null` means a solid rectangle (`Simple`);
/// `lines != null` holds local Y-X bands (`Complex`), shared by GC reference.
final class _Strip {
  _Strip.simple(this.bounds)
      : area = bounds.area,
        yMask = 0,
        yShift = 0,
        lines = null,
        spans = null;

  _Strip.complex(
    this.bounds,
    this.area,
    this.yMask,
    this.yShift,
    this.lines,
    this.spans,
  );

  final IRect bounds;
  final int area;
  final int yMask;
  final int yShift;
  final Int32List? lines;
  final Int32List? spans;

  bool get isSimple => lines == null;
  @pragma('vm:prefer-inline')
  int get spanCount => spans == null ? 1 : _SpanList(spans!).count;

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  _LineList _linesView(Int32List tmp) {
    final l = lines;
    if (l != null) return _LineList(l);
    tmp[0] = bounds.top;
    tmp[1] = bounds.bottom;
    tmp[2] = 1;
    return _LineList(tmp);
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  _SpanList _spansView(Int32List tmp) {
    final s = spans;
    if (s != null) return _SpanList(s);
    tmp[0] = bounds.left;
    tmp[1] = bounds.right;
    return _SpanList(tmp);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  bool intersectsLTRB(int rl, int rt, int rr, int rb) {
    if (!bounds.intersectsLTRB(rl, rt, rr, rb)) return false;
    final rawLines = lines;
    if (rawLines == null) return true;

    // Reject vertical gaps in O(1) using the 64-bit Y-occupancy bitmask.
    final b0 = (max(rt, bounds.top) - bounds.top) >>> yShift;
    final b1 = (min(rb, bounds.bottom) - 1 - bounds.top) >>> yShift;
    if ((yMask & _bitRange(b0, b1 + 1)) == 0) return false;

    final ls = _LineList(rawLines);
    final sp = _SpanList(spans!);
    final n = ls.count;
    var i = _findFirstLineAfter(ls, n, rt);
    if (i >= n) return false;

    var sb = ls.spanStart(i);
    while (i < n && ls.top(i) < rb) {
      final se = ls.spanEnd(i);
      for (var k = sb; k < se; k++) {
        if (sp.left(k) >= rr) break;
        if (sp.right(k) > rl) return true;
      }
      sb = se;
      i++;
    }
    return false;
  }

  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  bool intersectsStrip(_Strip o) {
    if (!bounds.intersectsWithRect(o.bounds)) return false;
    final rawA = lines;
    final rawB = o.lines;
    if (rawA == null) {
      return rawB == null ||
          o.intersectsLTRB(
              bounds.left, bounds.top, bounds.right, bounds.bottom);
    }
    if (rawB == null) {
      final b = o.bounds;
      return intersectsLTRB(b.left, b.top, b.right, b.bottom);
    }

    final aLines = _LineList(rawA);
    final bLines = _LineList(rawB);
    final aSpans = _SpanList(spans!);
    final bSpans = _SpanList(o.spans!);
    final aCount = aLines.count;
    final bCount = bLines.count;
    var ai = 0;
    var bi = 0;
    if (aCount > _binarySearchThreshold &&
        aLines.bottom(_binarySearchThreshold) <= bLines.top(0)) {
      ai = _binarySearchLines(aLines, aCount, bLines.top(0));
    } else if (bCount > _binarySearchThreshold &&
        bLines.bottom(_binarySearchThreshold) <= aLines.top(0)) {
      bi = _binarySearchLines(bLines, bCount, aLines.top(0));
    }
    if (ai >= aCount || bi >= bCount) return false;

    var aSb = aLines.spanStart(ai);
    var bSb = bLines.spanStart(bi);
    while (ai < aCount && bi < bCount) {
      final aTop = aLines.top(ai);
      final aBot = aLines.bottom(ai);
      final aSe = aLines.spanEnd(ai);
      final bTop = bLines.top(bi);
      final bBot = bLines.bottom(bi);
      final bSe = bLines.spanEnd(bi);

      if (aBot <= bTop) {
        aSb = aSe;
        ai++;
      } else if (bBot <= aTop) {
        bSb = bSe;
        bi++;
      } else {
        if (_spansIntersect(aSpans, aSb, aSe, bSpans, bSb, bSe)) return true;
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

/// Finalizes a `_Strip`, computing exact area & 64-bit `yMask` and collapsing to
/// simple if it completely fills `bounds`.
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
_Strip? _finalizeStrip(IRect bounds, _PackedBuf linesBuf, _PackedBuf spansBuf) {
  if (spansBuf.count == 0) return null;
  if (spansBuf.count == 1) return _Strip.simple(bounds);

  final ls = linesBuf.lines;
  final sp = spansBuf.spans;
  final lineCount = linesBuf.count;
  final yShift = _maskShift64(bounds.height);

  var yMask = 0;
  var area = 0;
  var sb = 0;
  for (var i = 0; i < lineCount; i++) {
    final lTop = ls.top(i);
    final lBot = ls.bottom(i);
    final se = ls.spanEnd(i);
    var wSum = 0;
    for (var k = sb; k < se; k++) {
      wSum += sp.right(k) - sp.left(k);
    }
    area += wSum * (lBot - lTop);
    final b0 = (lTop - bounds.top) >>> yShift;
    final b1 = (lBot - 1 - bounds.top) >>> yShift;
    yMask |= _bitRange(b0, b1 + 1);
    sb = se;
  }

  if (area == bounds.area) return _Strip.simple(bounds);
  return _Strip.complex(
    bounds,
    area,
    yMask,
    yShift,
    linesBuf.copyExactList(),
    spansBuf.copyExactList(),
  );
}

@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
void _commitSpans(
    _PackedBuf lines, _PackedBuf spans, int top, int bot, int mark) {
  final n = lines.count;
  if (n > 0 && lines.lines.bottom(n - 1) == top) {
    final prev = n - 1;
    final ls = lines.lines;
    if (_spansEq(spans.spans, ls.spanStart(prev), ls.spanEnd(prev), spans.spans,
        mark, spans.count)) {
      spans.count = mark;
      ls.setBottom(prev, bot);
      return;
    }
  }
  lines.pushLine(top, bot, spans.count);
}

@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
void _appendLine(
  _PackedBuf lines,
  _PackedBuf spans,
  int top,
  int bot,
  _SpanList src,
  int s0,
  int s1,
) {
  final n = lines.count;
  if (n > 0 && lines.lines.bottom(n - 1) == top) {
    final prev = n - 1;
    final ls = lines.lines;
    if (_spansEq(
        spans.spans, ls.spanStart(prev), ls.spanEnd(prev), src, s0, s1)) {
      ls.setBottom(prev, bot);
      return;
    }
  }
  spans.extendElements(src.raw, s0, s1);
  lines.pushLine(top, bot, spans.count);
}

@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
void _appendTailLines(
  _PackedBuf lines,
  _PackedBuf spans,
  _LineList remLines,
  int start,
  int remCount,
  _SpanList remSpans,
  int sb,
  int curTop,
) {
  if (start >= remCount) return;
  final firstSe = remLines.spanEnd(start);
  _appendLine(
    lines,
    spans,
    max(curTop, remLines.top(start)),
    remLines.bottom(start),
    remSpans,
    sb,
    firstSe,
  );
  final next = start + 1;
  if (next >= remCount) return;

  final delta = spans.count - firstSe;
  spans.extendElements(remSpans.raw, firstSe, remLines.spanEnd(remCount - 1));
  lines.ensureExtra(remCount - next);
  final outL = lines.lines;
  var dst = lines.count;
  for (var i = next; i < remCount; i++) {
    outL.set(dst++, remLines.top(i), remLines.bottom(i),
        remLines.spanEnd(i) + delta);
  }
  lines.count = dst;
}

@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
int _drainSpanTail(
  _SpanList out,
  int outIdx,
  int curL,
  int curR,
  _SpanList src,
  int idx,
  int end,
) {
  while (idx < end) {
    final nl = src.left(idx);
    final nr = src.right(idx);
    idx++;
    if (nl > curR) {
      out.set(outIdx++, curL, curR);
      out.set(outIdx++, nl, nr);
      if (idx < end) {
        out.raw.setRange(
            outIdx << 1, (outIdx + end - idx) << 1, src.raw, idx << 1);
        outIdx += end - idx;
      }
      return outIdx;
    }
    if (nr > curR) curR = nr;
  }
  out.set(outIdx++, curL, curR);
  return outIdx;
}

@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
void _unionLineSpans(
  _PackedBuf dst,
  _SpanList a,
  int a0,
  int a1,
  _SpanList b,
  int b0,
  int b1,
) {
  dst.ensureExtra((a1 - a0) + (b1 - b0));
  final out = dst.spans;
  var outIdx = dst.count;
  var i = a0;
  var j = b0;
  int curL;
  int curR;
  if (a.left(i) < b.left(j)) {
    curL = a.left(i);
    curR = a.right(i++);
  } else {
    curL = b.left(j);
    curR = b.right(j++);
  }

  while (i < a1 && j < b1) {
    int nl;
    int nr;
    if (a.left(i) < b.left(j)) {
      nl = a.left(i);
      nr = a.right(i++);
    } else {
      nl = b.left(j);
      nr = b.right(j++);
    }
    if (nl > curR) {
      out.set(outIdx++, curL, curR);
      curL = nl;
      curR = nr;
    } else if (nr > curR) {
      curR = nr;
    }
  }

  dst.count = i < a1
      ? _drainSpanTail(out, outIdx, curL, curR, a, i, a1)
      : _drainSpanTail(out, outIdx, curL, curR, b, j, b1);
}

@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
int _intersectLineSpans(
  _PackedBuf dst,
  _SpanList a,
  int a0,
  int a1,
  _SpanList b,
  int b0,
  int b1,
) {
  if (a.left(a0) >= b.right(b1 - 1) || b.left(b0) >= a.right(a1 - 1)) return 0;
  final startCount = dst.count;
  dst.ensureExtra((a1 - a0) + (b1 - b0));
  final out = dst.spans;
  var outIdx = startCount;
  var i = a0;
  var j = b0;

  while (i < a1 && j < b1) {
    final al = a.left(i);
    final ar = a.right(i);
    final bl = b.left(j);
    final br = b.right(j);
    if (ar <= bl) {
      i++;
    } else if (br <= al) {
      j++;
    } else {
      final r = min(ar, br);
      out.set(outIdx++, max(al, bl), r);
      if (ar == r) i++;
      if (br == r) j++;
    }
  }
  dst.count = outIdx;
  return outIdx - startCount;
}

/// Builds a `_Strip` from non-empty rects already clipped to one strip and
/// pre-sorted by `top`.
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
_Strip? _buildStrip(_RectList rects, int rectCount, _PackedBuf activeBuf) {
  if (rectCount == 0) return null;
  if (rectCount == 1) {
    return _Strip.simple(
      IRect.fromLTRB(
          rects.left(0), rects.top(0), rects.right(0), rects.bottom(0)),
    );
  }

  var minL = rects.left(0);
  var maxR = rects.right(0);
  var maxB = rects.bottom(0);
  for (var i = 1; i < rectCount; i++) {
    minL = min(minL, rects.left(i));
    maxR = max(maxR, rects.right(i));
    maxB = max(maxB, rects.bottom(i));
  }
  final bounds = IRect.fromLTRB(minL, rects.top(0), maxR, maxB);

  final lines = _buildLines;
  final spans = _buildSpans;
  lines.count = 0;
  spans.count = 0;
  lines.ensureExtra(rectCount);
  spans.ensureExtra(rectCount * 2);
  activeBuf.count = 0;

  var nextRect = 0;
  var curY = _minI32;
  var minActiveBottom = _maxI32;

  while (nextRect < rectCount || activeBuf.count > 0) {
    if (curY >= minActiveBottom) {
      final a = activeBuf.active;
      var write = 0;
      for (var i = 0; i < activeBuf.count; i++) {
        if (a.bottom(i) > curY) {
          if (write != i) a.set(write, a.left(i), a.right(i), a.bottom(i));
          write++;
        }
      }
      activeBuf.count = write;
    }

    if (activeBuf.count == 0) {
      if (nextRect >= rectCount) break;
      curY = rects.top(nextRect);
    }

    // Insert rects entering at `curY` sorted by `left`, skipping dominated rects.
    while (nextRect < rectCount && rects.top(nextRect) <= curY) {
      final rl = rects.left(nextRect);
      final rr = rects.right(nextRect);
      final rb = rects.bottom(nextRect);
      nextRect++;

      final aCount = activeBuf.count;
      if (aCount == 0) {
        activeBuf.pushActive(rl, rr, rb);
        continue;
      }

      final a = activeBuf.active;
      if (a.left(aCount - 1) <= rl) {
        if (a.right(aCount - 1) < rr || a.bottom(aCount - 1) < rb) {
          activeBuf.pushActive(rl, rr, rb);
        }
        continue;
      }

      int pos;
      if (aCount <= 16) {
        pos = aCount;
        while (pos > 0 && a.left(pos - 1) > rl) {
          pos--;
        }
      } else {
        var lo = 0;
        var hi = aCount;
        while (lo < hi) {
          final mid = (lo + hi) >>> 1;
          if (a.left(mid) <= rl) {
            lo = mid + 1;
          } else {
            hi = mid;
          }
        }
        pos = lo;
      }

      if (pos > 0 && a.right(pos - 1) >= rr && a.bottom(pos - 1) >= rb) {
        continue;
      }
      activeBuf.insertActive(pos, rl, rr, rb);
    }

    // Sweep active list: emit merged X-spans, find min bottom, drop dominated rects.
    final a = activeBuf.active;
    final aCount = activeBuf.count;
    final spanMark = spans.count;
    spans.ensureExtra(aCount);
    final spOut = spans.spans;
    var spIdx = spanMark;

    var startX = a.left(0);
    var endX = a.right(0);
    var endY = a.bottom(0);
    var domR = endX;
    var domB = endY;
    var write = 1;

    for (var i = 1; i < aCount; i++) {
      final rl = a.left(i);
      final rr = a.right(i);
      final rb = a.bottom(i);
      if (rr <= domR && rb <= domB) continue;
      if (write != i) a.set(write, rl, rr, rb);
      write++;
      if (rl >= domR || (rr >= domR && rb >= domB)) {
        domR = rr;
        domB = rb;
      }
      if (rl > endX) {
        spOut.set(spIdx++, startX, endX);
        startX = rl;
        endX = rr;
      } else if (rr > endX) {
        endX = rr;
      }
      if (rb < endY) endY = rb;
    }
    activeBuf.count = write;
    spOut.set(spIdx++, startX, endX);
    spans.count = spIdx;

    minActiveBottom = endY;
    if (nextRect < rectCount) endY = min(endY, rects.top(nextRect));
    _commitSpans(lines, spans, curY, endY, spanMark);
    curY = endY;
  }

  return _finalizeStrip(bounds, lines, spans);
}

@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
_Strip? _unionStrips(_Strip? a, _Strip? b) {
  if (a == null) return b;
  if (b == null) return a;
  final ab = a.bounds;
  final bb = b.bounds;
  if (a.isSimple && ab.contains(bb)) return a;
  if (b.isSimple && bb.contains(ab)) return b;
  if (a.isSimple && b.isSimple) {
    if ((ab.left == bb.left &&
            ab.right == bb.right &&
            ab.top <= bb.bottom &&
            bb.top <= ab.bottom) ||
        (ab.top == bb.top &&
            ab.bottom == bb.bottom &&
            ab.left <= bb.right &&
            bb.left <= ab.right)) {
      return _Strip.simple(ab.union(bb));
    }
  }

  final aLines = a._linesView(_tmpLineA);
  final aSpans = a._spansView(_tmpSpanA);
  final bLines = b._linesView(_tmpLineB);
  final bSpans = b._spansView(_tmpSpanB);
  final aCount = aLines.count;
  final bCount = bLines.count;
  final lines = _buildLines;
  final spans = _buildSpans;
  lines.count = 0;
  spans.count = 0;
  lines.ensureExtra(aCount + bCount);
  spans.ensureExtra(aSpans.count + bSpans.count);

  var ai = 0;
  var bi = 0;
  var aSb = 0;
  var bSb = 0;
  var curTop = _minI32;
  while (ai < aCount && bi < bCount) {
    final aTop = max(curTop, aLines.top(ai));
    final alBot = aLines.bottom(ai);
    final aSe = aLines.spanEnd(ai);
    final bTop = max(curTop, bLines.top(bi));
    final blBot = bLines.bottom(bi);
    final bSe = bLines.spanEnd(bi);

    if (aTop < bTop) {
      final bot = min(alBot, bTop);
      _appendLine(lines, spans, aTop, bot, aSpans, aSb, aSe);
      curTop = bot;
      if (curTop == alBot) {
        aSb = aSe;
        ai++;
      }
    } else if (bTop < aTop) {
      final bot = min(blBot, aTop);
      _appendLine(lines, spans, bTop, bot, bSpans, bSb, bSe);
      curTop = bot;
      if (curTop == blBot) {
        bSb = bSe;
        bi++;
      }
    } else {
      final bot = min(alBot, blBot);
      final mark = spans.count;
      _unionLineSpans(spans, aSpans, aSb, aSe, bSpans, bSb, bSe);
      _commitSpans(lines, spans, aTop, bot, mark);
      curTop = bot;
      if (curTop == alBot) {
        aSb = aSe;
        ai++;
      }
      if (curTop == blBot) {
        bSb = bSe;
        bi++;
      }
    }
  }

  _appendTailLines(lines, spans, aLines, ai, aCount, aSpans, aSb, curTop);
  _appendTailLines(lines, spans, bLines, bi, bCount, bSpans, bSb, curTop);
  return _finalizeStrip(ab.union(bb), lines, spans);
}

@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
_Strip? _intersectStrips(_Strip? a, _Strip? b) {
  if (a == null || b == null) return null;
  final ab = a.bounds;
  final bb = b.bounds;
  if (!ab.intersectsWithRect(bb)) return null;
  if (a.isSimple && b.isSimple) return _Strip.simple(ab.intersection(bb)!);
  if (a.isSimple && ab.contains(bb)) return b;
  if (b.isSimple && bb.contains(ab)) return a;

  final aLines = a._linesView(_tmpLineA);
  final aSpans = a._spansView(_tmpSpanA);
  final bLines = b._linesView(_tmpLineB);
  final bSpans = b._spansView(_tmpSpanB);
  final aCount = aLines.count;
  final bCount = bLines.count;
  var ai = 0;
  var bi = 0;
  if (aCount > _binarySearchThreshold &&
      aLines.bottom(_binarySearchThreshold) <= bLines.top(0)) {
    ai = _binarySearchLines(aLines, aCount, bLines.top(0));
  } else if (bCount > _binarySearchThreshold &&
      bLines.bottom(_binarySearchThreshold) <= aLines.top(0)) {
    bi = _binarySearchLines(bLines, bCount, aLines.top(0));
  }
  if (ai >= aCount || bi >= bCount) return null;

  final outLines = _buildLines;
  final outSpans = _buildSpans;
  outLines.count = 0;
  outSpans.count = 0;
  var minL = _maxI32;
  var maxR = _minI32;
  var firstTop = 0;
  var lastBot = 0;
  var aSb = aLines.spanStart(ai);
  var bSb = bLines.spanStart(bi);
  var curTop = _minI32;

  while (ai < aCount && bi < bCount) {
    final aTop = max(curTop, aLines.top(ai));
    final alBot = aLines.bottom(ai);
    final aSe = aLines.spanEnd(ai);
    final bTop = max(curTop, bLines.top(bi));
    final blBot = bLines.bottom(bi);
    final bSe = bLines.spanEnd(bi);

    if (alBot <= bTop) {
      aSb = aSe;
      ai++;
    } else if (blBot <= aTop) {
      bSb = bSe;
      bi++;
    } else {
      final top = max(aTop, bTop);
      final bot = min(alBot, blBot);
      final mark = outSpans.count;
      if (_intersectLineSpans(outSpans, aSpans, aSb, aSe, bSpans, bSb, bSe) >
          0) {
        if (outLines.count == 0) firstTop = top;
        minL = min(minL, outSpans.spans.left(mark));
        maxR = max(maxR, outSpans.spans.right(outSpans.count - 1));
        lastBot = bot;
        _commitSpans(outLines, outSpans, top, bot, mark);
      }
      curTop = bot;
      if (curTop == alBot) {
        aSb = aSe;
        ai++;
      }
      if (curTop == blBot) {
        bSb = bSe;
        bi++;
      }
    }
  }

  return outLines.count == 0
      ? null
      : _finalizeStrip(
          IRect.fromLTRB(minL, firstTop, maxR, lastBot), outLines, outSpans);
}

/// 2-pass zero-division 64x64 coarse full-coverage filter for high-overdraw inputs.
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
_PackedBuf _coarseCullOverdraw(_RectList input, int count, IRect bounds) {
  final sx = _maskShift64(bounds.width);
  final sy = _maskShift64(bounds.height);
  final mx = (1 << sx) - 1;
  final my = (1 << sy) - 1;
  final minBigW = 2 << sx;
  final minBigH = 2 << sy;
  final bl = bounds.left;
  final bt = bounds.top;

  final grid = _cullGrid;
  grid.fillRange(0, 64, 0);
  final kept = _cullKept;
  kept.count = 0;
  kept.ensureExtra(count >> 1);

  for (var pass = 0; pass < 2; pass++) {
    final passBig = pass == 0;
    for (var i = 0; i < count; i++) {
      final rl = input.left(i);
      final rt = input.top(i);
      final rr = input.right(i);
      final rb = input.bottom(i);
      final w = rr - rl;
      final h = rb - rt;
      if (w <= 0 || h <= 0 || (w >= minBigW && h >= minBigH) != passBig)
        continue;

      final dl = rl - bl;
      final dr = rr - bl;
      final dt = rt - bt;
      final db = rb - bt;
      final need = _bitRange(dl >>> sx, (dr + mx) >>> sx);
      final cy0 = dt >>> sy;
      final cy1 = (db + my) >>> sy;
      var covered = true;
      for (var row = cy0; row < cy1; row++) {
        if ((grid[row] & need) != need) {
          covered = false;
          break;
        }
      }
      if (covered) continue;

      kept.pushRect(rl, rt, rr, rb);
      if (passBig) {
        final fx0 = (dl + mx) >>> sx;
        final fx1 = dr >>> sx;
        final fy0 = (dt + my) >>> sy;
        final fy1 = db >>> sy;
        if (fx0 < fx1 && fy0 < fy1) {
          final stamp = _bitRange(fx0, fx1);
          for (var row = fy0; row < fy1; row++) {
            grid[row] |= stamp;
          }
        }
      }
    }
  }
  return kept;
}

/// Balanced O(N log K) pairwise merge of strip slots into one global `_Strip`.
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:unsafe:no-interrupts')
_Strip? _mergeSlots(List<_Strip?> slots) {
  final cur = <_Strip>[
    for (final s in slots)
      if (s != null) s
  ];
  var len = cur.length;
  while (len > 1) {
    var out = 0;
    for (var i = 0; i < len; i += 2) {
      cur[out++] = i + 1 < len ? _unionStrips(cur[i], cur[i + 1])! : cur[i];
    }
    len = out;
  }
  return len == 0 ? null : cur[0];
}

// ---------------------------------------------------------------------------
// Public FastRegion API
// ---------------------------------------------------------------------------

/// Clean-slate pure Dart region using fixed 256 px X-strips (<= 16,384 px wide)
/// with a single-strip global fallback for wider local-space scenes.
final class FastRegion {
  const FastRegion._(
      this.bounds, this._firstStrip, this._isGlobal, this._strips);

  /// Empty region singleton (zero allocations).
  static const FastRegion empty = FastRegion._(IRect.empty, 0, false, null);

  factory FastRegion.fromRect(IRect rect) =>
      rect.isEmpty ? empty : FastRegion._(rect, 0, false, null);

  factory FastRegion.fromLTRB(int l, int t, int r, int b) =>
      FastRegion.fromRect(IRect.fromLTRB(l, t, r, b));

  /// Creates a region from a list of `IRect` objects.
  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  factory FastRegion.fromRects(List<IRect> rects) {
    if (rects.isEmpty) return empty;
    final flat = _RectList(Int32List(rects.length << 2));
    var out = 0;
    for (final r in rects) {
      if (!r.isEmpty) flat.set(out++, r.left, r.top, r.right, r.bottom);
    }
    return out == 0 ? empty : FastRegion._fromRectList(flat, out);
  }

  /// Creates a region from a flat stride-4 `Int32List` `[l, t, r, b, ...]`.
  factory FastRegion.fromFlatRects(Int32List flatRects) => flatRects.isEmpty
      ? empty
      : FastRegion._fromRectList(_RectList(flatRects), flatRects.length >>> 2);

  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  factory FastRegion._fromRectList(_RectList input, int totalIn) {
    var minL = _maxI32;
    var minT = _maxI32;
    var maxR = _minI32;
    var maxB = _minI32;
    var maxT = _minI32;
    var count = 0;
    var inputArea = 0;
    var onlyIdx = 0;

    for (var i = 0; i < totalIn; i++) {
      final l = input.left(i);
      final t = input.top(i);
      final r = input.right(i);
      final b = input.bottom(i);
      if (l < r && t < b) {
        onlyIdx = i;
        count++;
        minL = min(minL, l);
        minT = min(minT, t);
        maxT = max(maxT, t);
        maxR = max(maxR, r);
        maxB = max(maxB, b);
        inputArea += (r - l) * (b - t);
      }
    }
    if (count == 0) return empty;
    if (count == 1) {
      return FastRegion.fromLTRB(
        input.left(onlyIdx),
        input.top(onlyIdx),
        input.right(onlyIdx),
        input.bottom(onlyIdx),
      );
    }

    final bounds = IRect.fromLTRB(minL, minT, maxR, maxB);
    final boundsArea = bounds.area;

    _RectList work;
    int workCount;
    if (count >= 128 && inputArea > boundsArea + (boundsArea >>> 1)) {
      final culled = _coarseCullOverdraw(input, totalIn, bounds);
      work = culled.rects;
      workCount = culled.count;
    } else if (count == totalIn) {
      _workScratch.count = 0;
      _workScratch.ensureExtra(count);
      _workScratch.data.setRange(0, count << 2, input.raw);
      work = _workScratch.rects;
      workCount = count;
    } else {
      _workScratch.count = 0;
      _workScratch.ensureExtra(count);
      work = _workScratch.rects;
      var out = 0;
      for (var i = 0; i < totalIn; i++) {
        if (input.left(i) < input.right(i) && input.top(i) < input.bottom(i)) {
          work.copyFrom(out++, input, i);
        }
      }
      workCount = out;
    }

    final sorted = _radixSortByTop(work, workCount, minT, maxT);
    final firstStrip = minL >> _stripShift;
    final spanStrips = ((maxR - 1) >> _stripShift) - firstStrip + 1;
    final activeScratch = _activeScratch;

    // Single strip (<= 256 px) or wide canvas (> 16,384 px): one unpartitioned strip.
    if (spanStrips <= 1 || spanStrips > _maxStrips) {
      final slot = _buildStrip(sorted, workCount, activeScratch);
      if (slot == null) return empty;
      if (slot.area == boundsArea) return FastRegion.fromRect(bounds);
      return FastRegion._(
        bounds,
        firstStrip,
        spanStrips > _maxStrips,
        List<_Strip?>.filled(1, slot),
      );
    }

    final buckets = _stripBuckets;
    for (var s = 0; s < spanStrips; s++) {
      buckets[s].count = 0;
    }

    for (var i = 0; i < workCount; i++) {
      final rl = sorted.left(i);
      final rt = sorted.top(i);
      final rr = sorted.right(i);
      final rb = sorted.bottom(i);
      final s0 = rl >> _stripShift;
      final s1 = (rr - 1) >> _stripShift;
      if (s0 == s1) {
        buckets[s0 - firstStrip].pushRect(rl, rt, rr, rb);
      } else {
        for (var s = s0; s <= s1; s++) {
          final sl = s << _stripShift;
          final sr = min((s + 1) << _stripShift, _maxI32);
          buckets[s - firstStrip].pushRect(max(rl, sl), rt, min(rr, sr), rb);
        }
      }
    }

    final strips = List<_Strip?>.filled(spanStrips, null);
    var totalArea = 0;
    for (var s = 0; s < spanStrips; s++) {
      final b = buckets[s];
      final slot = _buildStrip(b.rects, b.count, activeScratch);
      if (slot != null) {
        totalArea += slot.area;
        strips[s] = slot;
      }
    }
    return totalArea == boundsArea
        ? FastRegion.fromRect(bounds)
        : FastRegion._(bounds, firstStrip, false, strips);
  }

  static FastRegion _fromGlobal(_Strip? slot) {
    if (slot == null) return empty;
    if (slot.isSimple) return FastRegion.fromRect(slot.bounds);
    return FastRegion._(slot.bounds, 0, true, List<_Strip?>.filled(1, slot));
  }

  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  static FastRegion _fromStrips(int firstStrip, List<_Strip?> strips) {
    var firstNe = -1;
    for (var i = 0; i < strips.length; i++) {
      if (strips[i] != null) {
        firstNe = i;
        break;
      }
    }
    if (firstNe < 0) return empty;
    var lastNe = strips.length - 1;
    while (strips[lastNe] == null) {
      lastNe--;
    }

    final trimmed = (firstNe == 0 && lastNe == strips.length - 1)
        ? strips
        : List<_Strip?>.generate(
            lastNe - firstNe + 1,
            (i) => strips[firstNe + i],
            growable: false,
          );
    var minL = _maxI32;
    var minT = _maxI32;
    var maxR = _minI32;
    var maxB = _minI32;
    var totalArea = 0;
    for (var i = 0; i < trimmed.length; i++) {
      final s = trimmed[i];
      if (s != null) {
        final b = s.bounds;
        minL = min(minL, b.left);
        minT = min(minT, b.top);
        maxR = max(maxR, b.right);
        maxB = max(maxB, b.bottom);
        totalArea += s.area;
      }
    }
    final bounds = IRect.fromLTRB(minL, minT, maxR, maxB);
    return totalArea == bounds.area
        ? FastRegion.fromRect(bounds)
        : FastRegion._(bounds, firstStrip + firstNe, false, trimmed);
  }

  final IRect bounds;
  final int _firstStrip;
  final bool _isGlobal;
  final List<_Strip?>? _strips;

  bool get isEmpty => bounds.isEmpty;
  bool get isSimple => _strips == null;
  bool get isComplex => _strips != null;

  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  _Strip? _slotAt(int s) {
    final st = _strips;
    if (st == null) {
      final sl = s << _stripShift;
      final sr = min((s + 1) << _stripShift, _maxI32);
      final l = max(bounds.left, sl);
      final r = min(bounds.right, sr);
      return l < r
          ? _Strip.simple(IRect.fromLTRB(l, bounds.top, r, bounds.bottom))
          : null;
    }
    final idx = s - _firstStrip;
    return (idx >= 0 && idx < st.length) ? st[idx] : null;
  }

  _Strip? _toGlobalSlot() {
    final st = _strips;
    if (st == null) return isEmpty ? null : _Strip.simple(bounds);
    return _isGlobal ? st[0] : _mergeSlots(st);
  }

  /// Intersects a stripped region against one `_Strip` (either a simple rect or a global strip).
  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  static FastRegion _intersectStrippedWithSlot(
      FastRegion stripped, _Strip slot) {
    final st = stripped._strips!;
    final s0 = max(slot.bounds.left >> _stripShift, stripped._firstStrip);
    final s1 = min((slot.bounds.right - 1) >> _stripShift,
        stripped._firstStrip + st.length - 1);
    if (s0 > s1) return empty;
    final base = s0 - stripped._firstStrip;
    return _fromStrips(
      s0,
      List<_Strip?>.generate(
        s1 - s0 + 1,
        (i) => _intersectStrips(st[base + i], slot),
        growable: false,
      ),
    );
  }

  /// Returns the union of regions `a` and `b`.
  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  static FastRegion makeUnion(FastRegion a, FastRegion b) {
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    if (a.isSimple && a.bounds.contains(b.bounds)) return a;
    if (b.isSimple && b.bounds.contains(a.bounds)) return b;

    final unionBounds = a.bounds.union(b.bounds);
    final firstStrip = unionBounds.left >> _stripShift;
    final spanStrips =
        ((unionBounds.right - 1) >> _stripShift) - firstStrip + 1;

    if (a._isGlobal || b._isGlobal || spanStrips > _maxStrips) {
      return _fromGlobal(_unionStrips(a._toGlobalSlot(), b._toGlobalSlot()));
    }

    final strips = List<_Strip?>.filled(spanStrips, null);
    var totalArea = 0;
    for (var offset = 0; offset < spanStrips; offset++) {
      final slot = _unionStrips(
          a._slotAt(firstStrip + offset), b._slotAt(firstStrip + offset));
      if (slot != null) {
        totalArea += slot.area;
        strips[offset] = slot;
      }
    }
    return totalArea == unionBounds.area
        ? FastRegion.fromRect(unionBounds)
        : FastRegion._(unionBounds, firstStrip, false, strips);
  }

  /// Returns the intersection of regions `a` and `b`.
  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  static FastRegion makeIntersection(FastRegion a, FastRegion b) {
    if (!a.bounds.intersectsWithRect(b.bounds)) return empty;
    if (a.isSimple && b.isSimple) {
      return FastRegion.fromRect(a.bounds.intersection(b.bounds)!);
    }
    if (a.isSimple || b.isSimple) {
      final simple = a.isSimple ? a : b;
      final reg = a.isSimple ? b : a;
      if (simple.bounds.contains(reg.bounds)) return reg;
      final rectSlot = _Strip.simple(simple.bounds);
      return reg._isGlobal
          ? _fromGlobal(_intersectStrips(reg._strips![0], rectSlot))
          : _intersectStrippedWithSlot(reg, rectSlot);
    }

    if (a._isGlobal && b._isGlobal) {
      return _fromGlobal(_intersectStrips(a._strips![0], b._strips![0]));
    }
    if (a._isGlobal || b._isGlobal) {
      final stripped = a._isGlobal ? b : a;
      final global = a._isGlobal ? a : b;
      return _intersectStrippedWithSlot(stripped, global._strips![0]!);
    }

    final aSt = a._strips!;
    final bSt = b._strips!;
    final s0 = max(a._firstStrip, b._firstStrip);
    final s1 =
        min(a._firstStrip + aSt.length - 1, b._firstStrip + bSt.length - 1);
    if (s0 > s1) return empty;
    final aBase = s0 - a._firstStrip;
    final bBase = s0 - b._firstStrip;
    return _fromStrips(
      s0,
      List<_Strip?>.generate(
        s1 - s0 + 1,
        (i) => _intersectStrips(aSt[aBase + i], bSt[bBase + i]),
        growable: false,
      ),
    );
  }

  /// Returns non-overlapping rectangles as a flat stride-4 `Int32List`.
  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  Int32List getFlatRects({bool deband = true}) {
    if (isEmpty) return Int32List(0);
    final st = _strips;
    if (st == null) {
      return (Int32List(4)
        ..[0] = bounds.left
        ..[1] = bounds.top
        ..[2] = bounds.right
        ..[3] = bounds.bottom);
    }

    var total = 0;
    for (var i = 0; i < st.length; i++) {
      final s = st[i];
      if (s != null) total += s.spanCount;
    }

    if (!deband) {
      final out = _RectList(Int32List(total << 2));
      var cursor = 0;
      for (var si = 0; si < st.length; si++) {
        final slot = st[si];
        if (slot == null) continue;
        final rawLines = slot.lines;
        if (rawLines == null) {
          final b = slot.bounds;
          out.set(cursor++, b.left, b.top, b.right, b.bottom);
        } else {
          final ls = _LineList(rawLines);
          final sp = _SpanList(slot.spans!);
          final n = ls.count;
          var sb = 0;
          for (var li = 0; li < n; li++) {
            final lTop = ls.top(li);
            final lBot = ls.bottom(li);
            final se = ls.spanEnd(li);
            for (var k = sb; k < se; k++) {
              out.set(cursor++, sp.left(k), lTop, sp.right(k), lBot);
            }
            sb = se;
          }
        }
      }
      return out.raw;
    }

    // O(N) two-pointer vertical debanding per strip.
    final out = _PackedBuf(4, total);
    var prev = _PackedBuf(4, 8);
    var cur = _PackedBuf(4, 8);

    for (var si = 0; si < st.length; si++) {
      final slot = st[si];
      if (slot == null) continue;
      final rawLines = slot.lines;
      if (rawLines == null) {
        final b = slot.bounds;
        out.pushRect(b.left, b.top, b.right, b.bottom);
        continue;
      }
      final ls = _LineList(rawLines);
      final sp = _SpanList(slot.spans!);
      final n = ls.count;
      prev.count = 0;
      var prevBottom = _minI32;
      var sb = 0;

      for (var li = 0; li < n; li++) {
        final lTop = ls.top(li);
        final lBot = ls.bottom(li);
        final se = ls.spanEnd(li);
        cur.count = 0;
        if (lTop != prevBottom) {
          out.extendElements(prev.data, 0, prev.count);
          prev.count = 0;
        }
        final pRects = prev.rects;
        final pCount = prev.count;
        var pi = 0;
        for (var k = sb; k < se; k++) {
          final sl = sp.left(k);
          final sr = sp.right(k);
          while (pi < pCount && pRects.left(pi) < sl) {
            out.pushRect(pRects.left(pi), pRects.top(pi), pRects.right(pi),
                pRects.bottom(pi));
            pi++;
          }
          if (pi < pCount && pRects.left(pi) == sl && pRects.right(pi) == sr) {
            cur.pushRect(sl, pRects.top(pi), sr, lBot);
            pi++;
          } else {
            cur.pushRect(sl, lTop, sr, lBot);
          }
        }
        out.extendElements(prev.data, pi, pCount);
        final tmp = prev;
        prev = cur;
        cur = tmp;
        prevBottom = lBot;
        sb = se;
      }
      out.extendElements(prev.data, 0, prev.count);
    }
    return out.toExactList();
  }

  /// Returns non-overlapping `IRect`s covering this region.
  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  List<IRect> getRects({bool deband = true}) {
    final flat = _RectList(getFlatRects(deband: deband));
    return List<IRect>.generate(
      flat.count,
      (i) => IRect.fromLTRB(
          flat.left(i), flat.top(i), flat.right(i), flat.bottom(i)),
    );
  }

  /// Zero-allocation rectangle intersection query.
  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  bool intersectsLTRB(int left, int top, int right, int bottom) {
    if (!bounds.intersectsLTRB(left, top, right, bottom)) return false;
    final st = _strips;
    if (st == null) return true;
    if (_isGlobal) return st[0]!.intersectsLTRB(left, top, right, bottom);

    final i0 = max(left >> _stripShift, _firstStrip) - _firstStrip;
    final i1 = min((right - 1) >> _stripShift, _firstStrip + st.length - 1) -
        _firstStrip;
    for (var i = i0; i <= i1; i++) {
      final slot = st[i];
      if (slot != null && slot.intersectsLTRB(left, top, right, bottom)) {
        return true;
      }
    }
    return false;
  }

  @pragma('vm:prefer-inline')
  bool intersectsRect(IRect rect) =>
      intersectsLTRB(rect.left, rect.top, rect.right, rect.bottom);

  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:unsafe:no-interrupts')
  bool intersectsRegion(FastRegion other) {
    if (!bounds.intersectsWithRect(other.bounds)) return false;
    if (isSimple) return other.isSimple || other.intersectsRect(bounds);
    if (other.isSimple) return intersectsRect(other.bounds);

    if (_isGlobal && other._isGlobal) {
      return _strips![0]!.intersectsStrip(other._strips![0]!);
    }
    if (_isGlobal || other._isGlobal) {
      final stripped = _isGlobal ? other : this;
      final gSlot = (_isGlobal ? this : other)._strips![0]!;
      final sSt = stripped._strips!;
      final i0 = max(gSlot.bounds.left >> _stripShift, stripped._firstStrip) -
          stripped._firstStrip;
      final i1 = min((gSlot.bounds.right - 1) >> _stripShift,
              stripped._firstStrip + sSt.length - 1) -
          stripped._firstStrip;
      for (var i = i0; i <= i1; i++) {
        final s = sSt[i];
        if (s != null && s.intersectsStrip(gSlot)) return true;
      }
      return false;
    }

    final aSt = _strips!;
    final bSt = other._strips!;
    final s0 = max(_firstStrip, other._firstStrip);
    final s1 =
        min(_firstStrip + aSt.length - 1, other._firstStrip + bSt.length - 1);
    for (var s = s0; s <= s1; s++) {
      final sa = aSt[s - _firstStrip];
      final sb = bSt[s - other._firstStrip];
      if (sa != null && sb != null && sa.intersectsStrip(sb)) return true;
    }
    return false;
  }
}
