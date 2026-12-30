#!/usr/bin/env bash
set -euo pipefail

# Static architectural, hot-path, zero-leak, and gate-integrity linter for Mos hotkey & per-app policy pipelines.
# Works offline without Xcode or Apple Developer credentials (runs on Linux CI as well as macOS).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$ROOT_DIR"

CHECK_GATE_BASE=""
STRICT_GATE_DIFF=0

usage() {
  cat <<'EOF'
Usage: scripts/qa/lint-hotkey-boundary.sh [options]
  --check-gate-diff <git-ref>  Inspect diff against <git-ref> for protected gate/referee edits & high-risk tap/HID changes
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

# Test-only seams in Mos/ that MUST stay strictly inside #if DEBUG (never leak into Release).
HOTKEY_TEST_SEAMS = (
    "setSnapshotForTests",
    "resetForTests",
    "testingKeyboardEventObserver",
    "testingMouseEventObserver",
    "setTestingMouseEventObserver",
    "clearTestingMouseEventObserver",
    "testingReportSink",
    "testingSendRequestShouldSucceed",
    "configureSlotForTests",
    "consumeAckForTests",
    "remainingSlotCountForTests",
    "divertedCIDsForSlotForTests",
    "lastAppliedCIDsForSlotForTests",
    "injectDivertedButtonEventForTests",
)

# Hot-path files in the button/hotkey dispatch chain.
HOTKEY_HOT_FILES = [
    "Mos/ButtonCore/ButtonCore.swift",
    "Mos/ButtonCore/ButtonUtils.swift",
    "Mos/ButtonCore/CompiledButtonPolicy.swift",
    "Mos/InputEvent/InputProcessor.swift",
    "Mos/Integration/LogiIntegrationBridge.swift",
]

HOTKEY_FORBIDDEN = [
    (re.compile(r"\bNSWorkspace\.shared\.frontmostApplication\b"),
     "Direct NSWorkspace.shared.frontmostApplication IPC is forbidden on input hot paths; read FrontmostApplicationTracker.shared.currentSnapshot instead"),
    (re.compile(r"\bUserDefaults\.standard\b"),
     "Direct UserDefaults.standard access is forbidden in button/input hot paths; read compiled policy/Options instead"),
    (re.compile(r"\bCGWindowListCopyWindowInfo\b"),
     "CGWindowListCopyWindowInfo IPC is forbidden in input hot paths"),
    (re.compile(r"\bDispatchQueue\.main\.sync\b"),
     "DispatchQueue.main.sync risks deadlock inside CGEventTap/HID callbacks"),
    (re.compile(r"\bThread\.sleep\s*\(|(?<![A-Za-z0-9_.])(?:usleep|sleep)\s*\("),
     "Blocking sleep call is forbidden in button/input pipelines"),
    (re.compile(r"\bString\s*\(\s*localized:"),
     "String(localized:) breaks macOS 10.13 minimum deployment target; use NSLocalizedString"),
]

NO_DYNAMIC_DIVERT_FILES = [
    "Mos/Options/ApplicationPolicyContext.swift",
    "Mos/ButtonCore/ButtonUtils.swift",
    "Mos/ButtonCore/CompiledButtonPolicy.swift",
]

NO_DYNAMIC_DIVERT_PATTERNS = [
    (re.compile(r"\btemporarilyDivertAll\s*\("),
     "Dynamic HID++ divert on frontmost app switch is forbidden; use static LogiUsageBootstrap aggregation"),
    (re.compile(r"\bsetUsage\s*\("),
     "Dynamic UsageRegistry mutation on frontmost app switch is forbidden; use static LogiUsageBootstrap aggregation"),
]


def strip_comments(line: str) -> str:
    idx = line.find("//")
    if idx != -1:
        line = line[:idx]
    return line


def parse_if_stack(stack, stripped):
    def eval_cond(cond):
        has_or = "||" in cond
        return (not has_or) and bool(re.search(r"(?<![!A-Za-z0-9_])DEBUG\b", cond))

    if stripped.startswith("#if "):
        stack.append(eval_cond(stripped[4:].strip()))
        return True
    if stripped.startswith("#elseif "):
        if stack:
            stack[-1] = eval_cond(stripped[8:].strip())
        return True
    if stripped.startswith("#else"):
        if stack:
            stack[-1] = False
        return True
    if stripped.startswith("#endif"):
        if stack:
            stack.pop()
        return True
    return False


# 1. Scan all production Swift files under Mos/ for static zero-leak of hotkey/Logi test seams
for path in sorted((root / "Mos").rglob("*.swift")):
    rel = str(path.relative_to(root))
    stack = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        stripped = raw.strip()
        if parse_if_stack(stack, stripped):
            continue
        code = strip_comments(raw)
        in_debug = any(stack)
        for sym in HOTKEY_TEST_SEAMS:
            if sym in code and not in_debug:
                violations.append(f"[ZERO-LEAK] {rel}:{lineno}: hotkey/policy test seam '{sym}' used outside #if DEBUG")

# 2. Scan button/input hot-path files for forbidden IPC/blocking/macOS-10.13-breaking APIs
for rel in HOTKEY_HOT_FILES:
    path = root / rel
    if not path.is_file():
        violations.append(f"[MISSING-CORE] Expected core hotkey pipeline file missing: {rel}")
        continue
    stack = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        stripped = raw.strip()
        if parse_if_stack(stack, stripped):
            continue
        code = strip_comments(raw)
        if any(stack):
            continue
        for rx, msg in HOTKEY_FORBIDDEN:
            if rx.search(code):
                violations.append(f"[HOTKEY-BOUNDARY] {rel}:{lineno}: {msg}")

# 3. Forbid dynamic HID++ divert on frontmost app switch
for rel in NO_DYNAMIC_DIVERT_FILES:
    path = root / rel
    if not path.is_file():
        continue
    stack = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        stripped = raw.strip()
        if parse_if_stack(stack, stripped):
            continue
        code = strip_comments(raw)
        if any(stack):
            continue
        for rx, msg in NO_DYNAMIC_DIVERT_PATTERNS:
            if rx.search(code):
                violations.append(f"[NO-DYNAMIC-DIVERT] {rel}:{lineno}: {msg}")

# 4. Guard against regression to pre-filtered logi* lookup in LogiIntegrationBridge
bridge_path = root / "Mos/Integration/LogiIntegrationBridge.swift"
if bridge_path.is_file():
    bridge_text = bridge_path.read_text(encoding="utf-8", errors="replace")
    if re.search(r"getBestMatchingBinding\s*\([^)]*hasPrefix\s*\(\s*\"logi\"", bridge_text, re.DOTALL):
        violations.append(
            "[ARBITRATION] Mos/Integration/LogiIntegrationBridge.swift must resolve ONE overall winner via "
            "ButtonUtils.shared.resolveWinningBinding(for:) instead of pre-filtering logi* actions"
        )

# 5. Optional diff-based gate-integrity & high-risk surface check
PROTECTED_HOTKEY_GATE_FILES = {
    "scripts/qa/hotkey-pipeline/scenario-matrix.json",
    "scripts/qa/hotkey-pipeline/hotkey-benchmark.py",
    "scripts/qa/hotkey-pipeline/HotkeyBenchmarkSupport.swift",
    "scripts/qa/check-hotkey-pipeline.sh",
    "scripts/qa/lint-hotkey-boundary.sh",
    "scripts/qa/lint-pr-hygiene.sh",
    "scripts/qa/audit-release-no-test-leak.sh",
    "MosTests/HotkeyPipelineRegressionTests.swift",
    ".agents/docs/hotkey-pipeline-gate.md",
    ".agents/docs/app-policy.md",
    ".github/workflows/ci.yml",
}

HIGH_RISK_HOTKEY_PATTERNS = [
    ("CGEventTapLocation", re.compile(r"^[+-](?![+-]).*\bCGEventTapLocation\b", re.MULTILINE)),
    ("CGEventTapOptions", re.compile(r"^[+-](?![+-]).*\bCGEventTapOptions\b", re.MULTILINE)),
    ("dispatchEventMask", re.compile(r"^[+-](?![+-]).*\bdispatchEventMask\b", re.MULTILINE)),
    ("MosEventMarker.syntheticCustom", re.compile(r"^[+-](?![+-]).*\bsyntheticCustom\b", re.MULTILINE)),
    ("clearActiveBindings", re.compile(r"^[+-](?![+-]).*\bclearActiveBindings\b", re.MULTILINE)),
    ("replayMouseTap", re.compile(r"^[+-](?![+-]).*\breplayMouseTap\b", re.MULTILINE)),
    ("replayNativeMouseButton", re.compile(r"^[+-](?![+-]).*\breplayNativeMouseButton\b", re.MULTILINE)),
    ("setControlReporting", re.compile(r"^[+-](?![+-]).*\bsetControlReporting\b", re.MULTILINE)),
    ("temporarilyDivertAll", re.compile(r"^[+-](?![+-]).*\btemporarilyDivertAll\b", re.MULTILINE)),
]

if gate_base:
    diff_files = subprocess.check_output(
        ["git", "diff", "--no-renames", "--name-only", gate_base, "--"], cwd=root, text=True
    ).splitlines()
    untracked_files = subprocess.check_output(
        ["git", "ls-files", "--others", "--exclude-standard"], cwd=root, text=True
    ).splitlines()
    all_changed = sorted(set(diff_files) | set(untracked_files))
    gate_touched = sorted(set(all_changed) & PROTECTED_HOTKEY_GATE_FILES)
    if gate_touched:
        msg = (
            "[HOTKEY-GATE-MODIFIED] Protected hotkey regression gate file(s) changed vs "
            f"{gate_base}: {', '.join(gate_touched)}. Maintainer review required."
        )
        if strict_gate and os.environ.get("MOS_ALLOW_GATE_EDIT") != "1":
            violations.append(msg)
        else:
            notices.append(msg)

    hotkey_prefixes = (
        "Mos/ButtonCore/",
        "Mos/InputEvent/",
        "Mos/Integration/",
        "Mos/Shortcut/",
        "Mos/Logi/",
        "Mos/Keys/KeyRecorder.swift",
        "Mos/Options/ApplicationPolicyContext.swift",
    )
    hotkey_changed = [f for f in diff_files if f.startswith(hotkey_prefixes)]
    hotkey_untracked = [f for f in untracked_files if f.startswith(hotkey_prefixes) and f.endswith(".swift")]
    patch_chunks = []
    if hotkey_changed:
        patch_chunks.append(
            subprocess.check_output(
                ["git", "diff", "--no-renames", gate_base, "--", *hotkey_changed], cwd=root, text=True
            )
        )
    for f in hotkey_untracked:
        fp = root / f
        if fp.is_file():
            patch_chunks.append(
                "\n".join("+" + line for line in fp.read_text(encoding="utf-8", errors="ignore").splitlines())
            )
    if patch_chunks:
        patch = "\n".join(patch_chunks)
        touched_tokens = sorted({
            label for label, rx in HIGH_RISK_HOTKEY_PATTERNS
            if rx.search(patch)
        })
        if touched_tokens:
            notices.append(
                "[HIGH-RISK-HOTKEY-SURFACE] Event-tap / replay / HID++ divert primitives modified: "
                + ", ".join(touched_tokens)
                + " (verify full HotkeyPipelineRegressionTests matrix & real-device checklist)"
            )

for n in notices:
    print(f"NOTICE: {n}")

if violations:
    for v in violations:
        print(f"FAIL: {v}")
    print(f"Hotkey boundary lint FAILED with {len(violations)} violation(s).")
    sys.exit(1)

print("PASS: Hotkey pipeline boundary, hot-path, zero-leak, and anti-dynamic-divert static checks passed.")
PY
