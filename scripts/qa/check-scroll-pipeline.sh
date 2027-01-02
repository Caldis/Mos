#!/usr/bin/env bash
set -euo pipefail

# 滚动插值流水线回归门禁统一入口:
# - 按 git diff 路径自动判定 SKIP / TIER1 / TIER1+TIER2
# - 静态边界检查: scripts/qa/lint-scroll-boundary.sh
# - Tier 1: MosTests 无头确定性回归 (含 handleScroll 上游 + 7 维轨迹/分配/代次/并发)
# - Tier 2: -O 独立切片构建真机 7 维配对门禁 + 交互式可视化报告 (/tmp); 无屏/CI 环境走 --headless 模式

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$ROOT_DIR"

MODE="auto"         # auto | tier1 | tier2
BASE_REF="HEAD"
ROUNDS="5"
OUT_DIR=""
DISPLAY_ARG=""
NO_CACHE=""
CONTRIBUTOR_MODE=0
CI_MODE=0
HEADLESS_TIER2=0
STRICT_GATE_DIFF=0

usage() {
  cat <<'EOF'
Usage: scripts/qa/check-scroll-pipeline.sh [options]
  --auto               按 git diff 自动路由 SKIP / TIER1 / TIER1+TIER2 (默认)
  --tier1-only         仅执行静态边界检查 + Tier 1 无头确定性回归测试
  --force-tier2        强制执行静态边界检查 + Tier 1 + Tier 2 全量门禁
  --contributor        开源贡献者无账号隔离模式 (在 /tmp 独立 DerivedData 以 ad-hoc 签名跑 Tier 1, 不碰默认 DerivedData)
  --ci                 无头 CI 模式 (强制执行静态边界 + 隔离 Tier 1 + Tier 2 --headless, 不因干净工作区 SKIP)
  --headless           Tier 2 走无屏模式 (-O 微基准 / 0 分配 / 代次隔离 / postQueue 排队延迟)
  --strict-gate-diff   若改动了受保护守门文件 (如 golden-baseline.json), 静态检查直接失败
  --base <git-ref>     对比基线 commit (默认: HEAD; 已提交分支可传 origin/master)
  --rounds <N>         Tier 2 配对 CPU 采样轮次 (默认: 5, 最低不可小于 3)
  --display <id|name>  指定 Tier 2 测试显示器
  --out <dir>          Tier 2 报告输出目录 (默认: /tmp/mos-scroll-gate/<timestamp>)
  --no-cache           禁用基线二进制缓存
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto) MODE="auto"; shift ;;
    --tier1-only) MODE="tier1"; shift ;;
    --force-tier2) MODE="tier2"; shift ;;
    --contributor) CONTRIBUTOR_MODE=1; shift ;;
    --ci) CI_MODE=1; CONTRIBUTOR_MODE=1; HEADLESS_TIER2=1; MODE="tier2"; shift ;;
    --headless) HEADLESS_TIER2=1; shift ;;
    --strict-gate-diff) STRICT_GATE_DIFF=1; shift ;;
    --base) BASE_REF="$2"; shift 2 ;;
    --rounds) ROUNDS="$2"; shift 2 ;;
    --display) DISPLAY_ARG="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --no-cache) NO_CACHE="--no-cache"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

# 显式验证基线 commit 有效, 禁止无效 --base 静默退化为 SKIP
if ! git rev-parse --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then
  echo "FAIL: invalid --base git ref: $BASE_REF" >&2
  exit 1
fi

if [[ "$HEADLESS_TIER2" -eq 0 && "$ROUNDS" -lt 3 ]]; then
  echo "FAIL: --rounds must be at least 3 to prevent noisy false passes." >&2
  exit 1
fi

# 防止在门禁运行中意外继承基线覆盖环境变量
unset MOS_UPDATE_GOLDEN TEST_RUNNER_MOS_UPDATE_GOLDEN

# 普通开源贡献者未配置 Config/MosDebug.local.xcconfig 时, 自动走隔离 ad-hoc 模式 (绝不触碰默认 DerivedData)
if [[ "$CONTRIBUTOR_MODE" -eq 0 && ! -f "$ROOT_DIR/Config/MosDebug.local.xcconfig" ]]; then
  CONTRIBUTOR_MODE=1
  echo "[scroll-gate] Config/MosDebug.local.xcconfig not found -> enabling isolated --contributor mode (ad-hoc in /tmp)."
fi

