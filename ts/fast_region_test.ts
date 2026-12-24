import { FastRegion, IRect } from './fast_region.ts';

let passed = 0;

function expect(cond: boolean, msg: string): void {
  if (!cond) throw new Error('FAILED: ' + msg);
}

function expectRectListEq(actual: IRect[], expected: IRect[], msg: string): void {
  if (actual.length !== expected.length) {
    throw new Error(`FAILED: ${msg} (length ${actual.length} != ${expected.length})`);
  }
  for (let i = 0; i < actual.length; i++) {
    if (!actual[i].equals(expected[i])) {
      throw new Error(`FAILED: ${msg} at ${i}`);
    }
  }
}

function assertGeometricallyEqual(actual: IRect[], expected: IRect[], label: string): void {
  for (let i = 0; i < actual.length; i++) {
    const a = actual[i];
    expect(!a.isEmpty, `${label}: empty rect in output`);
    for (let j = i + 1; j < actual.length; j++) {
      expect(!a.intersectsWithRect(actual[j]), `${label}: overlapping output rects`);
    }
  }

  const xsSet = new Set<number>();
  const ysSet = new Set<number>();
  for (let i = 0; i < actual.length; i++) {
    const r = actual[i];
    xsSet.add(r.left);
    xsSet.add(r.right);
    ysSet.add(r.top);
    ysSet.add(r.bottom);
  }
  for (let i = 0; i < expected.length; i++) {
    const r = expected[i];
    if (r.isEmpty) continue;
    xsSet.add(r.left);
    xsSet.add(r.right);
    ysSet.add(r.top);
    ysSet.add(r.bottom);
  }
  const sx = Array.from(xsSet).sort((a, b) => a - b);
  const sy = Array.from(ysSet).sort((a, b) => a - b);

  for (let yi = 0; yi + 1 < sy.length; yi++) {
    const y0 = sy[yi];
    const y1 = sy[yi + 1];
    for (let xi = 0; xi + 1 < sx.length; xi++) {
      const x0 = sx[xi];
      const x1 = sx[xi + 1];
      let inActual = false;
      for (let i = 0; i < actual.length; i++) {
        const r = actual[i];
        if (r.left <= x0 && r.right >= x1 && r.top <= y0 && r.bottom >= y1) {
          inActual = true;
          break;
        }
      }
      let inExpected = false;
      for (let i = 0; i < expected.length; i++) {
        const r = expected[i];
        if (!r.isEmpty && r.left <= x0 && r.right >= x1 && r.top <= y0 && r.bottom >= y1) {
          inExpected = true;
          break;
        }
      }
      if (inActual !== inExpected) {
        throw new Error(`FAILED: ${label} mismatch on cell [${x0},${x1})x[${y0},${y1})`);
      }
    }
  }
}

function runTest(name: string, fn: () => void): void {
  fn();
  passed++;
  console.log('[  OK  ] ' + name);
}

runTest('EmptyRegion', () => {
  const r = FastRegion.empty;
  expect(r.isEmpty, 'isEmpty');
  expect(r.isSimple, 'isSimple');
  expect(!r.isComplex, '!isComplex');
  expectRectListEq(r.getRects(), [], 'getRects');
});

runTest('SingleRectangle', () => {
  const r = FastRegion.fromRects([new IRect(10, 10, 50, 50)]);
  expect(!r.isEmpty && r.isSimple, 'single simple');
  expectRectListEq(r.getRects(), [new IRect(10, 10, 50, 50)], 'single');
});

runTest('EmptyRectHandling', () => {
  const r = FastRegion.fromRect(new IRect(10, 10, 10, 20));
  expect(r.isEmpty && r.isSimple && !r.isComplex, 'empty rect');
  const r2 = FastRegion.fromRects([
    new IRect(5, 5, 5, 10),
    new IRect(0, 0, 10, 10),
    new IRect(20, 20, 10, 25),
  ]);
  expect(r2.isSimple && r2.bounds.equals(new IRect(0, 0, 10, 10)), 'filter empty');
});

