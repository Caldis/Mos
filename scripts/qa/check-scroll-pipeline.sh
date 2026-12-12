#!/usr/bin/env bash
set -euo pipefail

# 滚动插值流水线回归门禁统一入口:
# - 按 git diff 路径自动判定 SKIP / TIER1 / TIER1+TIER2
# - Tier 1: MosTests 无头确定性回归 (手感轨迹, 相位/伴随手势, 跨刷新率, 零唤醒, 代次隔离, 零堆分配, 并发压测)
# - Tier 2: -O 独立构建真机 7 维配对门禁 + 交互式可视化对比报告 (/tmp)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$ROOT_DIR"

MODE="auto"       # auto | tier1 | tier2
BASE_REF="HEAD"
ROUNDS="4"
OUT_DIR=""
DISPLAY_ARG=""
NO_CACHE=""

usage() {
  cat <<'EOF'
Usage: scripts/qa/check-scroll-pipeline.sh [options]
  --auto              按 git diff 自动路由 SKIP / TIER1 / TIER1+TIER2 (默认)
  --tier1-only        仅执行 Tier 1 无头确定性回归测试
  --force-tier2       强制执行 Tier 1 + Tier 2 全量 7 维门禁
  --base <git-ref>    对比基线 commit (默认: HEAD; 若工作区干净且存在提交可传 origin/master)
  --rounds <N>        Tier 2 配对 CPU 采样轮次 (默认: 4, 最低不可小于 3)
  --display <id|name> 指定 Tier 2 测试显示器
  --out <dir>         Tier 2 报告输出目录 (默认: /tmp/mos-scroll-gate/<timestamp>)
  --no-cache          禁用基线二进制缓存
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto) MODE="auto"; shift ;;
    --tier1-only) MODE="tier1"; shift ;;
    --force-tier2) MODE="tier2"; shift ;;
    --base) BASE_REF="$2"; shift 2 ;;
    --rounds) ROUNDS="$2"; shift 2 ;;
    --display) DISPLAY_ARG="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --no-cache) NO_CACHE="--no-cache"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "$ROUNDS" -lt 3 ]]; then
  echo "FAIL: --rounds must be at least 3 to prevent noisy false passes." >&2
  exit 1
fi

detect_changed_files() {
  local tracked untracked
  tracked="$(git diff --name-only "$BASE_REF" -- 2>/dev/null || true)"
  untracked="$(git ls-files --others --exclude-standard -- Mos MosTests scripts/qa/scroll-pipeline 2>/dev/null || true)"
  printf '%s\n%s\n' "$tracked" "$untracked" | sed '/^$/d' | sort -u
}

classify_tier() {
  local tier="skip"
  local file
  while IFS= read -r file; do
    [[ -z "$file" ]] && continue
    case "$file" in
      Mos/ScrollCore/Interpolator.swift|\
      Mos/ScrollCore/ScrollFilter.swift|\
      Mos/ScrollCore/ScrollPoster.swift|\
      Mos/ScrollCore/ScrollPhase.swift|\
      Mos/ScrollCore/ScrollDispatchContext.swift|\
      Mos/ScrollCore/ScrollEvent.swift|\
      Mos/ScrollCore/ScrollUtils.swift|\
      Mos/ScrollCore/FrameClock/*|\
      Mos/ScrollCore/Adapters/Shared/PhasedTrackpadOutput.swift|\
      Mos/ScrollCore/Adapters/Shared/TrackpadGestureCompanions.swift)
        tier="tier2"
        ;;
      Mos/ScrollCore/ScrollCore.swift)
        # 触及 ScrollCore.swift 时检查是否修改了回调/平滑核心段
        if git diff "$BASE_REF" -- "$file" | grep -Eq 'scrollEventCallBack|handleScroll|ScrollPoster\.shared'; then
          tier="tier2"
        elif [[ "$tier" == "skip" ]]; then
          tier="tier1"
        fi
        ;;
      Mos/AppDelegate.swift)
        if git diff "$BASE_REF" -- "$file" | grep -Eq 'invalidateDisplayLayout|recreateDisplayLink'; then
          tier="tier2"
        fi
        ;;
      Mos/Options/Options.swift|Mos/Options/OptionsSchema.swift|Mos/Utils/Constants.swift|\
      Mos/ScrollCore/Adapters/*|MosTests/ScrollPipelineRegressionTests.swift|\
      scripts/qa/scroll-pipeline/golden-baseline.json)
        if [[ "$tier" == "skip" ]]; then
          tier="tier1"
        fi
        ;;
    esac
  done
  echo "$tier"
}

SELECTED_TIER="$MODE"
if [[ "$MODE" == "auto" ]]; then
  CHANGED="$(detect_changed_files)"
  SELECTED_TIER="$(printf '%s\n' "$CHANGED" | classify_tier)"
  echo "[scroll-gate] Base=$BASE_REF | Auto-routed tier: $SELECTED_TIER"
  if [[ "$SELECTED_TIER" == "skip" ]]; then
    echo "[scroll-gate] No scroll interpolation pipeline paths changed. SKIP."
    exit 0
  fi
fi

run_tier1() {
  echo "[scroll-gate] Running Tier 1 deterministic regression tests..."
  pkill -x "Mos Debug" 2>/dev/null || true
  local sign_args=()
  if [[ -f "$ROOT_DIR/Config/MosDebug.local.xcconfig" ]]; then
    sign_args+=(DEVELOPMENT_TEAM=N7Z52F27XK "CODE_SIGN_IDENTITY=Apple Development")
  fi
  xcodebuild -scheme Debug -destination 'platform=macOS' test \
    -only-testing:MosTests/ScrollPipelineRegressionTests \
    -only-testing:MosTests/InterpolatorTests \
    -only-testing:MosTests/ScrollFilterTests \
    -only-testing:MosTests/ScrollPosterStateTests \
    -only-testing:MosTests/ScrollPhaseTests \
    -only-testing:MosTests/ScrollDispatchContextTests \
    -only-testing:MosTests/PhasedTrackpadOutputTests \
    "${sign_args[@]}"
  echo "[scroll-gate] Tier 1 PASSED."
}

run_tier2() {
  echo "[scroll-gate] Running Tier 2 7-dimension benchmark gate against $BASE_REF..."
  if [[ -z "$OUT_DIR" ]]; then
    OUT_DIR="/tmp/mos-scroll-gate/$(date +%Y%m%d-%H%M%S)"
  fi
  local args=(
    gate
    --baseline "$BASE_REF"
    --rounds "$ROUNDS"
    --out "$OUT_DIR"
  )
  if [[ -n "$DISPLAY_ARG" ]]; then
    args+=(--display "$DISPLAY_ARG")
  fi
  if [[ -n "$NO_CACHE" ]]; then
    args+=("$NO_CACHE")
  fi
  python3 "$ROOT_DIR/scripts/qa/scroll-pipeline-benchmark.py" "${args[@]}"
}

run_tier1
if [[ "$SELECTED_TIER" == "tier2" ]]; then
  run_tier2
fi