detect_changed_files() {
  local tracked untracked
  tracked="$(git diff --no-renames --name-only "$BASE_REF" --)"
  untracked="$(git ls-files --others --exclude-standard -- Mos MosTests scripts/qa .github .agents/docs/scroll-pipeline-gate.md)"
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
      Mos/ScrollCore/Scenes/*|\
      Mos/ScrollCore/ApplicationSwitcherMonitor.swift|\
      Mos/ScrollCore/Adapters/ScrollAdapterCenter.swift|\
      Mos/ScrollCore/FrameClock/*|\
      Mos/ScrollCore/Adapters/Shared/PhasedTrackpadOutput.swift|\
      Mos/ScrollCore/Adapters/Shared/TrackpadGestureCompanions.swift)
        tier="tier2"
        ;;
      Mos/ScrollCore/ScrollCore.swift)
        # 触及 ScrollCore.swift 时结合函数上下文 (-W) 判定是否影响回调/平滑主路径
        if git diff -W "$BASE_REF" -- "$file" | grep -Eq 'func handleScroll|scrollEventCallBack|ScrollPoster\.shared|activeScrollPoster'; then
          tier="tier2"
        elif [[ "$tier" == "skip" ]]; then
          tier="tier1"
        fi
        ;;
      Mos/AppDelegate.swift)
        if git diff -W "$BASE_REF" -- "$file" | grep -Eq 'invalidateDisplayLayout|recreateDisplayLink'; then
          tier="tier2"
        fi
        ;;
      Mos/Options/Options.swift|Mos/Options/OptionsSchema.swift|Mos/Utils/Constants.swift|\
      Mos/ScrollCore/Adapters/*|\
      MosTests/ScrollPipelineRegressionTests.swift|\
      MosTests/ScrollSceneTests.swift|\
      MosTests/ApplicationSwitcherMonitorTests.swift|\
      scripts/qa/scroll-scenes/*|\
      MosTests/ScrollCoreHandleScrollTests.swift|\
      MosTests/ScrollUtilsLaunchpadTests.swift|\
      scripts/qa/scroll-pipeline/*|\
      scripts/qa/scroll-pipeline-benchmark.py|\
      scripts/qa/check-scroll-pipeline.sh|\
      scripts/qa/lint-scroll-boundary.sh|\
      scripts/qa/audit-release-no-test-leak.sh|\
      .github/workflows/ci.yml)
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

run_boundary_lint() {
  echo "[scroll-gate] Running static ScrollCore boundary & zero-leak lint..."
  local lint_args=(--check-gate-diff "$BASE_REF")
  if [[ "$STRICT_GATE_DIFF" -eq 1 ]]; then
    lint_args+=(--strict-gate-diff)
  fi
  "$ROOT_DIR/scripts/qa/lint-scroll-boundary.sh" "${lint_args[@]}"
}

run_tier1() {
  echo "[scroll-gate] Running Tier 1 deterministic regression tests..."
  local test_targets=(
    -only-testing:MosTests/ScrollPipelineRegressionTests
    -only-testing:MosTests/ScrollSceneTests
    -only-testing:MosTests/ApplicationSwitcherMonitorTests
    -only-testing:MosTests/ScrollCoreHandleScrollTests
    -only-testing:MosTests/ScrollUtilsLaunchpadTests
    -only-testing:MosTests/InterpolatorTests
    -only-testing:MosTests/ScrollFilterTests
    -only-testing:MosTests/ScrollPosterStateTests
    -only-testing:MosTests/ScrollPhaseTests
    -only-testing:MosTests/ScrollDispatchContextTests
    -only-testing:MosTests/PhasedTrackpadOutputTests
  )

  if [[ "$CONTRIBUTOR_MODE" -eq 1 ]]; then
    local iso_derived="${MOS_SCROLL_ISOLATED_DERIVED:-/tmp/mos-scroll-tier1-derived}"
    # 使用始终非空的命令数组, 兼容 macOS / GitHub Actions 默认 Bash 3.2 的 set -u 规则
    local xcode_cmd=(
      xcodebuild -scheme Debug -destination 'platform=macOS'
      -derivedDataPath "$iso_derived"
    )
    if [[ -n "${MOS_SPM_PACKAGES_DIR:-}" && -d "${MOS_SPM_PACKAGES_DIR}" ]]; then
      xcode_cmd+=(-clonedSourcePackagesDirPath "${MOS_SPM_PACKAGES_DIR}")
    else
      local existing_pkgs
      existing_pkgs="$(ls -dt "$HOME"/Library/Developer/Xcode/DerivedData/Mos-*/SourcePackages 2>/dev/null | head -n 1 || true)"
      if [[ -n "$existing_pkgs" && -d "$existing_pkgs" ]]; then
        xcode_cmd+=(-clonedSourcePackagesDirPath "$existing_pkgs")
      fi
    fi
    xcode_cmd+=(
      DEVELOPMENT_TEAM=""
      CODE_SIGN_IDENTITY="-"
      CODE_SIGNING_REQUIRED=NO
      ENABLE_HARDENED_RUNTIME=NO
      test "${test_targets[@]}"
    )
    echo "[scroll-gate] Tier 1 isolated contributor/CI build (DerivedData=$iso_derived, ad-hoc signed, Mos target 10.13)..."
    "${xcode_cmd[@]}"
  else
    pkill -x "Mos Debug" 2>/dev/null || true
    xcodebuild -scheme Debug -destination 'platform=macOS' test \
      "${test_targets[@]}" \
      DEVELOPMENT_TEAM=N7Z52F27XK \
      "CODE_SIGN_IDENTITY=Apple Development"
  fi
  "$ROOT_DIR/scripts/qa/scroll-scenes/run.sh" replay ishot-manual
  echo "[scroll-gate] Tier 1 PASSED."
}

run_tier2() {
  "$ROOT_DIR/scripts/qa/scroll-scenes/run.sh" bench
  if [[ -z "$OUT_DIR" ]]; then
    OUT_DIR="/tmp/mos-scroll-gate/$(date +%Y%m%d-%H%M%S)"
  fi

  if [[ "$HEADLESS_TIER2" -eq 1 ]]; then
    echo "[scroll-gate] Running Tier 2 HEADLESS CI gate against $BASE_REF..."
    local args=(headless --baseline "$BASE_REF" --out "$OUT_DIR")
    if [[ -n "$NO_CACHE" ]]; then
      args+=("$NO_CACHE")
    fi
    python3 "$ROOT_DIR/scripts/qa/scroll-pipeline-benchmark.py" "${args[@]}"
    return
  fi

  echo "[scroll-gate] Running Tier 2 7-dimension benchmark gate against $BASE_REF..."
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

run_boundary_lint
run_tier1
if [[ "$SELECTED_TIER" == "tier2" ]]; then
  run_tier2
fi
