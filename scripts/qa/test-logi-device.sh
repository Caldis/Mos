#!/usr/bin/env bash
set -euo pipefail

# Physical Logitech HID++ device test runner.
# - Enforces Mos single-instance discipline (stops /Applications/Mos.app & Mos Debug.app
#   before testing, and automatically restores /Applications/Mos.app on exit).
# - Runs only the DebugWithDevice real-device suite with normal Apple Development signing
#   (never CODE_SIGNING_ALLOWED=NO) and caffeinate to avoid display-sleep interference.
# - Blocks silent all-skip false-green runs unless --allow-skip is explicitly passed.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
cd "$ROOT_DIR"

INTERACTIVE=0
VHID_ONLY=0
ALLOW_SKIP=0
RESTORE_APP=1
VERBOSE=0
ONLY_TESTING=""
LOG_FILE="/tmp/mos-logi-device-test.log"

usage() {
  cat <<'EOF'
Usage: scripts/qa/test-logi-device.sh [options]

Options:
  --interactive               Enable interactive button-press test (LogiBridgeDeviceTests)
  --vhid                      Run opt-in CoreHID virtual HID kernel replay only (LogiVirtualHIDReplayTests)
  --allow-skip                Allow exit 0 if all tests skip (e.g. no physical device attached)
  --no-restore                Do not relaunch /Applications/Mos.app on exit
  --only <Class[/testMethod]> Run only MosTests/<Class[/testMethod]>
  --log <path>                Write full xcodebuild log to <path> (default: /tmp/mos-logi-device-test.log)
  --verbose                   Stream full xcodebuild output to stdout
  -h, --help                  Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --interactive) INTERACTIVE=1; shift ;;
    --vhid) VHID_ONLY=1; shift ;;
    --allow-skip) ALLOW_SKIP=1; shift ;;
    --no-restore) RESTORE_APP=0; shift ;;
    --only) ONLY_TESTING="$2"; shift 2 ;;
    --log) LOG_FILE="$2"; shift 2 ;;
    --verbose) VERBOSE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

RELEASE_APP="/Applications/Mos.app"
RELEASE_WAS_RUNNING=0

if pgrep -f '/Applications/Mos\.app/Contents/MacOS/Mos' >/dev/null 2>&1; then
  RELEASE_WAS_RUNNING=1
fi

stop_mos_instances() {
  if pgrep -f '/Applications/Mos\.app/Contents/MacOS/Mos' >/dev/null 2>&1; then
    echo "[test-logi-device] Stopping running /Applications/Mos.app (single-instance safety)..."
    osascript -e 'tell application "Mos" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6; do
      if ! pgrep -f '/Applications/Mos\.app/Contents/MacOS/Mos' >/dev/null 2>&1; then
        break
      fi
      sleep 0.5
    done
    if pgrep -f '/Applications/Mos\.app/Contents/MacOS/Mos' >/dev/null 2>&1; then
      pkill -f '/Applications/Mos\.app/Contents/MacOS/Mos' >/dev/null 2>&1 || true
      sleep 0.5
    fi
  fi

  if pgrep -f 'Mos Debug\.app/Contents/MacOS/Mos Debug' >/dev/null 2>&1; then
    echo "[test-logi-device] Stopping existing Mos Debug.app..."
    pkill -f 'Mos Debug\.app/Contents/MacOS/Mos Debug' >/dev/null 2>&1 || true
    sleep 0.5
  fi
}

cleanup() {
  local exit_code=$?
  if pgrep -f 'Mos Debug\.app/Contents/MacOS/Mos Debug' >/dev/null 2>&1; then
    pkill -f 'Mos Debug\.app/Contents/MacOS/Mos Debug' >/dev/null 2>&1 || true
    sleep 0.3
  fi
  if [[ "$RESTORE_APP" -eq 1 && "$RELEASE_WAS_RUNNING" -eq 1 && -d "$RELEASE_APP" ]]; then
    echo "[test-logi-device] Restoring /Applications/Mos.app..."
    open "$RELEASE_APP"
  fi
  exit "$exit_code"
}
trap cleanup EXIT INT TERM

stop_mos_instances

CMD=(
  caffeinate -d
  xcodebuild
  -scheme Debug
  -destination 'platform=macOS'
  CODE_SIGN_IDENTITY="Apple Development"
  DEVELOPMENT_TEAM="N7Z52F27XK"
)

