#!/usr/bin/env bash
set -euo pipefail

# 热键与分应用策略全链路回归门禁统一入口 (对标 scripts/qa/check-scroll-pipeline.sh):
# - 按 git diff 路径自动判定 SKIP / TIER1 / TIER1+TIER2
# - 静态边界检查: scripts/qa/lint-hotkey-boundary.sh + scripts/qa/lint-logi-boundary.sh
# - Tier 1: HotkeyPipelineRegressionTests (21 场景 7 维全链路矩阵 + 枚举穷举契约) 及全套热键/策略/Logi 非设备单测
# - Tier 2: -O 独立切片热路径延迟与零堆分配预算校验 + 交互式矩阵可视化报告 (/tmp/mos-hotkey-gate/<ts>/)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$ROOT_DIR"

MODE="auto"         # auto | tier1 | tier2
BASE_REF="HEAD"
OUT_DIR=""
CONTRIBUTOR_MODE=0
CI_MODE=0
STRICT_GATE_DIFF=0

usage() {
  cat <<'EOF'
Usage: scripts/qa/check-hotkey-pipeline.sh [options]
  --auto               按 git diff 自动路由 SKIP / TIER1 / TIER1+TIER2 (默认)
  --tier1-only         仅执行静态边界检查 + Tier 1 确定性全链路矩阵与单测
  --force-tier2        强制执行静态边界检查 + Tier 1 + Tier 2 (-O 热路径微基准 + 可视化报告)
  --contributor        开源贡献者无账号隔离模式 (在 /tmp 独立 DerivedData 以 ad-hoc 签名跑 Tier 1)
  --ci                 无头 CI 模式 (强制静态边界 + 隔离 Tier 1 + Tier 2 -O 微基准)
  --strict-gate-diff   若改动了受保护守门文件 (如 scenario-matrix.json), 静态检查直接失败
  --base <git-ref>     对比基线 commit (默认: HEAD; 已提交分支可传 origin/master)
  --out <dir>          报告输出目录 (默认: /tmp/mos-hotkey-gate/<timestamp>)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto) MODE="auto"; shift ;;
    --tier1-only) MODE="tier1"; shift ;;
    --force-tier2) MODE="tier2"; shift ;;
    --contributor) CONTRIBUTOR_MODE=1; shift ;;
    --ci) CI_MODE=1; CONTRIBUTOR_MODE=1; MODE="tier2"; shift ;;
    --strict-gate-diff) STRICT_GATE_DIFF=1; shift ;;
    --base) BASE_REF="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

if ! git rev-parse --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then
  echo "FAIL: invalid --base git ref: $BASE_REF" >&2
  exit 1
fi

if [[ "$CONTRIBUTOR_MODE" -eq 0 && ! -f "$ROOT_DIR/Config/MosDebug.local.xcconfig" ]]; then
  CONTRIBUTOR_MODE=1
  echo "[hotkey-gate] Config/MosDebug.local.xcconfig not found -> enabling isolated --contributor mode (ad-hoc in /tmp)."
fi

detect_changed_files() {
  local tracked untracked
  tracked="$(git diff --no-renames --name-only "$BASE_REF" --)"
  untracked="$(git ls-files --others --exclude-standard -- Mos MosTests scripts/qa .github .agents/docs/hotkey-pipeline-gate.md .agents/docs/app-policy.md)"
  printf '%s\n%s\n' "$tracked" "$untracked" | sed '/^$/d' | sort -u
}

