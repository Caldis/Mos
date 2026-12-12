#!/usr/bin/env bash
set -euo pipefail

# 机械化审计 Release 产物零测试/基准符号泄露:
# 验证仅限 #if DEBUG / #if DEBUG && MOS_SCROLL_BENCHMARK 的探针与测试钩子未进入外部 Release 构建

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to-Release-Mos.app-or-binary>" >&2
  exit 1
fi

TARGET="$1"
if [[ -d "$TARGET" && -d "$TARGET/Contents/MacOS" ]]; then
  EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$TARGET/Contents/Info.plist")"
  BINARY="$TARGET/Contents/MacOS/$EXEC_NAME"
else
  BINARY="$TARGET"
fi

if [[ ! -f "$BINARY" ]]; then
  echo "FAIL: binary not found: $BINARY" >&2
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
  "configureBenchmark"
  "benchmarkRunCoreMicrobench"
  "benchmarkProbeStaleFrameIsolation"
  "measureBenchmarkSelection"
  "invalidateBenchmarkFrameRate"
  "XCTestMosScrollBenchmark"
)

# 合并所有符号表与可执行段只读字符串
NM_OUT="$(/usr/bin/nm -gU "$BINARY" 2>/dev/null || true; /usr/bin/nm "$BINARY" 2>/dev/null || true)"
STR_OUT="$(/usr/bin/strings -a "$BINARY" 2>/dev/null || true)"

failures=0
for pat in "${FORBIDDEN_PATTERNS[@]}"; do
  if printf '%s\n%s\n' "$NM_OUT" "$STR_OUT" | grep -Fq "$pat"; then
    echo "FAIL: leaked test/benchmark symbol or string in Release binary: $pat"
    failures=$((failures + 1))
  fi
done

if [[ "$failures" -gt 0 ]]; then
  echo "Release zero-leak audit FAILED ($failures leaked identifier(s)) in $BINARY" >&2
  exit 1
fi

echo "PASS: Release zero-leak audit clean ($BINARY, ${#FORBIDDEN_PATTERNS[@]} forbidden patterns absent)."
