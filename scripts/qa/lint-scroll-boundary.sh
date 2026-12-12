#!/usr/bin/env bash
set -euo pipefail

# Static architectural, hot-path, zero-leak, and gate-integrity linter for Mos/ScrollCore/.
# Works offline without Xcode or Apple Developer credentials.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$ROOT_DIR"

CHECK_GATE_BASE=""
STRICT_GATE_DIFF=0

usage() {
  cat <<'EOF'
Usage: scripts/qa/lint-scroll-boundary.sh [options]
  --check-gate-diff <git-ref>  Inspect diff against <git-ref> for protected gate/referee edits & high-risk tap changes
  --strict-gate-diff           Exit non-zero if protected referee files changed (unless MOS_ALLOW_GATE_EDIT=1)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check-gate-diff) CHECK_GATE_BASE="$2"; shift 2 ;;
    --strict-gate-diff) STRICT_GATE_DIFF=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

python3 - "$ROOT_DIR" "$CHECK_GATE_BASE" "$STRICT_GATE_DIFF" <<'PY'
import os
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
gate_base = sys.argv[2]
strict_gate = sys.argv[3] == "1"

violations = []
notices = []

# Pure hot-path files where zero logging / zero UserDefaults / zero Options.shared / zero CGWindowList is enforced
PURE_HOT_FILES = {
    "Mos/ScrollCore/Interpolator.swift",
    "Mos/ScrollCore/ScrollFilter.swift",
    "Mos/ScrollCore/ScrollDispatchContext.swift",
    "Mos/ScrollCore/FrameClock/FrameTiming.swift",
    "Mos/ScrollCore/FrameClock/FixedRateFrameClock.swift",
    "Mos/ScrollCore/FrameClock/ScreenFrameClock.swift",
    "Mos/ScrollCore/Adapters/Shared/PhasedTrackpadOutput.swift",
    "Mos/ScrollCore/Adapters/Shared/TrackpadGestureCompanions.swift",
}

# Hot methods inside mixed files (lifecycle/init methods in these files may still log cold errors)
HOT_METHODS = {
    "Mos/ScrollCore/ScrollPoster.swift": {
        "update", "brake", "processing", "dispatchBatch", "collectPlan", "collectPhase", "post"
    },
    "Mos/ScrollCore/FrameClock/DisplayLinkFrameClock.swift": {
        "fire"
    },
    "Mos/ScrollCore/ScrollCore.swift": {
        "handleScroll"
    },
}

TEST_ONLY_SYMBOLS = (
    "nowProviderForTests",
    "stopDispatcherForTests",
    "smoothedFrameObserverForTests",
    "deliveryInterceptorForTests",
    "synchronousDeliveryForTests",
    "configureFixedDefaultsForTests",
    "scrollPosterForTests",
)
BENCH_ONLY_SYMBOLS = (
    "ScrollPipelineBenchmark",
    "configureBenchmark",
    "benchmarkRunCoreMicrobench",
    "benchmarkProbeStaleFrameIsolation",
    "benchmarkProbePostQueueLatency",
    "recordQueueDelay",
    "enqueuedAt",
)

GLOBAL_FORBIDDEN = [
    (re.compile(r"\bDispatchQueue\.main\.sync\b"), "DispatchQueue.main.sync risks deadlock with CVDisplayLink/postQueue"),
    (re.compile(r"\bUserDefaults\.standard\b"), "Direct UserDefaults.standard access in ScrollCore bypasses Options/ConfigSnapshot"),
    (re.compile(r"\bString\s*\(\s*localized:"), "String(localized:) breaks macOS 10.13 minimum deployment target; use NSLocalizedString"),
    (re.compile(r"\bThread\.sleep\s*\(|(?<![A-Za-z0-9_.])(?:usleep|sleep)\s*\("), "Blocking sleep call is forbidden in ScrollCore"),
]

HOT_IO_PATTERNS = [
    (re.compile(r"\bNSLog\s*\("), "NSLog() is forbidden in scroll hot paths outside #if DEBUG"),
    (re.compile(r"(?<![A-Za-z0-9_])print\s*\("), "print() is forbidden in scroll hot paths outside #if DEBUG"),
    (re.compile(r"\bCGWindowListCopyWindowInfo\b"), "CGWindowListCopyWindowInfo IPC is forbidden in scroll hot paths"),
]

PURE_HOT_EXTRA = [
    (re.compile(r"\bOptions\.shared\b"), "Direct Options.shared access in pure hot-path file; pass ConfigSnapshot instead"),
]


