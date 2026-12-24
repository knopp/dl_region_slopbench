import 'dart:typed_data';

import 'package:dl_region_dart/fast_region_unsafe.dart';

int _passed = 0;

void _expect(bool condition, String message) {
  if (!condition) {
    throw AssertionError('FAILED: $message');
  }
}

void _expectEq<T>(T actual, T expected, String message) {
  if (actual != expected) {
    throw AssertionError(
        'FAILED: $message\n  actual:   $actual\n  expected: $expected');
  }
}

void _expectListEq<T>(List<T> actual, List<T> expected, String message) {
  if (actual.length != expected.length) {
    throw AssertionError(
      'FAILED: $message (length ${actual.length} != ${expected.length})\n'
      '  actual:   $actual\n'
      '  expected: $expected',
    );
  }
  for (var i = 0; i < actual.length; i++) {
    if (actual[i] != expected[i]) {
      throw AssertionError(
        'FAILED: $message at index $i\n'
        '  actual:   ${actual[i]}\n'
        '  expected: ${expected[i]}',
      );
    }
  }
}

/// Independent brute-force scanline oracle on discrete coordinates to verify
/// exact geometric equivalence (no overlap + identical covered point set).
void _assertGeometricallyEqual(
  List<IRect> actual,
  List<IRect> expected,
  String label,
) {
  // 1. Verify no pair of rects in `actual` overlaps and none is empty.
  for (var i = 0; i < actual.length; i++) {
    final a = actual[i];
    _expect(!a.isEmpty, '$label: empty rect in output: $a');
    for (var j = i + 1; j < actual.length; j++) {
      _expect(
        !a.intersectsWithRect(actual[j]),
        '$label: overlapping output rects $a and ${actual[j]}',
      );
    }
  }

  // 2. Collect all unique X and Y coordinates and verify every elementary cell
  //    has identical membership in `actual` and `expected`.
  final xs = <int>{};
  final ys = <int>{};
  for (final r in actual) {
    xs.add(r.left);
    xs.add(r.right);
    ys.add(r.top);
    ys.add(r.bottom);
  }
  for (final r in expected) {
    if (r.isEmpty) continue;
    xs.add(r.left);
    xs.add(r.right);
    ys.add(r.top);
    ys.add(r.bottom);
  }
  final sx = xs.toList()..sort();
  final sy = ys.toList()..sort();

  for (var yi = 0; yi + 1 < sy.length; yi++) {
    final y0 = sy[yi];
    final y1 = sy[yi + 1];
    for (var xi = 0; xi + 1 < sx.length; xi++) {
      final x0 = sx[xi];
      final x1 = sx[xi + 1];
      var inActual = false;
      for (final r in actual) {
        if (r.left <= x0 && r.right >= x1 && r.top <= y0 && r.bottom >= y1) {
          inActual = true;
          break;
        }
      }
      var inExpected = false;
      for (final r in expected) {
        if (!r.isEmpty &&
            r.left <= x0 &&
            r.right >= x1 &&
            r.top <= y0 &&
            r.bottom >= y1) {
          inExpected = true;
          break;
        }
      }
      if (inActual != inExpected) {
        throw AssertionError(
          'FAILED: $label mismatch on cell [$x0,$x1)x[$y0,$y1): '
          'actual=$inActual expected=$inExpected',
        );
      }
    }
  }
}

void _runTest(String name, void Function() body) {
  body();
  _passed++;
  print('[  OK  ] $name');
}

