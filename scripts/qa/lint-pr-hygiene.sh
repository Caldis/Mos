#!/usr/bin/env bash
set -euo pipefail

# Lightweight PR hygiene & release-boundary guard (based on real open-PR failure patterns):
# - Hard FAIL (unless MOS_ALLOW_RELEASE_CONFIG_EDIT=1): modifying Sparkle feed/public key in Mos/Info.plist
# - Non-blocking NOTICE (CI ::warning::):
#   * touching UpdateManager.swift, scripts/release/*, or .github/workflows/*
#   * touching Mos.xcodeproj/project.pbxproj (Mos & MosTests use PBXFileSystemSynchronizedRootGroup)
#   * bulk *.xcstrings diff (> 500 changed lines)
#   * touching Mos/ScrollCore/**/*.swift with zero MosTests/ changes
#   * adding Timer.scheduledTimer or NSWorkspace notification observers inside Mos/ScrollCore/

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$ROOT_DIR"

BASE_REF="HEAD"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base) BASE_REF="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: scripts/qa/lint-pr-hygiene.sh [--base <git-ref>]"
      exit 0
      ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if ! git rev-parse --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then
  echo "FAIL: invalid --base git ref: $BASE_REF" >&2
  exit 1
fi

python3 - "$ROOT_DIR" "$BASE_REF" <<'PY'
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
base_ref = sys.argv[2]

diff_files = subprocess.check_output(
    ["git", "diff", "--no-renames", "--name-only", base_ref, "--"], cwd=root, text=True
).splitlines()
untracked = subprocess.check_output(
    ["git", "ls-files", "--others", "--exclude-standard"], cwd=root, text=True
).splitlines()
changed = sorted(set(diff_files) | set(untracked))

violations = []
notices = []

# 1. Hard block: modifying Sparkle SUFeedURL / SUPublicEDKey in Mos/Info.plist (compare parsed plist values,
#    because editing only the <string> value leaves <key>SUFeedURL</key> as an unchanged diff context line).
if "Mos/Info.plist" in diff_files:
    info_plist_path = root / "Mos/Info.plist"
    protected_keys = ("SUFeedURL", "SUPublicEDKey")
    protected_changed = []
    parse_error = None
    try:
        base_raw = subprocess.check_output(
            ["git", "show", f"{base_ref}:Mos/Info.plist"], cwd=root
        )
        base_plist = plistlib.loads(base_raw)
        if not info_plist_path.exists():
            protected_changed = list(protected_keys)
        else:
            head_plist = plistlib.loads(info_plist_path.read_bytes())
            for k in protected_keys:
                if base_plist.get(k) != head_plist.get(k):
                    protected_changed.append(k)
    except Exception as exc:
        parse_error = str(exc)

    if parse_error:
        violations.append(f"[RELEASE-CONFIG] Failed to parse Mos/Info.plist: {parse_error}")
    elif protected_changed:
        if os.environ.get("MOS_ALLOW_RELEASE_CONFIG_EDIT") != "1":
            violations.append(
                "[RELEASE-CONFIG] Mos/Info.plist modifies protected Sparkle key(s): "
                + ", ".join(protected_changed)
                + " (fork release config must not enter upstream PRs; set MOS_ALLOW_RELEASE_CONFIG_EDIT=1 for maintainer releases)."
            )
    else:
        notices.append("[PR-HYGIENE] Mos/Info.plist modified; verify no fork-specific bundle/version overrides leaked.")

# 2. Warning: release/update/workflow files
release_touched = [
    f for f in changed
    if f in ("Mos/Managers/UpdateManager.swift",)
    or f.startswith(("scripts/release/", ".github/workflows/", "Config/"))
    or "appcast" in f.lower()
]
if release_touched:
    notices.append(
        "[PR-HYGIENE] Release/update/workflow file(s) changed: " + ", ".join(release_touched)
    )

# 3. Warning: project.pbxproj edits (synchronized root groups normally need zero pbxproj edits)
if "Mos.xcodeproj/project.pbxproj" in changed:
    notices.append(
        "[PR-HYGIENE] Mos.xcodeproj/project.pbxproj modified; Mos & MosTests use PBXFileSystemSynchronizedRootGroup, so new Swift files rarely require pbxproj changes."
    )

# 4. Warning: bulk *.xcstrings diff (> 500 changed lines)
for f in diff_files:
    if f.endswith(".xcstrings"):
        numstat = subprocess.check_output(
            ["git", "diff", "--numstat", base_ref, "--", f], cwd=root, text=True
        ).strip()
        parts = numstat.split("\t")
        if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
            churn = int(parts[0]) + int(parts[1])
            if churn > 500:
                notices.append(
                    f"[PR-HYGIENE] Large localization catalog diff in {f} ({churn} lines); verify no unintended Xcode reformatting."
                )

# 5. Warning: Mos/ScrollCore/ production Swift edits with zero remaining MosTests/ Swift updates, or new Timer/observer lifecycles
scroll_swift = [f for f in changed if f.startswith("Mos/ScrollCore/") and f.endswith(".swift")]
test_files = [
    f for f in changed
    if f.startswith("MosTests/") and f.endswith(".swift") and (root / f).is_file()
]
if scroll_swift and not test_files:
    notices.append(
        "[PR-HYGIENE] Mos/ScrollCore/ modified without any MosTests/ updates (" + ", ".join(scroll_swift) + ")."
    )
hotkey_swift = [
    f for f in changed
    if f.startswith(("Mos/ButtonCore/", "Mos/InputEvent/", "Mos/Integration/")) and f.endswith(".swift")
]
if hotkey_swift and not test_files:
    notices.append(
        "[PR-HYGIENE] Hotkey/policy pipeline modified without any MosTests/ updates (" + ", ".join(hotkey_swift) + ")."
    )
if scroll_swift:
    added_lines = []
    tracked_scroll = [f for f in scroll_swift if f in diff_files]
    if tracked_scroll:
        patch = subprocess.check_output(
            ["git", "diff", "--no-renames", base_ref, "--", *tracked_scroll], cwd=root, text=True
        )
        added_lines.extend(
            line[1:] for line in patch.splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
    for f in scroll_swift:
        if f in untracked:
            fp = root / f
            if fp.is_file():
                added_lines.extend(fp.read_text(encoding="utf-8", errors="ignore").splitlines())
    if added_lines:
        code_lines = []
        for raw in added_lines:
            idx = raw.find("//")
            code_lines.append(raw[:idx] if idx != -1 else raw)
        added_blob = "\n".join(code_lines)
        lifecycle_hits = []
        if re.search(r"(Timer\.scheduledTimer|DispatchSource\.makeTimerSource)", added_blob):
            lifecycle_hits.append("Timer/DispatchSource")
        if re.search(r"NSWorkspace\.shared\.notificationCenter", added_blob):
            lifecycle_hits.append("NSWorkspace observer")
        if lifecycle_hits:
            notices.append(
                "[PR-HYGIENE] New lifecycle resource(s) added in Mos/ScrollCore/: "
                + ", ".join(lifecycle_hits)
                + " (verify cleanup on stop/deinit and zero idle wakeups)."
            )

for n in notices:
    print(f"NOTICE: {n}")

if violations:
    for v in violations:
        print(f"FAIL: {v}")
    sys.exit(1)

print("PASS: PR hygiene and release-boundary checks passed.")
PY