def strip_comments_and_strings(line: str) -> str:
    # Remove // comments (sufficient for Swift single-line checks without breaking regexes)
    idx = line.find("//")
    if idx != -1:
        line = line[:idx]
    return line


def parse_if_stack(stack, stripped):
    # Track conditional compilation blocks: list of (has_debug, has_bench)
    # Require explicit DEBUG / MOS_SCROLL_BENCHMARK tokens (not negated and not inside OR branches)
    def eval_cond(cond):
        has_or = "||" in cond
        is_debug = (not has_or) and bool(re.search(r"(?<![!A-Za-z0-9_])DEBUG\b", cond))
        is_bench = (not has_or) and bool(re.search(r"(?<![!A-Za-z0-9_])MOS_SCROLL_BENCHMARK\b", cond))
        return is_debug, is_bench

    if stripped.startswith("#if "):
        stack.append(eval_cond(stripped[4:].strip()))
        return True
    if stripped.startswith("#elseif "):
        if stack:
            stack[-1] = eval_cond(stripped[8:].strip())
        return True
    if stripped.startswith("#else"):
        if stack:
            stack[-1] = (False, False)
        return True
    if stripped.startswith("#endif"):
        if stack:
            stack.pop()
        return True
    return False


# 1. Scan all production Swift files under Mos/ for static zero-leak of test/benchmark seams
for path in sorted((root / "Mos").rglob("*.swift")):
    rel = str(path.relative_to(root))
    stack = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        stripped = raw.strip()
        if parse_if_stack(stack, stripped):
            continue
        code = strip_comments_and_strings(raw)
        in_debug = any(d for d, _ in stack)
        in_bench = in_debug and any(b for _, b in stack)
        for sym in BENCH_ONLY_SYMBOLS:
            if sym in code and not in_bench:
                violations.append(f"[ZERO-LEAK] {rel}:{lineno}: benchmark symbol '{sym}' used outside #if DEBUG && MOS_SCROLL_BENCHMARK")
        for sym in TEST_ONLY_SYMBOLS:
            if sym in code and not in_debug:
                violations.append(f"[ZERO-LEAK] {rel}:{lineno}: test seam '{sym}' used outside #if DEBUG")

