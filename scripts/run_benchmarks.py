#!/usr/bin/env python3
"""Build, test, and benchmark FastRegion across Rust, Dart, and TypeScript runtimes.

Measures execution speed (40 benchmarks, identical MT19937 workload), Peak Memory
Footprint, Peak RSS, and compiled binary size.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
BUILD_DIR = ROOT / "build"
RESULTS_DIR = BUILD_DIR / "results"

ALL_TARGETS = [
    "rust",
    "dart-unsafe",
    "dart",
    "bun-jit",
    "dartc",
    "bun-aot",
    "node",
    "shermes-typed",
    "shermes-untyped",
    "perry",
]

DISPLAY_NAMES = {
    "rust": "Rust (safe)",
    "dart-unsafe": "Dart AOT (unsafe pragmas)",
    "dart": "Dart AOT",
    "bun-jit": "Bun --compile (JIT)",
    "dartc": "dartc v0.8.0",
    "bun-aot": "Bun --aot --trim",
    "node": "Node.js (V8)",
    "shermes-typed": "Static Hermes -typed",
    "shermes-untyped": "Static Hermes untyped",
    "perry": "Perry (LLVM)",
}

CATEGORIES = [
    ("IntersectsSingleRect", lambda k: k.startswith("IntersectsSingleRect/")),
    ("IntersectsRegion", lambda k: k.startswith("IntersectsRegion/")),
    ("Union", lambda k: k.startswith("Operation/Union_")),
    ("Intersection", lambda k: k.startswith("Operation/Intersection_")),
    ("FromRects", lambda k: k.startswith("FromRects/")),
    ("GetRects", lambda k: k.startswith("GetRects/")),
]


def find_dart() -> str | None:
    if p := shutil.which("dart"):
        # If `dart` on PATH is Flutter's wrapper script, prefer the cached SDK binary directly.
        sdk_bin = Path(p).resolve().parent / "cache" / "dart-sdk" / "bin" / "dart"
        if sdk_bin.exists():
            return str(sdk_bin)
        return p
    flutter = shutil.which("flutter")
    if flutter:
        candidate = Path(flutter).resolve().parent / "cache" / "dart-sdk" / "bin" / "dart"
        if candidate.exists():
            return str(candidate)
    candidate = Path.home() / "Projects" / "flutter" / "flutter" / "bin" / "cache" / "dart-sdk" / "bin" / "dart"
    if candidate.exists():
        return str(candidate)
    return None


def find_dartc(explicit: str | None) -> str | None:
    if explicit and Path(explicit).exists():
        return explicit
    if env := os.environ.get("DARTC"):
        if Path(env).exists():
            return env
    if p := shutil.which("dartc"):
        return p
    return None


def find_shermes(explicit: str | None) -> str | None:
    if explicit and Path(explicit).exists():
        return explicit
    if env := os.environ.get("SHERMES"):
        if Path(env).exists():
            return env
    if p := shutil.which("shermes"):
        return p
    for candidate in [
        Path.home() / "Projects" / "hermes_static" / "build_release" / "bin" / "shermes",
        Path.home() / "Projects" / "static_hermes" / "build_release" / "bin" / "shermes",
    ]:
        if candidate.exists():
            return str(candidate)
    return None


def run_cmd(cmd: list[str], cwd: Path | None = None, env: dict[str, str] | None = None, stdin_text: str | None = None) -> subprocess.CompletedProcess[str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=merged_env,
        input=stdin_text,
        text=True,
        capture_output=True,
        check=True,
    )


def run_timed(cmd: list[str], env: dict[str, str] | None = None) -> tuple[str, float, float]:
    """Run cmd under /usr/bin/time and return (stdout, peak_footprint_mib, peak_rss_mib)."""
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    is_mac = platform.system() == "Darwin"
    time_cmd = ["/usr/bin/time", "-l"] if is_mac else ["/usr/bin/time", "-v"]
    proc = subprocess.run(
        time_cmd + cmd,
        env=merged_env,
        text=True,
        capture_output=True,
        check=True,
    )
    stderr = proc.stderr
    rss_mib = 0.0
    fp_mib = 0.0
    if is_mac:
        m_rss = re.search(r"(\d+)\s+maximum resident set size", stderr)
        m_fp = re.search(r"(\d+)\s+peak memory footprint", stderr)
        if m_rss:
            rss_mib = int(m_rss.group(1)) / (1024 * 1024)
        if m_fp:
            fp_mib = int(m_fp.group(1)) / (1024 * 1024)
    else:
        m_rss = re.search(r"Maximum resident set size \(kbytes\):\s*(\d+)", stderr)
        if m_rss:
            rss_mib = int(m_rss.group(1)) / 1024.0
            fp_mib = rss_mib
    return proc.stdout, fp_mib, rss_mib


def parse_benchmarks_json(text: str) -> dict[str, float]:
    data: dict[str, Any] | None = None
    if "JSON_BEGIN" in text and "JSON_END" in text:
        body = text.split("JSON_BEGIN", 1)[1].split("JSON_END", 1)[0].strip()
        data = json.loads(body)
    else:
        for line in text.splitlines():
            if line.strip().startswith('{"benchmarks":'):
                data = json.loads(line.strip())
                break
        if data is None:
            data = json.loads(text)

    out: dict[str, float] = {}
    for b in data["benchmarks"]:
        name: str = b["name"]
        if "GetRectsBoxed" in name:
            continue
        # Strip BM_<Impl>_ prefix
        parts = name.split("_", 2)
        key = parts[2] if len(parts) == 3 and parts[0] == "BM" else name
        us = b["cpu_time"] / 1000.0 if b["time_unit"] == "ns" else b["cpu_time"]
        out[key] = float(us)
    return out


def format_size(path: Path | None, extra: str = "") -> str:
    if path is None or not path.exists():
        return "system"
    sz = path.stat().st_size
    if sz >= 1024 * 1024:
        base = f"{sz / (1024 * 1024):.1f} MB"
    else:
        base = f"{sz / 1024:.0f} KB"
    return f"{base}{extra}"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--only",
        help=f"Comma-separated subset of targets ({','.join(ALL_TARGETS)})",
    )
    parser.add_argument("--skip-tests", action="store_true", help="Skip unit tests")
    parser.add_argument("--skip-build", action="store_true", help="Reuse existing compiled binaries")
    parser.add_argument("--runs", type=int, default=3, help="Number of runs per target (takes median; default: 3)")
    parser.add_argument("--dartc", help="Path to medz/dartc binary")
    parser.add_argument("--shermes", help="Path to Static Hermes `shermes` binary")
    args = parser.parse_args()

    selected = [t.strip() for t in args.only.split(",")] if args.only else list(ALL_TARGETS)
    for t in selected:
        if t not in ALL_TARGETS:
            sys.exit(f"Unknown target '{t}'. Choose from: {', '.join(ALL_TARGETS)}")

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    RESULTS_DIR.mkdir(parents=True, exist_ok=True)

    dart_bin = find_dart()
    dartc_bin = find_dartc(args.dartc)
    bun_bin = shutil.which("bun")
    node_bin = shutil.which("node")
    perry_bin = shutil.which("perry")
    shermes_bin = find_shermes(args.shermes)

    dart_env = {"HOME": os.environ.get("DART_HOME", "/tmp/dart_home")}
    shermes_generated = False

    summary: dict[str, dict[str, Any]] = {}

    for target in selected:
        print(f"\n==> [{target}] {DISPLAY_NAMES[target]}")
        bin_path: Path | None = None
        extra_size = ""
        bench_cmd: list[str] | None = None
        env_override: dict[str, str] | None = None

        if target == "rust":
            if not shutil.which("cargo"):
                print("  SKIP: cargo not found")
                continue
            if not args.skip_tests:
                print("  Running cargo test --release ...")
                run_cmd(["cargo", "test", "--release"], cwd=ROOT / "rust")
            if not args.skip_build:
                print("  Building rust bench ...")
                run_cmd(["cargo", "build", "--release", "--bin", "bench"], cwd=ROOT / "rust")
            bin_path = ROOT / "rust" / "target" / "release" / "bench"
            bench_cmd = [str(bin_path)]

        elif target in ("dart", "dart-unsafe"):
            if not dart_bin:
                print("  SKIP: dart not found")
                continue
            env_override = dart_env
            is_unsafe = target == "dart-unsafe"
            test_file = "test/fast_region_unsafe_test.dart" if is_unsafe else "test/fast_region_test.dart"
            bench_file = "bin/bench_unsafe.dart" if is_unsafe else "bin/bench.dart"
            if not args.skip_tests:
                print(f"  Running dart {test_file} ...")
                run_cmd([dart_bin, "run", test_file], cwd=ROOT / "dart", env=dart_env)
            bin_path = BUILD_DIR / ("dl_region_dart_unsafe_bench" if is_unsafe else "dl_region_dart_bench")
            if not args.skip_build:
                print(f"  Compiling Dart AOT binary ({bench_file}) ...")
                run_cmd(
                    [dart_bin, "compile", "exe", bench_file, "-o", str(bin_path)],
                    cwd=ROOT / "dart",
                    env=dart_env,
                )
            json_out = RESULTS_DIR / f"{target}_raw.json"
            bench_cmd = [str(bin_path), "--out", str(json_out)]

        elif target == "dartc":
            if not dartc_bin:
                print("  SKIP: dartc not found (pass --dartc or set DARTC env var)")
                continue
            test_bin = BUILD_DIR / "dl_region_dartc_test"
            bin_path = BUILD_DIR / "dl_region_dartc_bench"
            if not args.skip_build:
                print("  Compiling dartc binaries ...")
                if not args.skip_tests:
                    run_cmd([dartc_bin, "test/fast_region_test.dart", "-o", str(test_bin)], cwd=ROOT / "dart")
                run_cmd([dartc_bin, "bin/bench.dart", "-o", str(bin_path)], cwd=ROOT / "dart")
            if not args.skip_tests:
                print("  Running dartc tests ...")
                run_cmd([str(test_bin)])
            json_out = RESULTS_DIR / "dartc_raw.json"
            bench_cmd = [str(bin_path), "--out", str(json_out)]

        elif target == "bun-jit":
            if not bun_bin:
                print("  SKIP: bun not found")
                continue
            if not args.skip_tests:
                print("  Running TS tests under Bun ...")
                run_cmd([bun_bin, str(ROOT / "ts" / "fast_region_test.ts")])
            bin_path = BUILD_DIR / "dl_region_bun_jit_bench"
            if not args.skip_build:
                print("  Compiling Bun --compile (JIT) binary ...")
                run_cmd([bun_bin, "build", "--compile", str(ROOT / "ts" / "bench.ts"), "--outfile", str(bin_path)])
            bench_cmd = [str(bin_path)]

        elif target == "bun-aot":
            if not bun_bin:
                print("  SKIP: bun not found")
                continue
            test_bin = BUILD_DIR / "dl_region_bun_aot_test"
            bin_path = BUILD_DIR / "dl_region_bun_aot_bench"
            if not args.skip_build:
                print("  Compiling Bun --aot --trim binaries ...")
                if not args.skip_tests:
                    run_cmd([
                        bun_bin, "build", "--compile", "--aot", "--trim",
                        "--no-compile-function-source",
                        str(ROOT / "ts" / "fast_region_test.ts"),
                        "--outfile", str(test_bin),
                    ])
                run_cmd([
                    bun_bin, "build", "--compile", "--aot", "--trim",
                    "--no-compile-function-source",
                    str(ROOT / "ts" / "bench.ts"),
                    "--outfile", str(bin_path),
                ])
            if not args.skip_tests:
                print("  Running Bun --aot tests ...")
                run_cmd([str(test_bin)])
            bench_cmd = [str(bin_path)]

        elif target == "node":
            if not node_bin:
                print("  SKIP: node not found")
                continue
            if not args.skip_tests:
                print("  Running TS tests under Node.js ...")
                run_cmd([node_bin, str(ROOT / "ts" / "fast_region_test.ts")])
            bench_cmd = [node_bin, str(ROOT / "ts" / "bench.ts")]

        elif target in ("shermes-typed", "shermes-untyped"):
            if not shermes_bin:
                print("  SKIP: shermes not found (pass --shermes or set SHERMES env var)")
                continue
            if not shermes_generated:
                run_cmd([sys.executable, str(ROOT / "scripts" / "gen_shermes.py")])
                shermes_generated = True
            mode = "typed" if target == "shermes-typed" else "untyped"
            flags = ["-typed", "-O"] if mode == "typed" else ["-O"]
            test_src = BUILD_DIR / "shermes" / f"shermes_{mode}_test.js"
            bench_src = BUILD_DIR / "shermes" / f"shermes_{mode}_bench.js"
            if not bench_src.exists():
                print(f"  SKIP: {bench_src.name} was not generated (requires bun for untyped bundle)")
                continue
            test_bin = BUILD_DIR / f"dl_region_shermes_{mode}_test"
            bin_path = BUILD_DIR / f"dl_region_shermes_{mode}_bench"
            if not args.skip_build:
                print(f"  Compiling Static Hermes ({mode}) binaries ...")
                if not args.skip_tests:
                    run_cmd([shermes_bin, *flags, "-o", str(test_bin), str(test_src)])
                run_cmd([shermes_bin, *flags, "-o", str(bin_path), str(bench_src)])
            if not args.skip_tests:
                print(f"  Running Static Hermes ({mode}) tests ...")
                run_cmd([str(test_bin)])
            vm_lib = Path(shermes_bin).resolve().parent.parent / "lib" / "libhermesvm.dylib"
            if vm_lib.exists():
                extra_size = f" + {vm_lib.stat().st_size / (1024 * 1024):.1f} MB VM"
            bench_cmd = [str(bin_path)]

        elif target == "perry":
            if not perry_bin:
                print("  SKIP: perry not found")
                continue
            test_bin = BUILD_DIR / "dl_region_perry_test"
            bin_path = BUILD_DIR / "dl_region_perry_bench"
            if not args.skip_build:
                print("  Compiling Perry binaries (this takes ~1 min) ...")
                if not args.skip_tests:
                    run_cmd([perry_bin, str(ROOT / "ts" / "fast_region_test.ts"), "-o", str(test_bin)], stdin_text="n\n")
                run_cmd([perry_bin, str(ROOT / "ts" / "bench.ts"), "-o", str(bin_path)], stdin_text="n\n")
                # Clean up Perry's stray cache dir inside ts/
                perry_nm = ROOT / "ts" / "node_modules"
                if perry_nm.exists():
                    shutil.rmtree(perry_nm)
            if not args.skip_tests:
                print("  Running Perry tests ...")
                run_cmd([str(test_bin)])
            bench_cmd = [str(bin_path)]

        assert bench_cmd is not None
        num_runs = max(1, args.runs)
        print(f"  Running 40 benchmarks ({num_runs}x, taking median) ...")
        run_benches: list[dict[str, float]] = []
        run_fps: list[float] = []
        run_rss: list[float] = []
        for run_idx in range(num_runs):
            stdout, fp_mib_i, rss_mib_i = run_timed(bench_cmd, env=env_override)
            if target in ("dart", "dart-unsafe", "dartc"):
                b_i = parse_benchmarks_json((RESULTS_DIR / f"{target}_raw.json").read_text())
            else:
                b_i = parse_benchmarks_json(stdout)
            run_benches.append(b_i)
            run_fps.append(fp_mib_i)
            run_rss.append(rss_mib_i)
            if num_runs > 1:
                print(
                    f"    run {run_idx + 1}/{num_runs}: {sum(b_i.values()):.1f} us | "
                    f"Footprint {fp_mib_i:.2f} MiB | RSS {rss_mib_i:.2f} MiB"
                )

        all_keys = sorted(run_benches[0].keys())
        benches = {k: statistics.median(rb[k] for rb in run_benches) for k in all_keys}
        fp_mib = statistics.median(run_fps)
        rss_mib = statistics.median(run_rss)
        total_us = sum(benches.values())
        entry = {
            "target": target,
            "name": DISPLAY_NAMES[target],
            "runs": num_runs,
            "total_us": total_us,
            "peak_footprint_mib": fp_mib,
            "peak_rss_mib": rss_mib,
            "binary_size": format_size(bin_path, extra_size),
            "benchmarks": benches,
        }
        summary[target] = entry
        (RESULTS_DIR / f"{target}.json").write_text(json.dumps(entry, indent=2))
        print(
            f"  Median ({num_runs} runs): {total_us:.1f} us | Footprint {fp_mib:.2f} MiB | "
            f"RSS {rss_mib:.2f} MiB | Size {entry['binary_size']}"
        )

    if not summary:
        sys.exit("No targets ran.")

    ref_key = "rust" if "rust" in summary else next(iter(summary))
    ref = summary[ref_key]
    keys = sorted(ref["benchmarks"].keys())

    ordered = sorted(summary.values(), key=lambda e: e["total_us"])

    print("\n\n### Summary (40 Benchmarks)\n")
    print(f"| Implementation | Total (us) | vs {ref['name']} | Geomean vs {ref['name']} | Peak Footprint | Peak RSS | Binary Size |")
    print("|---|---:|---:|---:|---:|---:|---:|")
    for e in ordered:
        ratio = e["total_us"] / ref["total_us"]
        gm = math.exp(
            sum(math.log(e["benchmarks"][k] / ref["benchmarks"][k]) for k in keys) / len(keys)
        )
        print(
            f"| {e['name']} | {e['total_us']:.1f} | {ratio:.2f}x | {gm:.2f}x | "
            f"{e['peak_footprint_mib']:.2f} MiB | {e['peak_rss_mib']:.2f} MiB | {e['binary_size']} |"
        )

    print("\n### Category Breakdown (us)\n")
    header = "| Category | " + " | ".join(e["name"] for e in ordered) + " |"
    sep = "|---|" + "|".join("---:" for _ in ordered) + "|"
    print(header)
    print(sep)
    for cname, pred in CATEGORIES:
        ck = [k for k in keys if pred(k)]
        vals = " | ".join(f"{sum(e['benchmarks'][k] for k in ck):.1f}" for e in ordered)
        print(f"| {cname} ({len(ck)}) | {vals} |")

    (RESULTS_DIR / "summary.json").write_text(json.dumps(summary, indent=2))
    print(f"\nSaved full JSON results to {RESULTS_DIR / 'summary.json'}")


if __name__ == "__main__":
    main()