void main() {
  _runTest('EmptyRegion', () {
    final r = FastRegion.empty;
    _expect(r.isEmpty, 'isEmpty');
    _expect(r.isSimple, 'isSimple');
    _expect(!r.isComplex, '!isComplex');
    _expectListEq(r.getRects(), const <IRect>[], 'getRects');
  });

  _runTest('SingleRectangle', () {
    final r =
        FastRegion.fromRects(const <IRect>[IRect.fromLTRB(10, 10, 50, 50)]);
    _expect(!r.isEmpty, '!isEmpty');
    _expect(r.isSimple, 'isSimple');
    _expectListEq(
      r.getRects(),
      const <IRect>[IRect.fromLTRB(10, 10, 50, 50)],
      'single rect',
    );
  });

  _runTest('EmptyRectHandling', () {
    final r = FastRegion.fromRect(const IRect.fromLTRB(10, 10, 10, 20));
    _expect(r.isEmpty, 'zero-width empty');
    _expect(r.isSimple, 'isSimple');
    _expect(!r.isComplex, '!isComplex');
    _expectListEq(r.getRects(), const <IRect>[], 'empty getRects');

    final r2 = FastRegion.fromRects(const <IRect>[
      IRect.fromLTRB(5, 5, 5, 10),
      IRect.fromLTRB(0, 0, 10, 10),
      IRect.fromLTRB(20, 20, 10, 25),
    ]);
    _expect(r2.isSimple, 'single valid rect');
    _expectEq(r2.bounds, const IRect.fromLTRB(0, 0, 10, 10), 'bounds');
  });

  _runTest('NonOverlappingRectangles1', () {
    final input = <IRect>[
      for (var i = 0; i < 10; i++) IRect.fromXYWH(50 * i, 50 * i, 50, 50),
    ];
    final r = FastRegion.fromRects(input);
    _assertGeometricallyEqual(r.getRects(deband: true), input, 'deband');
    _assertGeometricallyEqual(r.getRects(deband: false), input, 'raw');
  });

  _runTest('NonOverlappingRectangles2', () {
    const input = <IRect>[
      IRect.fromXYWH(5, 5, 10, 10),
      IRect.fromXYWH(25, 5, 10, 10),
      IRect.fromXYWH(5, 25, 10, 10),
      IRect.fromXYWH(25, 25, 10, 10),
    ];
    final r = FastRegion.fromRects(input);
    _expectListEq(r.getRects(), input, '4 disjoint');
  });

  _runTest('NonOverlappingRectangles3', () {
    const input = <IRect>[
      IRect.fromXYWH(0, 0, 10, 10),
      IRect.fromXYWH(-11, -11, 10, 10),
      IRect.fromXYWH(11, 11, 10, 10),
      IRect.fromXYWH(-11, 0, 10, 10),
      IRect.fromXYWH(0, 11, 10, 10),
      IRect.fromXYWH(0, -11, 10, 10),
      IRect.fromXYWH(11, 0, 10, 10),
      IRect.fromXYWH(11, -11, 10, 10),
      IRect.fromXYWH(-11, 11, 10, 10),
    ];
    final r = FastRegion.fromRects(input);
    _assertGeometricallyEqual(r.getRects(), input, 'negative + positive');
  });

  _runTest('MergeTouchingRectangles', () {
    final r = FastRegion.fromRects(const <IRect>[
      IRect.fromXYWH(0, 0, 10, 10),
      IRect.fromXYWH(-10, -10, 10, 10),
      IRect.fromXYWH(10, 10, 10, 10),
      IRect.fromXYWH(-10, 0, 10, 10),
      IRect.fromXYWH(0, 10, 10, 10),
      IRect.fromXYWH(0, -10, 10, 10),
      IRect.fromXYWH(10, 0, 10, 10),
      IRect.fromXYWH(10, -10, 10, 10),
      IRect.fromXYWH(-10, 10, 10, 10),
    ]);
    _expect(r.isSimple, 'collapses to simple across strip boundary x=0');
    _expectListEq(
      r.getRects(),
      const <IRect>[IRect.fromXYWH(-10, -10, 30, 30)],
      'merged 30x30',
    );
  });

  _runTest('OverlappingRectangles', () {
    final input = <IRect>[
      for (var i = 0; i < 10; i++) IRect.fromXYWH(10 * i, 10 * i, 50, 50),
    ];
    final r = FastRegion.fromRects(input);
    _assertGeometricallyEqual(
        r.getRects(deband: true), input, 'overlap deband');
    _assertGeometricallyEqual(r.getRects(deband: false), input, 'overlap raw');
  });

  _runTest('Deband', () {
    final r = FastRegion.fromRects(const <IRect>[
      IRect.fromXYWH(0, 0, 50, 50),
      IRect.fromXYWH(60, 0, 20, 20),
      IRect.fromXYWH(90, 0, 50, 50),
    ]);
    _expectListEq(
      r.getRects(deband: true),
      const <IRect>[
        IRect.fromXYWH(60, 0, 20, 20),
        IRect.fromXYWH(0, 0, 50, 50),
        IRect.fromXYWH(90, 0, 50, 50),
      ],
      'deband=true',
    );
    _expectListEq(
      r.getRects(deband: false),
      const <IRect>[
        IRect.fromXYWH(0, 0, 50, 20),
        IRect.fromXYWH(60, 0, 20, 20),
        IRect.fromXYWH(90, 0, 50, 20),
        IRect.fromXYWH(0, 20, 50, 30),
        IRect.fromXYWH(90, 20, 50, 30),
      ],
      'deband=false',
    );
  });

  _runTest('UnionAndIntersectionBasic', () {
    final r1 = FastRegion.fromRects(const <IRect>[
      IRect.fromXYWH(0, 0, 20, 20),
      IRect.fromXYWH(20, 20, 20, 20),
    ]);
    final r2 = FastRegion.fromRects(const <IRect>[
      IRect.fromXYWH(20, 0, 20, 20),
      IRect.fromXYWH(0, 20, 20, 20),
    ]);
    _expect(!r1.intersectsRegion(r2), 'checkerboard disjoint');
    final u = FastRegion.makeUnion(r1, r2);
    _expect(u.isSimple, 'checkerboard union collapses to simple');
    _expectEq(u.bounds, const IRect.fromXYWH(0, 0, 40, 40), 'union bounds');
    final inter = FastRegion.makeIntersection(r1, r2);
    _expect(inter.isEmpty, 'checkerboard intersection empty');

    _expectEq(
      FastRegion.makeUnion(FastRegion.empty, r1).bounds,
      r1.bounds,
      'union with empty',
    );
    _expect(
      FastRegion.makeIntersection(FastRegion.empty, r1).isEmpty,
      'intersection with empty',
    );
  });

  _runTest('HighOverdrawCoarseCull', () {
    // >128 rects with >1.5x overdraw triggers 64x64 coarse culling.
    final input = <IRect>[
      const IRect.fromLTRB(0, 0, 600, 600),
      for (var i = 0; i < 200; i++)
        IRect.fromXYWH((i * 17) % 500, (i * 31) % 500, 60, 60),
      const IRect.fromLTRB(700, 100, 800, 200),
    ];
    final r = FastRegion.fromRects(input);
    _assertGeometricallyEqual(
      r.getRects(deband: true),
      const <IRect>[
        IRect.fromLTRB(0, 0, 600, 600),
        IRect.fromLTRB(700, 100, 800, 200),
      ],
      'high overdraw',
    );
    _expect(r.intersectsRect(const IRect.fromLTRB(50, 50, 60, 60)), 'hit big');
    _expect(
      !r.intersectsRect(const IRect.fromLTRB(610, 10, 690, 500)),
      'miss gap',
    );
    _expect(
      !r.intersectsRect(const IRect.fromLTRB(710, 300, 790, 400)),
      'miss y_mask gap',
    );
  });

  _runTest('RandomizedDifferentialNormalAndWideGlobal', () {
    var seed = 0x123456789ABCDEF0;
    int nextInt() {
      seed = (seed * 6364136223846793005 + 1442695040888963407);
      return (seed >>> 33) & 0x7FFFFFFF;
    }

    List<IRect> genRects(int x0, int span, int y0, int ySpan, int n) {
      return <IRect>[
        for (var i = 0; i < n; i++)
          IRect.fromXYWH(
            x0 + (nextInt() % span),
            y0 + (nextInt() % ySpan),
            1 + (nextInt() % 300),
            1 + (nextInt() % 180),
          ),
      ];
    }

    // Covers: normal stripped, negative X, single-strip, >16k global fallback,
    // stripped vs global, global vs global, and disjoint >16k union.
    const configs = <(int, int, int, int, int)>[
      (0, 800, 0, 600, 25),
      (-400, 1200, -400, 800, 25),
      (0, 100, 0, 400, 20),
      (-400, 1200, -50000, 100000, 25),
      (-50000, 100000, 0, 1000, 25),
      (0, 1000, 25000, 1000, 20),
      (-30000, 50000, -20000, 80000, 25),
    ];

    for (var c = 0; c < configs.length; c++) {
      final (ax, aspan, bx, bspan, n) = configs[c];
      for (var trial = 0; trial < 8; trial++) {
        final ra = genRects(ax, aspan, -400, 800, n);
        final rb = genRects(bx, bspan, -400, 800, n);

        final fa = FastRegion.fromRects(ra);
        final fb = FastRegion.fromRects(rb);

        // Verify fromFlatRects matches fromRects.
        final flatA = Int32List(ra.length * 4);
        for (var i = 0; i < ra.length; i++) {
          flatA[i * 4] = ra[i].left;
          flatA[i * 4 + 1] = ra[i].top;
          flatA[i * 4 + 2] = ra[i].right;
          flatA[i * 4 + 3] = ra[i].bottom;
        }
        final faFlat = FastRegion.fromFlatRects(flatA);
        _expectEq(faFlat.bounds, fa.bounds, 'flat bounds c=$c t=$trial');
        _expectListEq(
          faFlat.getRects(deband: false),
          fa.getRects(deband: false),
          'flat rects c=$c t=$trial',
        );

        // Verify construction geometry (both deband=false and deband=true).
        _assertGeometricallyEqual(
            fa.getRects(deband: false), ra, 'A raw c=$c t=$trial');
        _assertGeometricallyEqual(
            fa.getRects(deband: true), ra, 'A deband c=$c t=$trial');

        // Verify union.
        final u = FastRegion.makeUnion(fa, fb);
        final uRev = FastRegion.makeUnion(fb, fa);
        final expectedUnion = <IRect>[...ra, ...rb];
        _assertGeometricallyEqual(
            u.getRects(deband: false), expectedUnion, 'U c=$c t=$trial');
        _assertGeometricallyEqual(
            uRev.getRects(deband: true), expectedUnion, 'Urev c=$c t=$trial');

        // Verify intersection against pairwise rect intersections.
        final expectedInter = <IRect>[];
        for (final a in ra) {
          for (final b in rb) {
            final inter = a.intersection(b);
            if (inter != null) expectedInter.add(inter);
          }
        }
        final inter = FastRegion.makeIntersection(fa, fb);
        final interRev = FastRegion.makeIntersection(fb, fa);
        _assertGeometricallyEqual(
            inter.getRects(deband: false), expectedInter, 'I c=$c t=$trial');
        _assertGeometricallyEqual(interRev.getRects(deband: true),
            expectedInter, 'Irev c=$c t=$trial');

        // Verify intersectsRegion.
        final expectedHit = expectedInter.isNotEmpty;
        _expectEq(fa.intersectsRegion(fb), expectedHit,
            'intersectsRegion A,B c=$c t=$trial');
        _expectEq(fb.intersectsRegion(fa), expectedHit,
            'intersectsRegion B,A c=$c t=$trial');

        // Verify random intersectsRect queries.
        for (var q = 0; q < 20; q++) {
          final qr = IRect.fromXYWH(
            ax + (nextInt() % aspan),
            -450 + (nextInt() % 900),
            1 + (nextInt() % 200),
            1 + (nextInt() % 200),
          );
          final expectedQ = ra.any((r) => r.intersectsWithRect(qr));
          _expectEq(fa.intersectsRect(qr), expectedQ,
              'intersectsRect c=$c t=$trial q=$q');
        }
      }
    }
  });

  print('\nAll $_passed Dart FastRegion test suites PASSED.');
}