if [[ "$VHID_ONLY" -eq 1 ]]; then
  CMD+=(-only-testing:MosTests/LogiVirtualHIDReplayTests)
else
  CMD+=(-testPlan DebugWithDevice)
  if [[ -n "$ONLY_TESTING" ]]; then
    CMD+=(-only-testing:"MosTests/${ONLY_TESTING}")
  fi
fi
CMD+=(test)

ENV_ARGS=()
if [[ "$VHID_ONLY" -eq 1 ]]; then
  ENV_ARGS+=(
    LOGI_VHID_REPLAY=1
    TEST_RUNNER_LOGI_VHID_REPLAY=1
  )
else
  ENV_ARGS+=(
    LOGI_REAL_DEVICE=1
    TEST_RUNNER_LOGI_REAL_DEVICE=1
  )
fi
if [[ "$ALLOW_SKIP" -eq 0 ]]; then
  ENV_ARGS+=(
    LOGI_REQUIRE_DEVICE=1
    TEST_RUNNER_LOGI_REQUIRE_DEVICE=1
  )
fi
STATUS_FILE="${MOS_INTERACTIVE_TEST_STATUS_PATH:-$HOME/Library/Logs/Mos/hidpp-interactive-test-status.json}"
if [[ "$INTERACTIVE" -eq 1 ]]; then
  ENV_ARGS+=(
    LOGI_INTERACTIVE_PRESS=1
    TEST_RUNNER_LOGI_INTERACTIVE_PRESS=1
    MOS_INTERACTIVE_TEST_STATUS_PATH="$STATUS_FILE"
    TEST_RUNNER_MOS_INTERACTIVE_TEST_STATUS_PATH="$STATUS_FILE"
  )
  echo "[test-logi-device] Interactive HUD mode enabled; live progress JSON: $STATUS_FILE"
fi

echo "[test-logi-device] Running $([[ "$VHID_ONLY" -eq 1 ]] && echo "VHID kernel replay" || echo "DebugWithDevice") (interactive=$INTERACTIVE vhid=$VHID_ONLY allow_skip=$ALLOW_SKIP log=$LOG_FILE)..."
set +e
if [[ "$VERBOSE" -eq 1 || "$INTERACTIVE" -eq 1 ]]; then
  env "${ENV_ARGS[@]}" "${CMD[@]}" 2>&1 | tee "$LOG_FILE"
  XCODE_STATUS=${PIPESTATUS[0]}
else
  env "${ENV_ARGS[@]}" "${CMD[@]}" >"$LOG_FILE" 2>&1
  XCODE_STATUS=$?
fi
set -e

echo "=== [LogiDeviceTest] Hardware Diagnostics ==="
grep -E '\[LogiDeviceTest\]|\[LogiInteractiveTest\]' "$LOG_FILE" || echo "(no [LogiDeviceTest] diagnostic lines captured)"

echo "=== Test Case Summary ==="
grep -E "Test Case '.*' (passed|failed|skipped)|Executed [0-9]+ tests|\*\* TEST (SUCCEEDED|FAILED) \*\*" "$LOG_FILE" || true

PASSED_COUNT="$(grep -Ec "Test Case '.*' passed" "$LOG_FILE" || true)"
FAILED_COUNT="$(grep -Ec "Test Case '.*' failed" "$LOG_FILE" || true)"
SKIPPED_COUNT="$(grep -Ec "Test Case '.*' skipped" "$LOG_FILE" || true)"

echo "[test-logi-device] Totals: passed=$PASSED_COUNT failed=$FAILED_COUNT skipped=$SKIPPED_COUNT (full log: $LOG_FILE)"

if [[ "$XCODE_STATUS" -ne 0 || "$FAILED_COUNT" -gt 0 ]]; then
  echo "[test-logi-device] FAIL: xcodebuild exited $XCODE_STATUS (failed=$FAILED_COUNT). Check $LOG_FILE" >&2
  exit 1
fi

if [[ "$ALLOW_SKIP" -eq 0 && "$PASSED_COUNT" -eq 0 ]]; then
  echo "[test-logi-device] FAIL: 0 real-device tests passed (skipped=$SKIPPED_COUNT). Refusing silent false green." >&2
  exit 1
fi

if [[ "$VHID_ONLY" -eq 1 ]]; then
  echo "[test-logi-device] PASS: $PASSED_COUNT virtual HID kernel replay test(s) verified."
else
  echo "[test-logi-device] PASS: $PASSED_COUNT real-device test(s) verified on hardware."
fi
