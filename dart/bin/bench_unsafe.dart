import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dl_region_dart/fast_region_unsafe.dart';

/// Exact MT19937 PRNG matching C++ `std::mt19937` seeded with `std::seed_seq{2, 1, 3}`.
final class _Mt19937 {
  _Mt19937.seedSeq(List<int> seeds)
      : _mt = Uint32List(624),
        _index = 624 {
    // Replicate libstdc++/libc++ std::seed_seq::generate(begin, end) for 624 u32s.
    final s = seeds.length;
    const n = 624;
    const t = 11;
    const p = (n - t) ~/ 2; // 306
    const q = p + t; // 317

    final state = Uint32List(n);
    state.fillRange(0, n, 0x8b8b8b8b);

    int t1(int x) => ((x ^ (x >>> 27)) * 1664525) & 0xFFFFFFFF;
    int t2(int x) => ((x ^ (x >>> 27)) * 1566083941) & 0xFFFFFFFF;

    final m = s + 1 > n ? s + 1 : n;
    for (var k = 0; k < m; k++) {
      final r1 = t1(state[k % n] ^ state[(k + p) % n] ^ state[(k - 1) % n]);
      var r2 = (r1 + (k == 0 ? s : (k <= s ? (k % n) + seeds[k - 1] : k % n))) &
          0xFFFFFFFF;
      state[(k + p) % n] = (state[(k + p) % n] + r1) & 0xFFFFFFFF;
      state[(k + q) % n] = (state[(k + q) % n] + r2) & 0xFFFFFFFF;
      state[k % n] = r2;
    }
    for (var k = m; k < m + n; k++) {
      final r3 = t2(
        (state[k % n] + state[(k + p) % n] + state[(k - 1) % n]) & 0xFFFFFFFF,
      );
      final r4 = (r3 - (k % n)) & 0xFFFFFFFF;
      state[(k + p) % n] = (state[(k + p) % n] ^ r3) & 0xFFFFFFFF;
      state[(k + q) % n] = (state[(k + q) % n] ^ r4) & 0xFFFFFFFF;
      state[k % n] = r4;
    }
    _mt.setAll(0, state);
  }

  final Uint32List _mt;
  int _index;

  int nextU32() {
    if (_index >= 624) _twist();
    var y = _mt[_index++];
    y ^= (y >>> 11);
    y ^= (y << 7) & 0x9d2c5680;
    y ^= (y << 15) & 0xefc60000;
    y ^= (y >>> 18);
    return y & 0xFFFFFFFF;
  }

  void _twist() {
    for (var i = 0; i < 624; i++) {
      final y = (_mt[i] & 0x80000000) | (_mt[(i + 1) % 624] & 0x7fffffff);
      _mt[i] = _mt[(i + 397) % 624] ^ (y >>> 1);
      if ((y & 1) != 0) _mt[i] ^= 0x9908b0df;
    }
    _index = 0;
  }

  int nextRange(int lo, int hi) {
    final span = hi - lo + 1;
    return lo + (nextU32() % span);
  }
}

Int32List _generateFlatRects(
  _Mt19937 rng,
  IRect bounds,
  int numRects,
  int maxSize,
) {
  final maxX = maxSize < bounds.width ? maxSize : bounds.width;
  final maxY = maxSize < bounds.height ? maxSize : bounds.height;
  final out = Int32List(numRects * 4);
  for (var i = 0; i < numRects; i++) {
    final x = rng.nextRange(bounds.left, bounds.right - maxX);
    final y = rng.nextRange(bounds.top, bounds.bottom - maxY);
    final w = rng.nextRange(1, maxX);
    final h = rng.nextRange(1, maxY);
    final k = i << 2;
    out[k] = x;
    out[k + 1] = y;
    out[k + 2] = x + w;
    out[k + 3] = y + h;
  }
  return out;
}

IRect _randomSubRect(_Mt19937 rng, IRect rect, double sizeFactor) {
  final w = (rect.width * sizeFactor).toInt();
  final h = (rect.height * sizeFactor).toInt();
  final x = rng.nextRange(0, rect.width - w);
  final y = rng.nextRange(0, rect.height - h);
  return IRect.fromXYWH(rect.left + x, rect.top + y, w, h);
}