runTest('MergeTouchingRectangles', () => {
  const r = FastRegion.fromRects([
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
  expect(r.isSimple, 'collapses across x=0');
  expectRectListEq(r.getRects(), [IRect.fromXYWH(-10, -10, 30, 30)], '30x30');
});

runTest('Deband', () => {
  const r = FastRegion.fromRects([
    IRect.fromXYWH(0, 0, 50, 50),
    IRect.fromXYWH(60, 0, 20, 20),
    IRect.fromXYWH(90, 0, 50, 50),
  ]);
  expectRectListEq(
    r.getRects(true),
    [IRect.fromXYWH(60, 0, 20, 20), IRect.fromXYWH(0, 0, 50, 50), IRect.fromXYWH(90, 0, 50, 50)],
    'deband=true',
  );
  expectRectListEq(
    r.getRects(false),
    [
      IRect.fromXYWH(0, 0, 50, 20),
      IRect.fromXYWH(60, 0, 20, 20),
      IRect.fromXYWH(90, 0, 50, 20),
      IRect.fromXYWH(0, 20, 50, 30),
      IRect.fromXYWH(90, 20, 50, 30),
    ],
    'deband=false',
  );
});

runTest('HighOverdrawCoarseCull', () => {
  const input: IRect[] = [new IRect(0, 0, 600, 600)];
  for (let i = 0; i < 200; i++) {
    input.push(IRect.fromXYWH((i * 17) % 500, (i * 31) % 500, 60, 60));
  }
  input.push(new IRect(700, 100, 800, 200));
  const r = FastRegion.fromRects(input);
  assertGeometricallyEqual(
    r.getRects(true),
    [new IRect(0, 0, 600, 600), new IRect(700, 100, 800, 200)],
    'high overdraw',
  );
  expect(r.intersectsRect(new IRect(50, 50, 60, 60)), 'hit');
  expect(!r.intersectsRect(new IRect(610, 10, 690, 500)), 'miss gap');
  expect(!r.intersectsRect(new IRect(710, 300, 790, 400)), 'miss yMask gap');
});

runTest('RandomizedDifferentialNormalAndWideGlobal', () => {
  let state = 0x12345678 | 0;
  function nextU32(): number {
    // xorshift32 (pure 32-bit, zero BigInt)
    let x = state;
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    state = x;
    return x >>> 0;
  }

  function genRects(x0: number, span: number, y0: number, ySpan: number, n: number): IRect[] {
    const out: IRect[] = [];
    for (let i = 0; i < n; i++) {
      out.push(
        IRect.fromXYWH(
          x0 + (nextU32() % span),
          y0 + (nextU32() % ySpan),
          1 + (nextU32() % 300),
          1 + (nextU32() % 180),
        ),
      );
    }
    return out;
  }

  const configs: Array<[number, number, number, number, number]> = [
    [0, 800, 0, 600, 25],
    [-400, 1200, -400, 800, 25],
    [0, 100, 0, 400, 20],
    [-400, 1200, -50000, 100000, 25],
    [-50000, 100000, 0, 1000, 25],
    [0, 1000, 25000, 1000, 20],
    [-30000, 50000, -20000, 80000, 25],
  ];

  for (let c = 0; c < configs.length; c++) {
    const cfg = configs[c];
    for (let trial = 0; trial < 8; trial++) {
      const ra = genRects(cfg[0], cfg[1], -400, 800, cfg[4]);
      const rb = genRects(cfg[2], cfg[3], -400, 800, cfg[4]);
      const fa = FastRegion.fromRects(ra);
      const fb = FastRegion.fromRects(rb);

      assertGeometricallyEqual(fa.getRects(false), ra, `A raw c=${c} t=${trial}`);
      assertGeometricallyEqual(fa.getRects(true), ra, `A deband c=${c} t=${trial}`);

      const u = FastRegion.makeUnion(fa, fb);
      assertGeometricallyEqual(u.getRects(false), ra.concat(rb), `U c=${c} t=${trial}`);

      const expectedInter: IRect[] = [];
      for (let i = 0; i < ra.length; i++) {
        for (let j = 0; j < rb.length; j++) {
          const inter = ra[i].intersection(rb[j]);
          if (inter !== null) expectedInter.push(inter);
        }
      }
      const inter = FastRegion.makeIntersection(fa, fb);
      assertGeometricallyEqual(inter.getRects(false), expectedInter, `I c=${c} t=${trial}`);

      expect(fa.intersectsRegion(fb) === (expectedInter.length > 0), `intersectsRegion c=${c}`);
      expect(fb.intersectsRegion(fa) === (expectedInter.length > 0), `intersectsRegion rev c=${c}`);
    }
  }
});

console.log(`\nAll ${passed} TypeScript FastRegion test suites PASSED.`);
