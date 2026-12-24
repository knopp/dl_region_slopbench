#!/usr/bin/env python3
"""Generate Static Hermes (Flow -typed and untyped JS) sources from ts/*.ts.

Keeps ts/ free of duplicated code by transforming ts/fast_region.ts,
ts/fast_region_test.ts, and ts/bench.ts into build/shermes/ on demand.
"""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TS_DIR = ROOT / "ts"
OUT_DIR = ROOT / "build" / "shermes"

FLOW_HELPERS = """// Auto-generated from ts/fast_region.ts for Static Hermes (`shermes -typed`).
function allocNums(n: number): number[] {
  const a: number[] = [];
  for (let i = 0; i < n; i++) a.push(0);
  return a;
}
function fillVal(a: number[], v: number): void {
  for (let i = 0, n = a.length; i < n; i++) a[i] = v;
}
function copyNums(dst: number[], src: number[]): void {
  for (let i = 0, n = src.length; i < n; i++) dst[i] = src[i];
}
function sliceNums(src: number[], len: number): number[] {
  const a: number[] = [];
  for (let i = 0; i < len; i++) a.push(src[i]);
  return a;
}
"""

UNTYPED_SHIM = """if (typeof performance === "undefined") {
  var performance = { now: function() { return Date.now(); } };
}
if (typeof console === "undefined") {
  var console = {
    log: function() { print.apply(null, arguments); },
    error: function() { print.apply(null, arguments); }
  };
}
"""


def convert_to_flow(src: str) -> str:
    src = re.sub(r"^import\s+.*$", "", src, flags=re.M)
    src = re.sub(r"\bexport\s+", "", src)
    src = re.sub(r"\b(private|public|protected|readonly)\s+", "", src)
    src = re.sub(r"(\w|\]|\))!(?!=)", r"\1", src)
    src = src.replace("Int32Array", "number[]").replace("Uint32Array", "number[]")
    src = re.sub(r"new number\[\]\(([^)]+)\)", r"allocNums(\1)", src)
    src = re.sub(r"(\w+)\.fill\(([^)]+)\)", r"fillVal(\1, \2)", src)
    src = re.sub(r"(\w+)\.set\((\w+)\)", r"copyNums(\1, \2)", src)
    src = re.sub(r"(\w+(?:\.\w+)*)\.slice\(0,\s*([^)]+)\)", r"sliceNums(\1, \2)", src)
    src = src.replace("performance.now()", "Date.now()")
    src = src.replace("console.log(", "print(")
    src = src.replace("console.error(", "print(")
    src = re.sub(r"interface\s+(\w+)\s*\{", r"type \1 = {", src)
    src = re.sub(r"Array<\[([^\]]+)\]>", r"[\1][]", src)
    src = src.replace(": unknown", ": any")

    lines = src.splitlines()
    out: list[str] = []
    in_class = False
    for line in lines:
        if re.match(r"^class\s+\w+", line):
            in_class = True
            out.append(line)
            continue
        if in_class and line == "}":
            in_class = False
            out.append(line)
            continue
        if in_class:
            m = re.match(r"^  ((?:get\s+)?[a-zA-Z_]\w*\s*\()", line)
            if (
                m
                and not line.strip().startswith("constructor(")
                and not line.strip().startswith("static ")
            ):
                out.append("  @Hermes.final")
        out.append(line)
    return "\n".join(out) + "\n"


def generate_typed() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    core = convert_to_flow((TS_DIR / "fast_region.ts").read_text())
    test_src = convert_to_flow((TS_DIR / "fast_region_test.ts").read_text())
    bench_src = convert_to_flow((TS_DIR / "bench.ts").read_text())

    # Static Hermes -typed requires an explicit return after while(true).
    bench_src = bench_src.replace(
        "      iters = next > iters ? next : iters * 2;\n    }\n  }\n}",
        "      iters = next > iters ? next : iters * 2;\n    }\n  }\n  return 0;\n}",
    )

    # Replace Set/Array.from in test oracle with typed insertion-sort dedup.
    test_src = test_src.replace('process.exit(1)', 'throw new Error("test failed")')
    test_src = test_src.replace(
        """  const xsSet = new Set<number>();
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
  const sy = Array.from(ysSet).sort((a, b) => a - b);""",
        """  const xsArr: number[] = [];
  const ysArr: number[] = [];
  for (let i = 0; i < actual.length; i++) {
    const r = actual[i];
    xsArr.push(r.left);
    xsArr.push(r.right);
    ysArr.push(r.top);
    ysArr.push(r.bottom);
  }
  for (let i = 0; i < expected.length; i++) {
    const r = expected[i];
    if (r.isEmpty) continue;
    xsArr.push(r.left);
    xsArr.push(r.right);
    ysArr.push(r.top);
    ysArr.push(r.bottom);
  }
  const sortUniq = (a: number[]): number[] => {
    for (let i = 1; i < a.length; i++) {
      const v = a[i];
      let j = i;
      while (j > 0 && a[j - 1] > v) {
        a[j] = a[j - 1];
        j--;
      }
      a[j] = v;
    }
    const u: number[] = [];
    for (let i = 0; i < a.length; i++) {
      if (i === 0 || a[i] !== a[i - 1]) u.push(a[i]);
    }
    return u;
  };
  const sx = sortUniq(xsArr);
  const sy = sortUniq(ysArr);""",
    )

    (OUT_DIR / "shermes_typed_test.js").write_text(FLOW_HELPERS + core + "\n" + test_src)
    (OUT_DIR / "shermes_typed_bench.js").write_text(FLOW_HELPERS + core + "\n" + bench_src)


def generate_untyped() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for src_name, dst_name in [
        ("fast_region_test.ts", "shermes_untyped_test.js"),
        ("bench.ts", "shermes_untyped_bench.js"),
    ]:
        out_path = OUT_DIR / dst_name
        subprocess.run(
            ["bun", "build", str(TS_DIR / src_name), "--format=iife", f"--outfile={out_path}"],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        out_path.write_text(UNTYPED_SHIM + out_path.read_text())


if __name__ == "__main__":
    generate_typed()
    if shutil.which("bun"):
        generate_untyped()
    print(f"Generated Static Hermes sources in {OUT_DIR}")
