#!/bin/bash
# UI 交互可达性与布局验证一键脚本:
# - 默认模式: 静态 Storyboard 完整性 lint + UIInteractionAuditTests + UILayoutSmokeTests (含双外观 PNG)
# - --audit-only: 仅跑静态 Storyboard lint + 零 PNG 的 UIInteractionAuditTests (~1s, 适合交互改动与日常快速迭代)
# 前置: 无 Mos Debug 实例在跑 (test host 启动会终止已有实例).
set -euo pipefail
cd "$(dirname "$0")/../.."

AUDIT_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --audit-only) AUDIT_ONLY=1 ;;
    -h|--help)
      echo "Usage: scripts/qa/render-ui.sh [--audit-only]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

python3 scripts/qa/lint-storyboard.py

if pgrep -f "Mos Debug.app" >/dev/null 2>&1; then
  echo "error: Mos Debug 正在运行, 先退出它 (Xcode 停止调试或 quit 应用) 再执行" >&2
  exit 1
fi

IDENTITY="${MOS_TEST_SIGN_IDENTITY:-Apple Development}"
TEAM="${MOS_TEST_TEAM:-N7Z52F27XK}"
LOG="$(mktemp -t mos-render-ui)"

if [[ "$AUDIT_ONLY" -eq 1 ]]; then
  TEST_ARGS=(-only-testing:MosTests/UIInteractionAuditTests)
else
  TEST_ARGS=(-only-testing:MosTests/UIInteractionAuditTests -only-testing:MosTests/UILayoutSmokeTests)
fi

if ! xcodebuild -scheme Debug -destination 'platform=macOS' test \
  "${TEST_ARGS[@]}" \
  CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="$TEAM" \
  > "$LOG" 2>&1; then
  echo "UI verification failed; last lines:" >&2
  tail -50 "$LOG" >&2
  exit 1
fi

grep -E "\[UIAudit\]|Test Suite '(UIInteractionAuditTests|UILayoutSmokeTests)'" "$LOG"
if [[ "$AUDIT_ONLY" -eq 0 ]]; then
  echo "渲染产物 (逐张目检):"
  grep -oE "\[UILayoutSmoke\] rendered .+" "$LOG" | sed 's/\[UILayoutSmoke\] rendered /  /'
fi