classify_tier() {
  local tier="skip"
  local file
  while IFS= read -r file; do
    [[ -z "$file" ]] && continue
    case "$file" in
      Mos/ButtonCore/*|\
      Mos/InputEvent/*|\
      Mos/Integration/*|\
      Mos/Shortcut/*|\
      Mos/Options/ApplicationPolicyContext.swift|\
      Mos/Logi/Core/LogiDeviceSession.swift|\
      Mos/Logi/Core/LogiSessionManager.swift|\
      Mos/Logi/Bridge/*|\
      Mos/Logi/Usage/*|\
      Mos/Logi/Divert/*|\
      scripts/qa/hotkey-pipeline/*|\
      scripts/qa/check-hotkey-pipeline.sh|\
      scripts/qa/lint-hotkey-boundary.sh)
        tier="tier2"
        ;;
      Mos/ScrollCore/ScrollCore.swift)
        if git diff -W "$BASE_REF" -- "$file" | grep -Eq 'handleScrollHotkey|hotkeyEventCallBack|handleHotkeyCGEvent|shouldDeferToMosScrollButtonBinding|hidDashHeldKeys|hidToggleHeldKeys|hidBlockHeldKeys'; then
          tier="tier2"
        elif [[ "$tier" == "skip" ]]; then
          tier="tier1"
        fi
        ;;
      Mos/Options/*|\
      Mos/Keys/KeyRecorder.swift|\
      Mos/Windows/PreferencesWindow/ApplicationView/Application.swift|\
      Mos/Windows/PreferencesWindow/ButtonsView/RecordedEvent.swift|\
      Mos/CLI/*|\
      MosTests/HotkeyPipelineRegressionTests.swift|\
      MosTests/ApplicationPolicy*Tests.swift|\
      MosTests/OptionsMigrationTests.swift|\
      MosTests/Button*Tests.swift|\
      MosTests/InputProcessorTests.swift|\
      MosTests/ScrollCoreHotkeyTests.swift|\
      MosTests/Logi*Tests.swift|\
      MosTests/UsageRegistry*Tests.swift|\
      .agents/docs/hotkey-pipeline-gate.md|\
      .agents/docs/app-policy.md|\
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
  echo "[hotkey-gate] Base=$BASE_REF | Auto-routed tier: $SELECTED_TIER"
  if [[ "$SELECTED_TIER" == "skip" ]]; then
    echo "[hotkey-gate] No hotkey/policy pipeline paths changed. SKIP."
    exit 0
  fi
fi

if [[ -z "$OUT_DIR" ]]; then
  OUT_DIR="/tmp/mos-hotkey-gate/$(date +%Y%m%d-%H%M%S)"
fi
mkdir -p "$OUT_DIR"
TIER1_JSON="$OUT_DIR/tier1-results.json"

run_boundary_lint() {
  echo "[hotkey-gate] Running static Hotkey & Logi boundary lints..."
  local lint_args=(--check-gate-diff "$BASE_REF")
  if [[ "$STRICT_GATE_DIFF" -eq 1 ]]; then
    lint_args+=(--strict-gate-diff)
  fi
  "$ROOT_DIR/scripts/qa/lint-hotkey-boundary.sh" "${lint_args[@]}"
  "$ROOT_DIR/scripts/qa/lint-logi-boundary.sh"
}

run_tier1() {
  echo "[hotkey-gate] Running Tier 1 full-pipeline hotkey matrix & unit regression tests..."
  local test_targets=(
    -only-testing:MosTests/HotkeyPipelineRegressionTests
    -only-testing:MosTests/ApplicationPolicyPersistenceTests
    -only-testing:MosTests/ApplicationPolicyResolverTests
    -only-testing:MosTests/OptionsMigrationTests
    -only-testing:MosTests/ButtonCoreLifecycleTests
    -only-testing:MosTests/ButtonUtilsCacheTests
    -only-testing:MosTests/ButtonBindingTests
    -only-testing:MosTests/InputProcessorTests
    -only-testing:MosTests/ShortcutExecutorOpenTargetTests
    -only-testing:MosTests/ScrollActionPortTests
    -only-testing:MosTests/ScrollCoreHotkeyTests
    -only-testing:MosTests/ScrollTargetApplicationRulesTests
    -only-testing:MosTests/LogiBoundaryEnforcementTests
    -only-testing:MosTests/LogiUsageBootstrapTests
    -only-testing:MosTests/LogiBridgeDispatchTests
    -only-testing:MosTests/UsageRegistryTests
    -only-testing:MosTests/UsageRegistryEndToEndTests
    -only-testing:MosTests/LogiDivertReconciliationTests
    -only-testing:MosTests/LogiTeardownTests
  )

  if [[ "$CONTRIBUTOR_MODE" -eq 1 ]]; then
    local iso_derived="${MOS_HOTKEY_ISOLATED_DERIVED:-/tmp/mos-hotkey-tier1-derived}"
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
    echo "[hotkey-gate] Tier 1 isolated contributor/CI build (DerivedData=$iso_derived, ad-hoc signed)..."
    TEST_RUNNER_MOS_HOTKEY_REPORT_OUT="$TIER1_JSON" MOS_HOTKEY_REPORT_OUT="$TIER1_JSON" "${xcode_cmd[@]}"
  else
    pkill -x "Mos Debug" 2>/dev/null || true
    TEST_RUNNER_MOS_HOTKEY_REPORT_OUT="$TIER1_JSON" MOS_HOTKEY_REPORT_OUT="$TIER1_JSON" \
      xcodebuild -scheme Debug -destination 'platform=macOS' test \
      "${test_targets[@]}" \
      DEVELOPMENT_TEAM=N7Z52F27XK \
      "CODE_SIGN_IDENTITY=Apple Development"
  fi
  echo "[hotkey-gate] Tier 1 PASSED."
}

run_tier2() {
  echo "[hotkey-gate] Running Tier 2 -O hot-path microbench & generating visual report in $OUT_DIR..."
  python3 "$ROOT_DIR/scripts/qa/hotkey-pipeline/hotkey-benchmark.py" \
    --tier1-json "$TIER1_JSON" \
    --out "$OUT_DIR"
}

run_boundary_lint
run_tier1
if [[ "$SELECTED_TIER" == "tier2" ]]; then
  run_tier2
else
  python3 "$ROOT_DIR/scripts/qa/hotkey-pipeline/hotkey-benchmark.py" \
    --tier1-json "$TIER1_JSON" \
    --out "$OUT_DIR" \
    --skip-bench
fi
