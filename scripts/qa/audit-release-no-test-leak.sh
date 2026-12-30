#!/usr/bin/env bash
set -euo pipefail

# 机械化审计 Release 产物零测试/基准符号泄露:
# 验证仅限 #if DEBUG / #if DEBUG && MOS_SCROLL_BENCHMARK 的探针与测试钩子未进入外部 Release 构建
# 使用临时文件直查 (避免 pipefail + grep -q 的 SIGPIPE 假阴性), 并使用 macOS `strings -` 全段扫描

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to-Release-Mos.app-or-binary>" >&2
  exit 1
fi

TARGET="$1"
BINARIES=()
if [[ -d "$TARGET" && -d "$TARGET/Contents/MacOS" ]]; then
  while IFS= read -r candidate; do
    [[ -f "$candidate" ]] && BINARIES+=("$candidate")
  done < <(find "$TARGET/Contents/MacOS" -maxdepth 1 -type f | sort)
else
  BINARIES+=("$TARGET")
fi

if [[ "${#BINARIES[@]}" -eq 0 || ! -f "${BINARIES[0]}" ]]; then
  echo "FAIL: binary not found: $TARGET" >&2
  exit 1
fi

FORBIDDEN_PATTERNS=(
  "ScrollPipelineBenchmark"
  "MOS_SCROLL_BENCHMARK"
  "nowProviderForTests"
  "stopDispatcherForTests"
  "smoothedFrameObserverForTests"
  "deliveryInterceptorForTests"
  "synchronousDeliveryForTests"
  "configureFixedDefaultsForTests"
  "scrollPosterForTests"
  "configureBenchmark"
  "benchmarkRunCoreMicrobench"
  "benchmarkProbeStaleFrameIsolation"
  "benchmarkProbePostQueueLatency"
  "recordQueueDelay"
  "measureBenchmarkSelection"
  "invalidateBenchmarkFrameRate"
  "XCTestMosScrollBenchmark"
  "setSnapshotForTests"
  "testingKeyboardEventObserver"
  "testingMouseEventObserver"
  "setTestingMouseEventObserver"
  "testingReportSink"
  "testingSendRequestShouldSucceed"
  "configureSlotForTests"
  "consumeAckForTests"
  "remainingSlotCountForTests"
  "divertedCIDsForSlotForTests"
  "lastAppliedCIDsForSlotForTests"
  "injectDivertedButtonEventForTests"
)

DUMP_FILE="$(mktemp /tmp/mos-release-audit-dump.XXXXXX)"
trap 'rm -f "$DUMP_FILE"' EXIT

scanned=0
for bin in "${BINARIES[@]}"; do
  if file "$bin" | grep -Fq "Mach-O"; then
    /usr/bin/nm -gU "$bin" >>"$DUMP_FILE" 2>/dev/null || true
    /usr/bin/nm "$bin" >>"$DUMP_FILE" 2>/dev/null || true
    if ! /usr/bin/strings - "$bin" >>"$DUMP_FILE"; then
      echo "FAIL: strings failed on Mach-O binary: $bin" >&2
      exit 1
    fi
    scanned=$((scanned + 1))
  fi
done

if [[ "$scanned" -eq 0 || ! -s "$DUMP_FILE" ]]; then
  echo "FAIL: no readable Mach-O binary found under: $TARGET" >&2
  exit 1
fi

# 反向基线校验: 确认被审计二进制确实包含 Mos 滚动核心符号 (防止误指 Sparkle Updater.app 或空产物假通过)
if ! grep -Fq "ScrollPoster" "$DUMP_FILE"; then
  echo "FAIL: target binary does not appear to be Mos (missing ScrollPoster symbol/string): $TARGET" >&2
  exit 1
fi

failures=0
for pat in "${FORBIDDEN_PATTERNS[@]}"; do
  if grep -Fq "$pat" "$DUMP_FILE"; then
    echo "FAIL: leaked test/benchmark symbol or string in binary: $pat"
    failures=$((failures + 1))
  fi
done

if [[ "$failures" -gt 0 ]]; then
  echo "Release zero-leak audit FAILED ($failures leaked identifier(s)) in $TARGET" >&2
  exit 1
fi

echo "PASS: Release zero-leak audit clean ($TARGET, ${#BINARIES[@]} Mach-O file(s), ${#FORBIDDEN_PATTERNS[@]} forbidden patterns absent)."