# 2. Scan Mos/ScrollCore/**/*.swift for architectural & hot-path boundaries
func_decl_re = re.compile(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(")

for path in sorted((root / "Mos/ScrollCore").rglob("*.swift")):
    rel = str(path.relative_to(root))
    is_pure_hot = rel in PURE_HOT_FILES
    tracked_hot_funcs = HOT_METHODS.get(rel, set())
    stack = []
    brace_depth = 0
    active_hot_func = None
    active_hot_depth = -1
    pending_hot_func = None

    for lineno, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        stripped = raw.strip()
        if parse_if_stack(stack, stripped):
            continue
        code = strip_comments_and_strings(raw)
        in_debug = any(d for d, _ in stack)

        # Track hot-method entry/exit via brace depth
        if tracked_hot_funcs:
            m = func_decl_re.search(code)
            if m and m.group(1) in tracked_hot_funcs and active_hot_func is None:
                pending_hot_func = m.group(1)
            opens = code.count("{")
            closes = code.count("}")
            if pending_hot_func is not None and opens > 0:
                active_hot_func = pending_hot_func
                active_hot_depth = brace_depth
                pending_hot_func = None
            brace_depth += opens - closes
            if active_hot_func is not None and brace_depth <= active_hot_depth:
                active_hot_func = None
                active_hot_depth = -1

        if not in_debug:
            for rx, msg in GLOBAL_FORBIDDEN:
                if rx.search(code):
                    violations.append(f"[SCROLL-BOUNDARY] {rel}:{lineno}: {msg}")
            if is_pure_hot:
                for rx, msg in HOT_IO_PATTERNS + PURE_HOT_EXTRA:
                    if rx.search(code):
                        violations.append(f"[HOT-PATH] {rel}:{lineno}: {msg}")
            elif active_hot_func is not None:
                for rx, msg in HOT_IO_PATTERNS:
                    if rx.search(code):
                        violations.append(f"[HOT-METHOD:{active_hot_func}] {rel}:{lineno}: {msg}")

# 3. Optional diff-based gate-integrity & high-risk surface check
PROTECTED_GATE_FILES = {
    "scripts/qa/scroll-pipeline/golden-baseline.json",
    "scripts/qa/scroll-pipeline/Probe.swift",
    "scripts/qa/scroll-pipeline/BenchmarkSupport.swift",
    "scripts/qa/scroll-pipeline/report.py",
    "scripts/qa/scroll-pipeline/regression-report.html",
    "scripts/qa/scroll-pipeline-benchmark.py",
    "scripts/qa/check-scroll-pipeline.sh",
    "scripts/qa/audit-release-no-test-leak.sh",
    "scripts/qa/lint-scroll-boundary.sh",
    "scripts/qa/lint-pr-hygiene.sh",
    "MosTests/ScrollPipelineRegressionTests.swift",
    "MosTests/ScrollCoreHandleScrollTests.swift",
    "MosTests/ScrollUtilsLaunchpadTests.swift",
    "MosTests/CLIRegistryCoverageTests.swift",
    ".agents/docs/scroll-pipeline-gate.md",
    ".github/workflows/ci.yml",
    "Mos.xcodeproj/project.pbxproj",
}
HIGH_RISK_PATTERNS = [
    ("CGEventTapLocation", re.compile(r"^[+-](?![+-]).*\bCGEventTapLocation\b", re.MULTILINE)),
    ("CGEventTapOptions", re.compile(r"^[+-](?![+-]).*\bCGEventTapOptions\b", re.MULTILINE)),
    ("syntheticSmoothEventMarker", re.compile(r"^[+-](?![+-]).*\bsyntheticSmoothEventMarker\b", re.MULTILINE)),
    ("postToPid", re.compile(r"^[+-](?![+-]).*\bpostToPid\b", re.MULTILINE)),
    ("post(tap:)", re.compile(r"^[+-](?![+-]).*\.post\s*\(\s*tap:", re.MULTILINE)),
    ("tapPostEvent", re.compile(r"^[+-](?![+-]).*\btapPostEvent\b", re.MULTILINE)),
    ("advanceGeneration", re.compile(r"^[+-](?![+-]).*\badvanceGeneration\b", re.MULTILINE)),
    ("cgAnnotatedSessionEventTap", re.compile(r"^[+-](?![+-]).*\bcgAnnotatedSessionEventTap\b", re.MULTILINE)),
    ("cgSessionEventTap", re.compile(r"^[+-](?![+-]).*\bcgSessionEventTap\b", re.MULTILINE)),
    ("cghidEventTap", re.compile(r"^[+-](?![+-]).*\bcghidEventTap\b", re.MULTILINE)),
]

if gate_base:
    diff_files = subprocess.check_output(
        ["git", "diff", "--no-renames", "--name-only", gate_base, "--"], cwd=root, text=True
    ).splitlines()
    untracked_files = subprocess.check_output(
        ["git", "ls-files", "--others", "--exclude-standard"], cwd=root, text=True
    ).splitlines()
    all_changed = sorted(set(diff_files) | set(untracked_files))
    gate_touched = sorted(set(all_changed) & PROTECTED_GATE_FILES)
    if gate_touched:
        msg = (
            "[GATE-MODIFIED] Protected regression gate file(s) changed vs "
            f"{gate_base}: {', '.join(gate_touched)}. Maintainer visual review required."
        )
        if strict_gate and os.environ.get("MOS_ALLOW_GATE_EDIT") != "1":
            violations.append(msg)
        else:
            notices.append(msg)

    scroll_changed = [f for f in diff_files if f.startswith("Mos/ScrollCore/")]
    scroll_untracked = [f for f in untracked_files if f.startswith("Mos/ScrollCore/") and f.endswith(".swift")]
    patch_chunks = []
    if scroll_changed:
        patch_chunks.append(
            subprocess.check_output(
                ["git", "diff", "--no-renames", gate_base, "--", *scroll_changed], cwd=root, text=True
            )
        )
    for f in scroll_untracked:
        fp = root / f
        if fp.is_file():
            patch_chunks.append(
                "\n".join("+" + line for line in fp.read_text(encoding="utf-8", errors="ignore").splitlines())
            )
    if patch_chunks:
        patch = "\n".join(patch_chunks)
        touched_tokens = sorted({
            label for label, rx in HIGH_RISK_PATTERNS
            if rx.search(patch)
        })
        if touched_tokens:
            notices.append(
                "[HIGH-RISK-SURFACE] Event-tap / dispatch primitives modified: "
                + ", ".join(touched_tokens)
                + " (requires manual event-tap checklist review per community-pr-loop)"
            )

for n in notices:
    print(f"NOTICE: {n}")

if violations:
    for v in violations:
        print(f"FAIL: {v}")
    print(f"Scroll boundary lint FAILED with {len(violations)} violation(s).")
    sys.exit(1)

print("PASS: ScrollCore boundary, hot-path, and zero-leak static checks passed.")
PY