/// Global sink to prevent Dart AOT dead-code elimination.
Object? _sink;

/// Runs `fn` for at least `minTimeUs` microseconds (matching Google Benchmark's
/// `--benchmark_min_time=0.2`), returning average nanoseconds per iteration.
double _measureNs(void Function() fn, {int minTimeUs = 200000}) {
  // Warmup
  for (var i = 0; i < 5; i++) {
    fn();
  }

  var iters = 1;
  final sw = Stopwatch();
  while (true) {
    sw.reset();
    sw.start();
    for (var i = 0; i < iters; i++) {
      fn();
    }
    sw.stop();
    final elapsedUs = sw.elapsedMicroseconds;
    if (elapsedUs >= minTimeUs) {
      return (elapsedUs * 1000.0) / iters;
    }
    if (elapsedUs < 1000) {
      iters *= 10;
    } else {
      final scale = (minTimeUs * 1.2) / elapsedUs;
      final next = (iters * scale).ceil();
      iters = next > iters ? next : iters * 2;
    }
  }
}

void main(List<String> args) {
  String? outPath;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--out' && i + 1 < args.length) {
      outPath = args[i + 1];
    }
  }

  final results = <Map<String, Object>>[];

  void bench(String name, String unit, void Function() fn) {
    final ns = _measureNs(fn);
    final val = unit == 'ns' ? ns : ns / 1000.0;
    results.add(<String, Object>{
      'name': 'BM_DartFastUnsafe_$name',
      'cpu_time': val,
      'time_unit': unit,
    });
    final formatted = unit == 'ns'
        ? '${val.toStringAsFixed(1).padLeft(9)} ns'
        : '${val.toStringAsFixed(2).padLeft(9)} us';
    print('${'BM_DartFastUnsafe_$name'.padRight(52)} $formatted');
  }

  const sizes = <(String, int)>[
    ('Tiny', 30),
    ('Small', 100),
    ('Medium', 400),
    ('Large', 1500),
  ];

  // 1. IntersectsSingleRect (500 rects in 0..4000, 100 query rects)
  for (final (label, maxSize) in sizes) {
    final rng = _Mt19937.seedSeq(const <int>[2, 1, 3]);
    final init = Int32List(500 * 4);
    for (var i = 0; i < 500; i++) {
      final x = rng.nextRange(0, 4000);
      final y = rng.nextRange(0, 4000);
      final w = rng.nextRange(1, maxSize);
      final h = rng.nextRange(1, maxSize);
      final k = i << 2;
      init[k] = x;
      init[k + 1] = y;
      init[k + 2] = x + w;
      init[k + 3] = y + h;
    }
    final region = FastRegion.fromFlatRects(init);
    final queries = Int32List(100 * 4);
    for (var i = 0; i < 100; i++) {
      final x = rng.nextRange(0, 4000);
      final y = rng.nextRange(0, 4000);
      final w = rng.nextRange(1, maxSize);
      final h = rng.nextRange(1, maxSize);
      final k = i << 2;
      queries[k] = x;
      queries[k + 1] = y;
      queries[k + 2] = x + w;
      queries[k + 3] = y + h;
    }
    bench('IntersectsSingleRect/$label', 'ns', () {
      var hits = 0;
      for (var k = 0; k < 400; k += 4) {
        if (region.intersectsLTRB(
          queries[k],
          queries[k + 1],
          queries[k + 2],
          queries[k + 3],
        )) {
          hits++;
        }
      }
      _sink = hits;
    });
  }

  // 2. IntersectsRegion (1.0 and 0.3 asymmetric)
  for (final (suffix, factor) in const <(String, double)>[
    ('', 1.0),
    ('Asymmetric', 0.3),
  ]) {
    for (final (label, maxSize) in sizes) {
      final rng = _Mt19937.seedSeq(const <int>[2, 1, 3]);
      const bounds1 = IRect.fromXYWH(0, 0, 4000, 4000);
      final bounds2 = _randomSubRect(rng, bounds1, factor);
      final r1 = FastRegion.fromFlatRects(
        _generateFlatRects(rng, bounds1, 500, maxSize),
      );
      final r2 = FastRegion.fromFlatRects(
        _generateFlatRects(rng, bounds2, (500 * factor).toInt(), maxSize),
      );
      bench('IntersectsRegion/$label$suffix', 'ns', () {
        _sink = r1.intersectsRegion(r2);
      });
    }
  }

  // 3. Operation: Union & Intersection (full, asymmetric, single-rect)
  for (final (opName, isUnion) in const <(String, bool)>[
    ('Union', true),
    ('Intersection', false),
  ]) {
    for (final (suffix, factor) in const <(String, double)>[
      ('', 1.0),
      ('Asymmetric', 0.3),
    ]) {
      for (final (label, maxSize) in sizes) {
        final rng = _Mt19937.seedSeq(const <int>[2, 1, 3]);
        const bounds1 = IRect.fromXYWH(0, 0, 4000, 4000);
        final bounds2 = _randomSubRect(rng, bounds1, factor);
        final r1 = FastRegion.fromFlatRects(
          _generateFlatRects(rng, bounds1, 500, maxSize),
        );
        final r2 = FastRegion.fromFlatRects(
          _generateFlatRects(rng, bounds2, (500 * factor).toInt(), maxSize),
        );
        bench('Operation/${opName}_$label$suffix', 'us', () {
          _sink = isUnion
              ? FastRegion.makeUnion(r1, r2)
              : FastRegion.makeIntersection(r1, r2);
        });
      }
    }
    if (!isUnion) {
      for (final (label, maxSize) in sizes) {
        final rng = _Mt19937.seedSeq(const <int>[2, 1, 3]);
        const bounds1 = IRect.fromXYWH(0, 0, 4000, 4000);
        final bounds2 = _randomSubRect(rng, bounds1, 1.0);
        final r1 = FastRegion.fromFlatRects(
          _generateFlatRects(rng, bounds1, 500, maxSize),
        );
        final r2 = FastRegion.fromFlatRects(
          _generateFlatRects(rng, bounds2, 1, maxSize),
        );
        bench('Operation/Intersection_SingleRect_$label', 'us', () {
          _sink = FastRegion.makeIntersection(r1, r2);
        });
      }
    }
  }

  // 4. FromRects (2000 rects in 0..4000)
  for (final (label, maxSize) in sizes) {
    final rng = _Mt19937.seedSeq(const <int>[2, 1, 3]);
    final rects = Int32List(2000 * 4);
    for (var i = 0; i < 2000; i++) {
      final x = rng.nextRange(0, 4000);
      final y = rng.nextRange(0, 4000);
      final w = rng.nextRange(1, maxSize);
      final h = rng.nextRange(1, maxSize);
      final k = i << 2;
      rects[k] = x;
      rects[k + 1] = y;
      rects[k + 2] = x + w;
      rects[k + 3] = y + h;
    }
    bench('FromRects/$label', 'us', () {
      _sink = FastRegion.fromFlatRects(rects);
    });
  }

  // 5. GetRects (flat Int32List) + GetRectsBoxed (List<IRect>)
  for (final (label, maxSize) in sizes) {
    final rng = _Mt19937.seedSeq(const <int>[2, 1, 3]);
    final rects = Int32List(2000 * 4);
    for (var i = 0; i < 2000; i++) {
      final x = rng.nextRange(0, 4000);
      final y = rng.nextRange(0, 4000);
      final w = rng.nextRange(1, maxSize);
      final h = rng.nextRange(1, maxSize);
      final k = i << 2;
      rects[k] = x;
      rects[k + 1] = y;
      rects[k + 2] = x + w;
      rects[k + 3] = y + h;
    }
    final region = FastRegion.fromFlatRects(rects);
    bench('GetRects/$label', 'us', () {
      _sink = region.getFlatRects(deband: false);
    });
    bench('GetRectsBoxed/$label', 'us', () {
      _sink = region.getRects(deband: false);
    });
  }

  if (outPath != null) {
    final jsonOut = const JsonEncoder.withIndent('  ').convert(<String, Object>{
      'benchmarks': results,
    });
    File(outPath).writeAsStringSync(jsonOut);
  }
  // Keep _sink live.
  if (_sink == Object()) {
    stderr.writeln(_sink);
  }
}
